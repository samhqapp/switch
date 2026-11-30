import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

/// Fixtures copy the shape of the Copilot CLI's `~/.copilot/session-store.db` table `assistant_usage_events`
/// (`input_tokens` includes cache read and cache write) and its `logs/process-*.log` sign-in line.
final class CopilotTokenIngestTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "CopilotTokenIngestTests-\(UUID())")
    private let now = Date(timeIntervalSince1970: 1_773_144_000) // 2026-03-10T12:00:00Z
    private var home: URL { root.appending(path: "home") }
    private var database: URL { CopilotTokenIngest.database(home: home) }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "support/cache/account.sqlite"),
                  activityDatabaseURL: root.appending(path: "support/activity/daily.sqlite"))
    }

    private func insert(_ values: [String]) throws {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE IF NOT EXISTS assistant_usage_events (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
              turn_index INTEGER, model TEXT NOT NULL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,
              cache_write_tokens INTEGER, reasoning_tokens INTEGER, initiator TEXT, created_at TEXT DEFAULT (datetime('now')),
              event_id TEXT);
            """ + values.map {
                "INSERT INTO assistant_usage_events (session_id, model, input_tokens, output_tokens, cache_read_tokens, "
                    + "cache_write_tokens, reasoning_tokens, created_at, event_id) VALUES (\($0));"
            }.joined()
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func log(_ name: String, _ text: String) throws {
        let folder = CopilotTokenIngest.logsFolder(home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appending(path: name))
    }

    private func account(_ login: String) -> AccountRecord {
        AccountRecord(id: UUID(), identity: AccountIdentity(providerID: ProviderID(rawValue: "copilot"),
                                                            userID: "github:\(login)", authMode: .oauth),
                      home: home, source: home, importedAt: now,
                      verification: .init(state: .verifiedLocally, checkedAt: now, detail: ""), credentialDigest: "d")
    }

    func testFreshInputExcludesCacheAndBothTimeFormatsRead() throws {
        try insert([
            "'s1', 'claude-sonnet-5.5', 45174, 2722, 39350, 5822, 56, '2026-03-10T08:46:14.897Z', 'e1'",
            "'s1', 'gemini-3.6-flash', 300, 10, 100, 0, 40, '2026-03-09 10:00:00', NULL",
        ])
        let calls = try CopilotTokenIngest.calls(in: database)
        XCTAssertEqual(calls.map(\.id), ["s1#e1", "s1#row:2"], "a row without event_id keeps its row id")
        XCTAssertEqual(calls[0].counts, TokenUsageCounts(input: 2, output: 2722, cacheRead: 39350, cacheWrite: 5822, total: 47896))
        XCTAssertEqual(calls[0].date.timeIntervalSince1970, 1_773_132_374.897, accuracy: 0.01)
        XCTAssertEqual(calls[1].counts, TokenUsageCounts(input: 200, output: 10, cacheRead: 100, cacheWrite: 0, total: 310),
                       "Gemini reasoning is not billed, so it is not added to output")
        XCTAssertEqual(calls[1].date, Date(timeIntervalSince1970: 1_773_050_400))
        XCTAssertEqual(calls[1].model, "gemini-3.6-flash")
    }

    func testOwnerIsTheAccountTheLogsNameElseTheOnlySavedOne() throws {
        let logs = CopilotTokenIngest.logsFolder(home: home)
        let octo = account("octo"), kim = account("kim")
        XCTAssertEqual(CopilotTokenIngest.owner(logs: logs, accounts: [octo]), octo.id.uuidString.lowercased(),
                       "no log: the only saved Copilot account")
        XCTAssertNil(CopilotTokenIngest.owner(logs: logs, accounts: [octo, kim]), "no log and two accounts: shared")
        try log("process-1-1.log", "2026-03-10T00:01:48.192Z [INFO] Signed in to https://github.com as Kim.\n")
        XCTAssertEqual(CopilotTokenIngest.owner(logs: logs, accounts: [octo, kim]), kim.id.uuidString.lowercased())
        XCTAssertNil(CopilotTokenIngest.owner(logs: logs, accounts: [octo]), "the CLI login is not a saved account")
        try log("process-2-2.log", "x [INFO] Signed in to https://github.com as octo.\n")
        XCTAssertNil(CopilotTokenIngest.owner(logs: logs, accounts: [octo, kim]), "two CLI logins: shared")
    }

    func testOverviewShowsCopilotOnItsAccountAndRescansOnlyWhenTheDatabaseChanges() async throws {
        try insert([
            "'s1', 'gpt-5.4', 1100, 20, 1000, 0, 5, '2026-03-10T08:00:00Z', NULL",
            "'s1', 'gpt-5.4', 10, 2, 0, 0, 0, '2026-03-09T08:00:00Z', NULL",
        ])
        let owner = account("octo").id.uuidString.lowercased()
        let store = try ledger()
        var sources = UsageHistorySources(ledger: store)
        sources.copilotDatabase = database
        sources.copilotAccountID = owner
        let history = UsageHistory(sources: sources)
        let week = await history.snapshot(now: now).summary(period: .week, grouping: .account)
        XCTAssertEqual(week.groups.map(\.key), [owner])
        XCTAssertEqual(week.groups.first?.counts, TokenUsageCounts(input: 110, output: 22, cacheRead: 1_000, cacheWrite: 0, total: 1_132))

        let source = "native:file:" + database.resolvingSymlinksInPath().path
        let cursor = try await store.tokenCursor(provider: "copilot", source: source)
        try await UsageHistory.ingestNative(sources, into: store, now: now)
        let unchanged = try await store.tokenCursor(provider: "copilot", source: source)
        XCTAssertEqual(unchanged, cursor, "an unchanged database is not read again")

        try insert(["'s2', 'gpt-5.4', 5, 5, 0, 0, 0, '2026-03-10T10:00:00Z', 'e9'"])
        let second = await history.snapshot(now: now)
        XCTAssertEqual(second.summary(period: .week, grouping: .account).totals.tokens, 1_142, "a new call adds, nothing doubles")
        let points = try await UsageHistory.activityDays(ledger: store, days: 30, now: now)
        XCTAssertEqual(Set(points.map(\.accountID)), [owner], "the account card reads the same rows")
    }
}
