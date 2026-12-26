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
        let hit = R.Hit(id: "w", title: "Weekly", used: 59, resetsAt: now.addingTimeInterval(52 * 3_600), kind: .weekly)
        XCTAssertEqual(R.lineText(hit, now: now), "41% unused, 52h left")
        let bare = R.Hit(id: "w", title: "Weekly", used: nil, resetsAt: hit.resetsAt, kind: .weekly)
        XCTAssertEqual(R.lineText(bare, now: now), "52h left")
    }

    func testThePeriodComesFromTheRealLength() {
        let day = 24 * 60
        XCTAssertEqual(R.kind(of: window("Usage", hours: 1, minutes: 7 * day)), .weekly)
        XCTAssertEqual(R.kind(of: window("Weekly", hours: 1, minutes: 30 * day)), .monthly, "the length beats the title")
        XCTAssertNil(R.kind(of: window("Requests", hours: 1, minutes: 14 * day)), "14 days is neither")
        XCTAssertNil(R.kind(of: window("Weekly", hours: 1, minutes: 300)), "a 5-hour window is never weekly")
        XCTAssertEqual(R.kind(of: window("Extra usage", hours: 24)), .monthly, "Cursor extra usage has no length")
        XCTAssertEqual(R.kind(of: window("Credits", hours: 24)), .monthly, "MiMo credits have no length")
        XCTAssertNil(R.kind(of: window("Requests", hours: 24)), "an untitled window with no length is not guessed")
        XCTAssertEqual(R.kind(of: window("Weekly", hours: 24)), .weekly, "the title counts only with no length")
    }

    func testHidingIsByWindowIDNotTitle() {
        let settings = R.Settings(scope: .weekly)
        let reset = now.addingTimeInterval(20 * 3_600)
        let first = R.Window(title: "Weekly", used: 10, resetsAt: reset, minutes: 10_080, id: "model-a")
        let second = R.Window(title: "Weekly", used: 20, resetsAt: reset.addingTimeInterval(3 * 3_600),
                              minutes: 10_080, id: "model-b")
        let hit = R.hit([first, second], settings: settings, now: now)!
        XCTAssertEqual(hit.id, "model-a")
        let entries = R.hiding(hit, provider: "minimax", account: account, in: [], now: now)
        let next = R.hit([first, second], settings: settings, now: now) {
            R.isHidden($0, provider: "minimax", account: self.account, in: entries)
        }
        XCTAssertEqual(next?.id, "model-b", "hiding one MiniMax model quota hides only that one")
        let twin = R.Window(title: "Weekly", used: 20, resetsAt: reset, minutes: 10_080, id: "model-c")
        let hidden = R.hiding(R.hit([first, twin], settings: settings, now: now)!, provider: "minimax",
                              account: account, in: [], now: now)
        XCTAssertEqual(R.hit([first, twin], settings: settings, now: now) {
            R.isHidden($0, provider: "minimax", account: self.account, in: hidden)
        }?.id, "model-c", "two quotas with one reset but other values are not one window")
    }

    func testTheSameWindowShownTwiceHidesTogether() {
        let reset = now.addingTimeInterval(3 * 86_400)
        let window = R.Window(title: "Monthly", used: 40, resetsAt: reset, minutes: 43_200, id: "monthly")
        let cost = R.Window(title: "Monthly credits", used: 40, resetsAt: reset.addingTimeInterval(60), minutes: nil)
        let hit = R.hit([window, cost], settings: R.Settings(), now: now)!
        let entries = R.hiding(hit, provider: "ollama", account: account, in: [], now: now)
        XCTAssertNil(R.hit([window, cost], settings: R.Settings(), now: now) {
            R.isHidden($0, provider: "ollama", account: self.account, in: entries)
        }, "Ollama's monthly window and its cost row are one reminder")
    }

    func testTheNextChange() {
        let settings = R.Settings(scope: .weekly, weeklyDays: 2)
        let inside = window("Weekly", hours: 47.5, minutes: 10_080)
        XCTAssertEqual(R.nextChange([inside], settings: settings, now: now), now.addingTimeInterval(0.5 * 3_600 + 1),
                       "47h turns into 46h half an hour from now")
        let last = window("Weekly", hours: 0.25, minutes: 10_080)
        XCTAssertEqual(R.nextChange([last], settings: settings, now: now), now.addingTimeInterval(0.25 * 3_600 + 1),
                       "under an hour, the next change is the reset itself")
        let outside = window("Weekly", hours: 60, minutes: 10_080)
        XCTAssertEqual(R.nextChange([outside], settings: settings, now: now), now.addingTimeInterval(12 * 3_600 + 1),
                       "a window outside its days starts its reminder 48h before the reset")
        XCTAssertEqual(R.nextChange([outside, inside], settings: settings, now: now),
                       now.addingTimeInterval(0.5 * 3_600 + 1), "the soonest change wins")
        XCTAssertNil(R.nextChange([window("5-hour", hours: 2, minutes: 300)], settings: settings, now: now))
    }

    func testAnUntitledWindowIsNamedByItsLength() {
        XCTAssertEqual([300, 10_080, 43_200, 1_440].map { TrayPresentation.periodLabel(minutes: $0) },
                       ["Session", "Weekly", "Monthly", "1-day window"], "an untitled 30-day window is Monthly")
    }

    func testSessionTitle() {
        XCTAssertEqual(TrayPresentation.displayTitle("5-hour"), "Session")
        XCTAssertEqual(TrayPresentation.displayTitle("Core 5-hour"), "Core Session")
        XCTAssertEqual(TrayPresentation.displayTitle("Weekly"), "Weekly")
        XCTAssertEqual(TrayPresentation.displayTitle("Spark credits"), "Spark credits")
    }

    func testMutedGroupGetsNoReminderAndTheOtherGroupStillDoes() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "UsageReminderTests.mute"))
        defaults.removePersistentDomain(forName: "UsageReminderTests.mute")
        let windows = [window("Claude weekly", hours: 20), window("Gemini weekly", hours: 30)]
        func hit() -> String? {
            R.hit(R.unmuted(windows, provider: "antigravity-cli", muted: R.mutedGroups(defaults)),
                  settings: R.Settings(), now: now)?.title
        }
        let claude = R.group(provider: "antigravity-cli", title: "Claude weekly")
        XCTAssertEqual(claude, "antigravity-cli|Claude")
        XCTAssertEqual(R.group(provider: "antigravity-cli", title: "Claude & GPT weekly"), claude)
        XCTAssertEqual(hit(), "Claude weekly")

        R.setMuted(claude, true, defaults: defaults)
        XCTAssertEqual(R.mutedGroups(defaults), [claude], "the key round-trips")
        XCTAssertEqual(hit(), "Gemini weekly", "Gemini still reminds")

        R.setMuted(claude, false, defaults: defaults)
        XCTAssertEqual(R.mutedGroups(defaults), [])
        XCTAssertEqual(hit(), "Claude weekly", "unmuting brings it back")
    }
}

private extension UsageReminder.Window {
    var hit: UsageReminder.Hit {
        UsageReminder.Hit(id: id, title: title, used: used, resetsAt: resetsAt!, kind: UsageReminder.kind(of: self)!)
    }
}
