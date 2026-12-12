import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

/// Backfills and account attribution for history whose logs are gone or carry no account.
final class HistoryGapsTests: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_773_144_000)
    private let day = "2026-03-10"
    private let account = "00000000-0000-0000-0000-00000000000a"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "history-gaps-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "cache/account.sqlite"),
                  activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
    }

    private func write(_ text: String, _ url: URL, modified: Date? = nil, created: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        var attributes: [FileAttributeKey: Any] = [.modificationDate: modified ?? now]
        if let created { attributes[.creationDate] = created }
        try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
    }

    private func seed(_ store: CodexUsageStatisticsCache, provider: String, source: String, day: String, tokens: Int64) async throws {
        let row = TokenUsageRow(day: day, counts: .init(total: tokens))
        let cursor = TokenUsageCursor(size: 1, modified: now, offset: 0)
        let saved = try await store.replaceTokenUsage(provider: provider, updates: [.init(accountID: nil, source: source,
            rows: [row], cursor: cursor, previous: nil)], observedAt: now)
        XCTAssertTrue(saved)
    }

    private func totals(_ store: CodexUsageStatisticsCache, _ service: String, from: String = "2026-03-01") async throws -> [String: Int64] {
        try await store.historyRows(from: from, through: day).filter { $0.point.service == service && $0.quarter == nil }
            .reduce(into: [:]) { $0[$1.point.accountID ?? "", default: 0] += $1.point.tokens }
    }

    // MARK: Codex

    private func codexState(_ home: URL, _ rows: [(id: String, rollout: String, tokens: Int64, user: String?, account: String?)]) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appending(path: "state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cwd TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '', creator_user_id TEXT, creator_account_id TEXT)
            """, nil, nil, nil), SQLITE_OK)
        let updated = Int64(now.timeIntervalSince1970) - 3_600
        for row in rows {
            var q: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO threads VALUES(?,?,?,?,?,'gpt-6','/work','',?,?)", -1, &q, nil), SQLITE_OK)
            sqlite3_bind_text(q, 1, row.id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(q, 2, row.rollout, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(q, 3, updated - 600)
            sqlite3_bind_int64(q, 4, updated)
            sqlite3_bind_int64(q, 5, row.tokens)
            if let user = row.user { sqlite3_bind_text(q, 6, user, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            if let id = row.account { sqlite3_bind_text(q, 7, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            XCTAssertEqual(sqlite3_step(q), SQLITE_DONE)
            sqlite3_finalize(q)
        }
    }

    func testCodexThreadsWithDeletedRolloutsAreAddedOnceToTheirCreatorAccount() async throws {
        let home = root.appending(path: "codex"), sessions = home.appending(path: "sessions")
        let kept = sessions.appending(path: "kept.jsonl")
        try write("{}\n", kept)
        try codexState(home, [
            (id: "a", rollout: sessions.appending(path: "a.jsonl").path, tokens: 100, user: "user-1", account: "chatgpt-1"),
            (id: "b", rollout: sessions.appending(path: "b.jsonl").path, tokens: 50, user: nil, account: nil),
            (id: "c", rollout: kept.path, tokens: 70, user: "user-1", account: "chatgpt-1"),
            (id: "d", rollout: sessions.appending(path: "d.jsonl").path, tokens: 900, user: "user-1", account: "chatgpt-1"),
            (id: "e", rollout: sessions.appending(path: "e.jsonl").path, tokens: 30, user: "user-2", account: "chatgpt-1"),
        ])
        let owner = AccountRecord(id: UUID(uuidString: account)!, identity: AccountIdentity(providerID: .codex,
            userID: "user-1", accountID: "chatgpt-1", authMode: .chatGPT), home: home, source: home, importedAt: now,
            verification: .init(state: .verifiedLocally, checkedAt: now, detail: ""), credentialDigest: "d")
        let store = try ledger()
        try await seed(store, provider: "codex", source: "codex:d", day: day, tokens: 900)
        // A rollout of the same model, split 60/10/30/0, that is not in the threads table.
        let split = TokenUsageRow(day: day, model: "gpt-6", counts: .init(input: 60, output: 10, cacheRead: 30, cacheWrite: 0, total: 100))
        let saved = try await store.replaceTokenUsage(provider: "codex", updates: [.init(accountID: nil, source: "codex:z",
            rows: [split], cursor: .init(size: 1, modified: now, offset: 0), previous: nil)], observedAt: now)
        XCTAssertTrue(saved)
        for _ in 0..<2 {
            try await CodexThreadBackfill.ingest(home: home, accounts: [owner], ledger: store, now: now)
            // a: its creator's account; b and e (another user on the same workspace): shared; c: its log
            // still exists; d: counted before its log was deleted, so its rows move to the creator.
            let result = try await totals(store, "codex")
            XCTAssertEqual(result, [account: 100 + 900, "shared:codex": 100 + 50 + 30])
        }
        let a = try await store.historyRows(from: day, through: day).first { $0.session == "codex:a" }
        XCTAssertEqual(a?.point.counts, .init(input: 60, output: 10, cacheRead: 30, cacheWrite: 0, total: 100))
        try write("{}\n", sessions.appending(path: "a.jsonl"))
        try await CodexThreadBackfill.ingest(home: home, accounts: [owner], ledger: store, now: now)
        let restored = try await totals(store, "codex")
        XCTAssertEqual(restored, [account: 900, "shared:codex": 180])
    }

    func testCodexBackfillPagesPastCountedAndUnchangedThreads() async throws {
        let home = root.appending(path: "codex")
        let store = try ledger()
        try codexState(home, (1...521).map { ("t\($0)", "", 1, nil, nil) })
        try await seed(store, provider: "codex", source: "codex:t9", day: day, tokens: 10)
        let page = try CodexThreadBackfill.threads(in: home.appending(path: "state_5.sqlite"),
                                                  since: .distantPast, after: "")
        XCTAssertEqual(page.count, 256, "Read only one batch of thread metadata at a time")
        for _ in 0..<2 {
            try await CodexThreadBackfill.ingest(home: home, accounts: [], ledger: store, now: now)
            let result = try await totals(store, "codex")
            XCTAssertEqual(result, ["shared:codex": 530])
        }
    }

    func testInvalidLateThreadRollsBackEarlierPages() async throws {
        let home = root.appending(path: "codex")
        let store = try ledger()
        let badID = String(repeating: "z", count: 16_385)
        try codexState(home, (1...256).map { ("t\($0)", "", 1, nil, nil) } + [(badID, "", 1, nil, nil)])
        do {
            try await CodexThreadBackfill.ingest(home: home, accounts: [], ledger: store, now: now)
            XCTFail("An oversized source ID must fail the backfill")
        } catch CodexUsageStatisticsCacheError.invalidSnapshot {}
        let saved = try await store.tokenCursors(provider: "codex")
        XCTAssertTrue(saved.isEmpty)
    }

    // MARK: Droid

    private func droidSession(_ folder: URL, _ id: String, org: String, tokens: Int, born: Date) throws {
        try write(#"{"type":"session_start","id":"\#(id)","cwd":"/work","organizationId":"\#(org)","owner":"me"}"# + "\n",
                  folder.appending(path: id + ".jsonl"), created: born)
        try write(#"{"model":"m","tokenUsage":{"inputTokens":\#(tokens),"outputTokens":0,"cacheReadTokens":0}}"#,
                  folder.appending(path: id + ".settings.json"))
    }

    func testDroidSessionsGoToTheLiveAccountOnlyForItsOrganization() async throws {
        let sessions = root.appending(path: "droid"), folder = sessions.appending(path: "-work")
        let since = now.addingTimeInterval(-7_200)
        try droidSession(folder, "new", org: "org-live", tokens: 10, born: now.addingTimeInterval(-60))
        try droidSession(folder, "older", org: "org-live", tokens: 20, born: since.addingTimeInterval(-86_400))
        try droidSession(folder, "other", org: "org-old", tokens: 40, born: since.addingTimeInterval(-86_400))
        let store = try ledger()
        try await NativeTokenIngest.droid(sessions, into: store, pricing: nil, now: now)
        let unknown = try await totals(store, "droid")
        XCTAssertEqual(unknown, ["shared:droid": 70])
        for _ in 0..<2 {
            try await NativeTokenIngest.droid(sessions, into: store, pricing: nil, live: (account, since), now: now)
            let result = try await totals(store, "droid")
            XCTAssertEqual(result, [account: 30, "shared:droid": 40])
        }
        // Two organizations since the account went live: no evidence which one is the account's.
        try droidSession(folder, "mixed", org: "org-old", tokens: 5, born: now.addingTimeInterval(-30))
        try await NativeTokenIngest.droid(sessions, into: store, pricing: nil, live: (account, since), now: now)
        let mixed = try await totals(store, "droid")
        XCTAssertEqual(mixed, ["shared:droid": 75])
    }

    // MARK: OpenCode

    func testOpenCodeMessagesCountOnceAcrossBothTablesAndOnlyAssistantTurns() async throws {
        let folder = root.appending(path: "opencode")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appending(path: "opencode.db").path, &db), SQLITE_OK)
        let ms = Int64(now.timeIntervalSince1970 * 1000) - 60_000
        let tokens = #"{"total":175,"input":100,"output":10,"reasoning":5,"cache":{"read":60,"write":0}}"#
        // OpenCode 2 rows carry the whole reply between `model` and `tokens`; this one is 4 KB of filler
        // that also quotes a "tokens" key, so only the row's own last `tokens` object may count.
        let filler = String(repeating: "x", count: 4_000) + #"\"tokens\":{\"input\":999}"#
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER,
              time_updated INTEGER, data TEXT);
            INSERT INTO message VALUES('m1','s',\(ms),\(ms),'{"role":"assistant","modelID":"qwen","providerID":"qwen_cloud","tokens":\(tokens)}');
            INSERT INTO message VALUES('u1','s',\(ms),\(ms),'{"role":"user","tokens":\(tokens)}');
            INSERT INTO session_message VALUES('m1','s','assistant',1,\(ms),\(ms),'{"model":{"id":"qwen"},"tokens":\(tokens)}');
            INSERT INTO session_message VALUES('m2','s','assistant',2,\(ms),\(ms),
              '{"model":{"providerID":"qwen_cloud","id":"qwen-2"},"text":"\(filler)","tokens":{"input":7,"output":3},"cost":0}');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let store = try ledger()
        for _ in 0..<2 {
            try await OpenCodeTokenIngest.ingest(folder, into: store, now: now)
            let rows = try await store.historyRows(from: day, through: day).filter { $0.quarter == nil }.map(\.point)
            XCTAssertEqual(rows.reduce(0) { $0 + $1.tokens }, 175 + 10)
            XCTAssertEqual(rows.first { $0.tokens == 175 }?.counts, .init(input: 100, output: 15, cacheRead: 60, cacheWrite: 0, total: 175))
            XCTAssertEqual(Set(rows.map(\.accountID)), ["shared:opencode"])
            XCTAssertEqual(Set(rows.map(\.model)), ["qwen", "qwen-2"])
        }
    }

    func testOpenCodeIncrementalPassMatchesAFullRescan() async throws {
        let folder = root.appending(path: "opencode"), file = folder.appending(path: "opencode.db")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ms = Int64(now.timeIntervalSince1970 * 1000) - 7_200_000
        var touch = 0.0
        func exec(_ sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)
            touch += 1
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(touch)], ofItemAtPath: file.path)
        }
        func row(_ id: String, _ created: Int64, _ updated: Int64, _ input: Int) -> String {
            "INSERT OR REPLACE INTO session_message VALUES('\(id)','s','assistant',0,\(created),\(updated),"
                + #"'{"model":{"id":"m"},"tokens":{"input":\#(input),"output":1}}');"#
        }
        func snapshot(_ store: CodexUsageStatisticsCache) async throws -> [String] {
            try await store.historyRows(from: day, through: day)
                .map { "\($0.quarter ?? -1) \($0.point.model ?? "") \($0.point.counts)" }.sorted()
        }
        try exec("""
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER,
              time_updated INTEGER, data TEXT);
            \(row("a", ms, ms, 10))
            """)
        let store = try ledger()
        try await OpenCodeTokenIngest.ingest(folder, into: store, now: now)
        // A reply that kept running (same row, more tokens, later time_updated) and a new reply.
        try exec(row("a", ms, ms + 60_000, 30) + row("b", ms + 120_000, ms + 120_000, 5))
        try await OpenCodeTokenIngest.ingest(folder, into: store, now: now)
        let full = try CodexUsageStatisticsCache(databaseURL: root.appending(path: "full/account.sqlite"),
                                                 activityDatabaseURL: root.appending(path: "full/daily.sqlite"))
        try await OpenCodeTokenIngest.ingest(folder, into: full, now: now)
        let incremental = try await snapshot(store)
        let rescan = try await snapshot(full)
        XCTAssertEqual(incremental, rescan)
        var total = try await totals(store, "opencode")
        XCTAssertEqual(total, ["shared:opencode": 31 + 6])

        // A row stamped before the watermark is not read again, which shows the pass is incremental.
        try exec(row("old", ms, ms - 3_600_000, 100))
        try await OpenCodeTokenIngest.ingest(folder, into: store, now: now)
        total = try await totals(store, "opencode")
        XCTAssertEqual(total, ["shared:opencode": 37])
        // A replaced database file (new file number) is read in full again.
        let copy = folder.appending(path: "copy.tmp")
        try FileManager.default.copyItem(at: file, to: copy)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: copy, to: file)
        try await OpenCodeTokenIngest.ingest(folder, into: store, now: now)
        total = try await totals(store, "opencode")
        XCTAssertEqual(total, ["shared:opencode": 37 + 101])
    }

    // MARK: Grok Build

    func testGrokTurnsAfterTheFirstSignInGoToThatUsersAccount() async throws {
        let sessions = root.appending(path: "grok/sessions"), log = root.appending(path: "grok/logs/unified.jsonl")
        let signIn = now.addingTimeInterval(-3_600)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try write(#"{"ts":"\#(formatter.string(from: signIn))","lvl":"info","msg":"auth init user_info check","ctx":{"user_id":"u-1","needs_user_info":false},"pid":1,"src":"x","ver":"1"}"# + "\n", log)
        func turn(_ id: String, _ tokens: Int, at date: Date) -> String {
            #"{"params":{"_meta":{"agentTimestampMs":\#(Int(date.timeIntervalSince1970 * 1000)),"eventId":"\#(id)"},"update":{"sessionUpdate":"turn_completed","usage":{"modelUsage":{"g":{"inputTokens":\#(tokens),"outputTokens":0}}}}}}"# + "\n"
        }
        try write(turn("late", 10, at: now.addingTimeInterval(-60)), sessions.appending(path: "p/late/updates.jsonl"))
        try write(turn("early", 20, at: signIn.addingTimeInterval(-60)), sessions.appending(path: "p/early/updates.jsonl"))
        let store = try ledger()
        for _ in 0..<2 {
            let owner = try await NativeTokenIngest.grokOwner(log: log, users: ["u-1": account], into: store, now: now)
            XCTAssertEqual(owner?.account, account)
            try await NativeTokenIngest.grok(sessions, into: store, owner: owner, now: now)
            let result = try await totals(store, "grok-build")
            XCTAssertEqual(result, [account: 10, "shared:grok-build": 20])
        }
        // A second user in the log: the turns no longer name one account.
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"ts":"\#(formatter.string(from: now))","msg":"auth init user_info check","ctx":{"user_id":"u-2"}}"# + "\n").utf8))
        try handle.close()
        let owner = try await NativeTokenIngest.grokOwner(log: log, users: ["u-1": account], into: store, now: now)
        XCTAssertNil(owner)
        try await NativeTokenIngest.grok(sessions, into: store, owner: owner, now: now)
        let shared = try await totals(store, "grok-build")
        XCTAssertEqual(shared, ["shared:grok-build": 30])
    }
}
