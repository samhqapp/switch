import Foundation
import XCTest
@testable import AIManagerCore

final class HomeRangeTests: XCTestCase {
    func testCustomAndAllTimeUseSavedDaysBeyondHeatmap() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try CodexUsageStatisticsCache(databaseURL: root.appending(path: "cache/usage.sqlite"),
                                                   activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
        let now = Date(timeIntervalSince1970: 1_773_144_000)
        let rows = [("2024-02-28", 10), ("2024-03-01", 20), ("2026-03-10", 40)].map {
            TokenUsageRow(day: $0.0, model: "test", project: "/sample", counts: .init(total: Int64($0.1)))
        }
        let saved = try await ledger.replaceTokenUsage(provider: "pi", accountID: nil, source: "fixture",
            rows: rows, cursor: .init(size: 70, modified: now, offset: 0), replacing: nil, observedAt: now)
        XCTAssertTrue(saved)
        let history = UsageHistory(sources: .init(ledger: ledger))
        let range = try await history.rangeSummary(period: .month, grouping: .project,
            fromDay: "2024-02-28", throughDay: "2024-03-01", now: now)
        XCTAssertEqual(range.days, ["2024-02-28", "2024-02-29", "2024-03-01"])
        XCTAssertEqual(range.groups.first?.daily, [10, 0, 20])
        let annual = await history.overviewSnapshot(now: now)
        XCTAssertEqual(annual.summary(period: .year, grouping: .model).totals.tokens, 40)
        let all = try await history.rangeSummary(period: .month, grouping: .model,
            fromDay: "", throughDay: "2026-03-10", now: now)
        XCTAssertEqual(all.days.first, "2024-02-28")
        XCTAssertEqual(all.totals.tokens, 70)
        let empty = try await history.rangeSummary(period: .month, grouping: .account,
            fromDay: "2024-02-29", throughDay: "2024-02-29", now: now)
        XCTAssertEqual(empty.days, ["2024-02-29"])
        XCTAssertEqual(empty.totals.tokens, 0)
    }
}
