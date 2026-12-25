import XCTest
import SwitchAppModel

final class SettingsSearchTests: XCTestCase {
    func testSettingsTextUsesMacMenuBarNames() throws {
        let tray = try XCTUnwrap(SettingsSearch.entries.first { $0.id == "tray" })
        XCTAssertEqual(tray.help, "Hide the window and keep Switch available from its menu-bar icon.")
        let usage = try XCTUnwrap(SettingsSearch.entries.first { $0.id == "menu-usage" })
        XCTAssertEqual(usage.help, "Accounts without their own choice show cached usage in the menu bar.")
        XCTAssertEqual(usage.section, "Menu bar")
    }

    func testNumberFormatRowIsFoundByCrore() {
        XCTAssertEqual(SettingsSearch.visibleIDs("crore"), ["numbers"])
        XCTAssertTrue(SettingsSearch.visibleIDs("number format")?.contains("numbers") == true)
    }
}
