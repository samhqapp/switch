import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

final class HistoryCacheTests: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_773_144_000) // 2026-03-10T12:00:00Z

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "HistoryCacheTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var activityURL: URL { root.appending(path: "activity/daily.sqlite") }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try CodexUsageStatisticsCache(databaseURL: root.appending(path: "cache/usage.sqlite"),
                                      activityDatabaseURL: activityURL)
    }

    private func day(_ offset: Int) -> String {
        ClaudeCostScanner.utcDayName(Int(now.timeIntervalSince1970 / 86_400) - offset)
    }

    private func put(_ store: CodexUsageStatisticsCache, _ source: String, _ tokens: Int64, age: Int = 0,
                     provider: String = "pi", event: String? = nil) async throws {
        let row = TokenUsageRow(day: day(age), model: "m1", project: "/Projects/alpha",
                                counts: .init(total: tokens), eventID: event)
        let previous = try await store.tokenCursor(provider: provider, source: source)
        let saved = try await store.replaceTokenUsage(
            provider: provider, accountID: nil, source: source, rows: tokens == 0 ? [] : [row],
            cursor: .init(size: tokens, modified: now, offset: 0), replacing: previous, observedAt: now)
        XCTAssertTrue(saved)
    }

    private func total(_ snapshot: UsageHistorySnapshot) -> Int64 {
        snapshot.summary(period: .year, grouping: .model).totals.tokens
    }

    // MARK: Saved day sums

    private let accountA = "aaaaaaaa-0000-0000-0000-000000000001"
    private let accountB = "bbbbbbbb-0000-0000-0000-000000000002"
    private let rates = ["gpt-5.1-codex": ModelRate(input: 1, output: 10, cacheRead: 0.1)]

    /// Every lane and overlap rule: shared and account rows, API reports beside transcripts, charts,
    /// old whole-project rows, unknown counters, copied events across days, and today's quarters.
    private func seed(_ store: CodexUsageStatisticsCache) async throws {
        let quarter = Int64(now.timeIntervalSince1970 / 900) - 2
        func save(_ provider: String, _ source: String, _ account: String?, _ rows: [TokenUsageRow]) async throws {
            let saved = try await store.replaceTokenUsage(
                provider: provider, accountID: account, source: source, rows: rows,
                cursor: .init(size: 1, modified: now, offset: 0), replacing: nil, observedAt: now)
            XCTAssertTrue(saved)
        }
        for age in [0, 1, 6, 20, 45, 200, 364, 400] {
            let full = TokenUsageCounts(input: 10, output: 5, cacheRead: 3, cacheWrite: 2, total: 20)
            try await save("claude-code", "c-shared-\(age)", nil, [
                .init(day: day(age), model: "claude-x", project: "/Projects/alpha", counts: full, costUSD: 0.1),
                .init(day: day(age), model: "claude-x", project: "/Projects/alpha", counts: full, costUSD: 0.2,
                      eventID: "second"),
                .init(day: day(age), model: "claude-y", project: "/Projects/beta", counts: .init(total: 7),
                      coverage: "partial-utc"),
                .init(day: day(age), model: "claude-z", project: "/Projects/beta", counts: .init(total: 0)),
            ])
            try await save("claude-code", "c-own-\(age)", accountA, [
                .init(day: day(age), model: "claude-x", project: "/Projects/alpha",
                      counts: .init(input: 4, output: 1, total: 5))])
            try await save("pi", "a-\(age)", nil, [
                .init(day: day(age), model: "m1", project: "/Projects/beta", counts: .init(total: 30),
                      eventID: "copied-\(age)")])
            try await save("pi", "b-\(age)", nil, [
                .init(day: day(age + 1), model: "m1", project: "/Projects/beta", counts: .init(total: 30),
                      eventID: "copied-\(age)")])
            var activity = CodexTranscriptActivity(
                threadID: "t\(age)", project: "/Projects/alpha", firstEvent: "\(day(age))T01:00:00Z:100",
                eventCount: 1, totalTokens: 100, days: [day(age): 100], complete: true)
            activity.models[day(age) + "\u{1F}gpt-5.1-codex"] = .init(tokens: 90, input: 70, cached: 40, output: 20)
            if age == 0 { activity.quarters["\(quarter)\u{1F}gpt-5.1-codex"] = .init(tokens: 9, input: 7, cached: 4, output: 2) }
            _ = try await store.recordTranscriptActivity(activity, fallbackID: "t\(age)")
        }
        try await store.upsertTokenUsage(provider: "codex", accountID: UUID(uuidString: accountA), rows: [
            .init(day: day(1), counts: .init(total: 40), coverage: "provider-day"),
            .init(day: day(6), counts: .init(total: 500), coverage: "provider-day")], observedAt: now)
        try await store.upsertTokenUsage(provider: "codex", accountID: UUID(uuidString: accountB), rows: [
            .init(day: day(20), model: "gpt-5.1-codex", counts: .init(total: 80), costUSD: 2,
                  coverage: "provider-day")], observedAt: now)
        try await store.retainHistoryPoints([
            .scan(.init(day: day(6), service: "openrouter", accountID: accountB, tokens: 0, costUSD: 1.5), observedAt: now),
            .scan(.init(day: day(6), service: "openrouter", accountID: accountB, tokens: 12), observedAt: now),
            .scan(.init(day: day(1), service: "claude-code", accountID: nil, model: "claude-x",
                        project: "/Projects/alpha", tokens: 90, costUSD: 3), observedAt: now),
        ])
    }

    private func history(_ store: CodexUsageStatisticsCache, _ rates: [String: ModelRate]? = nil) -> UsageHistory {
        let table = rates ?? self.rates
        return UsageHistory(sources: .init(ledger: store, pricing: { table }))
    }

    /// Every period and grouping of both reads, with costs equal to nine decimal places.
    private func assertMatchesFullRebuild(_ history: UsageHistory, _ label: String,
                                          file: StaticString = #filePath, line: UInt = #line) async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let saved = await history.overviewSnapshot(now: now)
        let full = await history.snapshot(now: now, ingest: false).forOverview()
        XCTAssertEqual(saved.unavailableSources, [], label, file: file, line: line)
        XCTAssertEqual(saved.pointCount, full.pointCount, label, file: file, line: line)
        XCTAssertGreaterThan(saved.pointCount, 0, label, file: file, line: line)
        for period in UsagePeriod.allCases {
            for grouping in UsageGrouping.allCases {
                func text(_ snapshot: UsageHistorySnapshot) throws -> String {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                    let data = try encoder.encode(snapshot.summary(period: period, grouping: grouping,
                                                                   now: now, calendar: utc))
                    var object = try JSONSerialization.jsonObject(with: data)
                    func rounded(_ value: Any) -> Any {
                        if let object = value as? [String: Any] { return object.mapValues(rounded) }
                        if let list = value as? [Any] { return list.map(rounded) }
                        if let number = value as? Double { return (number * 1e9).rounded() / 1e9 }
                        return value
                    }
                    object = rounded(object)
                    return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                                  as: UTF8.self)
                }
                XCTAssertEqual(try text(saved), try text(full), "\(label): \(period) by \(grouping)",
                               file: file, line: line)
            }
        }
    }

    func testSavedDaySumsEqualAFullRebuild() async throws {
        let store = try ledger()
        try await seed(store)
        let history = history(store)
        try await assertMatchesFullRebuild(history, "first read")
        let built = await store.summaryDaysRebuilt
        XCTAssertGreaterThan(built, 0)

        _ = await history.overviewSnapshot(now: now)
        let again = await store.summaryDaysRebuilt
        XCTAssertEqual(again, built, "an unchanged second read rebuilds no day")
        let rows = await store.historyRowsRead
        _ = await history.overviewSnapshot(now: now)
        let slotRows = await store.historyRowsRead
        XCTAssertEqual(slotRows - rows, 1, "only today's quarter row is read")

        // A new helper process reads the same saved sums.
        let restarted = try ledger()
        try await assertMatchesFullRebuild(self.history(restarted), "after restart")
        let fresh = await restarted.summaryDaysRebuilt
        XCTAssertEqual(fresh, 0)
    }

    func testOnlyChangedDaysAreRebuilt() async throws {
        let store = try ledger()
        try await seed(store)
        let history = history(store)
        _ = await history.overviewSnapshot(now: now)

        func rebuilt(_ label: String, after change: () async throws -> Void) async throws -> Int {
            let before = await store.summaryDaysRebuilt
            try await change()
            try await assertMatchesFullRebuild(history, label)
            return await store.summaryDaysRebuilt - before
        }

        let added = try await rebuilt("insert") { try await put(store, "new", 5, age: 2) }
        XCTAssertEqual(added, 1)
        let updated = try await rebuilt("replaced source") { try await put(store, "new", 6, age: 2) }
        XCTAssertEqual(updated, 1)
        let removed = try await rebuilt("removed source") { try await put(store, "new", 0, age: 2) }
        XCTAssertEqual(removed, 1)
        // Removing the winning copy makes the copy on the next day count.
        let copy = try await rebuilt("removed copy") { try await put(store, "a-20", 0, age: 20) }
        XCTAssertEqual(copy, 2)
        let moved = try await rebuilt("new owner") {
            try await store.assignTokenSources(provider: "claude-code", ["c-shared-45": accountB])
        }
        XCTAssertEqual(moved, 1)
        let same = try await rebuilt("identical report and chart") {
            try await store.upsertTokenUsage(provider: "codex", accountID: UUID(uuidString: accountA), rows: [
                .init(day: day(1), counts: .init(total: 40), coverage: "provider-day")],
                observedAt: now.addingTimeInterval(60))
            try await store.retainHistoryPoints([
                .scan(.init(day: day(6), service: "openrouter", accountID: accountB, tokens: 12), observedAt: now)])
        }
        XCTAssertEqual(same, 0)
        let slots = try await rebuilt("expired quarters") { try await store.pruneTokenSlots(before: .max) }
        XCTAssertEqual(slots, 0)
    }

    func testNewPricesRebuildTheDaysTheyPrice() async throws {
        let store = try ledger()
        try await seed(store)
        _ = await history(store).overviewSnapshot(now: now)
        let before = await store.summaryDaysRebuilt
        let dearer = history(store, ["gpt-5.1-codex": ModelRate(input: 2, output: 20, cacheRead: 0.2)])
        try await assertMatchesFullRebuild(dearer, "new prices")
        let rebuilt = await store.summaryDaysRebuilt - before
        XCTAssertEqual(rebuilt, 7, "the seven Codex days with a model inside the year")
    }

    func testAMovingWindowDropsOldDays() async throws {
        let store = try ledger()
        try await seed(store)
        let history = history(store)
        _ = await history.overviewSnapshot(now: now)
        let later = now.addingTimeInterval(10 * 86_400)
        let saved = await history.overviewSnapshot(now: later)
        let full = await history.snapshot(now: later, ingest: false).forOverview()
        XCTAssertEqual(saved.pointCount, full.pointCount)
        for period in [UsagePeriod.week, .month, .year] {
            XCTAssertEqual(saved.summary(period: period, grouping: .model).totals.tokens,
                           full.summary(period: period, grouping: .model).totals.tokens)
        }
    }

    // MARK: Source checks

    private func codexPaths(_ home: URL) -> ManagerPaths {
        ManagerPaths(applicationSupport: root, defaultHome: home, sharedRoot: home,
                     orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
    }

    private func rollout(_ id: String, total: Int) -> Data {
        Data("""
            {"type":"session_meta","payload":{"id":"\(id)","cwd":"/Projects/alpha"}}
            {"timestamp":"\(day(1))T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":1}}}}
            {"timestamp":"\(day(1))T11:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)}}}}

            """.utf8)
    }

    func testAQuietCodexScanSkipsTheThreadBackfill() async throws {
        let store = try ledger()
        let home = root.appending(path: "codex")
        try FileManager.default.createDirectory(at: home.appending(path: "sessions"), withIntermediateDirectories: true)
        let file = home.appending(path: "sessions/a.jsonl")
        try rollout("a", total: 100).write(to: file)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appending(path: "state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cwd TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '', creator_user_id TEXT, creator_account_id TEXT);
            INSERT INTO threads(id,rollout_path,created_at,updated_at,tokens_used,cwd)
              VALUES('a','\(file.path)',\(Int(Date().timeIntervalSince1970)),\(Int(Date().timeIntervalSince1970)),100,'/Projects/alpha');
            """, nil, nil, nil), SQLITE_OK)
        let paths = codexPaths(home)
        func scan() async throws -> Int {
            try await CodexTokenScanner.scan(paths: paths, accounts: [], ledger: store)
            return await store.backfillPasses
        }
        _ = try await scan()
        let settled = try await scan()
        let quiet = try await scan()
        XCTAssertEqual(quiet, settled, "nothing changed, so no pass")

        try FileManager.default.removeItem(at: file)
        let removed = try await scan()
        XCTAssertEqual(removed, settled + 1, "a removed rollout brings a pass")
    }

    func testARewriteThatKeptSizeAndModificationTimeIsRead() async throws {
        let store = try ledger()
        let home = root.appending(path: "codex")
        try FileManager.default.createDirectory(at: home.appending(path: "sessions"), withIntermediateDirectories: true)
        let file = home.appending(path: "sessions/a.jsonl")
        try rollout("a", total: 100).write(to: file)
        let stamp = Date(timeIntervalSince1970: 1_773_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        try await CodexTokenScanner.scan(home: home, ledger: store)
        func tokens() async throws -> Int64 {
            total(await UsageHistory(sources: .init(ledger: store)).overviewSnapshot(now: now))
        }
        let before = try await tokens()
        XCTAssertEqual(before, 100)

        // Same inode, size and modification time: only the change time differs.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: rollout("a", total: 900))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        try await CodexTokenScanner.scan(home: home, ledger: store)
        let after = try await tokens()
        XCTAssertEqual(after, 900)
    }

    // MARK: Claude dependency links

    private var projects: URL { root.appending(path: "claude/projects") }

    private func message(_ id: String, session: String, cwd: String? = nil, input: Int = 100) -> String {
        let directory = cwd.map { #""cwd":"\#($0)","# } ?? ""
        return #"{"timestamp":"2026-03-09T10:00:00Z","requestId":"r-\#(id)","sessionId":"\#(session)",\#(directory)"message":{"id":"\#(id)","model":"claude-x","usage":{"input_tokens":\#(input),"output_tokens":10}}}"#
    }

    private func logFile(_ name: String) -> URL { projects.appending(path: "-proj/\(name).jsonl") }

    private func writeLog(_ name: String, _ lines: [String]) throws {
        try FileManager.default.createDirectory(at: logFile(name).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: logFile(name))
    }

    private func claudeScanner(cache: String) -> ClaudeCostScanner {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        return ClaudeCostScanner(roots: [projects],
                                 cacheURL: ClaudeCostScanner.cacheURL(in: root.appending(path: cache)),
                                 pricing: { [:] }, calendar: utc)
    }

    private func otherLedger() throws -> CodexUsageStatisticsCache {
        try CodexUsageStatisticsCache(databaseURL: root.appending(path: "other/cache/usage.sqlite"),
                                      activityDatabaseURL: root.appending(path: "other/activity/daily.sqlite"))
    }

    private func claudeRows(_ store: CodexUsageStatisticsCache) async -> [String] {
        await UsageHistory(sources: .init(ledger: store)).snapshot(now: now, ingest: false).points.map {
            "\($0.day) \($0.project ?? "-") \($0.model ?? "-") \($0.tokens)"
        }.sorted()
    }

    /// Restarted scanners read links. They must leave the same ledger as one that kept every record.
    func testRestartedScansWithLinksMatchAScannerThatKeptItsRecords() async throws {
        let linkedStore = try ledger(), keptStore = try otherLedger()
        let kept = claudeScanner(cache: "kept")
        func check(_ label: String) async throws -> Int {
            let restarted = claudeScanner(cache: "linked")
            try await restarted.ingest(into: linkedStore, homes: [:], now: now)
            try await kept.ingest(into: keptStore, homes: [:], now: now)
            let linked = await claudeRows(linkedStore), full = await claudeRows(keptStore)
            XCTAssertEqual(linked, full, label)
            XCTAssertFalse(linked.isEmpty, label)
            return await restarted.cacheRecordsDecoded
        }

        try writeLog("a", [message("a1", session: "s1")])
        try writeLog("b", [message("b1", session: "s2", cwd: "/Projects/beta")])
        try writeLog("c", [message("c1", session: "s3", cwd: "/Projects/gamma")])
        _ = try await check("first scan")

        try writeLog("b", [message("b1", session: "s2", cwd: "/Projects/beta"), message("b2", session: "s2")])
        let appended = try await check("append")
        XCTAssertEqual(appended, 0, "unrelated records stay unopened")

        // A copied response joins two files into one group.
        try writeLog("c", [message("c1", session: "s3", cwd: "/Projects/gamma"), message("a1", session: "s1")])
        _ = try await check("copy joins a group")
        try writeLog("b", [message("b1", session: "s2", cwd: "/Projects/beta"), message("b2", session: "s2"),
                           message("b3", session: "s2")])
        let grouped = try await check("unrelated append beside a group")
        XCTAssertEqual(grouped, 0)

        // Another file names the directory of the first file's session.
        try writeLog("d", [message("d1", session: "s1", cwd: "/Projects/delta")])
        let attributed = try await check("changed directory")
        XCTAssertGreaterThan(attributed, 0, "the files it re-attributes are opened")

        try writeLog("c", [message("c1", session: "s3", cwd: "/Projects/gamma")])
        _ = try await check("copy splits the group")
    }

    func testDamagedOrMissingLinkedRecordsAreRebuiltFromTheLogs() async throws {
        let store = try ledger()
        try writeLog("a", [message("a1", session: "s1")])
        try writeLog("b", [message("b1", session: "s2", cwd: "/Projects/beta")])
        try await claudeScanner(cache: "linked").ingest(into: store, homes: [:], now: now)

        let cache = ClaudeCostScanner.cacheURL(in: root.appending(path: "linked"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(cache.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE claude_links SET payload=X'00'", nil, nil, nil), SQLITE_OK)
        try writeLog("b", [message("b1", session: "s2", cwd: "/Projects/beta"), message("b2", session: "s2")])
        try await claudeScanner(cache: "linked").ingest(into: store, homes: [:], now: now)
        let afterDamage = await claudeRows(store)
        XCTAssertEqual(afterDamage.count, 2)

        // Links are there but the sums they describe are gone, and the first file must be reopened.
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM claude_aggregates WHERE path LIKE '%a.jsonl'", nil, nil, nil),
                       SQLITE_OK)
        try writeLog("d", [message("d1", session: "s1", cwd: "/Projects/delta")])
        try await claudeScanner(cache: "linked").ingest(into: store, homes: [:], now: now)
        let points = await UsageHistory(sources: .init(ledger: store)).snapshot(now: now, ingest: false).points
        let delta = points.filter { $0.project == "/Projects/delta" }.reduce(Int64(0)) { $0 + $1.tokens }
        XCTAssertEqual(delta, 220, "both files of the session")
    }

    // MARK: Progressive reads

    func testEachSourceIsReportedOnceItsRowsAreReadable() async throws {
        let store = try ledger()
        final class Seen: @unchecked Sendable { var names: [String] = [] }
        let seen = Seen()
        var sources = UsageHistorySources(ledger: store)
        sources.ingestCodex = { _ in throw AIManagerError.sourceChanged }
        sources.claude = claudeScanner(cache: "progress")
        try writeLog("a", [message("a1", session: "s1")])
        let failures = await UsageHistory.scanNative(sources, into: store, now: now) { seen.names.append($0) }
        XCTAssertEqual(seen.names, ["codex", "claude-code"])
        XCTAssertEqual(failures, ["codex"], "a failed source is still reported as failed")
    }

    // MARK: First display and completion

    func testASlowProviderDoesNotHoldBackTheFirstDisplay() async throws {
        let store = try ledger()
        try await put(store, "old", 100, age: 1)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (started, didStart) = AsyncStream<Void>.makeStream()
        var sources = UsageHistorySources(ledger: store)
        let now = now, today = day(0)
        sources.ingestCodex = { ledger in
            didStart.finish()
            for await _ in gate {}
            let row = TokenUsageRow(day: today, counts: .init(total: 11))
            _ = try await ledger.replaceTokenUsage(provider: "codex", accountID: nil, source: "late", rows: [row],
                                                   cursor: .init(size: 1, modified: now, offset: 0),
                                                   replacing: nil, observedAt: now)
        }
        let history = UsageHistory(sources: sources)
        let full = Task { await history.snapshot(now: now) }
        for await _ in started {}

        let first = await history.snapshot(now: now, ingest: false)
        XCTAssertEqual(total(first), 100, "committed history shows while a provider is still scanning")

        release.finish()
        let done = await full.value
        XCTAssertEqual(total(done), 111)
        XCTAssertEqual(done.unavailableSources, [])
    }

    func testAFailedReadIsNeverReportedComplete() async throws {
        let store = try ledger()
        try await put(store, "old", 100, age: 1)
        var sources = UsageHistorySources(ledger: store)
        sources.ingestCodex = { _ in throw CocoaError(.fileReadUnknown) }
        let failedScan = await UsageHistory(sources: sources).snapshot(now: now)
        XCTAssertEqual(failedScan.unavailableSources, ["codex"])

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(activityURL.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE token_usage RENAME TO token_usage_gone", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let failedRead = await UsageHistory(sources: .init(ledger: store)).snapshot(now: now, ingest: false)
        XCTAssertEqual(failedRead.unavailableSources, ["ledger"])
        XCTAssertEqual(failedRead.pointCount, 0)
    }
}
