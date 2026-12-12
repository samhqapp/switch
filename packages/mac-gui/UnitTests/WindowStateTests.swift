import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class WindowStateTests: XCTestCase {
    @MainActor private func model() throws -> (AccountViewModel, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "home/.codex"), sharedRoot: root.appending(path: "home/.codex"),
            orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        return (AccountViewModel(paths: paths, manager: manager), root)
    }

    @MainActor private func fill(_ model: AccountViewModel) {
        model.usageHistory = UsageHistorySnapshot(points: [], today: "2026-11-30")
        model.usageHistoryLoadedAt = Date()
        model.usageEngine = UsageHistory(sources: .init())
        model.claudeActivity = ClaudeActivity.summarize([], now: Date())
        model.droidActivity = ClaudeActivity.summarize([], now: Date())
        model.tokenActivity = ["shared:codex": ClaudeActivity.summarize([], now: Date())]
    }

    @MainActor func testOpenThenCloseDropsTheWindowState() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        model.mainWindowOpened()
        fill(model)
        let generation = model.windowGeneration
        model.mainWindowClosed(after: .milliseconds(10))
        XCTAssertFalse(model.isMainWindowOpen)
        await model.windowRelease?.value
        XCTAssertNil(model.usageHistory)
        XCTAssertNil(model.usageHistoryLoadedAt)
        XCTAssertNil(model.usageEngine)
        XCTAssertNil(model.claudeActivity)
        XCTAssertNil(model.droidActivity)
        XCTAssertTrue(model.tokenActivity.isEmpty)
        XCTAssertNil(model.windowLoad)
        XCTAssertEqual(model.windowGeneration, generation + 1, "A load still running must drop its result")
    }

    @MainActor func testReopeningBeforeTheDelayKeepsTheState() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        model.mainWindowOpened()
        fill(model)
        model.mainWindowClosed(after: .seconds(30))
        let release = model.windowRelease
        model.mainWindowOpened()
        await release?.value
        XCTAssertTrue(model.isMainWindowOpen)
        XCTAssertNotNil(model.usageHistory)
        XCTAssertNotNil(model.usageEngine)
        XCTAssertNotNil(model.claudeActivity)
    }

    func testHistoryHelperRejectsMissingOrMalformedResults() async {
        for path in ["/usr/bin/false", "/usr/bin/true", "/bin/echo"] {
            do {
                _ = try await AccountViewModel.runHistoryHelper(URL(fileURLWithPath: path))
                XCTFail("The helper must succeed and return a JSON list of failed providers")
            } catch {}
        }
    }

    @MainActor func testOverviewJoinsBackgroundScan() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        model.tokenIngest = Task { ["droid"] }
        let failures = await model.ingestTokenUsage()
        XCTAssertEqual(failures, ["droid"])
    }
}
