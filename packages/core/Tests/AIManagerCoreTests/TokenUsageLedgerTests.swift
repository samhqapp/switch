import CSQLite
import Foundation
import XCTest

@testable import AIManagerCore

final class TokenUsageLedgerTests: XCTestCase {
    private var root: URL!
    private let day = "2026-03-10"
    private let now = Date(timeIntervalSince1970: 1_773_144_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "TokenUsageLedgerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(
            databaseURL: root.appending(path: "cache/usage.sqlite"),
            activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
    }

    func testProviderCorrectionReplacesVanishedModelAndRejectsOlderSnapshot() async throws {
        let db = try ledger()
        let id = UUID()
        let other = UUID()
        let row = TokenUsageRow(day: day, model: "one", counts: .init(input: 7, output: 3, cacheRead: 0, total: 10))
        let discarded = TokenUsageRow(day: day, model: "two", counts: .init(total: 40))
        try await db.upsertTokenUsage(provider: "openai", accountID: id, rows: [row, discarded], observedAt: now)
        try await db.upsertTokenUsage(provider: "openai", accountID: other, rows: [discarded], observedAt: now)
        try await db.upsertTokenUsage(provider: "openai", accountID: id, rows: [row], observedAt: now.addingTimeInterval(1))
        try await db.upsertTokenUsage(provider: "openai", accountID: id, rows: [discarded], observedAt: now)
        let capped = TokenUsageRow(day: day, model: "one", counts: .init(total: 2), coverage: "partial-utc")
        try await db.upsertTokenUsage(
            provider: "openai", accountID: id, rows: [capped], observedAt: now.addingTimeInterval(2))
        let snapshot = await UsageHistory(sources: .init(ledger: try ledger())).snapshot(now: now, ingest: false)
        let summary = snapshot.summary(period: .week, grouping: .account)
        XCTAssertEqual(summary.totals.tokens, 50)
        XCTAssertNil(summary.totals.counts?.input)
        let entry = try XCTUnwrap(summary.groups.first { $0.key == id.uuidString.lowercased() })
        XCTAssertEqual(entry.counts, row.counts)
        XCTAssertEqual(entry.tokens, 10)
    }

    func testDistinctOrganizationsSurviveRefreshWithoutAddingOverlappingAccountView() async throws {
        let db = try ledger()
        let id = UUID()
        func row(_ tokens: Int64) -> TokenUsageRow {
            .init(day: day, model: "m", counts: .init(input: tokens, total: tokens))
        }
        try await db.upsertTokenUsage(
            provider: "openrouter", accountID: nil, rows: [row(90)], observedAt: now, scope: "team-one")
        try await db.upsertTokenUsage(
            provider: "openrouter", accountID: nil, rows: [row(30)], observedAt: now, scope: "team-two")
        try await db.upsertTokenUsage(
            provider: "openrouter", accountID: nil, rows: [row(50)], observedAt: now, scope: "team-one")
        try await db.upsertTokenUsage(provider: "openrouter", accountID: id, rows: [row(60)], observedAt: now)
        let snapshot = await UsageHistory(sources: .init(ledger: db)).snapshot(now: now, ingest: false)
        let models = snapshot.summary(period: .week, grouping: .model)
        XCTAssertEqual(models.totals.tokens, 80)
        XCTAssertEqual(models.groups.first?.tokens, 80)
        XCTAssertEqual(snapshot.summary(period: .week, grouping: .account).groups.first?.tokens, 60)
    }

