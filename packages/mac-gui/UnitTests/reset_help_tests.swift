import XCTest
@testable import AIManagerMacGUI

final class ResetHelpTests: XCTestCase {
    private typealias P = MenuBarPresentation
    private let reset = Date(timeIntervalSince1970: 2 * 86_400 + 17 * 3_600)
    private let zone = TimeZone(secondsFromGMT: 19_800)!

    func testCountdownAndLocalWeekdayInBothClockFormats() throws {
        let now = reset.addingTimeInterval(-8_100)
        XCTAssertEqual(P.resetHelp(reset, now: now, hourFormat: .twelve, timeZone: zone),
                       "Resets in 2h 15m · Sat, 10:30 PM")
        XCTAssertEqual(P.resetHelp(reset, now: now, hourFormat: .twentyFour, timeZone: zone),
                       "Resets in 2h 15m · Sat, 22:30")
        XCTAssertEqual(P.resetText(reset, now: now, exact: false), "2h 15m")
        let help = try XCTUnwrap(P.resetHelp(reset, now: now, hourFormat: .twentyFour))
        XCTAssertTrue(label(reset, now: now).contains(help))
    }

    func testMissingResetIsOmitted() {
        XCTAssertNil(P.resetHelp(nil, now: reset, hourFormat: .auto))
        XCTAssertFalse(label(nil, now: reset).contains("Reset"))
    }

    func testNearResetKeepsSubMinuteAndPastStates() {
        XCTAssertEqual(P.resetHelp(reset, now: reset.addingTimeInterval(-1), hourFormat: .twentyFour, timeZone: zone),
                       "Resets in <1m · Sat, 22:30")
        XCTAssertEqual(P.resetHelp(reset, now: reset, hourFormat: .auto, used: 20), "Resetting…")
        XCTAssertEqual(P.resetHelp(reset, now: reset, hourFormat: .auto, used: 0), "Not started")
    }

    private func label(_ date: Date?, now: Date) -> String {
        let account = MenuBarAccountSnapshot(id: UUID(), identity: "Fixture", detail: "",
            isVerified: true, isActive: true, usage: .init(usedPercentage: 20, resetsAt: date))
        return P.accessibilityLabel(account, expanded: false, showsUsed: true, now: now, hourFormat: .twentyFour)
    }
}
