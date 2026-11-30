import Combine
import XCTest
@testable import AIManagerMacGUI

final class NavigationTests: XCTestCase {
    @MainActor func testPageRequestsAndShownPagesStaySeparate() {
        var requested: [AIManagerPage] = []
        var shown: [AIManagerPage] = []
        let requests = AIManagerNavigation.request.pages.sink { requested.append($0) }
        let confirmations = AIManagerNavigation.didShowPage.pages.sink { shown.append($0) }
        defer { requests.cancel(); confirmations.cancel() }

        AIManagerNavigation.request.post(.settings)
        XCTAssertEqual(requested, [.settings])
        XCTAssertTrue(shown.isEmpty)

        AIManagerNavigation.didShowPage.post(.settings)
        XCTAssertEqual(requested, [.settings])
        XCTAssertEqual(shown, [.settings])
    }
}
