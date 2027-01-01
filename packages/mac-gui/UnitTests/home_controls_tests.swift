import XCTest
import AIManagerCore
@testable import AIManagerMacGUI

final class HomeControlsTests: XCTestCase {
    func testRememberedRangesAndChartBuckets() {
        let custom = OverviewRange.custom(from: "2024-02-29", through: "2025-04-21")
        for range in OverviewRange.segments + OverviewRange.presets + [custom] {
            XCTAssertEqual(OverviewRange(saved: range.saved), range)
        }
        XCTAssertNil(OverviewRange(saved: "2025-02-29..2025-06-01"))
        XCTAssertNil(OverviewRange(saved: "2025-01-02..2025-01-01"))
        XCTAssertEqual(OverviewRange.sixMonths.bounds(today: "2027-01-01").from, "2026-07-02")
        XCTAssertEqual(OverviewRange.all.bounds(today: "2027-01-01").from, "")
        for days in [46, 181, 200, 201, 365, 559] {
            XCTAssertEqual(OverviewDates.buckets(days).flatMap { $0 }, Array(0..<days))
        }
    }

    func testChartKeepsFullProjectKeyAndNavigatesAcrossUnusedDays() {
        let path = "/work/sample"
        let data = UsageHistorySnapshot(points: [
            .init(day: "2026-03-08", service: "codex", project: path, tokens: 7),
            .init(day: "2026-03-10", service: "codex", project: path, tokens: 9)
        ], today: "2026-03-10")
        let chart = OverviewDataset.make(
            summary: data.summary(period: .week, grouping: .project),
            year: data.summary(period: .year, grouping: .model), accounts: [], hideEmails: true)
        XCTAssertEqual(chart.focus(path), path)
        XCTAssertNil(chart.focus("other"))
        let nearby = OverviewDayNearby(totals: chart.nearby(heatmap: false), day: data.today, tokens: 9)
        XCTAssertEqual(nearby.previous, "2026-03-08")
        XCTAssertNil(nearby.next)
        XCTAssertEqual(nearby.shown, ["2026-03-08", "2026-03-09", "2026-03-10"])
    }

    func testDaySearchAndNestedProjectTotals() throws {
        let day = "2026-03-10"
        let input = OverviewDayInput(points: [
            .init(day: day, service: "codex", model: "first", project: "/work/sample", tokens: 9),
            .init(day: day, service: "codex", model: "second", project: "/work/sample/docs", tokens: 7)
        ], sessions: [
            .init(id: "a", service: "codex", project: "/work/extra", tokens: 2),
            .init(id: "b", service: "codex", project: "/work/extra", tokens: 5)
        ])
        let detail = try XCTUnwrap(OverviewDayDetail.make(day: day, tokens: 16, input: input, accounts: []))
        let folders = detail.result(.init()).folders
        XCTAssertEqual(folders.map(\.tokens), [16, 7])
        XCTAssertEqual(folders.first?.folders.first?.id, "/work/sample/docs")
        XCTAssertEqual(detail.result(.init(query: " DOCS ")).tokens, 7)
        XCTAssertEqual(detail.result(.init(focus: "first")).tokens, 9)
        XCTAssertEqual(detail.result(.init(query: "missing")).tokens, 0)
        XCTAssertNil(OverviewDayDetail.shownPath("/work/sample", privacy: true))
        XCTAssertNil(OverviewDayDetail.shownPath("Unknown project", privacy: false))
    }
}
