import CSQLite
import Darwin
import Foundation

/// A private index of conversation files: where each file is and its stamps, never what it says.
/// Calls block on disk work, so run them from a detached utility task. A SQLite write lock keeps scans
/// one at a time across tasks and processes, and one transaction per scan makes a cancelled scan leave no trace.
public enum ConversationIndex {
    public struct Summary: Sendable {
        /// Every file the index knows, including files that are missing now.
        public let total: Int
        /// Files that are new or whose stamps differ from the last scan.
        public let changed: Int
        /// Files whose stamps are the same as in the last scan.
        public let skipped: Int
        /// Known files this scan could not reach, plus each existing path that could not be read.
        public let unavailable: Int
        public let lastScan: Date
    }

    static let databaseName = "conversation-index.sqlite"

    /// `full` looks in every place and lists every folder again. Otherwise the scan covers the default roots and
    /// the roots of earlier full scans, and lists only folders that changed.
    public static func refresh(paths: ManagerPaths, full: Bool) throws -> Summary {
        try refresh(paths: paths, full: full, roots: ConversationSources.roots(paths: paths, full: full),
                    accepts: { ConversationSources.accepts($0, in: $1) })
    }

    /// The last finished scan, or nil before the first one.
    public static func summary(paths: ManagerPaths) throws -> Summary? {
        guard let database = try ConversationIndexDatabase(paths: paths, create: false),
              try database.version() != 0 else { return nil }
        return try database.rows("SELECT total, changed, skipped, unavailable, finished FROM scan WHERE id = 1") {
            Summary(total: Int($0.int(0)), changed: Int($0.int(1)), skipped: Int($0.int(2)),
                    unavailable: Int($0.int(3)), lastScan: Date(timeIntervalSince1970: $0.double(4)))
        }.first
    }

    static func refresh(paths: ManagerPaths, full: Bool, roots: [ConversationSources.Root],
                        accepts: @escaping (URL, ConversationSources.Root) -> Bool) throws -> Summary {
        try Task.checkCancellation()
        guard let database = try ConversationIndexDatabase(paths: paths, create: true) else {
            throw AIManagerError.operationFailed("Could not create the conversation index.")
        }
        try database.beginScan()
        do {
            let summary = try ConversationScan(database: database, full: full, accepts: accepts)
                .run(roots: roots, paths: paths)
            try Task.checkCancellation()
            try database.run("COMMIT")
            return summary
        } catch {
            try? database.run("ROLLBACK")
            throw error
        }
    }
}

/// Metadata that tells one state of a file or folder from another. Any difference counts, so a restored older
/// file is a change too. The device number is left out: it can differ after each mount of an external drive.
private struct ConversationStamp: Equatable {
    var size: Int64 = 0
    var modified: Int64 = 0
    var changed: Int64 = 0
    var inode: Int64 = 0

    init(size: Int64, modified: Int64, changed: Int64, inode: Int64) {
        self.size = size
        self.modified = modified
        self.changed = changed
        self.inode = inode
    }

    init(_ info: stat) {
        size = Int64(info.st_size)
        modified = Self.nanoseconds(info.st_mtimespec)
        changed = Self.nanoseconds(info.st_ctimespec)
        inode = Int64(bitPattern: UInt64(info.st_ino))
    }

    /// Never equals a real folder, so the next scan lists the folder again.
    static let unknown = ConversationStamp(size: -1, modified: 0, changed: 0, inode: 0)

    /// Joins a database with its log. The inode stays that of the database.
    mutating func add(_ log: ConversationStamp) {
        size &+= log.size
        modified = max(modified, log.modified)
        changed = max(changed, log.changed)
    }

    private static func nanoseconds(_ time: timespec) -> Int64 {
        Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec)
    }
}

private final class ConversationScan {
    private struct KnownFile {
        let id: Int64
        let stamp: ConversationStamp
        let provider: String
    }

    private static let pageSize: Int64 = 256
    /// Some drives round times to two seconds. A folder modified this recently can change again with the same time.
    private static let settleTime: Int64 = 2_000_000_000

    private let database: ConversationIndexDatabase
    private let full: Bool
    private let accepts: (URL, ConversationSources.Root) -> Bool
    private var changed = 0
    private var skipped = 0
    private var failed = 0

