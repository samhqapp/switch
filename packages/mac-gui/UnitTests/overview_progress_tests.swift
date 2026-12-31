import XCTest
import AIManagerCore
@testable import AIManagerMacGUI

final class OverviewProgressTests: XCTestCase {
    func testReopenReadsOnlyPrivateCurrentCompactSnapshots() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "overview_v1.json")
        let day = "2026-12-31"
        let history = UsageHistorySnapshot(points: [
            .init(day: day, service: "codex", accountID: "test", tokens: 456)
        ], today: day)
        XCTAssertNil(OverviewDiskCache.save(history, to: url))
        let compact = history.forOverview()
        let write = try XCTUnwrap(OverviewDiskCache.save(compact, to: url))
        XCTAssertEqual(write.wait(timeout: .now() + 5), .success)
        let loaded = try XCTUnwrap(OverviewDiskCache.load(url, today: day))
        XCTAssertEqual(loaded.summary(period: .month, grouping: .account).totals.tokens, 456)
        XCTAssertNil(OverviewDiskCache.load(url, today: "2027-01-01"))
        var failed = compact
        failed.unavailableSources = ["ledger"]
        XCTAssertNil(OverviewDiskCache.save(failed, to: url))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertNil(OverviewDiskCache.load(url, today: day))
        try PrivateFiles.write(Data("broken".utf8), to: url)
        XCTAssertNil(OverviewDiskCache.load(url, today: day))
    }

    private func phase(_ hasData: Bool?, revealed: Bool = true, reading: Bool = false, slow: Bool = false,
                       failed: Bool = false) -> OverviewPhase {
        .resolve(hasData: hasData, revealed: revealed, reading: reading, slow: slow, failed: failed,
                 waiting: "waiting", empty: "empty")
    }

    func testSavedChartsStayWhileARefreshRuns() {
        for slow in [false, true] {
            XCTAssertEqual(phase(true, reading: true, slow: slow), .chart)
        }
        XCTAssertEqual(phase(true, failed: true), .chart)
    }

    func testALongReadTurnsSkeletonsIntoWords() {
        XCTAssertEqual(phase(nil, reading: true), .skeleton)
        XCTAssertEqual(phase(nil, reading: true, slow: true), .note("waiting"))
    }

    func testNothingFoundMidReadIsNotReportedAsNoUsage() {
        XCTAssertEqual(phase(false, reading: true), .skeleton)
        XCTAssertEqual(phase(false, reading: true, slow: true), .note("waiting"))
        XCTAssertEqual(phase(false), .note("empty"))
    }

    func testAFailedReadSaysSo() {
        for hasData in [nil, false] as [Bool?] {
            XCTAssertEqual(phase(hasData, failed: true), .note("Usage history couldn't be read."))
        }
    }

    func testChartsWaitForTheirTurnOnTheFirstReveal() {
        XCTAssertEqual(phase(true, revealed: false), .skeleton)
        XCTAssertLessThan(OverviewPhase.step * OverviewPhase.chartCount, .milliseconds(400))
    }
}
