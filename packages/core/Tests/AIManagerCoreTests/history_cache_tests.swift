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
