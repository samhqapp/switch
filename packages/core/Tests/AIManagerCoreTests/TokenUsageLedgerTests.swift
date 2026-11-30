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
