import Foundation
import XCTest
@testable import AIManagerCore

/// A quota refresh of Grok or Pi reads only the bytes appended since the last refresh.
final class LocalSpendIncrementalTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "LocalSpendIncremental-\(UUID())")
    private let now = Date()

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "db/account.sqlite"), activityDatabaseURL: root.appending(path: "db/daily.sqlite"))
    }

    private func append(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: url.path) else { return try Data(text.utf8).write(to: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(text.utf8))
    }

    private func size(_ url: URL) throws -> Int64 {
        // URL resource values are cached per URL object, so ask the file system each time.
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64)
    }

    func testGrokRefreshReadsOnlyAppendedTurns() async throws {
        let sessions = root.appending(path: "grok/sessions")
        let log = sessions.appending(path: "project/one/updates.jsonl")
        let stamp = Int(now.timeIntervalSince1970 * 1000)
        func turn(_ id: String, input: Int, ticks: Int) -> String {
            #"{"params":{"_meta":{"eventId":"\#(id)","agentTimestampMs":\#(stamp)},"update":{"sessionUpdate":"turn_completed","usage":{"modelUsage":{"g":{"inputTokens":\#(input),"outputTokens":1,"costUsdTicks":\#(ticks)}}}}}}"# + "\n"
        }
        let store = try ledger()
        let source = "native:file:" + log.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: "updates.jsonl").path
        try append(turn("a", input: 9, ticks: 10_000_000_000), to: log)
        let first = await GrokBuildUsage.localSpend(sessions: sessions, ledger: store, now: now)
        XCTAssertEqual(first?.chart?.total ?? 0, 1, accuracy: 1e-9)
        let read = try await store.tokenCursor(provider: "grok-build", source: source)
        XCTAssertEqual(read?.offset, try size(log))

        try append(turn("b", input: 19, ticks: 20_000_000_000), to: log)
        let second = await GrokBuildUsage.localSpend(sessions: sessions, ledger: store, now: now)
        XCTAssertEqual(second?.chart?.total ?? 0, 3, accuracy: 1e-9)
        XCTAssertEqual(second?.section?.rows.last?.value, "$3.00 \u{00B7} 30 tokens")
        let moved = try await store.tokenCursor(provider: "grok-build", source: source)
        XCTAssertEqual(moved?.offset, try size(log))

        // An unchanged log leaves the cursor and the totals as they were.
        let third = await GrokBuildUsage.localSpend(sessions: sessions, ledger: store, now: now)
        XCTAssertEqual(third?.chart?.total ?? 0, 3, accuracy: 1e-9)
        let still = try await store.tokenCursor(provider: "grok-build", source: source)
        XCTAssertEqual(still, moved)
    }

    func testPiRefreshReadsOnlyAppendedMessages() async throws {
        let sessions = root.appending(path: "pi/sessions")
        let log = sessions.appending(path: "--work--/trace.jsonl")
        let stamp = ISO8601DateFormatter().string(from: now)
        func message(_ id: String, input: Int) -> String {
            #"{"type":"message","id":"\#(id)","timestamp":"\#(stamp)","message":{"role":"assistant","model":"m","usage":{"input":\#(input),"output":1,"totalTokens":\#(input + 1)}}}"# + "\n"
        }
        let store = try ledger()
        try append(#"{"type":"session","id":"s","cwd":"/work/app"}"# + "\n" + message("a", input: 4), to: log)
        let first = try await PiUsage.scan(now: now, directories: [sessions], ledger: store)
        XCTAssertEqual(first.sections[1].rows.first { $0.label == "Tokens" }?.value, "5")
        let cursors = try await store.tokenCursors(provider: "pi")
        XCTAssertEqual(cursors.values.map(\.offset), [try size(log)])

        try append(message("b", input: 9), to: log)
        let second = try await PiUsage.scan(now: now, directories: [sessions], ledger: store)
        XCTAssertEqual(second.sections[1].rows.first { $0.label == "Messages" }?.value, "2")
        XCTAssertEqual(second.sections[1].rows.first { $0.label == "Tokens" }?.value, "15")
        XCTAssertEqual(second.sections[2].rows.map(\.label), ["app"])
        let moved = try await store.tokenCursors(provider: "pi")
        XCTAssertEqual(moved.values.map(\.offset), [try size(log)])

        let third = try await PiUsage.scan(now: now, directories: [sessions], ledger: store)
        XCTAssertEqual(third.sections[1].rows.first { $0.label == "Tokens" }?.value, "15")
        let still = try await store.tokenCursors(provider: "pi")
        XCTAssertEqual(still, moved)
    }
}
