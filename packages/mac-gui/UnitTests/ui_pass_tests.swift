import AIManagerCore
import SwiftUI
import SwitchAppModel
import XCTest
@testable import AIManagerMacGUI

@MainActor final class UIPassTests: XCTestCase {
    func testICloudStatsSyncIsOffUntilTurnedOnAndResetTurnsItOff() throws {
        let suite = "switch-icloud-stats-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ICloudStatsPreference.key, "syncUsageStatsToICloud")
        XCTAssertFalse(ICloudStatsPreference.isEnabled(defaults: defaults))
        defaults.set(true, forKey: "syncUsageStatsToICloud")
        XCTAssertTrue(ICloudStatsPreference.isEnabled(defaults: defaults))
        SettingsReset.reset(defaults: defaults)
        XCTAssertFalse(ICloudStatsPreference.isEnabled(defaults: defaults))
    }

    func testICloudRowIsFoundAndSaysWhatSyncs() throws {
        XCTAssertEqual(SettingsSearch.visibleIDs("icloud"), ["icloud-stats"])
        XCTAssertTrue(SettingsFilter("icloud").shows(section: SettingsCopy.iCloudTitle))
        let help = SettingsCopy.iCloudStatsHelp
        for fact in ["daily totals (tokens and estimated cost)", "tool and model", "Accounts, project names, and chats are never included"] {
            XCTAssertTrue(help.contains(fact), fact)
        }
    }

    /// The larger click area of an icon button must not move its neighbors.
    func testIconButtonKeepsTheLayoutOfItsIcon() {
        let icon = Button {} label: { Color.red.frame(width: 16, height: 16) }.aimIconButton()
        XCTAssertEqual(NSHostingView(rootView: icon).fittingSize, CGSize(width: 16, height: 16))
    }

    func testAllRefreshingProvidersFadeWithoutChangingTheWidth() throws {
        let resources = try XCTUnwrap(Bundle(path: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources").path))
        let providers: [ProviderID] = [.codex, .claudeCode, .droid]
        let groups = providers.map { provider in
            [MenuBarAccountSnapshot(id: UUID(), identity: "a", detail: "", isVerified: true, isActive: true,
                usage: MenuBarUsageSnapshot(usedPercentage: 40), providerID: provider)]
        }
        let rest = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups, in: resources))
        for step in 0...AIManagerBrand.breathSteps {
            let alpha = AIManagerBrand.breathAlpha(step)
            XCTAssertTrue((0.399...1.001).contains(alpha), "an icon never disappears")
            let busy = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups, in: resources,
                faded: Dictionary(uniqueKeysWithValues: providers.map { ($0, alpha) })))
            XCTAssertEqual(busy.size, rest.size)
        }
    }
}
