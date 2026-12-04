import AIManagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AIManagerMacGUI

final class TokenActivityTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 1_791_633_600)  // 2026-10-10T12:00:00Z

  private func point(_ account: String, _ day: String, _ tokens: Int64, _ counts: TokenUsageCounts,
                     cost: Double? = nil, service: String = "codex") -> UsageHistoryPoint {
    UsageHistoryPoint(day: day, service: service, accountID: account, tokens: tokens, costUSD: cost, counts: counts)
  }

  private func split(_ input: Int64, _ output: Int64, _ read: Int64, _ write: Int64) -> TokenUsageCounts {
    .init(input: input, output: output, cacheRead: read, cacheWrite: write)
  }

  func testLedgerSummarySumsDaysAndShowsNAForMissingCounters() throws {
    let shared = UsageHistory.sharedAccount("codex")
    let summaries = ClaudeActivity.summarize(ledger: [
      point(shared, "2026-10-10", 1_110, split(100, 10, 1_000, 0), cost: 0.5),
      point(shared, "2026-10-09", 500, .init(total: 500)),
      point(shared, "2026-09-11", 20, split(10, 10, 0, 0), cost: 0.25),
      point(shared, "2026-09-10", 999, split(999, 0, 0, 0)),  // 31 days ago: out of range
      point("shared:claude-code", "2026-10-10", 7, split(7, 0, 0, 0), service: "claude-code"),
      point("idle", "2026-10-10", 0, split(0, 0, 0, 0), service: "openai"),
    ], now: now)
    XCTAssertEqual(Array(summaries.keys), [shared], "Claude Code, or an account with no usage, got a ledger card")
    let rows = try XCTUnwrap(summaries[shared]).rows
    XCTAssertEqual(rows.map(\.tokens), [1_110, 500, 1_630])
    XCTAssertEqual(rows.map(\.costUSD), [0.5, nil, 0.75])
    XCTAssertEqual(rows[0].detail, "Input 100, output 10, cache read 1,000, cache write 0 tokens.")
    XCTAssertTrue(rows[1].detail.hasPrefix("Input N/A, output N/A, cache read N/A, cache write N/A tokens."))
    XCTAssertTrue(rows[2].detail.hasPrefix("Input N/A,"), "A total-only day inside the period made the split look known")
    let chart = try XCTUnwrap(summaries[shared]?.chart)
    XCTAssertEqual(chart.points.count, 30)
    XCTAssertEqual(chart.unit, "USD")
    XCTAssertEqual(chart.total, 0.75, accuracy: 1e-9)
  }

  func testLedgerKeepsAYearForThePeriodSplitAndStacksDailyBars() throws {
    let shared = UsageHistory.sharedAccount("codex")
    let summary = try XCTUnwrap(ClaudeActivity.summarize(ledger: [
      point(shared, "2026-10-10", 1_110, split(100, 10, 1_000, 0), cost: 0.5),
      point(shared, "2026-10-04", 20, split(10, 10, 0, 0)),
      point(shared, "2026-01-05", 7, split(7, 0, 0, 0)),
      point("old", "2026-01-05", 7, split(7, 0, 0, 0)),  // no use in 30 days: no card
    ], now: now)[shared])
    let utc = ClaudeActivity.utc
    func start(_ days: Int) -> Date { utc.date(byAdding: .day, value: -days, to: utc.startOfDay(for: now))! }
    XCTAssertEqual(summary.counts(from: start(6), through: now), split(110, 20, 1_000, 0), "Weekly split")
    XCTAssertEqual(summary.counts(from: start(364), through: now), split(117, 20, 1_000, 0), "Yearly split lost old days")
    XCTAssertNil(summary.counts(from: start(3), through: start(1)), "Days with no use gave a split")
    let bars = try XCTUnwrap(summary.tokenChart)
    XCTAssertEqual(bars.unit, "tokens")
    XCTAssertEqual(bars.total, 1_130)
    XCTAssertEqual(summary.day(try XCTUnwrap(bars.points.last))?.counts, split(100, 10, 1_000, 0))
    XCTAssertEqual(TokenKind.segments(split(100, 10, 1_000, 0), total: 1_110).map(\.value), [100, 10, 1_000])
    XCTAssertEqual(TokenKind.segments(.init(total: 50), total: 50).count, 1, "A total-only day lost its gray bar")
  }

  func testDailyActivitySplitUsesOnlyThisAccountAndHidesWithoutASplit() throws {
    let mine = UUID(), totalOnly = UUID(), idle = UUID()
    let activity = ClaudeActivity.summarize(ledger: [
      point(UsageHistory.sharedAccount("codex"), "2026-10-10", 9_000, split(9_000, 0, 0, 0)),
      point(mine.uuidString.lowercased(), "2026-10-10", 30, split(10, 10, 10, 0)),
      point(totalOnly.uuidString.lowercased(), "2026-10-10", 40, .init(total: 40)),
      point(idle.uuidString.lowercased(), "2026-03-02", 9, split(5, 4, 0, 0), service: "openai"),
    ], now: now)
    // Idle for 30 days: no activity card, but the Yearly split still shows the year.
    XCTAssertNil(ClaudeActivityPanel.ledger(activity, provider: ProviderID(rawValue: "openai"), accountID: idle))
    let year = try XCTUnwrap(UsageActivityCalendar.accountSplit(activity, accountID: idle))
    let yearStart = ClaudeActivity.utc.date(byAdding: .day, value: -364, to: now)!
    XCTAssertEqual(year.counts(from: yearStart, through: now), split(5, 4, 0, 0), "Yearly split lost an idle account")
    XCTAssertNil(year.counts(from: ClaudeActivity.utc.date(byAdding: .day, value: -6, to: now)!, through: now))
    let own = try XCTUnwrap(UsageActivityCalendar.accountSplit(activity, accountID: mine))
    XCTAssertEqual(own.counts(from: now, through: now), split(10, 10, 10, 0), "The bar counted another account's rows")
    XCTAssertNil(UsageActivityCalendar.accountSplit(activity, accountID: totalOnly), "A total-only account showed a bar")
    XCTAssertNil(UsageActivityCalendar.accountSplit(activity, accountID: UUID()), "An account with no rows fell back to all accounts")
  }

  func testCardPicksTheSharedGroupBeforeTheAccount() {
    let id = UUID()
    let one = ClaudeActivity.summarize(days: [
      ActivityDay(date: "2026-10-10", tokens: 1, counts: split(1, 0, 0, 0), costUSD: nil),
    ], now: now, calendar: ClaudeActivity.utc, chartID: "a")
    var two = one
    two.computedAt = now.addingTimeInterval(1)
    let both = [UsageHistory.sharedAccount("codex"): one, id.uuidString.lowercased(): two]
    XCTAssertEqual(ClaudeActivityPanel.ledger(both, provider: .codex, accountID: id)?.shared, true)
    XCTAssertEqual(ClaudeActivityPanel.ledger(both, provider: ProviderID(rawValue: "openai"), accountID: id)?.summary, two)
    XCTAssertNil(ClaudeActivityPanel.ledger(both, provider: ProviderID(rawValue: "openai"), accountID: UUID()))
  }

  /// Writes Light and Dark PNGs of the cards when SWITCH_RENDER_DIR is set. No window is shown.
  @MainActor func testRenderCards() throws {
    guard let folder = ProcessInfo.processInfo.environment["SWITCH_RENDER_DIR"] else { throw XCTSkip("No render folder") }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
      defaultHome: root.appending(path: "home/.codex"), sharedRoot: root.appending(path: "home/.codex"),
      orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
    let model = AccountViewModel(paths: paths, manager: try AccountManager(paths: paths, writerCheck: { _ in .inactive }))
    let today = Date()
    let api = UUID()
    let day = DateFormatter()
    day.locale = Locale(identifier: "en_US_POSIX")
    day.timeZone = TimeZone(identifier: "UTC")
    day.dateFormat = "yyyy-MM-dd"
    var points: [UsageHistoryPoint] = []
    for offset in 0..<30 {
      let name = day.string(from: today.addingTimeInterval(-Double(offset) * 86_400))
      let wave = Int64(1 + offset % 7)
      // Codex: older days come only as account totals, so the 30-day split is N/A.
      points.append(point(UsageHistory.sharedAccount("codex"), name, wave * 3_000_000,
        offset < 7 ? split(wave * 600_000, wave * 150_000, wave * 2_250_000, 0) : .init(total: wave * 3_000_000),
        cost: Double(wave) * 1.9))
      points.append(point(UsageHistory.sharedAccount("grok-build"), name, wave * 400_000,
        split(wave * 90_000, wave * 30_000, wave * 280_000, 0), service: "grok-build"))
      points.append(point(api.uuidString.lowercased(), name, wave * 120_000,
        split(wave * 70_000, wave * 20_000, wave * 30_000, 0), cost: Double(wave) * 0.41, service: "openrouter"))
    }
    model.tokenActivity = ClaudeActivity.summarize(ledger: points, now: today)
    let cards: [(String, ProviderID)] = [("codex", .codex), ("grok", .grokBuild), ("openrouter", ProviderID(rawValue: "openrouter")),
                                         ("settings-numbers", .codex)]
    for (name, provider) in cards {
      for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let card = name == "settings-numbers"
          ? AnyView(SettingsPage(model: model, query: "number format").frame(height: 240))
          : AnyView(ClaudeActivityPanel(model: model, providerID: provider, accountID: api))
        let view = card
          .padding(20).frame(width: 680).background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
          .write(to: URL(filePath: folder).appending(path: "activity-\(name)-\(look).png"))
      }
    }
  }

  func testNumberFormatIsUSEnglishUnlessSystemIsPicked() throws {
    let suite = "numberFormat.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let india = Locale(identifier: "en_IN")
    func tokens(_ value: Int64) -> String {
      UsagePresentation.formatTokens(value, locale: Fmt.locale(defaults: defaults, system: india))
    }
    XCTAssertEqual(tokens(12_000_000), "12M")
    XCTAssertEqual(tokens(3_400_000_000), "3.4B")
    XCTAssertEqual(Fmt.number(12_345_678, locale: Fmt.locale(defaults: defaults, system: india)), "12,345,678")
    defaults.set("system", forKey: Fmt.numberFormatKey)
    XCTAssertEqual(tokens(12_000_000), "1.2Cr")
    XCTAssertEqual(tokens(1_200_000), "12L")
    XCTAssertEqual(UsagePresentation.formatCurrency(1_234), "$1.2K")
  }
}
