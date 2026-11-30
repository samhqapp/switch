import Foundation
import XCTest
import AIManagerCore

final class ClaudeAggregateParityTests: XCTestCase {
    private let model = "claude-sonnet-4-5"
    private let day = "2026-03-10"
    private let now = Date(timeIntervalSince1970: 1_773_144_000) // 12:00 UTC

    func testCopiedStreamWinnerMovesOnRewriteAndStaysCorrectAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ClaudeAggregateParity-\(UUID())")
        let projects = root.appending(path: "projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = projects.appending(path: "parent.jsonl")
        let replay = projects.appending(path: "replay.jsonl")
        let longContext = entry("long", minute: "05", input: 150_000, output: 1_000, read: 60_000,
                                cache: #""cache_creation":{"ephemeral_5m_input_tokens":250,"ephemeral_1h_input_tokens":750}"#)
        let carriedCost = entry("carried", minute: "10", input: 700, output: 25, read: 50,
                                cache: #""cache_creation_input_tokens":10"#, metadata: #""costUSD":0.42,"#)
        try write([
            entry("stream", input: 1_200, output: 10, read: 300),
            entry("stream", input: 1_200, output: 50, read: 300),
            longContext, carriedCost,
        ], to: parent, modified: now)
        try write([
            entry("stream", root: "replay", request: "copied-request", input: 1_300, output: 75, read: 325,
                  cache: #""cache_creation_input_tokens":25"#, metadata: #""isSidechain":true,"#),
            longContext, carriedCost,
        ], to: replay, modified: now)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let cache = ClaudeCostScanner.cacheURL(in: root)
        let rates = [model: ModelRate(input: 3, output: 10, cacheWrite: 4, cacheRead: 1,
                                     inputAbove200k: 6, outputAbove200k: 20,
                                     cacheWriteAbove200k: 8, cacheReadAbove200k: 2)]
        func scanner() -> ClaudeCostScanner {
            ClaudeCostScanner(roots: [projects], cacheURL: cache, pricing: { rates }, calendar: calendar)
        }

        let running = scanner()
        // The larger sidechain replay loses to the complete parent stream. Tier pricing is per request.
        try await assertUsage(running, owner: "parent", tokens: [151_900, 1_075, 60_350, 1_030],
                              cost: 0.00448 + 1.051 + 0.42)

        try write(["{}"], to: parent, modified: now.addingTimeInterval(1))
        for scan in [running, scanner()] {
            try await assertUsage(scan, owner: "replay", tokens: [152_000, 1_100, 60_375, 1_035],
                                  cost: 0.005075 + 1.051 + 0.42)
        }

        try FileManager.default.removeItem(at: replay)
        let restarted = scanner()
        let daily = try await restarted.daily(now: now)
        let history = await restarted.historyWithSlots(now: now, account: account)
        let sessions = await restarted.daySessions(day: day, account: account)
        XCTAssertTrue(daily.isEmpty)
        XCTAssertTrue(history.days.isEmpty)
        XCTAssertTrue(history.slots.isEmpty)
        XCTAssertTrue(sessions.isEmpty)
    }

    private func assertUsage(_ scan: ClaudeCostScanner, owner: String, tokens: [Int], cost: Double) async throws {
        let days = try await scan.daily(now: now)
        XCTAssertEqual(days.map(\.date), [day])
        let daily = try XCTUnwrap(days.first)
        XCTAssertEqual([daily.inputTokens, daily.outputTokens, daily.cacheReadTokens, daily.cacheWriteTokens], tokens)
        XCTAssertEqual(try XCTUnwrap(daily.costUSD), cost, accuracy: 1e-9)
        XCTAssertTrue(daily.unpricedModels.isEmpty)

        let history = await scan.historyWithSlots(now: now, account: account)
        let quarter = Int(now.addingTimeInterval(-2 * 3_600).timeIntervalSince1970 / 900)
        XCTAssertEqual(history.days.map(\.day), [day])
        XCTAssertEqual(history.slots.map(\.day), [String(quarter)])
        let total = Int64(tokens.reduce(0, +))
        for row in history.days + history.slots {
            XCTAssertEqual(row.accountID, owner)
            XCTAssertEqual(row.project, "/work/\(owner)")
            XCTAssertEqual(row.model, model)
            XCTAssertEqual(row.tokens, total)
            XCTAssertEqual(try XCTUnwrap(row.costUSD), cost, accuracy: 1e-9)
        }

        let sessions = await scan.daySessions(day: day, account: account)
        XCTAssertEqual(sessions.map(\.sessionID), ["session"])
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.accountID, owner)
        XCTAssertEqual(session.project, "/work/\(owner)")
        XCTAssertEqual(session.model, model)
        XCTAssertEqual(session.tokens, total)
        XCTAssertEqual(try XCTUnwrap(session.costUSD), cost, accuracy: 1e-9)
    }

    private func account(_ path: String) -> String? {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    private func entry(_ id: String, root: String = "parent", request: String? = nil, minute: String = "00",
                       input: Int, output: Int, read: Int, cache: String = #""cache_creation_input_tokens":20"#,
                       metadata: String = "") -> String {
        #"{"timestamp":"\#(day)T10:\#(minute):00Z","sessionId":"session","cwd":"/work/\#(root)","requestId":"\#(request ?? id)",\#(metadata)"message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":\#(read),\#(cache)}}}"#
    }

    private func write(_ entries: [String], to url: URL, modified: Date) throws {
        try Data((entries.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
}
