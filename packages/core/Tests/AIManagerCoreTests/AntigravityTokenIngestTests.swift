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
                       TokenUsageCounts(input: 2_057, output: 844, cacheRead: 14_160, cacheWrite: 0, total: 17_061))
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

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
}
