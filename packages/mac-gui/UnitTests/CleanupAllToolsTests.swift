import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class CleanupAllToolsTests: XCTestCase {
    /// Two tools can hold a file at the same path inside their homes. "All tools" must keep them
    /// apart, so a pick in one tool never selects or moves the other tool's file.
    func testAllToolsKeepsSameNamedFilesApartByTool() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "CleanupAllToolsTests-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let line = #"{"type":"session_meta","payload":{"id":"one","cwd":"/Projects/Synthetic","source":"cli"}}"# + "\n"
        let sources = try ["codex", "second"].map { id -> CleanupSource in
            let home = root.appending(path: id)
            try files.createDirectory(at: home.appending(path: "sessions"), withIntermediateDirectories: true)
            try Data(line.utf8).write(to: home.appending(path: "sessions/one.jsonl"))
            return CleanupSource(id: id, tool: .codex, title: id.capitalized, detail: "", providerID: .codex,
                                 home: home, userHome: root.appending(path: "user"))
        }

        let groups = try sources.flatMap { source in
            try AccountManager.scanCleanup(source).categories.map { CleanupGroup(source: source, category: $0, labeled: true) }
        }
        let entries = groups.flatMap(\.items)

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(Set(entries.map(\.item.id)).count, 1, "Both tools list the same relative path.")
        XCTAssertEqual(Set(entries.map(\.id)).count, 2, "Each tool's file needs its own selection key.")
        XCTAssertEqual(Set(entries.map(\.source.id)), ["codex", "second"])
        XCTAssertTrue(groups.allSatisfy { $0.title.hasPrefix($0.source.title + " · ") && $0.id.hasPrefix($0.source.id + "/") })
    }
}
