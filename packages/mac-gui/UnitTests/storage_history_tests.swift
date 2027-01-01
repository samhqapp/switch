import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class StorageHistoryTests: XCTestCase {
  private let gmt = TimeZone(secondsFromGMT: 0)!
  private let noon = Date(timeIntervalSince1970: 1_767_268_800)  // 2026-01-01 12:00 GMT
  private var suite = ""
  private var defaults: UserDefaults!

  override func setUp() {
    suite = "storage-history-tests.\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suite)
  }

  override func tearDown() { defaults.removePersistentDomain(forName: suite) }

  private func source(_ id: String, _ tool: CleanupTool) -> CleanupSource {
    let home = URL(fileURLWithPath: "/private/secret-project")
    return CleanupSource(id: id, tool: tool, title: "Secret title", detail: "", providerID: .codex,
                         accountEmail: "person@example.com", home: home, userHome: home)
  }

  private func read(_ bytes: Int64, at date: Date, error: String? = nil) -> StorageUsage {
    var usage = StorageUsage()
    usage.bytes = bytes
    usage.error = error
    usage.readAt = date
    return usage
  }

  func testAddsUpEachToolAndStoresNoNamesOrPaths() throws {
    let store = StorageHistoryStore(defaults: defaults)
    store.record([source("one", .claude), source("two", .claude), source("three", .codex)],
                 usage: ["one": read(5, at: noon), "two": read(7, at: noon), "three": read(3, at: noon)],
                 now: noon, timeZone: gmt)
    XCTAssertEqual(store.days, [StorageDay(day: "2026-01-01", bytes: ["claude": 12, "codex": 3])])
    let data = try XCTUnwrap(defaults.data(forKey: StorageHistoryStore.key))
    let text = String(decoding: data, as: UTF8.self)
    for secret in ["ecret", "person", "one", "two", "three"] { XCTAssertFalse(text.contains(secret), secret) }
    XCTAssertEqual(StorageHistoryStore(defaults: defaults).days, store.days)
  }

  func testKeepsOnlyCompleteReadsFromToday() {
    let store = StorageHistoryStore(defaults: defaults)
    let sources = [source("a", .codex), source("b", .claude)]
    let good = read(4, at: noon)
    store.record([], usage: [:], now: noon, timeZone: gmt)
    store.record(sources, usage: ["a": good], now: noon, timeZone: gmt)
    store.record(sources, usage: ["a": good, "b": read(1, at: noon, error: "No access")], now: noon, timeZone: gmt)
    store.record(sources, usage: ["a": good, "b": read(1, at: noon.addingTimeInterval(-86_400))], now: noon, timeZone: gmt)
    XCTAssertEqual(store.days, [])
    XCTAssertNil(defaults.data(forKey: StorageHistoryStore.key))
  }

  func testOneSnapshotForEachLocalDay() {
    let store = StorageHistoryStore(defaults: defaults)
    let sources = [source("a", .codex)]
    for (bytes, hours) in [(Int64(1), 0.0), (2, 6), (3, 24)] {
      let date = noon.addingTimeInterval(hours * 3_600)
      store.record(sources, usage: ["a": read(bytes, at: date)], now: date, timeZone: gmt)
    }
    XCTAssertEqual(store.days.map(\.day), ["2026-01-01", "2026-01-02"])
    XCTAssertEqual(store.days.map { $0.bytes(of: .codex) }, [2, 3])
    XCTAssertEqual(StorageDay.text(noon, timeZone: TimeZone(secondsFromGMT: 13 * 3_600)!), "2026-01-02")
  }

  func testKeepsOneYearWithinTheSizeCap() throws {
    let today = "2026-12-31"
    let days = try (0..<500).map { back in
      StorageDay(day: try XCTUnwrap(StorageDay.text(today, minus: back)),
                 bytes: Dictionary(uniqueKeysWithValues: CleanupTool.allCases.map { ($0.rawValue, Int64(900_000_000_000)) }))
    }
    let kept = StorageHistoryStore.bounded(days, today: today)
    XCTAssertEqual(kept.count, StorageHistoryStore.maxDays)
    XCTAssertEqual(kept.first?.day, "2026-01-01")
    XCTAssertEqual(kept.last?.day, today)
    XCTAssertLessThanOrEqual(try JSONEncoder().encode(kept).count, StorageHistoryStore.maxBytes)

    let small = StorageHistoryStore.bounded(days, today: today, maxBytes: 2_000)
    XCTAssertFalse(small.isEmpty)
    XCTAssertLessThan(small.count, kept.count)
    XCTAssertEqual(small.last?.day, today)
    XCTAssertLessThanOrEqual(try JSONEncoder().encode(small).count, 2_000)
  }

  func testTestsAndMissingDefaultsKeepNothing() {
    XCTAssertNil(StorageHistoryStore.appDefaults)
    let store = StorageHistoryStore(defaults: nil)
    store.record([source("a", .codex)], usage: ["a": read(1, at: noon)], now: noon, timeZone: gmt)
    XCTAssertEqual(store.days, [])
  }

  func testIllustrationStartsAtZeroAndOnlyReportsTheCurrentSize() {
    let layout = StorageChartLayout(days: [], now: StorageDay(day: "", bytes: ["codex": 3, "claude": 1]))
    XCTAssertNil(layout.spot(x: 0, height: 0))
    XCTAssertEqual(layout.edges(of: .claude).last?.top, 1)
    XCTAssertEqual(layout.spot(x: 1, height: 0.75)?.tool, .claude)
    XCTAssertNil(layout.spot(x: 1, height: 0.75)?.day)
    XCTAssertNil(layout.spot(x: 0.05, height: 0.5))
  }

  func testChartShowsThePresentUntilTheSecondDay() {
    let now = StorageDay(day: "", bytes: ["codex": 30, "claude": 10])
    let first = StorageDay(day: "2026-01-01", bytes: ["codex": 99])
    let layout = StorageChartLayout(days: [first], now: now)
    XCTAssertFalse(layout.showsTime)
    XCTAssertEqual(layout.labels, [])
    XCTAssertEqual(layout.spot(x: 0.5, height: 0.5), StorageChartLayout.Spot(tool: .codex, day: nil))
    XCTAssertEqual(layout.spot(x: 0.5, height: 0.9), StorageChartLayout.Spot(tool: .claude, day: nil))
    XCTAssertNil(StorageChartLayout(days: [], now: StorageDay(day: "", bytes: [:])).spot(x: 0.5, height: 0.5))
  }

  func testChartPlacesDaysByDateAndFindsTheBandUnderThePointer() {
    let days = [
      StorageDay(day: "2026-01-01", bytes: ["codex": 10]),
      StorageDay(day: "2026-01-02", bytes: ["codex": 10, "claude": 10]),
      StorageDay(day: "2026-01-11", bytes: ["codex": 10, "claude": 30]),
    ]
    let layout = StorageChartLayout(days: days, now: days[2])
    XCTAssertEqual(layout.positions[1], 0.1, accuracy: 0.0001)
    XCTAssertEqual(layout.labels.count, 5)
    XCTAssertEqual(layout.labels.last, days[2].date)
    XCTAssertEqual(layout.spot(x: 1, height: 0.9), StorageChartLayout.Spot(tool: .claude, day: days[2]))
    XCTAssertEqual(layout.spot(x: 0, height: 0.1), StorageChartLayout.Spot(tool: .codex, day: days[0]))
    XCTAssertNil(layout.spot(x: 0, height: 0.9))
  }
}
