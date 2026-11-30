import Foundation
import XCTest
@testable import AIManagerCore

final class NativeTokenIngestTests: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_773_144_000)
    private let day = "2026-03-10"
    private let account = "00000000-0000-0000-0000-000000000001"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "native-usage-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "cache/account.sqlite"),
                  activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
    }

    private func write(_ text: String, _ url: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified ?? now], ofItemAtPath: url.path)
    }

    private func append(_ text: String, _ url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(text.utf8))
    }

    private func claude(_ id: String, model: String, input: Int, explicit: Bool = false) -> String {
        let cache = explicit ? #","cache_read_input_tokens":0,"cache_creation_input_tokens":0"# : ""
        return #"{"timestamp":"2026-03-10T10:02:00Z","sessionId":"s","cwd":"/work","requestId":"r-\#(id)","message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":\#(input),"output_tokens":0\#(cache)}}}"# + "\n"
    }

    func testDeletedClaudeWinnerTransfersOnlySharedResponsesAndRestoredCopyCountsOnce() async throws {
        let profile = root.appending(path: "profile"), shared = root.appending(path: "shared")
        let first = profile.appending(path: "projects/a.jsonl"), copy = shared.appending(path: "b.jsonl")
        try write(claude("a", model: "older", input: 40) + claude("both", model: "both", input: 100, explicit: true), first)
        let replay = claude("b", model: "newer", input: 20, explicit: true) + claude("both", model: "both", input: 90, explicit: true)
        try write(replay, copy)
        func ingest() async throws -> [UsageHistoryPoint] {
            let store = try ledger()
            let scan = ClaudeCostScanner(roots: [profile, shared], cacheURL: ClaudeCostScanner.cacheURL(in: root), pricing: { [:] })
            let sources = UsageHistorySources(claude: scan, claudeHomes: [account: profile], accounts: ["claude-code": [account]])
            try await UsageHistory.ingestNative(sources, into: store, now: now)
            return try await store.historyRows(from: day, through: day).map(\.point)
        }
        let original = try await ingest()
        XCTAssertEqual(original.reduce(0) { $0 + $1.tokens }, 160)
        XCTAssertEqual(original.first { $0.model == "both" }?.accountID, "shared:claude-code")
        XCTAssertNil(original.first { $0.model == "older" }?.counts?.cacheRead)
        XCTAssertEqual(original.first { $0.model == "newer" }?.counts?.cacheWrite, 0)
        try FileManager.default.removeItem(at: first)
        let transferred = try await ingest()
        XCTAssertEqual(transferred.reduce(0) { $0 + $1.tokens }, 150)
        XCTAssertEqual(transferred.first { $0.model == "both" }?.accountID, "shared:claude-code")
        XCTAssertEqual(transferred.first { $0.model == "older" }?.accountID, account)
        try FileManager.default.removeItem(at: copy)
        _ = try await ingest()
        try write(replay, shared.appending(path: "restored/b.jsonl"))
        let restored = try await ingest()
        XCTAssertEqual(restored.reduce(0) { $0 + $1.tokens }, 150)
        let retry = try await ingest()
        XCTAssertEqual(retry.reduce(0) { $0 + $1.tokens }, 150)
    }

    func testDroidReplacementMovesSessionDayAndDistinguishesMissingFromZero() async throws {
        let root = self.root.appending(path: "droid"), file = root.appending(path: "-work/id.settings.json")
        let source = UsageHistorySources(droidSessions: root, accounts: ["droid": [account]])
        let old = now.addingTimeInterval(-86_400)
        try write(#"{"model":"one","tokenUsage":{"inputTokens":10,"outputTokens":2,"cacheReadTokens":0}}"#, file, modified: old)
        let first = try ledger()
        try await UsageHistory.ingestNative(source, into: first, now: now)
        let earlier = try await first.historyRows(from: "2026-03-09", through: day)
        XCTAssertEqual(earlier.map(\.point.counts), [.init(input: 10, output: 2, cacheRead: 0, total: 12)])
        try write(#"{"model":"two","tokenUsage":{"inputTokens":12,"outputTokens":5,"cacheReadTokens":4,"cacheCreationTokens":1}}"#, file)
        let next = try ledger()
        try await UsageHistory.ingestNative(source, into: next, now: now)
        try await UsageHistory.ingestNative(source, into: next, now: now)
        let rows = try await next.historyRows(from: "2026-03-09", through: day)
        XCTAssertEqual(rows.map(\.point.day), [day])
        XCTAssertEqual(rows.map(\.point.counts), [.init(input: 12, output: 5, cacheRead: 4, cacheWrite: 1, total: 22)])
        XCTAssertEqual(rows.map(\.point.accountID), ["shared:droid"])
        XCTAssertEqual(rows.map(\.session), ["id"])
    }

    func testDeletedClaudeLogAndRewrittenPeerRetainOnlyUnobservedResponses() async throws {
        let logs = root.appending(path: "logs"), a = logs.appending(path: "a.jsonl"), b = logs.appending(path: "b.jsonl")
        func ingest() async throws -> [UsageHistoryPoint] {
            let store = try ledger()
            let scan = ClaudeCostScanner(roots: [logs], cacheURL: ClaudeCostScanner.cacheURL(in: root), pricing: { [:] })
            try await UsageHistory.ingestNative(.init(claude: scan), into: store, now: now)
            return try await store.historyRows(from: day, through: day).map(\.point)
        }
        try write(claude("lost", model: "same", input: 100) + claude("survives", model: "same", input: 100) +
            claude("also-lost", model: "different", input: 70), a)
        try write(claude("lost", model: "same", input: 90) + claude("survives", model: "same", input: 90) +
            claude("also-lost", model: "different", input: 60), b)
        let original = try await ingest()
        XCTAssertEqual(original.reduce(0) { $0 + $1.tokens }, 270)
        try FileManager.default.removeItem(at: a)
        try write(claude("survives", model: "same", input: 95) + claude("new", model: "new", input: 20), b)
        for _ in 0..<2 {
            let result = try await ingest()
            let models = Dictionary(grouping: result, by: \.model).mapValues { $0.reduce(0) { $0 + $1.tokens } }
            XCTAssertEqual(models, ["same": 195, "different": 70, "new": 20])
        }
    }

    func testGrokRestartAndPartialAppendKeepTurnDedupAndReportedSplits() async throws {
        let root = self.root.appending(path: "grok")
        let a = root.appending(path: "project/a/updates.jsonl"), b = root.appending(path: "project/b/updates.jsonl")
        let stamp = Int(now.timeIntervalSince1970 * 1000)
        func event(_ id: String, _ model: String, _ counts: String, time: Int) -> String {
            #"{"params":{"_meta":{"agentTimestampMs":\#(time),"eventId":"\#(id)"},"update":{"sessionUpdate":"turn_completed","usage":{"modelUsage":{"\#(model)":{\#(counts)}}}}}}"# + "\n"
        }
        let first = event("e", "g1", #""inputTokens":100,"outputTokens":10,"cachedReadTokens":20,"cacheCreationTokens":5"#, time: stamp)
        let next = event("f", "g2", #""inputTokens":50,"outputTokens":2"#, time: stamp)
        try write(first, a)
        try write(first, b)
        let sources = UsageHistorySources(grokSessions: root, accounts: ["grok-build": [account]])
        let store = try ledger()
        try await UsageHistory.ingestNative(sources, into: store, now: now)
        try append(event("e", "g1", #""inputTokens":999,"outputTokens":99"#, time: stamp-86_400_000) + String(next.dropLast(3)), a)
        let restarted = try ledger()
        try await UsageHistory.ingestNative(sources, into: restarted, now: now)
        let midway = try await restarted.historyRows(from: "2026-03-09", through: day)
        XCTAssertEqual(midway.map(\.point.counts), [.init(input: 75, output: 10, cacheRead: 20, cacheWrite: 5, total: 110)])
        let cursor = try await restarted.tokenCursor(provider: "grok-build", source: "native:file:" + a.resolvingSymlinksInPath().path)
        XCTAssertLessThan(try XCTUnwrap(cursor?.offset), try XCTUnwrap(cursor?.size))
        try append(String(next.suffix(3)), a)
        try await UsageHistory.ingestNative(sources, into: restarted, now: now)
        let finished = try await restarted.historyRows(from: "2026-03-09", through: day)
        XCTAssertEqual(finished.reduce(0) { $0 + $1.point.tokens }, 162)
        XCTAssertEqual(finished.first { $0.point.model == "g2" }?.point.counts, .init(output: 2, total: 52))
        XCTAssertEqual(Set(finished.compactMap(\.point.accountID)), ["shared:grok-build"])
    }
}
