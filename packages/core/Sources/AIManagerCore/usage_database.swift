import CSQLite
import Foundation

enum UsageDatabase {
    /// macOS can return CANTOPEN on the first query of a checkpointed WAL
    /// database because a read-only connection cannot create the sidecars.
    /// Both importers compare the database and WAL stamps again before saving.
    static func open(_ url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle = db else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        sqlite3_busy_timeout(handle, 2_000)
        let result = sqlite3_exec(handle, "SELECT count(*) FROM sqlite_master", nil, nil, nil)
        if result == SQLITE_OK { return handle }
        sqlite3_close(handle)
        guard result == SQLITE_CANTOPEN else { throw CocoaError(.fileReadCorruptFile) }
        for suffix in ["-wal", "-journal", "-shm"] {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: url.path + suffix)
                throw AIManagerError.sourceChanged
            } catch CocoaError.fileReadNoSuchFile { continue }
        }
        db = nil
        let uri = URL(fileURLWithPath: url.path).absoluteString + "?immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let snapshot = db else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        return snapshot
    }
}
