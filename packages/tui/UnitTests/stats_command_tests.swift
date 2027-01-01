import XCTest
import AIManagerCore
@testable import AIManagerTUI

final class StatsCommandTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "stats_\(UUID())")
    private let midnight = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func command(_ args: [String]) throws -> StatsCommand {
        try StatsCommand(CommandLineInput(["stats"] + args, environment: ["AI_MANAGER_ROOT": root.path]))
    }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try .init(databaseURL: root.appending(path: "cache/account.sqlite"),
                  activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
    }

    func testAllIncludesOlderYearsWithoutScanning() async throws {
        let cache = try ledger()
        let result = try await command(["--json", "--period", "all", "--indexed"])
            .report(ledger: cache, now: { self.midnight }) { XCTFail("Unexpected scan") }
        XCTAssertEqual(result.coverage.from, "1970-01-01")
        XCTAssertEqual(result.coverage.through, "2025-01-01")
        XCTAssertEqual(result.period, .all)
    }

    func testInvalidOptions() {
        XCTAssertThrowsError(try command([]))
        for args in [["--indexed", "--live"], ["--live", "--max-age", "1"], ["--indexed", "--max-age", "1"],
                     ["--max-age", "-1"], ["--max-age", "nan"], ["--period", "day"], ["--provider"],
                     ["--provider", "--live"], ["--live", "--live"], ["--", "extra"], ["--chats"]] {
            XCTAssertThrowsError(try command(["--json"] + args), "\(args)")
        }
    }

    func testIndexedNeverScansAndReportsMissingOrStale() async throws {
        let cache = try ledger()
        let query = try command(["--json", "--indexed"])
        let empty = try await query.report(ledger: cache, now: { midnight }) { XCTFail("Unexpected refresh") }
        XCTAssertTrue(empty.missing && empty.stale && empty.records.isEmpty)
        XCTAssertEqual(empty.period, .week)
        XCTAssertEqual(empty.coverage.from, "2024-12-26")
        XCTAssertEqual(empty.coverage.through, "2025-01-01")
        XCTAssertEqual(try empty.json(),
            #"{"coverage":{"from":"2024-12-26","through":"2025-01-01","timeZone":"UTC"},"missing":true,"period":"week","records":[],"stale":true}"#)
        try await cache.markUsageScanCompleted(at: midnight.addingTimeInterval(-301))
        let old = try await query.report(ledger: cache, now: { midnight }) { XCTFail("Unexpected refresh") }
        XCTAssertTrue(old.stale)
        XCTAssertFalse(old.missing)
    }

    func testDefaultAndCustomAgeAndLive() async throws {
        let cache = try ledger()
        let query = try command(["--json"])
        var scans = 0
        let initial = try await query.report(ledger: cache, now: { midnight }) { scans += 1 }
        XCTAssertFalse(initial.stale || initial.missing)
        XCTAssertEqual(scans, 1)
        let later = midnight.addingTimeInterval(299)
        _ = try await query.report(ledger: cache, now: { later }) { XCTFail("Fresh index scanned") }
        _ = try await command(["--json", "--max-age", "120"]).report(ledger: cache, now: { later }) { scans += 1 }
        _ = try await command(["--json", "--live"]).report(ledger: cache, now: { later }) { scans += 1 }
        _ = try await query.report(ledger: cache, now: { later.addingTimeInterval(301) }) { scans += 1 }
        XCTAssertEqual(scans, 4)
    }

    func testFailurePreservesPreviousCompletion() async throws {
        enum Failure: Error { case ingest }
        let cache = try ledger()
        try await cache.markUsageScanCompleted(at: midnight)
        do {
            _ = try await command(["--json", "--live"]).report(ledger: cache) { throw Failure.ingest }
            XCTFail("Scan failure was swallowed")
        } catch Failure.ingest {}
        let saved = try await cache.usageScanCompletedAt()
        XCTAssertEqual(saved, midnight)
    }

    func testNativeRefreshAndIndexedProviderFilter() async throws {
        let folder = root.appending(path: "grok-home/sessions/%2Fsynthetic/session")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let line = """
        {"params":{"update":{"sessionUpdate":"turn_completed","usage":{"modelUsage":{"grok-4":{"inputTokens":300,"outputTokens":100}}}},"_meta":{"agentTimestampMs":\(stamp),"eventId":"stats-test"}},"text":"private-chat-fixture"}
        """
        try Data((line + "\n").utf8).write(to: folder.appending(path: "updates.jsonl"))
        let result = try await command(["--json", "--live", "--provider", "grok-build"]).report()
        XCTAssertFalse(result.records.isEmpty)
        XCTAssertFalse(try result.json().contains("private-chat-fixture"))
        let filtered = try await command(["--json", "--indexed", "--provider", "codex", "--period", "today"]).report()
        XCTAssertTrue(filtered.records.isEmpty)
        XCTAssertFalse(filtered.missing)
        XCTAssertEqual(filtered.coverage.from, filtered.coverage.through)
    }
}
