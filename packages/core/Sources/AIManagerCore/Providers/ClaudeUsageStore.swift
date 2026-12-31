import CSQLite
import Foundation

import Darwin

/// Compressed per-file aggregates and compact message fingerprints.
final class ClaudeUsageStore {
    private let db: OpaquePointer
    private let maximumPayloadBytes: Int
    private var bytesSincePrune = 0
    private(set) var rebuilt = false
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let failure = AIManagerError.operationFailed("Could not read or update the Claude usage cache.")
    private static let schema = """
        CREATE TABLE IF NOT EXISTS claude_aggregates(
            path TEXT PRIMARY KEY, size INTEGER NOT NULL, mtime REAL NOT NULL, payload BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS claude_links(
            path TEXT PRIMARY KEY, size INTEGER NOT NULL, mtime REAL NOT NULL, payload BLOB NOT NULL)
        """

    init(url: URL, maximumPayloadBytes: Int = 512 * 1_024 * 1_024) throws {
        self.maximumPayloadBytes = maximumPayloadBytes
        let parent = url.deletingLastPathComponent()
        try CoreSupport.privateDirectory(parent, fileManager: .default)
        // Foundation can shorten /private/var to /var. SQLite NOFOLLOW requires the physical parent path.
        guard let physicalParent = realpath(parent.path, nil) else { throw Self.failure }
        defer { free(physicalParent) }
        let path = (String(cString: physicalParent) as NSString).appendingPathComponent(url.lastPathComponent)
        if !CoreSupport.entryExists(url) {
            let fd = open(path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
            if fd >= 0 { _ = close(fd) } else if errno != EEXIST { throw Self.failure }
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw Self.failure }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let opened else {
            sqlite3_close(opened)
            throw Self.failure
        }
        db = opened
        sqlite3_busy_timeout(db, 2_000)
        if info.st_size == 0 { try execute("PRAGMA auto_vacuum=FULL") }
        do { try execute(Self.schema) } catch { try recover(code: sqlite3_errcode(db)) }
        try? finishCompaction()
    }

    deinit { sqlite3_close(db) }

    var legacyTable: Bool {
        (try? withStatement("SELECT 1 FROM sqlite_master WHERE type='table' AND name='claude_files'") {
            sqlite3_step($0) == SQLITE_ROW
        }) ?? false
    }

    struct File: Equatable { var path: String; var size: Int; var mtime: Double }

    /// Called after the final budget eviction, under the same write lock as COMMIT.
    private func finishMigration(files: [File], cutoff: Double) throws -> (durable: Bool, missing: Set<String>) {
        let missing = try withStatement("SELECT 1 FROM claude_aggregates WHERE path=? AND size=? AND mtime=?") { statement in
            var missing = Set<String>()
            for file in files {
                sqlite3_reset(statement)
                try bindFile(statement, path: file.path, size: file.size, mtime: file.mtime)
                switch sqlite3_step(statement) {
                case SQLITE_ROW: break
                case SQLITE_DONE: missing.insert(file.path)
                default: throw Self.failure
                }
            }
            return missing
        }
        guard missing.isEmpty else { return (false, missing) }
        guard legacyTable else { return (true, []) }
        let rebuilt = Set(files.map(\.path))
        let complete = try withStatement("SELECT path FROM claude_files WHERE mtime >= ?") { statement in
            guard sqlite3_bind_double(statement, 1, cutoff) == SQLITE_OK else { throw Self.failure }
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                guard let bytes = sqlite3_column_text(statement, 0) else { throw Self.failure }
                let path = String(cString: bytes)
                // A chat folder moved behind a symlink keeps its old path in claude_files.
                if !rebuilt.contains(path), !rebuilt.contains(URL(fileURLWithPath: path).resolvingSymlinksInPath().path) {
                    var info = stat()
                    guard lstat(path, &info) != 0, errno == ENOENT || errno == ENOTDIR else { return false }
                }
                step = sqlite3_step(statement)
            }
            guard step == SQLITE_DONE else { throw Self.failure }
            return true
        }
        if complete {
            try execute("DROP TABLE claude_files")
            try execute("PRAGMA user_version=1")
        }
        return (complete, [])
    }

    /// user_version 1 is the committed migration awaiting a separate VACUUM transaction.
    /// A busy reader or an interrupted process leaves the marker for the next open.
    private func finishCompaction() throws {
        func pragma(_ sql: String) throws -> Int64 {
            try withStatement(sql) {
                guard sqlite3_step($0) == SQLITE_ROW else { throw Self.failure }
                return sqlite3_column_int64($0, 0)
            }
        }
        guard try pragma("PRAGMA user_version") == 1 else { return }
        if try pragma("PRAGMA freelist_count") > 0 { try execute("VACUUM") }
        try execute("PRAGMA user_version=2")
    }

