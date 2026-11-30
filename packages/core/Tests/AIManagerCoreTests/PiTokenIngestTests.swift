import Foundation
import XCTest
@testable import AIManagerCore

final class PiTokenIngestTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "PiTokenIngestTests-\(UUID())")
    private let now = Date(timeIntervalSince1970: 1_773_144_000)
    private let day = "2026-03-10"

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "support/cache/account.sqlite"),
                  activityDatabaseURL: root.appending(path: "support/activity/daily.sqlite"))
    }

    private func write(_ string: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(string.utf8).write(to: url)
    }

    private func append(_ string: String, to url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(string.utf8))
    }

    private func header(_ id: String, project: String) -> String {
        #"{"type":"session","id":"\#(id)","cwd":"/work/\#(project)"}"# + "\n"
    }

    private func message(_ id: String, model: String, input: Int) -> String {
        #"{"type":"message","id":"\#(id)","timestamp":"\#(day)T10:05:00Z","message":{"role":"assistant","model":"\#(model)","usage":{"input":\#(input),"output":2,"cacheRead":0,"cacheWrite":1,"cost":{"total":0.125}}}}"# + "\n"
    }

    func testNormalHistoryIngestsPiAndOMPCopiesAndCommitsOnlyNewlineTerminatedRecords() async throws {
        let pi = root.appending(path: "a-pi"), omp = root.appending(path: "z-omp")
        let file = pi.appending(path: "trace.jsonl")
        let first = message("copied", model: "first", input: 3)
        let next = message("new", model: "second", input: 6)
        try write(header("parent", project: "original") + first, to: file)
        try write(header("fork", project: "copied") + first, to: omp.appending(path: "fork.jsonl"))
        let source = "native:file:" + file.resolvingSymlinksInPath().path
        let store = try ledger()
        let history = UsageHistory(sources: .init(ledger: store, piSessions: [omp, pi]))
        let initial = await history.snapshot(now: now)
        XCTAssertTrue(initial.unavailableSources.isEmpty)
        XCTAssertEqual(initial.points.map(\.counts), [.init(input: 3, output: 2, cacheRead: 0, cacheWrite: 1, total: 6)])
        XCTAssertEqual(initial.points.first?.accountID, "shared:pi")
        XCTAssertEqual(initial.points.first?.project, "original")
        XCTAssertEqual(initial.points.first?.costUSD, 0.125)
        let originalCursor = try await store.tokenCursor(provider: "pi", source: source)
        try await UsageHistory.ingestNative(.init(piSessions: [pi, omp]), into: store, now: now.addingTimeInterval(1))
        let unchanged = try await store.tokenCursor(provider: "pi", source: source)
        XCTAssertEqual(unchanged, originalCursor)

        try append(message("copied", model: "replay", input: 70) + String(next.dropLast(2)), to: file)
        let reopened = try ledger()
        let restarted = UsageHistory(sources: .init(ledger: reopened, piSessions: [pi, omp]))
        let midway = await restarted.snapshot(now: now)
        XCTAssertTrue(midway.unavailableSources.isEmpty)
        XCTAssertEqual(midway.points.map(\.tokens), [6])
        let saved = try await reopened.tokenCursor(provider: "pi", source: source)
        let cursor = try XCTUnwrap(saved)
        XCTAssertEqual(cursor.size - cursor.offset, Int64(next.utf8.count - 2))

        try append(String(next.suffix(2)), to: file)
        let finished = await restarted.snapshot(now: now)
        XCTAssertTrue(finished.unavailableSources.isEmpty)
        XCTAssertEqual(finished.points.map(\.tokens).sorted(), [6, 9])
        XCTAssertEqual(Set(finished.points.compactMap(\.project)), ["original"])
        let sessions = await restarted.daySessions(day: day)
        XCTAssertEqual(sessions.map(\.tokens), [15])
        let final = try await reopened.tokenCursor(provider: "pi", source: source)
        XCTAssertEqual(final?.size, final?.offset)
    }

    func testProviderFallbackRetainsTheLastReadAndDoesNotDuplicateRestoredLogs() async throws {
        let home = root.appending(path: "user")
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"), defaultHome: home.appending(path: ".codex"),
            sharedRoot: home.appending(path: ".codex"), orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let sessions = try XCTUnwrap(PiTokenIngest.sessionDirectories(paths: paths).first)
        let file = sessions.appending(path: "trace.jsonl")
        let log = header("actual", project: "original") + message("unique", model: "first", input: 3)
        try write(log, to: file)
        var usage = PiUsage.map(PiUsage.entries(in: Data(log.utf8), file: file), now: now)
        usage.fetchedAt = now
        let result = usage
        let spec = ProviderSpec(id: "pi", name: "Pi fixture", fields: [.apiKey("TEST_KEY")], usage: { _ in result })
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, providerSpecs: [spec])
        let account = try await manager.addProviderAccount(providerID: spec.id, fields: ["apiKey": "fixture"])
        try FileManager.default.removeItem(at: file)
        _ = try await manager.readProviderUsage(accountID: account.id)
        let store = try await manager.usageHistoryCache()
        let history = UsageHistory(sources: .init(ledger: store, piSessions: [sessions]))
        let missing = await history.snapshot(now: now)
        XCTAssertEqual(missing.summary(period: .week, grouping: .model).totals.tokens, 6)
        XCTAssertEqual(Set(missing.points.compactMap(\.accountID)), ["shared:pi"])

        try write(log, to: file)
        let restored = await history.snapshot(now: now)
        XCTAssertEqual(restored.summary(period: .week, grouping: .model).totals.tokens, 6)
        XCTAssertEqual(restored.summary(period: .week, grouping: .model).totals.counts,
                       .init(input: 3, output: 2, cacheRead: 0, cacheWrite: 1, total: 6))
    }
}
