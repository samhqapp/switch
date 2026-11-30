import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

final class CodexTokenScannerTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appending(path: "codex") }
    private var database: URL { root.appending(path: "activity/daily.sqlite") }
    private var file: URL { home.appending(path: "sessions/rollout.jsonl") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "CodexTokenScanner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "cache/usage.sqlite"), activityDatabaseURL: database)
    }

    private func metadata(_ id: String, fork: Bool = false) -> [String: Any] {
        var payload = ["id": id, "cwd": "/Project"]
        if fork { payload["forked_from_id"] = "original" }
        return ["type": "session_meta", "payload": payload]
    }

    private func event(_ total: Int, _ time: String, _ fields: [String: Int] = [:]) -> [String: Any] {
        var counts = fields
        counts["total_tokens"] = total
        return ["timestamp": time, "type": "event_msg", "payload": ["type": "token_count", "info": [
            "total_token_usage": counts, "last_token_usage": ["total_tokens": 9_999]]]]
    }

    private func lines(_ records: [[String: Any]]) throws -> Data {
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record))
            data.append(10)
        }
        return data
    }

    private func append(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func stored(_ columns: String) throws -> [[String?]] {
        var db: OpaquePointer?, query: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        let sql = "SELECT \(columns) FROM token_usage WHERE provider='codex' AND quarter=-1 ORDER BY day,source"
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(query) }
        var rows: [[String?]] = []
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(query)).map { sqlite3_column_text(query, $0).map { String(cString: $0) } })
            default: throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    func testPartialLineRestartFourClassesAndArchiveCopy() async throws {
        let records: [[String: Any]] = [
            metadata("original"), ["type": "turn_context", "payload": ["model": "gpt-test"]],
            event(120, "2026-09-15T23:59:00Z", ["input_tokens": 100, "cached_input_tokens": 40,
                                                  "cache_write_input_tokens": 10, "output_tokens": 20])]
        let first = try lines(records)
        let last = try lines([event(180, "2026-09-16T00:01:00Z",
            ["input_tokens": 150, "cached_input_tokens": 60, "cache_write_input_tokens": 10, "output_tokens": 30])])
        let split = last.count / 2
        try (first + last.prefix(split)).write(to: file)
        let cache = try ledger()
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        let cursor = try await cache.tokenCursor(provider: "codex", source: CoreSupport.canonical(file).path)
        XCTAssertEqual(cursor?.offset, Int64(first.count))
        XCTAssertEqual(cursor?.size, Int64(first.count + split))
        do {
            try await CodexTokenScanner.preserve(files: [file], home: home, ledger: cache)
            XCTFail("Partial source accepted for deletion")
        } catch AIManagerError.invalidSource { }
        try append(last.suffix(from: split))
        let reopened = try ledger()
        try await CodexTokenScanner.scan(home: home, ledger: reopened)
        let copy = home.appending(path: "archived_sessions/copied.jsonl")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: copy)
        try await CodexTokenScanner.scan(home: home, ledger: reopened)
        try await CodexTokenScanner.preserve(files: [file], home: home, ledger: reopened)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: copy)
        try await CodexTokenScanner.scan(home: home, ledger: reopened)
        XCTAssertEqual(try stored("day,model,input,output,cache_read,cache_write,total"), [
            ["2026-09-15", "gpt-test", "50", "20", "40", "10", "120"],
            ["2026-09-16", "gpt-test", "30", "10", "20", "0", "60"]])
    }

    func testGrowingRewriteReplaysChangedModelBeforeOldOffset() async throws {
        let cache = try ledger()
        let first = event(25, "2026-09-14T10:00:00Z")
        func records(_ model: String) -> [[String: Any]] {
            [metadata("original"), ["type": "turn_context", "payload": ["model": model]], first]
        }
        try lines(records("old-model")).write(to: file)
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: lines(records("new-model") + [event(35, "2026-09-14T12:00:00Z")]))
        try handle.close()
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        XCTAssertEqual(try stored("model,total"), [["new-model", "35"]])
    }

    func testMissingCountersStayUnknownAndOnlyExclusiveHomesHaveOwners() async throws {
        func account(_ path: URL) -> AccountRecord {
            .init(id: UUID(), identity: .init(authMode: .chatGPT), home: path, source: path,
                  importedAt: Date(), verification: .init(state: .verifiedLocally, detail: ""), credentialDigest: "")
        }
        let exclusive = account(root.appending(path: "exclusive"))
        let privateFile = exclusive.home.appending(path: "sessions/private.jsonl")
        try FileManager.default.createDirectory(at: privateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines([metadata("a"), event(12, "2026-09-16T00:00:00Z", ["input_tokens": 10, "output_tokens": 2])]).write(to: file)
        try lines([metadata("b"), event(12, "2026-09-16T00:00:00Z", ["input_tokens": 10, "output_tokens": 2,
                        "cached_input_tokens": 0, "cache_write_input_tokens": 0])]).write(to: privateFile)
        let paths = ManagerPaths(applicationSupport: root, defaultHome: home, sharedRoot: home,
                                 orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        try await CodexTokenScanner.scan(paths: paths, accounts: [account(home), exclusive], ledger: ledger())
        XCTAssertEqual(try stored("account,input,output,cache_read,cache_write,total"), [
            ["shared:codex", nil, "2", nil, nil, "12"], [exclusive.id.uuidString.lowercased(), "10", "2", "0", "0", "12"]])
    }

    func testResetInheritedCountersAndTruncationRetainKnownActivityAndProtectCleanup() async throws {
        let initial = [metadata("original"), event(100, "2026-09-16T01:00:00Z"), event(200, "2026-09-16T02:00:00Z")]
        try lines(initial).write(to: file)
        let cache = try ledger()
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        try append(lines([event(5, "2026-09-16T03:00:00Z")]))
        let fork = home.appending(path: "sessions/fork.jsonl")
        try lines([metadata("fork", fork: true)] + initial).write(to: fork)
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        XCTAssertEqual(try stored("total"), [["200"]])
        for source in [file, fork] {
            do {
                try await CodexTokenScanner.preserve(files: [source], home: home, ledger: cache)
                XCTFail("Inherited or regressed counters accepted")
            } catch AIManagerError.invalidSource { }
        }
        try lines(Array(initial.prefix(2))).write(to: file)
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        do {
            try await CodexTokenScanner.preserve(files: [file], home: home, ledger: cache)
            XCTFail("Cleanly parsed truncation accepted")
        } catch AIManagerError.invalidSource { }
        try Data().write(to: file)
        try await CodexTokenScanner.scan(home: home, ledger: cache)
        do {
            try await CodexTokenScanner.preserve(files: [file], home: home, ledger: cache)
            XCTFail("Truncation before metadata lost the retained thread identity")
        } catch AIManagerError.invalidSource { }
        XCTAssertEqual(try stored("total"), [["200"]])
    }
}
