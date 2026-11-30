import XCTest
@testable import AIManagerMacGUI

final class BootOnceTests: XCTestCase {
    func testEachKindSpeaksOnceUntilTheMacRestarts() throws {
        let suite = "switch-boot-once-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = BootOnce(defaults: defaults, boot: 1_000)
        XCTAssertTrue(first.claim("droid.chats"))
        XCTAssertFalse(first.claim("droid.chats"), "Same kind, same boot: stay quiet.")
        XCTAssertTrue(first.claim("autoswitch.claude"), "Another kind still speaks once.")
        XCTAssertFalse(BootOnce(defaults: defaults, boot: 1_000).claim("droid.chats"),
                       "An app restart is not a Mac restart.")

        let rebooted = BootOnce(defaults: defaults, boot: 2_000)
        XCTAssertTrue(rebooted.claim("droid.chats"), "After a Mac restart the kind speaks again.")
        XCTAssertFalse(rebooted.claim("droid.chats"))
        XCTAssertEqual(defaults.dictionary(forKey: BootOnce.key)?.count, 1, "Old boots are dropped.")
    }

    func testTheBootKeyIsTheRealBootTime() {
        let boot = BootOnce.currentBoot()
        XCTAssertGreaterThan(boot, 0)
        XCTAssertLessThan(boot, Int(Date().timeIntervalSince1970))
        XCTAssertEqual(boot, BootOnce.currentBoot())
    }
}
