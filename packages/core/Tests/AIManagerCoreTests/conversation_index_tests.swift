import CSQLite
import Darwin
import Foundation
import XCTest
@testable import AIManagerCore

final class ConversationIndexTests: XCTestCase {
    private var root: URL!
    private var paths: ManagerPaths!
    private var chats: URL { root.appending(path: "chats", directoryHint: .isDirectory) }
    private var database: URL { paths.applicationSupport.appending(path: ConversationIndex.databaseName) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ConversationIndexTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = ManagerPaths.environment(["AI_MANAGER_ROOT": root.path])
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func write(_ text: String, to path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func source(_ url: URL, provider: String = "codex", kind: String = "jsonl") -> ConversationSources.Root {
        .init(provider: provider, url: url, kind: kind)
    }

    private func scan(full: Bool = false, _ roots: [ConversationSources.Root]) throws -> ConversationIndex.Summary {
        try ConversationIndex.refresh(paths: paths, full: full, roots: roots) { file, _ in file.pathExtension == "jsonl" }
    }

    /// Old enough for the index to trust the folder and skip listing it.
    private func settle(_ folder: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: folder.path)
    }

    private func check(_ summary: ConversationIndex.Summary?, _ total: Int, changed: Int, skipped: Int, unavailable: Int,
                       line: UInt = #line) {
        XCTAssertEqual(summary.map { [$0.total, $0.changed, $0.skipped, $0.unavailable] },
                       [total, changed, skipped, unavailable], line: line)
    }

    private func column(_ sql: String) throws -> [String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            values.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
        }
        return values
    }

    func testDefaultSourcesUnderTheIsolatedHome() throws {
        let home = paths.userHome.path.dropFirst(root.path.count + 1)
        let prefix = home.isEmpty ? "" : home + "/"
        try write("{}", to: prefix + ".claude/projects/test/a.jsonl")
        try write("{}", to: prefix + ".codex/sessions/rollout-x.jsonl")
        XCTAssertNil(try ConversationIndex.summary(paths: paths))

        let first = try ConversationIndex.refresh(paths: paths, full: false)
        check(first, 2, changed: 2, skipped: 0, unavailable: 0)
        let saved = try XCTUnwrap(ConversationIndex.summary(paths: paths))
        check(saved, 2, changed: 2, skipped: 0, unavailable: 0)
        XCTAssertEqual(saved.lastScan.timeIntervalSince1970, first.lastScan.timeIntervalSince1970, accuracy: 0.001)
        check(try ConversationIndex.refresh(paths: paths, full: false), 2, changed: 0, skipped: 2, unavailable: 0)
    }

    func testNewEditedAndRestoredOlderFilesAreChanges() throws {
        try write("one", to: "chats/deep/a.jsonl")
        try write("two", to: "chats/deep/b.jsonl")
        try write("no", to: "chats/deep/notes.txt")
        check(try scan([source(chats)]), 2, changed: 2, skipped: 0, unavailable: 0)

        // The folder is unchanged for these scans, so the index must check each known file by itself.
        let deep = chats.appending(path: "deep")
        try settle(deep)
        try settle(chats)
        check(try scan([source(chats)]), 2, changed: 0, skipped: 2, unavailable: 0)
        let handle = try FileHandle(forWritingTo: deep.appending(path: "a.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        check(try scan([source(chats)]), 2, changed: 1, skipped: 1, unavailable: 0)

        try write("old", to: "chats/deep/b.jsonl")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: deep.appending(path: "b.jsonl").path)
        try write("new", to: "chats/deep/c.jsonl")
        check(try scan([source(chats)]), 3, changed: 2, skipped: 1, unavailable: 0)
    }

    func testMissingFilesAndRootsKeepTheirRows() throws {
        try write("one", to: "chats/a.jsonl")
        try write("two", to: "chats/b.jsonl")
        _ = try scan([source(chats)])
        try FileManager.default.removeItem(at: chats.appending(path: "a.jsonl"))
        check(try scan([source(chats)]), 2, changed: 0, skipped: 1, unavailable: 1)

        let away = root.appending(path: "away")
        try FileManager.default.moveItem(at: chats, to: away)
        check(try scan([source(chats)]), 2, changed: 0, skipped: 0, unavailable: 2)
        check(try scan(full: true, []), 2, changed: 0, skipped: 0, unavailable: 2)
        try FileManager.default.moveItem(at: away, to: chats)
        check(try scan([source(chats)]), 2, changed: 0, skipped: 1, unavailable: 1)
    }

    func testNormalScanKeepsRootsOfAnEarlierFullScan() throws {
        try write("one", to: "chats/a.jsonl")
        try write("two", to: "extra/b.jsonl")
        let extra = root.appending(path: "extra")
        _ = try scan(full: true, [source(chats), source(extra, provider: "claude")])
        try write("three", to: "extra/c.jsonl")
        check(try scan([source(chats)]), 3, changed: 1, skipped: 2, unavailable: 0)
        XCTAssertEqual(try column("SELECT provider FROM files WHERE name = 'c.jsonl'"), ["claude"])
    }

    func testOverlappingAndLinkedRootsCountEachFileOnce() throws {
        try write("one", to: "chats/deep/a.jsonl")
        try write("two", to: "chats/b.jsonl")
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: chats)
        let roots = [source(chats), source(link), source(chats.appending(path: "deep"), provider: "claude")]
        check(try scan(roots), 2, changed: 2, skipped: 0, unavailable: 0)
        check(try scan(roots.reversed()), 2, changed: 0, skipped: 2, unavailable: 0)
        XCTAssertEqual(try column("SELECT provider FROM files ORDER BY name"), ["claude", "codex"])
    }

