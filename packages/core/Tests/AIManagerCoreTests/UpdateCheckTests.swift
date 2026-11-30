import XCTest
@testable import AIManagerCore

final class UpdateCheckTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ iso: String) -> Date { Fmt.iso(iso)! }

    private func query(_ state: UpdateCheckState, _ now: Date) -> String {
        UpdateCheck.parameters(version: "3.11.0", build: "3011000", state: state, now: now, calendar: calendar)
            .map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    func testCountingFlagsAndRecordedState() {
        var state = UpdateCheckState()
        let first = date("2026-11-14T10:00:00Z")
        XCTAssertEqual(query(state, first), "platform=macos&version=3.11.0&build=3011000&d=1&m=1")
        // A failed check records nothing, so the next request still counts.
        XCTAssertTrue(query(state, first).hasSuffix("&d=1&m=1"))

        UpdateCheck.recordSuccess(&state, now: first, calendar: calendar)
        XCTAssertEqual(state.lastDay, "2026-11-14")
        XCTAssertEqual(state.lastMonth, "2026-11")
        XCTAssertEqual(query(state, first.addingTimeInterval(7 * 3600)), "platform=macos&version=3.11.0&build=3011000")
        XCTAssertTrue(query(state, date("2026-11-15T09:00:00Z")).hasSuffix("build=3011000&d=1"))
        XCTAssertTrue(query(state, date("2026-12-01T09:00:00Z")).hasSuffix("&d=1&m=1"))
    }

    /// 3.10.0 and older stored a `lastAttempt` too; their saved state still decodes, so no count is lost.
    func testOldStateDecodes() throws {
        let old = Data(#"{"lastAttempt":786000000,"lastDay":"2026-11-14","lastMonth":"2026-11"}"#.utf8)
        let state = try JSONDecoder().decode(UpdateCheckState.self, from: old)
        XCTAssertEqual(state, UpdateCheckState(lastDay: "2026-11-14", lastMonth: "2026-11"))
    }
}
