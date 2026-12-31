import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class ResetTimelineTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 1_000_000)

  private func window(_ title: String, hours: Double?) -> UsageWindow {
    UsageWindow(id: title, title: title, usedPercent: 40,
      resetsAt: hours.map { now.addingTimeInterval($0 * 3_600) })
  }

  func testAccountsShareOneAxisSoonestFirst() {
    let later = UUID(), sooner = UUID()
    let timeline = ResetTimeline([
      (later, [window("Weekly", hours: 100)]),
      (sooner, [window("Weekly", hours: 50), window("Session", hours: 2)]),
    ], now: now)
    XCTAssertEqual(timeline.rows.map(\.id), [sooner, later])
    XCTAssertEqual(timeline.rows[0].windows.map(\.title), ["Session", "Weekly"])
    XCTAssertEqual(timeline.position(now), 0)
    XCTAssertEqual(timeline.position(now.addingTimeInterval(50 * 3_600)), 0.5, accuracy: 0.0001)
    XCTAssertEqual(timeline.position(timeline.end), 1)
    XCTAssertEqual(timeline.text(timeline.rows[0], exact: false), "Session in 2h 0m · Weekly in 2d 2h")
    XCTAssertEqual(timeline.missing, 0)
  }

  func testPastAndUnknownResetsAreCountedNotDrawn() {
    let known = UUID()
    let timeline = ResetTimeline([
      (UUID(), [window("Weekly", hours: nil)]),
      (UUID(), [window("Weekly", hours: 0)]),
      (UUID(), []),
      (known, [window("Session", hours: -1), window("Weekly", hours: 24)]),
    ], now: now)
    XCTAssertEqual(timeline.rows.map(\.id), [known])
    XCTAssertEqual(timeline.rows[0].windows.map(\.title), ["Weekly"])
    XCTAssertEqual(timeline.missing, 3)
  }

  func testNoResetsKeepsAnEmptyAxis() {
    let timeline = ResetTimeline([(UUID(), [])], now: now)
    XCTAssertTrue(timeline.rows.isEmpty)
    XCTAssertEqual(timeline.missing, 1)
    XCTAssertEqual(timeline.position(now.addingTimeInterval(60)), 0)
  }
}
