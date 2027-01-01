import AIManagerCore
import SwiftUI
import XCTest
@testable import AIManagerMacGUI

@MainActor final class AccountLimitPeriodsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day = 86_400.0

    /// Two finished weeks and one that runs for two days, with a check every six hours.
    private func weeks() throws -> LimitPlot {
        var readings: [LimitPlot.Reading] = []
        for (start, length, used) in [(-16.0, 7.0, 80.0), (-9, 7, 62), (-2, 2, 20)] {
            let reset = now.addingTimeInterval((start + 7) * day)
            for step in 0..<Int(length * 4) {
                let share = Double(step) / (length * 4 - 1)
                readings.append(.init(date: now.addingTimeInterval((start + Double(step) / 4) * day),
                                      left: 100 - used * share, reset: reset))
            }
        }
        return try XCTUnwrap(LimitPlot(readings: readings, minutes: 10_080, now: now))
    }

    func testNewestPeriodIsFirstAndEachRunsForward() throws {
        let plot = try weeks()
        let sections = LimitPeriods(plot: plot, width: 720).sections
        XCTAssertEqual(sections.count, 3)
        XCTAssertEqual(sections.map(\.cycle.start), plot.cycles.reversed().map(\.start))
        XCTAssertEqual(sections[0].left, 0)
        XCTAssertEqual(try XCTUnwrap(sections.last).right, 720, accuracy: 0.5)
        for (left, right) in zip(sections, sections.dropFirst()) { XCTAssertLessThan(left.right, right.left) }
        for section in sections {
            XCTAssertLessThan(section.x(section.cycle.start), section.x(section.cycle.end))
        }
        XCTAssertGreaterThanOrEqual(sections[0].width, 120)
    }

    func testOnlyFinishedPeriodsSayWhatWasUsed() throws {
        let plot = try weeks()
        XCTAssertEqual(plot.cycles.map { plot.used(in: $0)?.percent }, [80, 62, nil])
        XCTAssertEqual(plot.used(in: plot.cycles[0])?.isExact, true)
    }

    func testAnOldLastCheckIsOnlyAMinimum() throws {
        let reset = now.addingTimeInterval(-day)
        let plot = try XCTUnwrap(LimitPlot(
            readings: [.init(date: now.addingTimeInterval(-4 * day), left: 90, reset: reset),
                       .init(date: now.addingTimeInterval(-3 * day), left: 70, reset: reset)],
            minutes: 10_080, now: now))
        XCTAssertEqual(plot.used(in: plot.cycles[0]), .init(percent: 30, isExact: false))
    }

    func testPointerReadsOnlyRealChecks() throws {
        let plot = try weeks()
        let periods = LimitPeriods(plot: plot, width: 720)
        let newest = try XCTUnwrap(plot.cycles.last?.runs.last?.readings.last)
        XCTAssertEqual(periods.reading(at: periods.sections[0].x(newest.date)), newest)
        XCTAssertEqual(periods.reading(at: periods.sections[1].left), plot.cycles[1].runs[0].readings[0])
    }

    func testCurveStaysBetweenItsPoints() {
        let points = [CGPoint(x: 0, y: 5), CGPoint(x: 10, y: 5), CGPoint(x: 20, y: 40), CGPoint(x: 60, y: 42)]
        let box = LimitPeriodsCanvas.curve(points).cgPath.boundingBoxOfPath
        XCTAssertEqual(box.minY, 5, accuracy: 0.01)
        XCTAssertEqual(box.maxY, 42, accuracy: 0.01)
    }

    func testPressOutsideOnlyClosesTheDock() {
        func press(open: Bool, inDock: Bool = false, clicks: Int = 1, since: TimeInterval? = nil) -> AccountsDockPress {
            .decide(isOpen: open, inDock: inDock, clickCount: clicks, sinceClose: since, doubleClick: 0.5)
        }
        XCTAssertEqual(press(open: true), .close)
        XCTAssertEqual(press(open: true, inDock: true), .pass)
        XCTAssertEqual(press(open: true, clicks: 2), .ignore)
        XCTAssertEqual(press(open: false, clicks: 2, since: 0.2), .ignore)
        XCTAssertEqual(press(open: false, clicks: 1, since: 0.2), .pass)
        XCTAssertEqual(press(open: false, clicks: 2, since: 3), .pass)
    }

    func testDockLeavesOutDiskForUnknownTools() {
        XCTAssertEqual(AccountsDock.height(expanded: false, pageHeight: 800), 300)
        XCTAssertEqual(AccountsDock.height(expanded: false, pageHeight: 800, showsDisk: false), 220)
        XCTAssertTrue(AccountDisk.isKnown(.codex))
        XCTAssertFalse(AccountDisk.isKnown(ProviderID(rawValue: "cursor")))
    }

    func testDiskSplitsOwnFilesFromSharedOnes() throws {
        func item(_ root: Int, _ path: String, _ bytes: Int) -> String {
            #"{"root":\#(root),"path":"\#(path)","companions":[],"title":"x","updatedAt":0,"bytes":\#(bytes),"isDirectory":false,"inode":1,"device":1,"modifiedAt":0}"#
        }
        func category(_ id: String, _ items: [String]) -> String {
            #"{"id":"\#(id)","title":"\#(id)","detail":"","risk":"safe","preselected":false,"byProject":false,"ageBased":true,"items":[\#(items.joined(separator: ","))]}"#
        }
        let json = "[" + [
            category("logs", [item(1, "profiles/a/logs/1", 10), item(1, "profiles/ab/logs/1", 20), item(0, "logs/1", 5)]),
            category("conversations", [item(0, "projects/1", 100)]),
            category("images", [item(0, "projects/1", 50)]),
        ].joined(separator: ",") + "]"
        let categories = try JSONDecoder().decode([CleanupCategory].self, from: Data(json.utf8))
        let disk = AccountDisk(categories: categories, profile: "profiles/a", accounts: 2)
        XCTAssertEqual(disk.own, 10)
        XCTAssertEqual(disk.parts, [.init(name: "conversations", bytes: 100), .init(name: "logs", bytes: 25)])
        XCTAssertEqual(disk.total, 135)
        XCTAssertNil(AccountDisk(categories: categories, profile: nil, accounts: 2).own)
    }
}