    init(database: ConversationIndexDatabase, full: Bool, accepts: @escaping (URL, ConversationSources.Root) -> Bool) {
        self.database = database
        self.full = full
        self.accepts = accepts
    }

    func run(roots: [ConversationSources.Root], paths: ManagerPaths) throws -> ConversationIndex.Summary {
        for root in try resolvedRoots(roots, paths: paths) {
            try scan(root)
        }
        let total = try database.rows("SELECT count(*) FROM files") { Int($0.int(0)) }.first ?? 0
        let summary = ConversationIndex.Summary(
            total: total, changed: changed, skipped: skipped,
            unavailable: total - changed - skipped + failed, lastScan: Date())
        try database.run("""
            INSERT OR REPLACE INTO scan (id, total, changed, skipped, unavailable, finished) VALUES (1, ?, ?, ?, ?, ?)
            """, [.int(Int64(summary.total)), .int(Int64(summary.changed)), .int(Int64(summary.skipped)),
                  .int(Int64(summary.unavailable)), .double(summary.lastScan.timeIntervalSince1970)])
        return summary
    }

    /// Reachable roots by real path, without repeats. The deepest root comes first and owns the files that
    /// a wider root also covers, whatever order the caller used.
    private func resolvedRoots(_ roots: [ConversationSources.Root], paths: ManagerPaths) throws -> [ConversationSources.Root] {
        let saved = try database.rows("SELECT provider, path, kind FROM roots WHERE full = 1") {
            Self.root(provider: $0.text(0), path: $0.text(1), kind: $0.text(2))
        }
        var resolved: Set<ConversationSources.Root> = []
        for root in roots + saved {
            try Task.checkCancellation()
            guard paths.allowsRead(root.url) else { continue }
            guard let path = realpath(root.url.path, nil) else {
                noteFailure(errno)
                continue
            }
            defer { free(path) }
            resolved.insert(Self.root(provider: root.provider, path: String(cString: path), kind: root.kind))
        }
        return resolved.sorted {
            let first = $0.url.path, second = $1.url.path
            let depths = (first.utf8.count, second.utf8.count)
            if depths.0 != depths.1 { return depths.0 > depths.1 }
            return (first, $0.provider, $0.kind) < (second, $1.provider, $1.kind)
        }
    }

    /// A kind that begins with `file:` names one database file. Every other root is a folder.
    private static func isDatabaseFile(_ kind: String) -> Bool { kind.hasPrefix("file:") }

    private static func root(provider: String, path: String, kind: String) -> ConversationSources.Root {
        .init(provider: provider, url: URL(fileURLWithPath: path, isDirectory: !isDatabaseFile(kind)), kind: kind)
    }

