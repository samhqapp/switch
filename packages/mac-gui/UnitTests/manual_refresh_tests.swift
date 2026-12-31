import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

@MainActor final class ManualRefreshTests: XCTestCase {
    private struct ScanError: LocalizedError { var errorDescription: String? { "Folder is locked" } }

    /// Records the scans, and holds each one until the test opens the gate.
    private final class Scans: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var calls: [Bool] = []
        private var onMain = false
        var full: [Bool] { lock.withLock { calls } }
        var ranOnMain: Bool { lock.withLock { onMain } }
        func run(_ full: Bool) {
            lock.withLock { calls.append(full); onMain = onMain || Thread.isMainThread }
            gate.wait()
        }
        func open() { gate.signal() }
    }

    private nonisolated static func status(files: Int, unavailable: Int = 0) -> ChatIndexStatus {
        ChatIndexStatus(files: files, changed: 2, skipped: 3, unavailable: unavailable,
                        lastScan: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testScanShowsProgressAtOnceAndRunsOnlyOnceOffTheMainThread() async throws {
        let scans = Scans()
        let store = ManualRefreshStore(scan: { scans.run($0); return Self.status(files: 1_234) }, read: { nil })
        let running = try XCTUnwrap(store.startScan())
        XCTAssertEqual(store.scanning, .changed)
        XCTAssertTrue(store.isRunning)
        XCTAssertNil(store.startScan(), "a second request must not start a scan")
        XCTAssertNil(store.startScan(full: true))
        scans.open()
        await running.value
        XCTAssertEqual(scans.full, [false])
        XCTAssertFalse(scans.ranOnMain)
        XCTAssertFalse(store.isRunning)
        XCTAssertEqual(store.status?.files, 1_234)
        XCTAssertTrue(store.summary.contains("chat files indexed, not backed up"), store.summary)

        let full = try XCTUnwrap(store.startScan(full: true))
        XCTAssertEqual(store.scanning, .full)
        scans.open()
        await full.value
        XCTAssertEqual(scans.full, [false, true])
    }

    func testFailedScanKeepsTheLastGoodCount() async throws {
        let store = ManualRefreshStore(scan: { full in
            if full { throw ScanError() }
            return Self.status(files: 7)
        }, read: { nil })
        await store.startScan()?.value
        XCTAssertFalse(store.needsAttention)
        await store.startScan(full: true)?.value
        XCTAssertEqual(store.status?.files, 7)
        XCTAssertTrue(store.needsAttention)
        XCTAssertTrue(store.summary.hasPrefix("Last scan failed"), store.summary)
        XCTAssertTrue(store.summary.contains("7 chat files indexed"), store.summary)
        XCTAssertTrue(store.detail.contains("Folder is locked"), store.detail)
        await store.startScan()?.value
        XCTAssertNil(store.failure)
    }

    func testSavedCountsAreReadOnceWithoutAScan() async {
        let scans = Scans(), reads = Scans()
        reads.open()
        let store = ManualRefreshStore(
            scan: { scans.run($0); return Self.status(files: 1) },
            read: { reads.run(false); return Self.status(files: 9, unavailable: 4) })
        await store.loadStatus()
        await store.loadStatus()
        XCTAssertEqual(reads.full.count, 1)
        XCTAssertFalse(reads.ranOnMain)
        XCTAssertTrue(scans.full.isEmpty)
        XCTAssertEqual(store.status?.files, 9)
        XCTAssertTrue(store.needsAttention)
        XCTAssertTrue(store.summary.contains("4 unavailable"), store.summary)
    }

    func testIsolatedHomeNeverScans() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let home = root.appending(path: "home/.codex")
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"), defaultHome: home,
            sharedRoot: home, orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        for store in [ManualRefreshStore(paths: paths, hasManager: true), ManualRefreshStore()] {
            await store.loadStatus()
            XCTAssertNil(store.startScan())
            XCTAssertFalse(store.isRunning)
            XCTAssertNil(store.failure)
            XCTAssertEqual(store.summary, "Not scanned yet")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
