import AIManagerCore
import SwiftUI
import XCTest
@testable import AIManagerMacGUI

final class UsageRefreshScheduleTests: XCTestCase {
    @MainActor
    func testPauseMenuItemTogglesTheSameAccountAcrossMenus() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu requires macOS 14.4") }
        // AppKit routes menu actions through NSApp, which a headless XCTest host may lack.
        _ = NSApplication.shared
        let id = UUID()
        defer { UserDefaults.standard.removeObject(forKey: UsageRefreshPause.key(id)) }
        for paused in [false, true] {
            let menu = NSHostingMenu(rootView: PauseUsageToggle(accountID: id))
            menu.update()
            let item = try XCTUnwrap(menu.item(withTitle: "Pause Automatic Refresh"))
            XCTAssertTrue(item.isEnabled)
            XCTAssertEqual(item.state, paused ? .on : .off)
            menu.performActionForItem(at: menu.index(of: item))
            let deadline = Date().addingTimeInterval(1)
            while UsageRefreshPause.isPaused(id) == paused, Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(UsageRefreshPause.isPaused(id), !paused)
        }
    }

    @MainActor
    func testPauseSurvivesReloadAndExcludesBothSidesOfAutoSwitch() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let current = UUID(), spare = UUID()
        func decision() throws -> AutoSwitch.Decision {
            let reloaded = try XCTUnwrap(UserDefaults(suiteName: name))
            let order = [current, spare].map { id in
                let input = QuotaAccountInput(id: id, providerKey: "codex", providerName: "Codex",
                    accountLabel: "Fixture", windows: [
                        .init(id: "weekly", title: "Weekly", usedPercent: id == current ? 100 : 10)
                    ], signIn: .ok)
                return AutoSwitchController.candidate(id, input: input, defaults: reloaded)
            }
            return AutoSwitch.decide(order: order, defaultID: current, threshold: 1)
        }
        XCTAssertEqual(try decision(), .switchTo(spare))
        defaults.set(true, forKey: UsageRefreshPause.key(current))
        XCTAssertEqual(try decision(), .stay)
        XCTAssertTrue(MenuBarUsagePreferences.showsUsage(for: current, defaults: defaults))
        defaults.set(false, forKey: UsageRefreshPause.key(current))
        XCTAssertEqual(try decision(), .switchTo(spare))
        defaults.set(true, forKey: UsageRefreshPause.key(spare))
        XCTAssertEqual(try decision(), .noneLeft)
        SettingsReset.reset(defaults: defaults)
        XCTAssertEqual(try decision(), .switchTo(spare))
    }

    @MainActor
    func testPausedUsageSkipsScheduleAndPopoverButAllowsManualRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "user/.codex")
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: home, sharedRoot: home, orcaAccountsRoot: root.appending(path: "orca"))
        let spec = ProviderSpec(id: "fixture", name: "Fixture", fields: [.apiKey("TEST_KEY")],
            usage: { _ in ProviderUsage(plan: "Synthetic") })
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, providerSpecs: [spec])
        let account = try await manager.addProviderAccount(providerID: spec.id, fields: ["apiKey": "fixture"])
        let codex = AccountRecord(id: UUID(), identity: .init(providerID: .codex, authMode: .chatGPT),
            home: home, source: home, importedAt: .distantPast,
            verification: .init(state: .imported, detail: ""), credentialDigest: "")
        let ids = [account.id, codex.id]
        for id in ids { UserDefaults.standard.set(true, forKey: UsageRefreshPause.key(id)) }
        defer { for id in ids { UserDefaults.standard.removeObject(forKey: UsageRefreshPause.key(id)) } }
        let model = AccountViewModel(paths: paths, manager: manager)
        model.isMainWindowOpen = false
        model.status = ManagerStatus(accounts: [account, codex], defaultAccountID: codex.id,
            sharedRoot: home, pendingRecovery: [])
        XCTAssertFalse(model.shouldRefreshDefaultUsage)
        await model.refreshAutomaticUsage(onCadence: true)
        await model.refreshAnyUsage(accountIDs: ids, automatic: true)
        XCTAssertTrue(model.providerUsage.isEmpty)
        await model.refreshAnyUsage(accountID: account.id)
        XCTAssertEqual(model.providerUsage[account.id]?.usage?.plan, "Synthetic")
        XCTAssertTrue(UsageRefreshPause.isPaused(account.id))
        XCTAssertEqual(model.status?.accounts.map(\.id), ids)
        UserDefaults.standard.set(false, forKey: UsageRefreshPause.key(account.id))
        model.providerUsage[account.id] = nil
        await model.refreshAutomaticUsage(onCadence: true)
        XCTAssertEqual(model.providerUsage[account.id]?.usage?.plan, "Synthetic")
        XCTAssertNil(model.providerUsage[codex.id])
    }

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
        let shown = UUID(), trayHidden = UUID(), usageOff = UUID()
        MenuBarServicePreferences.toggleAccountVisibility(trayHidden, defaults: defaults)
        MenuBarServicePreferences.toggleVisibility(.codex, defaults: defaults)
        MenuBarUsagePreferences.setOverride(false, for: usageOff, defaults: defaults)
        XCTAssertTrue(AccountViewModel.usageDrivesBackgroundWork(shown, defaults: defaults))
        // The popover lists tray-hidden accounts and hidden services too, so their usage stays fresh.
        XCTAssertTrue(AccountViewModel.usageDrivesBackgroundWork(trayHidden, defaults: defaults))
        XCTAssertFalse(AccountViewModel.usageDrivesBackgroundWork(usageOff, defaults: defaults))
        defaults.set(true, forKey: AutoSwitchPreferences.enabledKey)
        XCTAssertTrue(AccountViewModel.usageDrivesBackgroundWork(usageOff, defaults: defaults))

        let now = Date(timeIntervalSince1970: 50_000)
        let background = AccountViewModel.backgroundUsageRefreshInterval
        XCTAssertFalse(AccountViewModel.automaticUsageRefreshIsDue(
            fetchedAt: now.addingTimeInterval(-6 * 60), failedAt: nil, interval: background, now: now))
        XCTAssertTrue(AccountViewModel.automaticUsageRefreshIsDue(
            fetchedAt: now.addingTimeInterval(-background), failedAt: nil, interval: background, now: now))
    }
}
