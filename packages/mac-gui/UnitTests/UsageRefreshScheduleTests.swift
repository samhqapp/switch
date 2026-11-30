import XCTest
@testable import AIManagerMacGUI

final class UsageRefreshScheduleTests: XCTestCase {
    func testCadencesStayAlignedAfterCoalescedTicksAndSleep() {
        let start = Date(timeIntervalSince1970: 10_000)
        func minute(_ value: Int) -> Date { start.addingTimeInterval(Double(value * 60)) }
        var schedule = UsageRefreshSchedule(start: start)
        XCTAssertEqual(schedule.nextFire, minute(3))
        XCTAssertEqual(schedule.takeDue(at: minute(2)), [])
        XCTAssertEqual(schedule.takeDue(at: minute(3)), [.codex])
        XCTAssertEqual(schedule.nextFire, minute(5))
        XCTAssertEqual(schedule.takeDue(at: minute(5)), [.provider])
        XCTAssertEqual(schedule.nextFire, minute(6))
        XCTAssertEqual(schedule.takeDue(at: minute(15)), [.codex, .provider])
        XCTAssertEqual(schedule.takeDue(at: minute(15)), [])
        XCTAssertEqual(schedule.nextFire, minute(18))
        XCTAssertEqual(schedule.takeDue(at: minute(59)), [.codex, .provider])
        XCTAssertEqual(schedule.nextFire, minute(60))
    }

    @MainActor
    func testBackgroundCodexRefreshOnlyForAccountsThatDriveWork() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "UsageRefreshScheduleTests-\(UUID())"))
        let shown = UUID(), hidden = UUID()
        MenuBarServicePreferences.toggleAccountVisibility(hidden, defaults: defaults)
        XCTAssertTrue(AccountViewModel.usageDrivesBackgroundWork(shown, provider: .codex, defaults: defaults))
        XCTAssertFalse(AccountViewModel.usageDrivesBackgroundWork(hidden, provider: .codex, defaults: defaults))
        defaults.set(true, forKey: AutoSwitchPreferences.enabledKey)
        XCTAssertTrue(AccountViewModel.usageDrivesBackgroundWork(hidden, provider: .codex, defaults: defaults))

        let now = Date(timeIntervalSince1970: 50_000)
        let background = AccountViewModel.backgroundUsageRefreshInterval
        XCTAssertFalse(AccountViewModel.automaticUsageRefreshIsDue(
            fetchedAt: now.addingTimeInterval(-6 * 60), failedAt: nil, interval: background, now: now))
        XCTAssertTrue(AccountViewModel.automaticUsageRefreshIsDue(
            fetchedAt: now.addingTimeInterval(-background), failedAt: nil, interval: background, now: now))
    }
}