    /// Checks only the named file and its write-ahead log, never the other files beside it.
    private func scanDatabaseFile(_ root: ConversationSources.Root) throws {
        let folder = root.url.deletingLastPathComponent().path
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return noteFailure(errno) }
        defer { close(descriptor) }
        _ = try checkFile(root.url.lastPathComponent, in: folder, descriptor: descriptor,
                          provider: root.provider, includesLog: true)
    }

    private func scan(_ root: ConversationSources.Root) throws {
        let path = root.url.path
        let key: [ConversationIndexDatabase.Value] = [.text(root.provider), .text(path), .text(root.kind)]
        try database.run("""
            INSERT INTO roots (provider, path, kind, full) VALUES (?, ?, ?, ?)
            ON CONFLICT (provider, path, kind) DO UPDATE SET full = max(full, excluded.full)
            """, key + [.int(full ? 1 : 0)])
        if Self.isDatabaseFile(root.kind) { return try scanDatabaseFile(root) }
        guard let id = try database.rows("SELECT id FROM roots WHERE provider = ? AND path = ? AND kind = ?", key, {
            $0.int(0)
        }).first else { return }

        // The waiting folders live in a temporary table, so a wide tree does not fill memory.
        try addFolder(path, parent: "", rootID: id)
        while let next = try database.rows("SELECT id, path FROM temp.queue ORDER BY id DESC LIMIT 1", [], {
            ($0.int(0), $0.text(1))
        }).first {
            try Task.checkCancellation()
            try database.run("DELETE FROM temp.queue WHERE id = ?", [.int(next.0)])
            try withAutoreleasePool { try scanFolder(next.1, root: root, rootID: id) }
        }
    }

    private func scanFolder(_ path: String, root: ConversationSources.Root, rootID: Int64) throws {
        // The path is a real path, so a symbolic link anywhere in it means it was swapped.
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return noteFailure(errno) }
        guard let stream = fdopendir(descriptor) else {
            noteFailure(errno)
            close(descriptor)
            return
        }
        defer { closedir(stream) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return noteFailure(errno) }
        let stamp = ConversationStamp(info)
        let folderKey: [ConversationIndexDatabase.Value] = [.int(rootID), .text(path)]
        let saved = try database.rows(
            "SELECT size, modified, changed, inode FROM folders WHERE root_id = ? AND path = ?", folderKey) { $0.stamp(0) }.first
        if !full, saved == stamp {
            return try checkKnownEntries(of: path, descriptor: descriptor, rootID: rootID)
        }

        let complete = try listFolder(path, stream: stream, descriptor: descriptor, root: root, rootID: rootID)
        var after = stat()
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let settled = complete && fstat(descriptor, &after) == 0 && ConversationStamp(after) == stamp
            && stamp.modified < now - Self.settleTime
        let trusted = settled ? stamp : .unknown
        if trusted != saved {
            try database.run("""
                UPDATE folders SET size = ?, modified = ?, changed = ?, inode = ? WHERE root_id = ? AND path = ?
                """, trusted.values + folderKey)
        }
    }

    /// The folder has the same entries as before. Appending to a file does not touch its folder, so check each file.
    private func checkKnownEntries(of folder: String, descriptor: Int32, rootID: Int64) throws {
        var last = ""
        while true {
            let names = try database.rows(
                "SELECT name FROM files WHERE folder = ? AND name > ? ORDER BY name LIMIT ?",
                [.text(folder), .text(last), .int(Self.pageSize)]) { $0.text(0) }
            for name in names {
                try Task.checkCancellation()
                _ = try checkFile(name, in: folder, descriptor: descriptor, provider: nil)
            }
            guard let final = names.last else { break }
            last = final
        }
        try database.run("INSERT INTO temp.queue (path) SELECT path FROM folders WHERE root_id = ? AND parent = ?",
                         [.int(rootID), .text(folder)])
    }

    /// Reads the folder one entry at a time. False when an entry was missed and the folder needs another listing.
    private func listFolder(_ folder: String, stream: UnsafeMutablePointer<DIR>, descriptor: Int32,
                            root: ConversationSources.Root, rootID: Int64) throws -> Bool {
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name) else { return false }
        var complete = true
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                let code = errno
                if code != 0 {
                    noteFailure(code)
                    complete = false
                }
                return complete
            }
            // The record is often shorter than `dirent`, so read the name in place and never copy the struct.
            let rawName = (UnsafeRawPointer(entry) + nameOffset).assumingMemoryBound(to: CChar.self)
            guard let name = String(validatingUTF8: rawName) else {
                failed += 1
                complete = false
                continue
            }
            if name == "." || name == ".." { continue }

            var type = Int32(entry.pointee.d_type)
            if type == Int32(DT_UNKNOWN) {
                var info = stat()
                guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    noteFailure(errno)
                    complete = false
                    continue
                }
                if info.st_mode & S_IFMT == S_IFDIR { type = Int32(DT_DIR) }
                if info.st_mode & S_IFMT == S_IFREG { type = Int32(DT_REG) }
            }

            // Symbolic links match neither case, so the scan never leaves the root and never loops.
            if type == Int32(DT_DIR) {
                try addFolder(Self.join(folder, name), parent: folder, rootID: rootID)
            } else if type == Int32(DT_REG) {
                let accepted = withAutoreleasePool {
                    accepts(URL(fileURLWithPath: Self.join(folder, name), isDirectory: false), root)
                }
                if accepted, try !checkFile(name, in: folder, descriptor: descriptor, provider: root.provider) {
                    complete = false
                }
            }
        }
    }

    /// Compares one file with its row. `provider` is nil for a known file, which keeps its provider.
    /// False when the file could not be checked; its row stays as it was.
    private func checkFile(_ name: String, in folder: String, descriptor: Int32, provider: String?,
                           includesLog: Bool = false) throws -> Bool {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            noteFailure(errno)
            return false
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return false }
        var stamp = ConversationStamp(info)
        if includesLog || name.hasSuffix(".db") || name.hasSuffix(".sqlite") {
            // New rows stay in the log until SQLite copies them into the main file.
            var log = stat()
            if fstatat(descriptor, name + "-wal", &log, AT_SYMLINK_NOFOLLOW) != 0 {
                noteFailure(errno)
            } else if log.st_mode & S_IFMT == S_IFREG {
                stamp.add(ConversationStamp(log))
            }
        }
        let known = try database.rows("""
            SELECT id, provider, size, modified, changed, inode FROM files WHERE folder = ? AND name = ?
            """, [.text(folder), .text(name)]) {
            KnownFile(id: $0.int(0), stamp: $0.stamp(2), provider: $0.text(1))
        }.first

        guard let known else {
            guard let provider else { return true }
            try database.run("""
                INSERT INTO files (provider, folder, name, size, modified, changed, inode) VALUES (?, ?, ?, ?, ?, ?, ?)
                """, [.text(provider), .text(folder), .text(name)] + stamp.values)
            _ = try markSeen(database.lastInsertedID)
            changed += 1
            return true
        }
        // An overlapping root already counted this file.
        guard try markSeen(known.id) else { return true }
        let owner = provider ?? known.provider
        if known.stamp == stamp { skipped += 1 } else { changed += 1 }
        if known.stamp != stamp || known.provider != owner {
            try database.run("""
                UPDATE files SET provider = ?, size = ?, modified = ?, changed = ?, inode = ? WHERE id = ?
                """, [.text(owner)] + stamp.values + [.int(known.id)])
        }
        return true
    }

    /// Saves the folder before it is read: when reading fails, later scans still try it again.
    private func addFolder(_ path: String, parent: String, rootID: Int64) throws {
        try database.run("INSERT OR IGNORE INTO folders (root_id, path, parent, size, modified, changed, inode) VALUES (?, ?, ?, ?, ?, ?, ?)",
                         [.int(rootID), .text(path), .text(parent)] + ConversationStamp.unknown.values)
        try database.run("INSERT INTO temp.queue (path) VALUES (?)", [.text(path)])
    }

    private func markSeen(_ id: Int64) throws -> Bool {
        try database.run("INSERT OR IGNORE INTO temp.seen (id) VALUES (?)", [.int(id)])
        return database.changedRows > 0
    }

    /// A missing path is normal: an app that is not installed, a deleted chat, an unplugged drive.
    private func noteFailure(_ code: Int32) {
        if code != ENOENT, code != ENOTDIR { failed += 1 }
    }

    private static func join(_ folder: String, _ name: String) -> String {
        folder == "/" ? "/" + name : folder + "/" + name
    }
}

