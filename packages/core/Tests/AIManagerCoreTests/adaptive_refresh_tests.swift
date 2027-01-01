import XCTest
@testable import AIManagerCore

final class AdaptiveRefreshTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testIdleReadStillDueAtOneMinuteUnlessProviderRequiresLonger() {
        var pace = UsageRefreshPace()
        pace.record([], at: now.addingTimeInterval(-3600))
        pace.started(at: now)
        for provider in [ProviderID.codex, .droid] {
            XCTAssertFalse(pace.isDue(provider, at: now.addingTimeInterval(59.99)))
            XCTAssertTrue(pace.isDue(provider, at: now.addingTimeInterval(60)))
        }
        for (name, wait) in [("tavily", 120.0), ("doubao", 300), ("bedrock", 300)] {
            let provider = ProviderID(rawValue: name)
            XCTAssertFalse(pace.allows(provider, at: now.addingTimeInterval(wait - 0.01)))
            XCTAssertFalse(pace.isDue(provider, at: now.addingTimeInterval(wait - 0.01)))
            XCTAssertTrue(pace.isDue(provider, at: now.addingTimeInterval(wait)))
        }
    }

    func testRapidDepletionRespectsExactFloorThenReturnsToMinute() {
        var pace = UsageRefreshPace()
        pace.record([.init(id: "a", title: "A", usedPercent: 5)], at: now.addingTimeInterval(-60))
        pace.record([.init(id: "a", title: "A", usedPercent: 7)], at: now)
        pace.started(at: now)
        XCTAssertFalse(pace.isDue(.codex, at: now.addingTimeInterval(29.99)))
        XCTAssertFalse(pace.allows(.codex, at: now.addingTimeInterval(29.99)))
        XCTAssertTrue(pace.isDue(.codex, at: now.addingTimeInterval(30)))
        XCTAssertFalse(pace.isDue(.droid, at: now.addingTimeInterval(30)))
        pace.started(at: now.addingTimeInterval(180))
        XCTAssertFalse(pace.isDue(.codex, at: now.addingTimeInterval(210)))
        XCTAssertTrue(pace.isDue(.codex, at: now.addingTimeInterval(240)))
    }
}