    func testNestedLinksAreNotFollowed() throws {
        try write("one", to: "chats/a.jsonl")
        try write("two", to: "outside/b.jsonl")
        for (name, target) in [("loop", chats), ("outside", root.appending(path: "outside")),
                               ("file.jsonl", root.appending(path: "outside/b.jsonl"))] {
            try FileManager.default.createSymbolicLink(at: chats.appending(path: name), withDestinationURL: target)
        }
        check(try scan([source(chats)]), 1, changed: 1, skipped: 0, unavailable: 0)
    }

    func testDatabaseRootChecksOnlyThatFileAndItsLog() throws {
        try write("db", to: "store/state.db")
        try write("chat", to: "store/other.jsonl")
        let roots = [source(root.appending(path: "store/state.db"), provider: "opencode", kind: "file:opencode")]
        check(try scan(full: true, roots), 1, changed: 1, skipped: 0, unavailable: 0)
        check(try scan([]), 1, changed: 0, skipped: 1, unavailable: 0)
        try write("log", to: "store/state.db-wal")
        check(try scan(roots), 1, changed: 1, skipped: 0, unavailable: 0)
        try write("log and more", to: "store/state.db-wal")
        check(try scan(roots), 1, changed: 1, skipped: 0, unavailable: 0)
        check(try scan(roots), 1, changed: 0, skipped: 1, unavailable: 0)
        XCTAssertEqual(try column("SELECT name FROM files"), ["state.db"])
    }

    func testUnreadableFolderIsReportedAndTriedAgain() throws {
        try XCTSkipIf(getuid() == 0, "Root can read every folder.")
        try write("one", to: "chats/a.jsonl")
        try write("two", to: "chats/locked/b.jsonl")
        let locked = chats.appending(path: "locked")
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o700) }
        try settle(chats)
        check(try scan([source(chats)]), 1, changed: 1, skipped: 0, unavailable: 1)
        // Opening the folder up does not touch its parent, which the index no longer lists.
        XCTAssertEqual(chmod(locked.path, 0o700), 0)
        check(try scan([source(chats)]), 2, changed: 1, skipped: 1, unavailable: 0)
    }

    func testCancelledScanChangesNothing() async throws {
        try write("one", to: "chats/a.jsonl")
        _ = try scan([source(chats)])
        try write("two", to: "chats/b.jsonl")
        try write("three", to: "chats/c.jsonl")

        let paths = try XCTUnwrap(self.paths)
        let roots = [source(chats)]
        let cancelled = await Task.detached { () -> Bool in
            do {
                _ = try ConversationIndex.refresh(paths: paths, full: true, roots: roots) { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
                return false
            } catch {
                return error is CancellationError
            }
        }.value
        XCTAssertTrue(cancelled)
        check(try ConversationIndex.summary(paths: paths), 1, changed: 1, skipped: 0, unavailable: 0)
        XCTAssertEqual(try column("SELECT name FROM files"), ["a.jsonl"])
        check(try scan(roots), 3, changed: 2, skipped: 1, unavailable: 0)
    }

    func testIndexIsPrivateAndHoldsNoChatText() throws {
        try write("a very secret opening line", to: "chats/a.jsonl")
        _ = try scan([source(chats)])
        let mode = try FileManager.default.attributesOfItem(atPath: database.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        for name in try FileManager.default.contentsOfDirectory(atPath: paths.applicationSupport.path) {
            let bytes = try Data(contentsOf: paths.applicationSupport.appending(path: name))
            XCTAssertNil(bytes.range(of: Data("secret".utf8)), name)
        }
    }

    func testRefusesALinkedIndex() throws {
        try write("keep", to: "victim")
        try FileManager.default.createDirectory(at: paths.applicationSupport, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: database, withDestinationURL: root.appending(path: "victim"))
        XCTAssertThrowsError(try scan([source(chats)]))
        XCTAssertThrowsError(try ConversationIndex.summary(paths: paths))
        XCTAssertEqual(try String(contentsOf: root.appending(path: "victim"), encoding: .utf8), "keep")
    }

    func testIsolationIgnoresRootsOutsideTheTestHome() throws {
        let outside = FileManager.default.temporaryDirectory.appending(path: "ConversationIndexOutside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("x".utf8).write(to: outside.appending(path: "a.jsonl"))
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        check(try scan(full: true, [source(outside), source(link)]), 0, changed: 0, skipped: 0, unavailable: 0)
    }
}
