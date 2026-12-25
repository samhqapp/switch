import CoreGraphics
import XCTest
@testable import AIManagerMacGUI

/// With two displays, a click on the menu bar icon of the display that was not active opened the popover and closed
/// it at once (samhqapp/sam-ui#53).
final class MenuBarPopoverDismissalTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 3840, height: 2160)
    private let builtIn = CGRect(x: -2336, y: 216, width: 2336, height: 1510)
    private var dismissal: MenuBarPopoverDismissal { .init(openedAt: 100, display: main) }

    func testTheDisplayChangeOfTheOpeningClickKeepsThePopover() {
        XCTAssertFalse(dismissal.mayClose(at: 100.02, requested: false, userActs: false))
        XCTAssertEqual(dismissal.itemMoved(to: nil, at: 100.01), .stay, "between two displays the item has no screen")
        XCTAssertEqual(dismissal.itemMoved(to: builtIn, at: 100.02), .follow)
    }

    func testAClickOutsideEscAndTheIconCloseItAtOnce() {
        XCTAssertTrue(dismissal.mayClose(at: 100.02, requested: false, userActs: true))
        XCTAssertTrue(dismissal.mayClose(at: 100.02, requested: true, userActs: false))
    }

    func testItClosesLikeAnyTransientPopoverOnceItSettled() {
        XCTAssertTrue(dismissal.mayClose(at: 100.5, requested: false, userActs: false))
        XCTAssertEqual(dismissal.itemMoved(to: builtIn, at: 101), .close)
        XCTAssertEqual(dismissal.itemMoved(to: main, at: 101), .stay, "another app's icon came or went")
    }
}