    static func removeLegacyFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return unlink(url.path) == 0
    }

    func read(path: String, size: Int, mtime: Double) throws -> Data? {
        do {
            return try withStatement("SELECT payload FROM claude_aggregates WHERE path=? AND size=? AND mtime=?") { statement in
                try bindFile(statement, path: path, size: size, mtime: mtime)
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return nil
                case SQLITE_ROW:
                    guard let bytes = sqlite3_column_blob(statement, 0) else { throw Self.failure }
                    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                default: throw Self.failure
                }
            }
        } catch {
            try recover(code: sqlite3_errcode(db))
            return nil
        }
    }

    /// What links a file to its messages and sessions, without its sums. Nil when missing or unreadable.
    func links(path: String, size: Int, mtime: Double) -> Data? {
        try? withStatement("SELECT payload FROM claude_links WHERE path=? AND size=? AND mtime=?") { statement in
            try bindFile(statement, path: path, size: size, mtime: mtime)
            guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        }
    }

    func writeLinks(path: String, size: Int, mtime: Double, data: Data) throws {
        try withStatement("INSERT OR REPLACE INTO claude_links(path,size,mtime,payload) VALUES(?,?,?,?)") { statement in
            try bindFile(statement, path: path, size: size, mtime: mtime)
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, 4, $0.baseAddress, UInt64($0.count), Self.transient)
            }
            guard result == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
        }
    }

    func previousPayload(path: String, smallerThan size: Int) throws -> Data? {
        try withStatement("SELECT payload FROM claude_aggregates WHERE path=? AND size<?") { statement in
            guard sqlite3_bind_text(statement, 1, path, -1, Self.transient) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 2, Int64(size)) == SQLITE_OK else { throw Self.failure }
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(statement, 0) else { throw Self.failure }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            default: throw Self.failure
            }
        }
    }

    func write(path: String, size: Int, mtime: Double, data: Data) throws {
        guard data.count <= maximumPayloadBytes else {
            try withStatement("DELETE FROM claude_aggregates WHERE path=?") { statement in
                guard sqlite3_bind_text(statement, 1, path, -1, Self.transient) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
            }
            return
        }
        // Bound temporary growth during the first import as well as the final committed payload.
        if bytesSincePrune >= maximumPayloadBytes / 4 { try pruneToBudget() }
        try withStatement("INSERT OR REPLACE INTO claude_aggregates(path,size,mtime,payload) VALUES(?,?,?,?)") { statement in
            try bindFile(statement, path: path, size: size, mtime: mtime)
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, 4, $0.baseAddress, UInt64($0.count), Self.transient)
            }
            guard result == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
        }
        bytesSincePrune += data.count
    }

    @discardableResult
    func update(pruneBefore cutoff: Double?, migration: (files: [File], cutoff: Double)? = nil,
                _ changes: () throws -> Void) throws -> (durable: Bool, missing: Set<String>) {
        var result: (durable: Bool, missing: Set<String>) = (false, [])
        try execute("BEGIN IMMEDIATE")
        do {
            if let cutoff {
                for table in ["claude_aggregates", "claude_links"] {
                    try withStatement("DELETE FROM \(table) WHERE mtime < ?") { statement in
                        guard sqlite3_bind_double(statement, 1, cutoff) == SQLITE_OK,
                              sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
                    }
                }
            }
            try changes()
            try pruneToBudget()
            if let migration { result = try finishMigration(files: migration.files, cutoff: migration.cutoff) }
            try execute("COMMIT")
        } catch {
            let code = sqlite3_errcode(db)
            try? execute("ROLLBACK")
            try recover(code: code)
            throw error
        }
        if result.durable { try? finishCompaction() }
        return result
    }

    private func pruneToBudget() throws {
        try withStatement("""
            DELETE FROM claude_aggregates
            WHERE (SELECT total(length(payload)) FROM claude_aggregates) > ?1 AND rowid IN (
                SELECT id FROM (
                    SELECT rowid AS id, sum(length(payload)) OVER (ORDER BY mtime DESC, path) AS bytes
                    FROM claude_aggregates
                ) WHERE bytes > ?1)
            """) { statement in
            guard sqlite3_bind_int64(statement, 1, Int64(maximumPayloadBytes)) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
        }
        bytesSincePrune = 0
    }

    /// RESET_DATABASE lets SQLite lock and rebuild its file in place, even with another process using the cache.
    private func recover(code: Int32) throws {
        guard code == SQLITE_CORRUPT || code == SQLITE_NOTADB,
              switch_sqlite_reset_database(db, 1) == SQLITE_OK else { throw Self.failure }
        do {
            defer { _ = switch_sqlite_reset_database(db, 0) }
            try execute("VACUUM")
        }
        try execute(Self.schema)
        rebuilt = true
    }

    private func bindFile(_ statement: OpaquePointer, path: String, size: Int, mtime: Double) throws {
        guard sqlite3_bind_text(statement, 1, path, -1, Self.transient) == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, Int64(size)) == SQLITE_OK,
              sqlite3_bind_double(statement, 3, mtime) == SQLITE_OK else { throw Self.failure }
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Self.failure }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Self.failure }
    }
}
