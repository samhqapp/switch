import XCTest
@testable import AIManagerMacGUI

final class AntigravityBarTests: XCTestCase {
    func testSharedQuotaKeepsOldBarChoices() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        MenuBarBarPreferences.set(.init(glance: ["Claude weekly": true], expanded: ["Claude 5-hour": false],
                                        order: ["Claude weekly", "Gemini weekly"]), for: .antigravityCLI, defaults: defaults)
        let choices = MenuBarBarPreferences.choices(for: .antigravityCLI, defaults: defaults)
        XCTAssertEqual(choices.order, ["Claude & GPT weekly", "Gemini weekly"])
        XCTAssertEqual(choices.glance, ["Claude & GPT weekly": true])
        XCTAssertEqual(choices.expanded, ["Claude & GPT 5-hour": false])
    }
}
