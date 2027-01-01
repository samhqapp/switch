import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class AccountsListTests: XCTestCase {
    @MainActor func testWeeklyStaysInSecondColumnWithoutSession() {
        let weekly = AccountLimit(window: .init(id: "week", title: "Weekly", usedPercent: 75, windowMinutes: 10080))
        let session = AccountLimit(window: .init(id: "session", title: "Session", usedPercent: 20, windowMinutes: 300))
        XCTAssertEqual(AccountLimit.columns([weekly]).map { $0?.id }, [nil, "week", nil])
        XCTAssertEqual(AccountLimit.columns([weekly, session]).map { $0?.id }, ["session", "week", nil])
    }

    @MainActor func testDockFollowsListAndReopensWithoutPreviousBars() {
        let ids = [UUID(), UUID()]
        let reel = AccountsReel()
        reel.show(ids[0], shares: [0.4]) { ids }
        XCTAssertEqual(reel.direction, 0)
        reel.show(ids[0], shares: [0.3]) { ids }
        reel.show(ids[1], shares: [0.8]) { ids }
        XCTAssertEqual(reel.direction, 1)
        XCTAssertEqual(reel.startShares, [0.3])
        reel.show(ids[0], shares: [0.2]) { ids }
        XCTAssertEqual(reel.direction, -1)
        reel.show(nil, shares: []) { ids }
        reel.show(ids[1], shares: [0.8]) { ids }
        XCTAssertEqual(reel.direction, 0)
        XCTAssertTrue(reel.startShares.isEmpty)
    }

    @MainActor func testCompactRowsExcludeBothKindsOfGap() {
        func account(_ provider: ProviderID) -> AccountRecord {
            let root = URL(fileURLWithPath: "/example")
            return AccountRecord(id: UUID(), identity: .init(providerID: provider, authMode: .oauth),
                home: root, source: root, importedAt: Date(), verification: .init(state: .imported, detail: ""),
                credentialDigest: "")
        }
        let other = ProviderID(rawValue: "cursor")
        let a = account(.codex), b = account(.codex), c = account(other)
        let layout = AccountsListLayout.rows([(.codex, [a, b]), (other, [c])])
        XCTAssertNil(layout.entry(atY: -1))
        for (y, id) in [(0, a.id), (37, b.id), (83, c.id)] {
            for offset in [0.0, 18.0, 35.9] {
                XCTAssertEqual(layout.entry(atY: CGFloat(y) + CGFloat(offset))?.id, id)
            }
        }
        XCTAssertNil(layout.entry(atY: 36.5))
        XCTAssertEqual(AccountsListLayout.hovered(atY: 36.5, in: layout), a.id)
        XCTAssertNil(AccountsListLayout.hovered(atY: 78, in: layout))
        XCTAssertNil(layout.entry(atY: 78))
        XCTAssertEqual(layout.height, 119)
        XCTAssertNil(layout.entry(atY: layout.height))
    }
}
