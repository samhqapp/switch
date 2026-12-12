import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class WindowStateTests: XCTestCase {
    func testBackgroundStartSuppressesWindowEvenIfAlreadyActive() {
        for active in [false, true] {
            XCTAssertEqual(AIManagerLaunchContext.mainWindow(arguments: ["Switch", "--background"],
                                                            event: nil, isActive: active), .none)
        }
    }

    func testHistoryHelperDrainsResultsLargerThanAPipe() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appending(path: "fixture")
        let expected = Array(repeating: "large-result", count: 12_000)
        try JSONEncoder().encode(expected).write(to: helper.appendingPathExtension("json"))
        try "#!/bin/sh\nexec /bin/cat \"$0.json\"\n"
            .write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let result = try await AccountViewModel.runHistoryHelper(helper)
        XCTAssertEqual(result.count, expected.count)
    }

    @MainActor func testReleasedWindowSkipsQueuedReadersAndReopens() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        let reads = model.windowReads
        model.mainWindowClosed(after: .zero)
        await model.windowRelease?.value
        do {
            let _: [String] = try await AccountViewModel.readUsage(URL(fileURLWithPath: "/usr/bin/false"), [], reads)
            XCTFail("A released window must discard a queued request before starting the helper")
        } catch is CancellationError {}
        model.mainWindowOpened()
        XCTAssertFalse(model.windowReads.isCancelled)
    }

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

    @MainActor func testCompactDayWithoutHelperReadsOnlyTheSelectedDay() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try await XCTUnwrap(model.manager).usageHistoryCache()
        try await cache.upsertTokenUsage(provider: "openai", accountID: UUID(), rows: [
            .init(day: "2026-03-09", model: "m", counts: .init(total: 9)),
            .init(day: "2026-03-10", model: "m", counts: .init(total: 17))
        ], observedAt: Date())
        model.usageEngine = UsageHistory(sources: .init(ledger: cache))
        model.usageHistory = UsageHistorySnapshot(points: [], today: "2026-03-10").forOverview()
        let detail = await model.loadUsageDay("2026-03-10")
        XCTAssertEqual(detail.points.map(\.tokens), [17])
        XCTAssertNotNil(detail.sessions)
    }

    @MainActor func testOverviewJoinsBackgroundScan() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        model.tokenIngest = Task { ["droid"] }
        let failures = await model.ingestTokenUsage()
        XCTAssertEqual(failures, ["droid"])
    }

    @MainActor func testClosedWindowKeepsAllMenuPeriodsWithoutTheDailyRows() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_773_144_000)
        let rows = [CodexDailyUsageSnapshot(startDate: "2026-03-10", tokens: 3),
                    CodexDailyUsageSnapshot(startDate: "2026-03-09", tokens: 4)]
        let cache = try await XCTUnwrap(model.manager).usageHistoryCache()
        try await cache.upsertSuccess(accountID: id, snapshot: .init(account: nil, requiresOpenAIAuthentication: nil,
            rateLimits: nil, usage: nil, dailyUsage: rows, fetchedAt: Date()))
        let entry = try await cache.latest(for: id)
        var state = ProviderUsageState(codexSnapshot: entry?.snapshot, codexCache: entry, retainedDaily: rows)
        state.releaseHistory(now: now)
        XCTAssertNil(state.retainedDaily)
        XCTAssertEqual(state.codexCache?.snapshot?.dailyUsage, [])
        XCTAssertEqual(state.codexSnapshot?.dailyUsage, [])
        XCTAssertEqual(state.menuTotals, [.today: 3, .yesterday: 4, .weekly: 7, .monthly: 7, .yearly: 7, .sinceReset: 7])
        let restored = try await cache.latest(for: id)
        XCTAssertEqual(restored?.snapshot?.dailyUsage, rows)
    }
}
