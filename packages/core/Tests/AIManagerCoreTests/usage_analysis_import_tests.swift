import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

final class UsageAnalysisImportTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let home = URL(fileURLWithPath: "/Users/example")
    private let day = "2026-01-01"

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func fixture() throws -> (CodexUsageStatisticsCache, URL) {
        let store = try CodexUsageStatisticsCache(
            databaseURL: root.appending(path: "cache/usage.sqlite"),
            activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
        let url = root.appending(path: "analysis.sqlite")
        try CodexUsageStatisticsCache.withDatabase(at: url) { db in
            try CodexUsageStatisticsCache.execute(db, """
                CREATE TABLE workspaces(tool,session,project,origin);
                CREATE TABLE metrics(tool,session,project,total);
                CREATE TABLE zcode_requests(id PRIMARY KEY,session,model,project,started_ms,input,output,
                    cache_read,cache_write,total);
                CREATE TABLE continue_usage(id PRIMARY KEY,model,prompt,generated,timestamp);
                INSERT INTO metrics VALUES ('codex','one','/projects/alpha',500),
                    ('codex','absent','/projects/alpha',999), ('droid','one','/projects/beta',20);
                INSERT INTO workspaces VALUES ('codex','two','/a','thread'), ('codex','two','/b','session'),
                    ('codex','three','/conflict','thread');
                INSERT INTO zcode_requests VALUES ('req','z','m','/z',1767225600000,4,5,6,7,22),
                    ('unknown','x','m',NULL,1767225600000,1,2,NULL,NULL,3);
                INSERT INTO continue_usage VALUES ('req','m',2,3,'2026-01-01T01:02:03.000Z'),
                    ('bad','m','invalid',3,1767225600), ('unix','m',1,1,1767225600);
                """)
        }
        return (store, url)
    }

    func testContinueSQLiteTimestampIsUTC() async throws {
        let (store, url) = try fixture()
        try CodexUsageStatisticsCache.withDatabase(at: url) { db in
            try CodexUsageStatisticsCache.execute(db, """
                INSERT INTO continue_usage VALUES ('sqlite-date','m',7,5,'2025-05-15 00:01:02')
                """)
        }
        _ = try await store.importUsageAnalysis(from: url, home: home)
        let rows = try await store.usageRecords(from: "2025-05-15", through: "2025-05-15", provider: "continue")
        XCTAssertEqual(rows.map(\.tokensForTotal), [12])
    }

    func testReplayAndUnassignedUsage() async throws {
        let (store, url) = try fixture()
        let original = try Data(contentsOf: url)
        let instant = Date(timeIntervalSince1970: 1_767_225_600)
        let cursor = TokenUsageCursor(size: 1, modified: instant, offset: 1)
        let rows: [TokenUsageRow] = [
            .init(day: day, project: "Unknown project", counts: .init(total: 10), sessionID: "codex:one"),
            .init(day: day, counts: .init(total: 11), sessionID: "codex:two"),
            .init(day: day, project: "/known", counts: .init(total: 12), sessionID: "codex:three"),
        ]
        _ = try await store.replaceTokenUsage(provider: "codex", accountID: nil, source: "scan", rows: rows,
                                              cursor: cursor, replacing: nil, observedAt: instant)
        _ = try await store.replaceTokenUsage(provider: "droid", accountID: nil, source: "scan", rows: [
            .init(day: day, project: "/Users/example/.factory", counts: .init(total: 20), sessionID: "one")
        ], cursor: cursor, replacing: nil, observedAt: instant)
        let first = try await store.importUsageAnalysis(from: url, home: home)
        XCTAssertEqual(first.projectMappings, 3)
        XCTAssertEqual(first.zcodeRequests, 2)
        XCTAssertEqual(first.continueEvents, 2)
        XCTAssertEqual(first.skipped, 1)
        let again = try await store.importUsageAnalysis(from: url, home: home)
        XCTAssertEqual(again.projectMappings, 0)
        XCTAssertEqual(again.duplicates, 4)
        XCTAssertEqual(try Data(contentsOf: url), original)
        _ = try await store.replaceTokenUsage(provider: "codex", accountID: nil, source: "scan", rows: rows,
                                              cursor: cursor, replacing: cursor, observedAt: instant)
        let records = try await store.usageRecords(from: day, through: day, provider: nil)
        XCTAssertEqual(records.count, 8)
        XCTAssertEqual(records.reduce(0) { $0 + $1.tokensForTotal }, 85)
        XCTAssertEqual(records.first { $0.session == "codex:one" }?.project, "/projects/alpha")
        XCTAssertEqual(records.first { $0.session == "one" }?.project, "/projects/beta")
        XCTAssertNil(records.first { $0.session == "codex:two" }?.project)
        XCTAssertEqual(records.first { $0.session == "codex:three" }?.project, "/known")
        XCTAssertEqual(records.first { $0.session == "z" }?.project, "/z")
        XCTAssertEqual(records.first { $0.session == "z" }?.counts?.cacheWrite, 7)
        XCTAssertNil(records.first { $0.session == "x" }?.project)
        XCTAssertTrue(records.filter { $0.provider == "continue" }.allSatisfy {
            $0.shared && $0.project == nil && $0.session == nil
        })
    }

    func testInvalidEventRollsBackEarlierWrites() async throws {
        let (store, url) = try fixture()
        try CodexUsageStatisticsCache.withDatabase(at: url) { db in
            try CodexUsageStatisticsCache.execute(db, """
                INSERT INTO continue_usage VALUES ('oversized',hex(zeroblob(9000)),1,1,1767225600)
                """)
        }
        do {
            _ = try await store.importUsageAnalysis(from: url, home: home)
            XCTFail("Expected oversized model to abort the transaction")
        } catch CodexUsageStatisticsCacheError.invalidSnapshot {}
        let rows = try await store.usageRecords(from: day, through: day, provider: nil)
        XCTAssertTrue(rows.isEmpty)
    }
}
