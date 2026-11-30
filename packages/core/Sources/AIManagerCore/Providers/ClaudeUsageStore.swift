import CSQLite
import Foundation

#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import CRT
#else
import Glibc
#endif

/// One unpriced payload per source log. A scan writes only files whose fingerprints changed.
final class ClaudeUsageStore {
    private let db: OpaquePointer
    private let maximumPayloadBytes: Int
    private var bytesSincePrune = 0
    private(set) var rebuilt = false
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let failure = AIManagerError.operationFailed("Could not read or update the Claude usage cache.")
    private static let schema = """
        CREATE TABLE IF NOT EXISTS claude_files(
            path TEXT PRIMARY KEY, size INTEGER NOT NULL, mtime REAL NOT NULL, payload BLOB NOT NULL)
        """

    init(url: URL, maximumPayloadBytes: Int = 512 * 1_024 * 1_024) throws {
        self.maximumPayloadBytes = maximumPayloadBytes
        let parent = url.deletingLastPathComponent()
        try CoreSupport.privateDirectory(parent, fileManager: .default, preserveExistingACL: true)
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
    }

    deinit { sqlite3_close(db) }

    static func removeLegacyFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return unlink(url.path) == 0
    }

    func read(path: String, size: Int, mtime: Double) throws -> Data? {
        do {
            return try withStatement("SELECT payload FROM claude_files WHERE path=? AND size=? AND mtime=?") { statement in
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

    func write(path: String, size: Int, mtime: Double, data: Data) throws {
        guard data.count <= maximumPayloadBytes else {
            try withStatement("DELETE FROM claude_files WHERE path=?") { statement in
                guard sqlite3_bind_text(statement, 1, path, -1, Self.transient) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
            }
            return
        }
        // Bound temporary growth during the first import as well as the final committed payload.
        if bytesSincePrune >= maximumPayloadBytes / 4 { try pruneToBudget() }
        try withStatement("INSERT OR REPLACE INTO claude_files(path,size,mtime,payload) VALUES(?,?,?,?)") { statement in
            try bindFile(statement, path: path, size: size, mtime: mtime)
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, 4, $0.baseAddress, UInt64($0.count), Self.transient)
            }
            guard result == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
        }
        bytesSincePrune += data.count
    }

    func update(pruneBefore cutoff: Double?, _ changes: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            if let cutoff {
                try withStatement("DELETE FROM claude_files WHERE mtime < ?") { statement in
                    guard sqlite3_bind_double(statement, 1, cutoff) == SQLITE_OK,
                          sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure }
                }
            }
            try changes()
            try pruneToBudget()
            try execute("COMMIT")
        } catch {
            let code = sqlite3_errcode(db)
            try? execute("ROLLBACK")
            try recover(code: code)
            throw error
        }
    }

    private func pruneToBudget() throws {
        try withStatement("""
            DELETE FROM claude_files
            WHERE (SELECT total(length(payload)) FROM claude_files) > ?1 AND rowid IN (
                SELECT id FROM (
                    SELECT rowid AS id, sum(length(payload)) OVER (ORDER BY mtime DESC, path) AS bytes
                    FROM claude_files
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
