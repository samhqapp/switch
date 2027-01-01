import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

final class UsageDatabaseTests: XCTestCase {
    func testCheckpointedAndLiveWAL() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "test ?#.db")
        func read() throws -> Int32 {
            let db = try UsageDatabase.open(url)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_db_readonly(db, "main"), 1)
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM calls", -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return sqlite3_column_int(statement, 0)
        }
        var writer: OpaquePointer?
        let seed = root.appending(path: "seed.db")
        XCTAssertEqual(sqlite3_open(seed.path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; CREATE TABLE calls(id); INSERT INTO calls VALUES(1)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_wal_checkpoint(writer, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        try FileManager.default.copyItem(at: seed, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-wal"))
        XCTAssertEqual(try read(), 1)
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO calls VALUES(2)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try read(), 2)
    }
}
