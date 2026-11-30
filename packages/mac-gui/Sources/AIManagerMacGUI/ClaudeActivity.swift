import AIManagerCore
import Foundation

// Foundation-only summary of a provider's token use: Today, Yesterday, and the last 30 days. Claude
// Code and Droid come from their own scans (local days); every other provider from the token_usage
// ledger (UTC days). The model checks compile this file.

struct ClaudeActivityRow: Equatable, Sendable {
  var label: String
  var tokens: Int
  /// Estimated API-equivalent cost; nil when nothing in the period could be priced.
  var costUSD: Double?
  /// Exact token buckets for the tooltip and accessibility value.
  var detail: String
  /// The period's split; a type is nil when any day in it lacks that counter.
  var counts = TokenUsageCounts()
}

struct ClaudeActivitySummary: Equatable, Sendable {
  var rows: [ClaudeActivityRow]
  /// Models with usage but no published price. Their cost is not in the totals.
  var unpricedModels: [String]
  var computedAt: Date
  /// 30 local days, zero-filled: estimated dollars when any day is priced, else tokens.
  var chart: UsageChart? = nil
  /// Every day the source returned, by "yyyy-MM-dd": 30 days for scans, a year for the ledger.
  var history: [String: ActivityDay] = [:]

  /// The 30-day chart as tokens per day, for bars stacked by type. Nil when no day has a split.
  var tokenChart: UsageChart? {
    guard let chart, chart.points.contains(where: { TokenKind.isSplit(day($0)?.counts) }) else { return nil }
    return UsageChart(id: chart.id + "-tokens", title: "Daily tokens by type", unit: "tokens", points: chart.points.map {
      UsagePoint(label: $0.label, date: $0.date, value: Double(day($0)?.tokens ?? 0))
    })
  }

  /// Use in the last 30 days. The ledger keeps a year for the Daily activity split; the activity card needs this.
  var usedThisMonth: Bool { rows.last.map { $0.tokens > 0 || ($0.costUSD ?? 0) > 0 } ?? false }

  /// The history entry under a chart point (chart dates are the day names read as UTC).
  func day(_ point: UsagePoint) -> ActivityDay? {
    point.date.flatMap { history[Self.dayName($0)] }
  }

  /// The summed split of the history days from `start` through `end`, nil when none of them has usage.
  func counts(from start: Date, through end: Date) -> TokenUsageCounts? {
    guard start <= end else { return nil }
    let days = stride(from: start, through: end, by: 86_400).compactMap { history[Self.dayName($0)] }.filter { $0.tokens > 0 }
    guard let head = days.first else { return nil }
    return days.dropFirst().reduce(head.counts) { $0.combined(with: $1.counts) }
  }

  /// "yyyy-MM-dd" of a UTC day.
  static func dayName(_ date: Date) -> String {
    let day = ClaudeActivity.utc.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
  }
}

/// One day of one provider. A nil counter is one the source does not report for that day.
struct ActivityDay: Equatable, Sendable {
  var date: String
  var tokens: Int64
  var counts: TokenUsageCounts
  var costUSD: Double?
  var unpricedModels: [String] = []
}

