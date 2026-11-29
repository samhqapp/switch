import Foundation
import XCTest
@testable import SwitchAppModel

final class UsageReminderTests: XCTestCase {
    private typealias R = UsageReminder
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let account = UUID()

    private func window(_ title: String, hours: Double, used: Int? = 59, minutes: Int? = nil) -> R.Window {
        R.Window(title: title, used: used, resetsAt: now.addingTimeInterval(hours * 3_600), minutes: minutes)
    }

    func testWeeklyInsideItsDaysIsActiveAndOutsideIsNot() {
        let settings = R.Settings(scope: .weekly, weeklyDays: 2)
        XCTAssertEqual(R.hit([window("Weekly", hours: 47)], settings: settings, now: now)?.title, "Weekly")
        XCTAssertEqual(R.hit([window("Weekly", hours: 48)], settings: settings, now: now)?.title, "Weekly")
        XCTAssertNil(R.hit([window("Weekly", hours: 49)], settings: settings, now: now))
        XCTAssertNil(R.hit([window("Weekly", hours: -1)], settings: settings, now: now), "a past reset is not a reminder")
        XCTAssertNil(R.hit([window("5-hour", hours: 2)], settings: settings, now: now), "Session is never a reminder")
    }

    func testThereIsNoUsageRule() {
        let settings = R.Settings(scope: .weekly, weeklyDays: 2)
        XCTAssertNotNil(R.hit([window("Weekly", hours: 10, used: 0)], settings: settings, now: now))
        XCTAssertNotNil(R.hit([window("Weekly", hours: 10, used: 100)], settings: settings, now: now))
    }

    func testMonthlyCountsOnlyWhenTheToggleIsOn() {
        let monthly = window("Monthly", hours: 24 * 6)
        XCTAssertNil(R.hit([monthly], settings: R.Settings(scope: .weekly, monthlyDays: 7), now: now))
        XCTAssertEqual(R.hit([monthly], settings: R.Settings(scope: .weeklyAndMonthly, monthlyDays: 7), now: now)?.title,
                       "Monthly")
        XCTAssertNil(R.hit([window("Monthly", hours: 24 * 8)], settings: R.Settings(monthlyDays: 7), now: now))
        XCTAssertEqual(R.kind(of: window("Pro", hours: 1, minutes: 43_200)), .monthly, "length alone names the window")
    }

    func testTheSoonestResetWins() {
        let hit = R.hit([window("Monthly", hours: 30), window("Weekly", hours: 20)], settings: R.Settings(), now: now)
        XCTAssertEqual(hit?.title, "Weekly")
    }

    func testHideLastsUntilTheNextReset() {
        let settings = R.Settings(scope: .weekly, weeklyDays: 2)
        let hit = R.hit([window("Weekly", hours: 20)], settings: settings, now: now)!
        let entries = R.hiding(hit, provider: "codex", account: account, in: [], now: now)
        let hidden: (R.Hit) -> Bool = { R.isHidden($0, provider: "codex", account: self.account, in: entries) }

        XCTAssertNil(R.hit([window("Weekly", hours: 20)], settings: settings, now: now, isHidden: hidden))
        XCTAssertNil(R.hit([window("Weekly", hours: 20.2)], settings: settings, now: now, isHidden: hidden),
                     "a reset that drifts by minutes is the same reset")
        let nextWeek = now.addingTimeInterval(7 * 86_400)
        let next = R.Window(title: "Weekly", used: 10, resetsAt: nextWeek.addingTimeInterval(20 * 3_600), minutes: nil)
        XCTAssertNotNil(R.hit([next], settings: settings, now: nextWeek, isHidden: hidden), "the next reset shows again")
        XCTAssertFalse(R.isHidden(hit, provider: "codex", account: UUID(), in: entries), "only that account is hidden")
        XCTAssertFalse(R.isHidden(hit, provider: "claude", account: account, in: entries), "only that provider")

        let later = R.hiding(next.hit, provider: "codex", account: account, in: entries, now: nextWeek)
        XCTAssertEqual(later.count, 1, "a passed reset's entry is dropped")
    }

    func testHoursAndLineText() {
        XCTAssertEqual(R.hoursText(until: now.addingTimeInterval(52.9 * 3_600), now: now), "52h")
        XCTAssertEqual(R.hoursText(until: now.addingTimeInterval(1_800), now: now), "<1h")
        let hit = R.Hit(title: "Weekly", used: 59, resetsAt: now.addingTimeInterval(52 * 3_600))
        XCTAssertEqual(R.lineText(hit, now: now), "41% unused, 52h left")
        XCTAssertEqual(R.lineText(R.Hit(title: "Weekly", used: nil, resetsAt: hit.resetsAt), now: now), "52h left")
    }

    func testSessionTitle() {
        XCTAssertEqual(TrayPresentation.displayTitle("5-hour"), "Session")
        XCTAssertEqual(TrayPresentation.displayTitle("Core 5-hour"), "Core Session")
        XCTAssertEqual(TrayPresentation.displayTitle("Weekly"), "Weekly")
        XCTAssertEqual(TrayPresentation.displayTitle("Spark credits"), "Spark credits")
    }
}

private extension UsageReminder.Window {
    var hit: UsageReminder.Hit { UsageReminder.Hit(title: title, used: used, resetsAt: resetsAt!) }
}
