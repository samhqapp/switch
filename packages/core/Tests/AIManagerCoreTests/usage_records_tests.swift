import Foundation
import XCTest
@testable import AIManagerCore

final class UsageRecordsTests: XCTestCase {
    func testDroidAttributionDoesNotAddLegacyUsageTwice() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try CodexUsageStatisticsCache(databaseURL: root.appending(path: "cache/usage.sqlite"),
                                               activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
        let day = "2026-03-10"
        let now = Date()
        let old = UsageHistoryPoint(day: day, service: "droid", model: "m", project: "/work", tokens: 100)
        try await db.retainHistoryPoints([.scan(old, observedAt: now)])
        for (id, count) in [("assigned", 60), ("shared", 30)] {
            let row = TokenUsageRow(day: day, model: "m", project: "/work", counts: .init(total: Int64(count)))
            try await db.replaceTokenUsage(provider: "droid", accountID: id == "shared" ? nil : UUID().uuidString,
                source: id, rows: [row], cursor: .init(size: 1, modified: now, offset: 1), replacing: nil, observedAt: now)
        }
        let rows = try await db.usageRecords(from: day, through: day, provider: "droid")
        XCTAssertEqual(rows.map(\.tokensForTotal).reduce(0, +), 100)
        XCTAssertEqual(rows.filter { $0.lane == "legacy" }.map(\.tokens), [10])
    }

    func testDroidDetailSurvivesRemovalAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let sessions = root.appending(path: "sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func ledger() throws -> CodexUsageStatisticsCache {
            try .init(databaseURL: root.appending(path: "cache/usage.sqlite"),
                      activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
        }
        let now = Date()
        let day = ClaudeCostScanner.utcDayName(Int(now.timeIntervalSince1970 / 86_400))
        let file = sessions.appending(path: "old.settings.json")
        let usage = #"{"model":"one","tokenUsage":{"inputTokens":10,"outputTokens":2,"cacheReadTokens":0}}"#
        try Data(usage.utf8).write(to: file)
        let source = UsageHistorySources(droidSessions: sessions)
        let first = try ledger()
        try await UsageHistory.ingestNative(source, into: first, now: now)
        try await first.markUsageScanCompleted(at: now)
        try FileManager.default.removeItem(at: sessions)
        let second = try ledger()
        try await UsageHistory.ingestNative(source, into: second, now: now)
        let stamp = try await second.usageScanCompletedAt()
        XCTAssertEqual(try XCTUnwrap(stamp).timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 0.001)
        let rows = try await second.usageRecords(from: day, through: day, provider: "droid")
        XCTAssertEqual(rows.map(\.tokensForTotal), [12])
        XCTAssertEqual(rows.first?.session, "old")
        XCTAssertEqual(rows.first?.counts?.input, 10)
        XCTAssertNil(rows.first?.counts?.cacheWrite)
        XCTAssertEqual(rows.first?.timeBasis, "sessionLastActiveDay")
        let other = try await second.usageRecords(from: day, through: day, provider: "codex")
        XCTAssertTrue(other.isEmpty)
    }
}