    func testActivityDaysSumsEachAccountDayAndKeepsMissingSplitUnknown() async throws {
        let db = try ledger()
        let id = UUID()
        let yesterday = "2026-03-09"
        try await db.upsertTokenUsage(provider: "openai", accountID: id, rows: [
            .init(day: day, model: "a", counts: .init(input: 7, output: 3, cacheRead: 2, cacheWrite: 0, total: 12)),
            .init(day: day, model: "b", counts: .init(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, total: 2)),
            .init(day: yesterday, model: "a", counts: .init(total: 40)),
        ], observedAt: now)
        _ = try await db.replaceTokenUsage(
            provider: "grok-build", accountID: nil, source: "s1",
            rows: [.init(day: day, model: "g", counts: .init(input: 5, output: 5, cacheRead: 10, cacheWrite: 0, total: 20))],
            cursor: .init(size: 1, modified: now, offset: 1), replacing: nil, observedAt: now)
        let points = try await UsageHistory.activityDays(ledger: db, days: 30, now: now)
        func point(_ account: String, _ day: String) throws -> UsageHistoryPoint {
            try XCTUnwrap(points.first { $0.accountID == account && $0.day == day })
        }
        let today = try point(id.uuidString.lowercased(), day)
        XCTAssertEqual(today.tokens, 14)
        XCTAssertEqual([today.counts?.input, today.counts?.output, today.counts?.cacheRead], [8, 4, 2])
        let older = try point(id.uuidString.lowercased(), yesterday)
        XCTAssertEqual(older.tokens, 40)
        XCTAssertNil(older.counts?.input, "A total-only day reported a zero split")
        let grok = try point(UsageHistory.sharedAccount("grok-build"), day)
        XCTAssertEqual(grok.tokens, 20)
        XCTAssertEqual(grok.counts?.cacheRead, 10)
        XCTAssertEqual(points.count, 3)
    }

