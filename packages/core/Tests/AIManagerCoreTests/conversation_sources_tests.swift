import Foundation
import XCTest
@testable import AIManagerCore

final class ConversationSourcesTests: XCTestCase {
    func testExternalDiscoveryAndEditorHistory() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let paths = ManagerPaths.environment(["AI_MANAGER_ROOT": home.path])
        let drive = home.appending(path: "External")
        let files = [
            "External/data/_custom/claude/projects/project/subagents/agent-one.jsonl",
            "External/codex/archived_sessions/rollout-a.jsonl.zst",
            "External/.gemini/tmp/project/chats/session-one.json",
            "External/.gemini/antigravity-cli/conversations/one.db",
            "External/.local/share/opencode/opencode.db",
            "Library/Application Support/Code/User/workspaceStorage/folder/chatSessions/one.jsonl",
            "Library/Application Support/Cursor/User/globalStorage/saoudrizwan.claude-dev/tasks/1/api_conversation_history.json"
        ]
        for file in files + ["External/.gemini/tmp/project/log.json", "External/random.jsonl",
                             "External/.local/share/opencode/other.db", "External/codex/archived_sessions/settings.json"] {
            let url = home.appending(path: file)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        XCTAssertTrue(ConversationSources.discover(paths: paths, full: false, volumes: [drive], environment: [:]).isEmpty)
        let roots = ConversationSources.discover(paths: paths, full: true, volumes: [drive], environment: [:])
        let first = try ConversationIndex.refresh(paths: paths, full: true, roots: roots,
            accepts: { ConversationSources.accepts($0, in: $1) })
        XCTAssertEqual(first.total, files.count)
        try Data("entry".utf8).write(to: drive.appending(path: ".gemini/antigravity-cli/conversations/one.db-wal"))
        let next = try ConversationIndex.refresh(paths: paths, full: false)
        XCTAssertEqual(next.changed, 1)
        XCTAssertEqual(next.skipped, files.count - 1)
        try fm.removeItem(at: drive)
        let offline = try ConversationIndex.refresh(paths: paths, full: false)
        XCTAssertEqual(offline.total, files.count)
        XCTAssertEqual(offline.unavailable, 5)
    }

    func testLargeTranscriptIsIndexedWithoutLoadingItsContents() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let paths = ManagerPaths.environment(["AI_MANAGER_ROOT": home.path])
        let folder = home.appending(path: ".claude/projects/example")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "large.jsonl")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 512 * 1024 * 1024)
        try handle.close()
        let before = ProcessInfo.processInfo.systemUptime
        let first = try ConversationIndex.refresh(paths: paths, full: true)
        let middle = ProcessInfo.processInfo.systemUptime
        let second = try ConversationIndex.refresh(paths: paths, full: false)
        let end = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(first.changed, 1)
        XCTAssertEqual(second.skipped, 1)
        print("Conversation index 512 MiB sparse fixture: full \(middle - before)s incremental \(end - middle)s")
    }
}