private extension ConversationStamp {
    var values: [ConversationIndexDatabase.Value] {
        [.int(size), .int(modified), .int(changed), .int(inode)]
    }
}

private final class ConversationIndexDatabase {
    enum Value {
        case int(Int64)
        case double(Double)
        case text(String)
    }

    struct Row {
        let statement: OpaquePointer

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func stamp(_ first: Int32) -> ConversationStamp {
            ConversationStamp(size: int(first), modified: int(first + 1), changed: int(first + 2), inode: int(first + 3))
        }
    }

    private static let schemaVersion: Int64 = 1
    private static let lockWait: TimeInterval = 60
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    var lastInsertedID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changedRows: Int32 { sqlite3_changes(handle) }

    /// Nil when there is no index yet and `create` is false.
    init?(paths: ManagerPaths, create: Bool) throws {
        let support = paths.applicationSupport
        guard paths.allowsRead(support) else { throw AIManagerError.unsafePath(support.path) }
        if create { try CoreSupport.privateDirectory(support, fileManager: .default) }
        // SQLITE_OPEN_NOFOLLOW refuses a link anywhere in the path, and /var is one on macOS.
        guard let resolved = realpath(support.path, nil) else {
            if !create, errno == ENOENT { return nil }
            throw AIManagerError.unsafePath(support.path)
        }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/" + ConversationIndex.databaseName
        guard try Self.secureFile(path, create: create) else { return nil }

        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            // Swift runs deinit only for a fully built object, and a throwing init may not be one.
            let failure = error()
            sqlite3_close_v2(handle)
            handle = nil
            throw failure
        }
        sqlite3_busy_timeout(handle, 250)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    /// Checks by path only: closing a second descriptor on the file would drop the SQLite locks of this process.
    private static func secureFile(_ path: String, create: Bool) throws -> Bool {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw AIManagerError.unsafePath(path) }
            guard create else { return false }
            let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if descriptor >= 0 {
                close(descriptor)
            } else if errno != EEXIST {
                throw AIManagerError.operationFailed("Could not create the conversation index.")
            }
            guard lstat(path, &info) == 0 else { throw AIManagerError.unsafePath(path) }
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw AIManagerError.unsafePath(path)
        }
        if info.st_mode & 0o777 != 0o600 {
            guard fchmodat(AT_FDCWD, path, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else { throw AIManagerError.unsafePath(path) }
        }
        return true
    }

    /// Takes the write lock and holds it until COMMIT or ROLLBACK. Readers keep seeing the last finished scan.
    func beginScan() throws {
        let deadline = Date().addingTimeInterval(Self.lockWait)
        try waitForLock("PRAGMA journal_mode=WAL", until: deadline)
        try execute("""
            PRAGMA synchronous=NORMAL;
            PRAGMA temp_store=FILE;
            CREATE TEMP TABLE queue (id INTEGER PRIMARY KEY, path TEXT NOT NULL);
            CREATE TEMP TABLE seen (id INTEGER PRIMARY KEY);
            """)
        try waitForLock("BEGIN IMMEDIATE", until: deadline)
        guard try version() == 0 else { return }
        try execute("""
            CREATE TABLE roots (
                id INTEGER PRIMARY KEY, provider TEXT NOT NULL, path TEXT NOT NULL, kind TEXT NOT NULL,
                full INTEGER NOT NULL, UNIQUE (provider, path, kind));
            CREATE TABLE folders (
                root_id INTEGER NOT NULL, path TEXT NOT NULL, parent TEXT NOT NULL, size INTEGER NOT NULL,
                modified INTEGER NOT NULL, changed INTEGER NOT NULL, inode INTEGER NOT NULL,
                PRIMARY KEY (root_id, path)) WITHOUT ROWID;
            CREATE INDEX folders_by_parent ON folders (root_id, parent);
            CREATE TABLE files (
                id INTEGER PRIMARY KEY, provider TEXT NOT NULL, folder TEXT NOT NULL, name TEXT NOT NULL,
                size INTEGER NOT NULL, modified INTEGER NOT NULL, changed INTEGER NOT NULL, inode INTEGER NOT NULL,
                UNIQUE (folder, name));
            CREATE TABLE scan (
                id INTEGER PRIMARY KEY CHECK (id = 1), total INTEGER NOT NULL, changed INTEGER NOT NULL,
                skipped INTEGER NOT NULL, unavailable INTEGER NOT NULL, finished REAL NOT NULL);
            PRAGMA user_version = \(Self.schemaVersion);
            """)
    }

    /// 0 for an index that has no finished scan yet.
    func version() throws -> Int64 {
        let version = try rows("PRAGMA user_version") { $0.int(0) }.first ?? 0
        guard version == 0 || version == Self.schemaVersion else {
            throw AIManagerError.operationFailed("A newer version of Switch made the conversation index.")
        }
        return version
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try rows(sql, values) { _ in }
    }

    func rows<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> T) throws -> [T] {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .int(let number): result = sqlite3_bind_int64(statement, index, number)
            case .double(let number): result = sqlite3_bind_double(statement, index, number)
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            }
            guard result == SQLITE_OK else { throw error() }
        }
        var output: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: output.append(try read(Row(statement: statement)))
            case SQLITE_DONE: return output
            default: throw error()
            }
        }
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error() }
        statements[sql] = statement
        return statement
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    /// Each try waits up to the busy timeout, so Cancel is noticed quickly.
    private func waitForLock(_ sql: String, until deadline: Date) throws {
        while true {
            try Task.checkCancellation()
            let result = sqlite3_exec(handle, sql, nil, nil, nil)
            if result == SQLITE_OK { return }
            guard result == SQLITE_BUSY else { throw error() }
            guard Date() < deadline else {
                throw AIManagerError.operationFailed("Another conversation scan is still running.")
            }
            // SQLite can report busy at once, without using its own timeout.
            sqlite3_sleep(50)
        }
    }

    private func error() -> AIManagerError {
        let detail = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown error"
        return .operationFailed("The conversation index failed: \(detail)")
    }
}
