import XCTest
@testable import AIManagerCore

final class UsageRefreshPaceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    private func windows(_ used: Double) -> [UsageWindow] { [UsageWindow(id: "w", title: "W", usedPercent: used)] }

    func testOnceAMinuteUntilTheNumbersStandStill() {
        var pace = UsageRefreshPace()
        XCTAssertEqual(pace.interval(at: at(0)), 60)
        pace.record(windows(10), at: at(0))
        pace.record(windows(10), at: at(9 * 60))
        XCTAssertEqual(pace.interval(at: at(9 * 60)), 60)
        XCTAssertEqual(pace.interval(at: at(10 * 60)), 2 * 60)
        XCTAssertEqual(pace.interval(at: at(30 * 60)), 5 * 60)
        // Any movement brings the normal pace back.
        pace.record(windows(11), at: at(40 * 60))
        XCTAssertEqual(pace.interval(at: at(40 * 60)), 60)
    }

    func testFasterWhileALimitIsUsedUpFast() {
        var pace = UsageRefreshPace()
        pace.record(windows(10), at: at(0))
        pace.record(windows(11), at: at(60))
        XCTAssertEqual(pace.interval(at: at(60)), 30)
        pace.record(windows(11), at: at(90))
        XCTAssertEqual(pace.interval(at: at(3 * 60)), 30)
        XCTAssertEqual(pace.interval(at: at(4 * 60)), 60)
        // A slow rise (1% in 10 minutes) and a reset are not fast.
        pace.record(windows(12), at: at(11 * 60))
        XCTAssertEqual(pace.interval(at: at(11 * 60)), 60)
        pace.record(windows(0), at: at(12 * 60))
        XCTAssertEqual(pace.interval(at: at(12 * 60)), 60)
    }

    func testBalanceCountsAsMovement() {
        var pace = UsageRefreshPace()
        pace.record([], cost: UsageCost(balance: 5), at: at(0))
        pace.record([], cost: UsageCost(balance: 4), at: at(20 * 60))
        XCTAssertEqual(pace.interval(at: at(20 * 60)), 60)
    }

    func testNeverPastAProvidersLimit() {
        var pace = UsageRefreshPace()
        XCTAssertTrue(pace.isDue(.codex, at: at(0)))
        pace.record(windows(10), at: at(0))
        pace.record(windows(20), at: at(60))
        pace.started(at: at(60))
        XCTAssertTrue(pace.isDue(.codex, at: at(90)))
        XCTAssertFalse(pace.isDue(.droid, at: at(90)))
        XCTAssertTrue(pace.isDue(.droid, at: at(120)))
        for (id, floor) in [("codex", 30.0), ("tavily", 120), ("doubao", 300), ("bedrock", 300), ("amp", 60)] {
            let provider = ProviderID(rawValue: id)
            XCTAssertEqual(UsageRefreshPace.floor(provider), floor, id)
            XCTAssertFalse(pace.allows(provider, at: at(60 + floor - 6)), id)
            XCTAssertTrue(pace.allows(provider, at: at(60 + floor)), id)
        }
    }
}
