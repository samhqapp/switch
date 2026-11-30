import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

/// Fixtures copy the shape of `agy`'s `~/.gemini/antigravity-cli/conversations/<id>.db`: a `steps` table whose
/// `metadata` protobuf holds the call time (field 1) and token counts (field 9), and `gen_metadata` naming the model.
final class AntigravityTokenIngestTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "AntigravityTokenIngestTests-\(UUID())")
    private let now = Date(timeIntervalSince1970: 1_773_144_000) // 2026-03-10T12:00:00Z

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "support/cache/account.sqlite"),
                  activityDatabaseURL: root.appending(path: "support/activity/daily.sqlite"))
    }

    private var folder: URL { AntigravityTokenIngest.conversationsFolder(home: root.appending(path: "home")) }

    // MARK: Protobuf fixture helpers

    private func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        while value >= 0x80 { out.append(UInt8(value & 0x7f) | 0x80); value >>= 7 }
        return out + [UInt8(value)]
    }
    private func number(_ field: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(field << 3)) + varint(value) }
    private func bytes(_ field: Int, _ value: [UInt8]) -> [UInt8] {
        varint(UInt64(field << 3 | 2)) + varint(UInt64(value.count)) + value
    }

    private func stepMetadata(at seconds: Int, id: String, input: UInt64, output: UInt64, cacheRead: UInt64) -> Data {
        let time = number(1, UInt64(seconds)) + number(2, 500_000_000)
        let usage = number(1, 1532) + number(2, input) + number(3, output) + number(5, cacheRead) + number(6, 24)
            + bytes(7, Array(id.utf8)) + number(9, output / 2) + number(10, output - output / 2)
        return Data(bytes(1, time) + number(3, 2) + bytes(9, usage) + number(11, 1532))
    }

    private func genMetadata() -> Data {
        Data(bytes(1, number(3, 1532) + bytes(19, Array("gemini-4-neon".utf8)) + bytes(21, Array("Gemini 4 Neon (High)".utf8))))
    }

    private func exec(_ db: OpaquePointer?, _ sql: String, _ blob: Data? = nil) throws {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        if let blob { _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(blob.count), nil) } }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    private func conversation(_ name: String, steps: [(idx: Int, type: Int, metadata: Data?)]) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name + ".db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try exec(db, "CREATE TABLE IF NOT EXISTS steps (idx integer PRIMARY KEY, step_type integer, metadata blob)")
        try exec(db, "CREATE TABLE IF NOT EXISTS gen_metadata (idx integer PRIMARY KEY, data blob, size integer)")
        try exec(db, "INSERT OR REPLACE INTO gen_metadata (idx, data, size) VALUES (0, ?, 0)", genMetadata())
        for step in steps {
            if let metadata = step.metadata {
                try exec(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (\(step.idx), \(step.type), ?)", metadata)
            } else {
                try exec(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (\(step.idx), \(step.type), NULL)")
            }
        }
        return url
    }

    // MARK: Tests

    func testReadsEachModelCallWithItsTimeModelAndTokenSplit() throws {
        let url = try conversation("c1", steps: [
            (0, 14, nil),
            (1, 15, stepMetadata(at: 1_773_136_800, id: "r1", input: 2_057, output: 844, cacheRead: 14_160)),
            (2, 101, Data(number(3, 2))),
        ])
        let calls = try AntigravityTokenIngest.calls(in: url)
        XCTAssertEqual(calls.count, 1, "a step without field 9 is not a model call")
        XCTAssertEqual(calls.first?.id, "r1")
        XCTAssertEqual(calls.first?.model, "gemini-4-neon")
        XCTAssertEqual(calls.first?.date, Date(timeIntervalSince1970: 1_773_136_800.5))
        XCTAssertEqual(calls.first?.counts,
                       TokenUsageCounts(input: 2_057, output: 844, cacheRead: 14_160, cacheWrite: 0, total: 17_061),
                       "field 3 already holds reasoning (9) plus text (10), so neither is added again")
    }

    func testOverviewShowsAntigravityAsASharedGroupAndRescansOnlyChangedConversations() async throws {
        let url = try conversation("c1", steps: [
            (1, 15, stepMetadata(at: 1_773_136_800, id: "r1", input: 100, output: 20, cacheRead: 1_000)), // 2026-03-10
            (2, 15, stepMetadata(at: 1_773_050_400, id: "r2", input: 10, output: 2, cacheRead: 0)), // 2026-03-09
        ])
        let store = try ledger()
        let history = UsageHistory(sources: .init(ledger: store, antigravityConversations: folder))
        let first = await history.snapshot(now: now)
        XCTAssertTrue(first.unavailableSources.isEmpty)
        let week = first.summary(period: .week, grouping: .account)
        XCTAssertEqual(week.groups.map(\.key), ["shared:antigravity-cli"])
        XCTAssertEqual(week.groups.first?.services, ["antigravity-cli"])
        XCTAssertEqual(week.totals.tokens, 1_132)
        XCTAssertEqual(week.groups.first?.counts, TokenUsageCounts(input: 110, output: 22, cacheRead: 1_000, cacheWrite: 0, total: 1_132))
        XCTAssertEqual(week.totals.activeAccounts, 1, "a shared tool with usage is one active account")
        XCTAssertEqual(first.summary(period: .week, grouping: .model).groups.map(\.key), ["gemini-4-neon"])

        let source = "native:file:" + url.resolvingSymlinksInPath().path
        let cursor = try await store.tokenCursor(provider: "antigravity-cli", source: source)
        try await UsageHistory.ingestNative(.init(ledger: store, antigravityConversations: folder), into: store, now: now)
        let unchanged = try await store.tokenCursor(provider: "antigravity-cli", source: source)
        XCTAssertEqual(unchanged, cursor, "an unchanged conversation is not read again")

        _ = try conversation("c1", steps: [(3, 15, stepMetadata(at: 1_773_140_000, id: "r3", input: 5, output: 5, cacheRead: 0))])
        let second = await history.snapshot(now: now)
        XCTAssertEqual(second.summary(period: .week, grouping: .account).totals.tokens, 1_142, "a new call adds, nothing doubles")
        let today = second.summary(period: .today, grouping: .account, now: now, calendar: utc)
        XCTAssertEqual(today.totals.tokens, 1_130, "today's hours come from the call times")
    }

    /// One `agy` process log, shaped like `antigravity-cli/log/cli-<time>.log`, created at `created`.
    private func log(_ name: String, created: Date, lines: [String]) throws {
        let logs = folder.deletingLastPathComponent().appending(path: "log")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let url = logs.appending(path: name)
        try lines.map { "I0310 10:00:00.000000      42 server.go:1] " + $0 }.joined(separator: "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
    }

    private let c1 = "11111111-1111-4111-8111-111111111111", c2 = "22222222-2222-4222-8222-222222222222"
    private let owner = "aaaaaaaa-0000-4000-8000-000000000001", other = "aaaaaaaa-0000-4000-8000-000000000002"
    private let c3 = "33333333-3333-4333-8333-333333333333", c4 = "44444444-4444-4444-8444-444444444444"

    func testEachConversationGoesToTheAccountItsProcessLogNames() async throws {
        _ = try conversation(c1, steps: [(1, 15, stepMetadata(at: 1_773_136_800, id: "a", input: 100, output: 10, cacheRead: 0))])
        _ = try conversation(c2, steps: [(1, 15, stepMetadata(at: 1_773_136_900, id: "b", input: 200, output: 20, cacheRead: 0))])
        _ = try conversation(c3, steps: [(1, 15, stepMetadata(at: 1_773_137_000, id: "c", input: 300, output: 30, cacheRead: 0))])
        _ = try conversation(c4, steps: [(1, 15, stepMetadata(at: 1_773_050_400, id: "d", input: 400, output: 40, cacheRead: 0))])
        let start = Date(timeIntervalSince1970: 1_773_130_000) // after c4's call, before the others
        try log("cli-a.log", created: start, lines: [
            "applyAuthResult: email=Owner@Example.com, authMethod=consumer, quotaProject=",
            "Created conversation \(c1) (backend=BACKEND_TYPE_UNSPECIFIED)",
            "Starting conversation update stream for \(c2)",
        ])
        try log("cli-b.log", created: start.addingTimeInterval(60), lines: [
            "applyAuthResult: email=other@example.com, authMethod=consumer, quotaProject=",
            "Sending user message to conversation \(c2) (items=1, media=0)",
        ])
        let store = try ledger()
        var sources = UsageHistorySources(ledger: store, antigravityConversations: folder)
        sources.antigravityAccounts = ["owner@example.com": owner, "other@example.com": other]
        let week = await UsageHistory(sources: sources).snapshot(now: now).summary(period: .week, grouping: .account)
        let tokens = Dictionary(uniqueKeysWithValues: week.groups.map { ($0.key, $0.counts?.total ?? -1) })
        XCTAssertEqual(tokens, [
            owner: 110, // c1 is created in the owner's process
            // c2: a log that sends a message beats one that only watches it. c3: no log names it, so the
            // account of the newest process started before its first call.
            other: 220 + 330,
            "shared:antigravity-cli": 440, // c4 ran before any log, so no evidence
        ])
    }

    func testAnEmailWithNoSwitchAccountStaysShared() async throws {
        _ = try conversation(c1, steps: [(1, 15, stepMetadata(at: 1_773_136_800, id: "a", input: 100, output: 10, cacheRead: 0))])
        try log("cli-a.log", created: Date(timeIntervalSince1970: 1_773_130_000),
                lines: ["applyAuthResult: email=stranger@example.com", "Created conversation \(c1)"])
        let store = try ledger()
        var sources = UsageHistorySources(ledger: store, antigravityConversations: folder)
        sources.antigravityAccounts = ["owner@example.com": owner]
        let week = await UsageHistory(sources: sources).snapshot(now: now).summary(period: .week, grouping: .account)
        XCTAssertEqual(week.groups.map(\.key), ["shared:antigravity-cli"])
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
}