    /// The duplicate check must look an event up by its index. When it walked every earlier source of the
    /// provider instead, a large ledger kept the activity cards waiting for minutes (#212).
    func testActivityDaysFindsCopiedEventsWithoutScanningEverySource() async throws {
        let db = try ledger()
        let days = [day, "2026-03-09", "2026-02-12"]
        let sources = 60, events = 100, copied = 300
        func row(_ event: Int, tokens: Int64, cost: Double) -> TokenUsageRow {
            .init(day: days[event % days.count], model: "m", project: "/p",
                  counts: .init(input: tokens, output: 0, cacheRead: 0, cacheWrite: 0, total: tokens),
                  costUSD: cost, eventID: "e\(event)")
        }
        let cursor = TokenUsageCursor(size: 1, modified: now, offset: 1)
        var updates = (0..<sources).map { source in
            TokenUsageSourceUpdate(
                accountID: nil, source: String(format: "s%03d", source),
                rows: (0..<events).map { row(source * events + $0, tokens: 10, cost: 0.5) },
                cursor: cursor, previous: nil)
        }
        // A later source repeats old events with other numbers: the first source's numbers count.
        updates.append(.init(accountID: nil, source: "z-copy",
                             rows: (0..<copied).map { row($0, tokens: 999, cost: 9) }, cursor: cursor, previous: nil))
        let saved = try await db.replaceTokenUsage(provider: "pi", updates: updates, observedAt: now)
        XCTAssertTrue(saved)

        let start = Date()
        let points = try await UsageHistory.activityDays(ledger: db, days: 30, now: now)
        let elapsed = Date().timeIntervalSince(start)
        print("activity days: \(sources * events + copied) logged events in \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 1)
        XCTAssertEqual(Set(points.map(\.day)), Set(days))
        XCTAssertEqual(points.count, days.count)
        XCTAssertEqual(points.map(\.tokens), Array(repeating: Int64(sources * events / days.count * 10), count: days.count))
        XCTAssertEqual(points.compactMap(\.costUSD).reduce(0, +), Double(sources * events) * 0.5, accuracy: 1e-6)
        let snapshot = await UsageHistory(sources: .init(ledger: db)).snapshot(now: now, ingest: false)
        XCTAssertEqual(snapshot.points.map(\.tokens).reduce(0, +), Int64(sources * events * 10))
    }

    func testSharedHomeInLastBatchCoversEarlierAccountReports() async throws {
        let db = try ledger()
        let older = "2026-02-12"
        try await db.upsertTokenUsage(provider: "grok-build", accountID: UUID(), rows: [
            .init(day: older, model: "g", counts: .init(total: 17))
        ], observedAt: now)
        _ = try await db.replaceTokenUsage(
            provider: "grok-build", accountID: nil, source: "shared",
            rows: [.init(day: day, model: "g", counts: .init(total: 31))],
            cursor: .init(size: 1, modified: now, offset: 1), replacing: nil, observedAt: now)
        let points = try await UsageHistory.activityDays(ledger: db, days: 30, now: now)
        XCTAssertEqual(points.map(\.tokens).sorted(), [17, 31])
        XCTAssertTrue(points.allSatisfy { $0.accountID == UsageHistory.sharedAccount("grok-build") })
        let engine = UsageHistory(sources: .init(ledger: db))
        let detail = try await engine.dayPoints(day: older)
        XCTAssertEqual(detail.map(\.tokens), [17])
    }

    func testOneTransactionRejectsStaleCursorsAndRollsBackInvalidRows() async throws {
        let db = try ledger()
        let provider = "droid"
        let source = "session-1"
        let row = TokenUsageRow(day: day, counts: .init(total: 20))
        let one = TokenUsageCursor(size: 4, modified: now, offset: 4, state: Data([1]))
        let two = TokenUsageCursor(size: 10, modified: now, offset: 10, state: Data([2]))
        let first = try await db.replaceTokenUsage(
            provider: provider, accountID: nil, source: source, rows: [row], cursor: one,
            replacing: nil, observedAt: now)
        XCTAssertTrue(first)
        let losing = try await db.replaceTokenUsage(
            provider: provider, accountID: nil, source: source, rows: [], cursor: two,
            replacing: nil, observedAt: now)
        XCTAssertFalse(losing)
        do {
            _ = try await db.replaceTokenUsage(
                provider: provider, accountID: nil, source: source,
                rows: [.init(day: "invalid day", counts: .init(total: 100))], cursor: two, replacing: one, observedAt: now)
            XCTFail("An invalid replacement must roll back")
        } catch { XCTAssertEqual(error as? CodexUsageStatisticsCacheError, .invalidSnapshot) }
        let reopened = try ledger()
        let cursor = try await reopened.tokenCursor(provider: provider, source: source)
        XCTAssertEqual(cursor, one)
        let snapshot = await UsageHistory(sources: .init(ledger: reopened)).snapshot(now: now, ingest: false)
        XCTAssertEqual(snapshot.points.map(\.tokens), [20])
        XCTAssertEqual(snapshot.points.first?.accountID, "shared:droid")
        let quarter = Int64(now.timeIntervalSince1970 / 900)
        var slot = row
        slot.quarter = quarter
        _ = try await reopened.replaceTokenUsage(provider: provider, accountID: nil, source: source, rows: [row, slot],
                                                 cursor: two, replacing: one, observedAt: now)
        try await reopened.pruneTokenSlots(before: quarter + 1)
        let pruned = await UsageHistory(sources: .init(ledger: reopened)).snapshot(now: now, ingest: false)
        XCTAssertTrue(pruned.slots.isEmpty)
        XCTAssertEqual(pruned.points.map(\.tokens), [20])
    }

    func testMigratedProjectKeepsUnobservedBalanceAfterSourceRewrite() async throws {
        let db = try ledger()
        let p = UsageHistoryPoint(day: day, service: "droid", model: "m", project: "/work", tokens: 100, costUSD: 10)
        try await db.retainHistoryPoints([.scan(p, observedAt: now)])
        let history = UsageHistory(sources: .init(ledger: db))
        let cursor = TokenUsageCursor(size: 1, modified: now, offset: 1)
        func feed(_ key: String, _ total: Int64, previous: TokenUsageCursor?) async throws {
            let row = TokenUsageRow(
                day: day, model: "m", project: "/work", counts: .init(input: total, output: 0, total: total), costUSD: 1)
            _ = try await db.replaceTokenUsage(
                provider: "droid", accountID: nil, source: key, rows: [row], cursor: cursor,
                replacing: previous, observedAt: now)
        }
        try await feed("a", 40, previous: nil)
        let partial = await history.snapshot(now: now, ingest: false)
        XCTAssertEqual(partial.summary(period: .week, grouping: .model).totals.tokens, 100)
        XCTAssertEqual(partial.summary(period: .week, grouping: .model).totals.costUSD, 10)
        try await feed("b", 60, previous: nil)
        try await feed("b", 10, previous: cursor)
        let corrected = await history.snapshot(now: now, ingest: false)
        XCTAssertNil(corrected.summary(period: .week, grouping: .model).totals.counts?.input)
        XCTAssertEqual(corrected.points.filter { $0.counts?.input != nil }.map(\.tokens).reduce(0, +), 50)
        XCTAssertEqual(corrected.points.map(\.tokens).reduce(0, +), 100)
    }
}
