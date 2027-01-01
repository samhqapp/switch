import XCTest
import AIManagerCore
@testable import AIManagerMacGUI

final class OverviewProgressTests: XCTestCase {
    func testResetAxisPreservesTodaysDetailAcrossLongWindows() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func hours(_ n: Double) -> Date { now.addingTimeInterval(n * 3600) }
        for end in [hours(1), hours(48), hours(24 * 30)] {
            let axis = OverviewResetAxis(now: now, end: end)
            XCTAssertEqual(axis.position(hours(-1), now: now), 0)
            XCTAssertEqual(axis.position(hours(12), now: now), 0.25)
            XCTAssertEqual(axis.position(hours(24), now: now), 0.5)
            XCTAssertEqual(axis.position(hours(Double(axis.days + 1) * 12), now: now), 0.75)
            XCTAssertEqual(axis.position(hours(Double(axis.days) * 24), now: now), 1)
            XCTAssertGreaterThanOrEqual(hours(Double(axis.days) * 24), end)
            XCTAssertEqual(axis.labels.count, 5)
        }
    }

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

    private func partial(_ tokens: Int64, unavailable: [String] = []) -> UsageHistorySnapshot {
        .init(points: tokens == 0 ? [] : [.init(day: "2026-12-31", service: "codex", accountID: "test", tokens: tokens)],
              today: "2026-12-31", unavailableSources: unavailable)
    }

    /// A read that stays open until the test answers it.
    @MainActor private final class SlowRead {
        var started = 0
        private var waiting: CheckedContinuation<UsageHistorySnapshot?, Never>?
        func read() async -> UsageHistorySnapshot? {
            started += 1
            return await withCheckedContinuation { waiting = $0 }
        }
        func answer(_ snapshot: UsageHistorySnapshot?, file: StaticString = #filePath, line: UInt = #line) async {
            for _ in 0..<5_000 where waiting == nil { try? await Task.sleep(for: .milliseconds(1)) }
            guard let read = waiting else { return XCTFail("no read is waiting", file: file, line: line) }
            waiting = nil
            read.resume(returning: snapshot)
        }
    }

    @MainActor func testScanNoticesShareOneReadAtATime() async {
        let slow = SlowRead()
        var shown = 0
        let reads = ScanReads(pause: .zero, read: { await slow.read() }) { _ in shown += 1 }
        reads.notice()
        for _ in 0..<1_000 where slow.started == 0 { await Task.yield() }
        for _ in 0..<5 { reads.notice() }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(slow.started, 1, "notices during a read start no second read beside it")
        await slow.answer(partial(1))
        await slow.answer(partial(2))
        await reads.task?.value
        XCTAssertEqual(slow.started, 2, "they share exactly one more read")
        XCTAssertEqual(shown, 2)
    }

    @MainActor func testAReadThatOutlivesItsScanIsDropped() async {
        let slow = SlowRead()
        var shown = 0
        let reads = ScanReads(pause: .zero, read: { await slow.read() }) { _ in shown += 1 }
        reads.notice()
        for _ in 0..<1_000 where slow.started == 0 { await Task.yield() }
        reads.stop()
        await slow.answer(partial(1))
        await reads.task?.value
        reads.notice()
        XCTAssertNil(reads.task)
        XCTAssertEqual(shown, 0)
    }

    @MainActor func testAnEmptyOrFailedPartialReadShowsNothingAndTheNextOneDoes() async {
        let slow = SlowRead()
        var shown = 0
        let reads = ScanReads(pause: .zero, read: { await slow.read() }) { _ in shown += 1 }
        for answer in [nil, partial(0), partial(1, unavailable: ["ledger"]), partial(1)] {
            reads.notice()
            await slow.answer(answer)
            await reads.task?.value
        }
        XCTAssertEqual(slow.started, 4)
        XCTAssertEqual(shown, 1)
    }

    private func phase(_ hasData: Bool?,revealed: Bool = true, reading: Bool = false, slow: Bool = false,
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
