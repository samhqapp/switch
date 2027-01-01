import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class StorageReviewTests: XCTestCase {
  func testCategoryListAndExistingDestinations() {
    XCTAssertEqual(SettingsCategory.groups.flatMap { $0 }, SettingsCategory.allCases)
    XCTAssertEqual(SettingsCategory(stored: "advanced"), .data)
    XCTAssertEqual(SettingsCategory(stored: "general"), .general)
    XCTAssertNil(SettingsCategory(stored: ""))
    XCTAssertNil(SettingsCategory(stored: "unknown"))
  }

  @MainActor func testBackupScopeRequiresTheCorrectRootAndAWholePathComponent() async {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let source = CleanupSource(id: "codex", tool: .codex, title: "Codex", detail: "",
                               providerID: .codex, home: home, userHome: home)
    XCTAssertTrue(CleanupBackupFirst.covers("sessions/a.jsonl", root: 0, source: source, set: nil))
    XCTAssertFalse(CleanupBackupFirst.covers("sessions/a.jsonl", root: 1, source: source, set: nil))
    XCTAssertFalse(CleanupBackupFirst.covers("sessions_old/a.jsonl", root: 0, source: source, set: nil))
    XCTAssertFalse(CleanupBackupFirst.covers("sessions/auth.json", root: 0, source: source, set: nil))
    let linked = CleanupSource(id: "claude-projects", tool: .claude, title: "Claude", detail: "",
                               providerID: .claudeCode, home: home, userHome: home)
    XCTAssertFalse(CleanupBackupFirst.covers("projects/a.jsonl", root: 0, source: linked, set: nil))
  }
}