enum ClaudeActivity {
  /// The scan reruns at most this often, except on manual refresh.
  static let interval: TimeInterval = 15 * 60
  static let days = 30
  /// The ledger stores UTC days.
  static let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }()
  /// Providers with their own card from their own scan.
  static let scannedProviders: Set<String> = [ProviderID.claudeCode.rawValue, ProviderID.droid.rawValue]

  static func isDue(computedAt: Date?, force: Bool, now: Date = Date()) -> Bool {
    if force { return true }
    guard let computedAt else { return true }
    return now.timeIntervalSince(computedAt) >= interval
  }

  static func summarize(
    _ daily: [ClaudeDailyCost], now: Date, calendar: Calendar = .current, chartID: String = "claude-daily"
  ) -> ClaudeActivitySummary {
    summarize(days: daily.map {
      ActivityDay(
        date: $0.date, tokens: Int64($0.inputTokens + $0.outputTokens + $0.cacheReadTokens + $0.cacheWriteTokens),
        counts: .init(input: Int64($0.inputTokens), output: Int64($0.outputTokens),
                      cacheRead: Int64($0.cacheReadTokens), cacheWrite: Int64($0.cacheWriteTokens)),
        costUSD: $0.costUSD, unpricedModels: $0.unpricedModels)
    }, now: now, calendar: calendar, chartID: chartID)
  }

  /// `daily` holds at most one entry per date.
  static func summarize(
    days daily: [ActivityDay], now: Date, calendar: Calendar = .current, chartID: String
  ) -> ClaudeActivitySummary {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    let today = formatter.string(from: now)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: now).map(formatter.string(from:))

    func row(_ label: String, _ days: [ActivityDay]) -> ClaudeActivityRow {
      let priced = days.compactMap(\.costUSD)
      let zero = TokenUsageCounts(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)
      let c = days.reduce(zero) { $0.combined(with: $1.counts) }
      func count(_ value: Int64?) -> String { value.map { Fmt.number(Double($0)) } ?? "N/A" }
      let unknown = [c.input, c.output, c.cacheRead, c.cacheWrite].contains(nil)
      return ClaudeActivityRow(
        label: label, tokens: Int(days.reduce(Int64(0)) { $0 + $1.tokens }),
        costUSD: priced.isEmpty ? nil : priced.reduce(0, +),
        detail: "Input \(count(c.input)), output \(count(c.output)), "
          + "cache read \(count(c.cacheRead)), cache write \(count(c.cacheWrite)) tokens."
          + (unknown ? " N/A: some days have only a daily total, with no split." : ""), counts: c)
    }
    let unpriced = Set(daily.flatMap(\.unpricedModels)).sorted()
    let priced = daily.contains { $0.costUSD != nil }
    var byDay: [String: Double] = [:]
    for offset in 0..<days {
      if let day = calendar.date(byAdding: .day, value: -offset, to: now) { byDay[formatter.string(from: day)] = 0 }
    }
    for entry in daily where byDay[entry.date] != nil {
      byDay[entry.date] = priced ? (entry.costUSD ?? 0) : Double(entry.tokens)
    }
    let chart = UsageChart.daily(
      id: chartID, title: priced ? "Daily cost (API-equivalent estimate)" : "Daily tokens",
      unit: priced ? "USD" : "tokens", values: byDay)
    return ClaudeActivitySummary(
      rows: [
        row("Today", daily.filter { $0.date == today }),
        row("Yesterday", daily.filter { $0.date == yesterday }),
        row("Last 30 days", daily.filter { byDay[$0.date] != nil }),
      ],
      unpricedModels: unpriced, computedAt: now,
      chart: chart.flatMap { $0.total > 0 ? $0 : nil },
      history: Dictionary(daily.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first }))
  }

  /// One summary per `UsageHistory.sharedAccount(provider)` or lowercased account id, from ledger points.
  /// Claude Code and Droid keep their scans: those count local days, the ledger counts UTC days.
  static func summarize(ledger points: [UsageHistoryPoint], now: Date) -> [String: ClaudeActivitySummary] {
    let used = points.filter { !scannedProviders.contains($0.service) && $0.accountID != nil }
    return Dictionary(grouping: used) { $0.accountID! }.compactMapValues { days in
      guard days.contains(where: { $0.tokens > 0 || ($0.costUSD ?? 0) > 0 }) else { return nil }
      return summarize(days: days.map {
        ActivityDay(date: $0.day, tokens: $0.tokens, counts: $0.counts ?? .init(total: $0.tokens), costUSD: $0.costUSD)
      }, now: now, calendar: utc, chartID: "ledger-daily")
    }
  }

  /// Scans every profile's shared `projects/` logs. Heavy on the first run: call it off the main actor.
  static func compute(scanner: ClaudeCostScanner, now: Date = Date()) async throws -> ClaudeActivitySummary {
    return summarize(try await scanner.daily(days: days, now: now), now: now)
  }

  /// The same summary from Droid's session files (local days, last 30). Call it off the main actor.
  static func computeDroid(
    scanner: DroidSessionScanner, sessions: URL, pricing: ClaudePricingSource, now: Date = Date(), calendar: Calendar = .current
  ) async -> ClaudeActivitySummary {
    let start = calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now)) ?? now
    let found = await scanner.sessions(in: sessions, from: start)
    let rates = found.contains { $0.model != nil } ? await pricing.loader()() : [:]
    return summarize(DroidUsage.daily(found, rates: rates, calendar: calendar), now: now, calendar: calendar,
                     chartID: "droid-daily")
  }

  /// Every other provider's summaries from the token_usage ledger. Reads SQLite only; call it off the main actor.
  static func computeLedger(
    ledger: CodexUsageStatisticsCache, pricing: (@Sendable () async -> [String: ModelRate])?, now: Date = Date()
  ) async throws -> [String: ClaudeActivitySummary] {
    // 366 days: the Daily activity card's Yearly split reads the same history.
    summarize(ledger: try await UsageHistory.activityDays(ledger: ledger, days: 366, now: now, pricing: pricing), now: now)
  }
}
