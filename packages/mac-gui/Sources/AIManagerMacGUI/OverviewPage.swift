import AIManagerCore
import SwiftUI

// The Overview page: a usage dashboard on one open page, with no cards. A period control and a
// grouping control drive the totals and four charts (OverviewCharts.swift); the next resets and the
// recent backups are in overview_resets.swift. Account switching lives on Accounts. The history loads off the main actor (AccountViewModel.loadUsageHistory).

// MARK: - Colors

/// A brand color for each service, and one stable palette for models and projects.
enum OverviewPalette {
  private static let ramp: [Color] = [
    0x5B8DEF, 0xF0883E, 0x3FB68B, 0xB26BE0, 0xE5638B, 0xD9B43A,
    0x2FB5C7, 0x7A6BE0, 0x9BCB4A, 0xE0705A, 0x5CA0D3, 0xC98A5E,
  ].map { Color(hex: $0) }
  static let other = Color(nsColor: .tertiaryLabelColor)

  /// FNV-1a: the same key gets the same color on every launch (`hashValue` changes per launch).
  static func hash(_ key: String) -> UInt32 {
    key.utf8.reduce(2_166_136_261) { ($0 ^ UInt32($1)) &* 16_777_619 }
  }

  static func hashed(_ key: String) -> Color { ramp[Int(hash(key) % UInt32(ramp.count))] }

  /// The key's hashed ramp slot, or the next free one when a larger series on screen already has it,
  /// so no two series of one chart share a color. `taken` collects the slots in use.
  static func color(_ key: String, taken: inout Set<Int>) -> Color {
    var slot = Int(hash(key) % UInt32(ramp.count))
    while taken.contains(slot), taken.count < ramp.count { slot = (slot + 1) % ramp.count }
    taken.insert(slot)
    return ramp[slot]
  }

  /// The service's brand color; its next accounts get lighter and darker steps of it.
  static func account(service: String, rank: Int) -> Color {
    guard UsageBarColor.table[service] != nil,
          let brand = UsageBarColor.color(usedPercent: 0, providerID: ProviderID(rawValue: service)) else { return hashed(service) }
    guard rank > 0, let base = NSColor(brand).usingColorSpace(.sRGB) else { return brand }
    let steps: [CGFloat] = [0, 0.38, -0.3, 0.62, -0.5]
    let step = steps[rank % steps.count]
    return Color(nsColor: base.blended(withFraction: abs(step), of: step > 0 ? .white : .black) ?? base)
  }
}

// MARK: - Data

struct OverviewSeries: Identifiable, Equatable {
  let id: String
  let label: String
  let color: Color
  let tokens: Int64
  /// Tokens per day, aligned with `OverviewDataset.days`.
  let daily: [Int64]
  /// The tool behind an account group (nil for models, projects, and Other); its brand tile
  /// tells two accounts with one label apart.
  var service: String?

  /// What a tooltip names: "Claude Code · ada@example" (the tool, then the account), or the
  /// bare label for a model, a project, "Other", and a shared group that already carries the tool name.
  var tipLabel: String {
    guard let service, !label.hasSuffix(" (shared)") else { return label }
    return "\(OverviewDayDetail.toolName(service)) · \(label)"
  }
}

/// One tool's tokens per day over the heatmap's year.
struct OverviewYearTool: Equatable {
  let service: String
  let daily: [Int64]
}

/// The brand tile of an account group's tool, small enough to sit on the text line.
struct OverviewServiceTile: View {
  static let size: CGFloat = 13
  let service: String?
  /// Keep the tile's space on a row without one ("Other"), so the labels of a list stay aligned.
  var reserve = false

  var body: some View {
    if let service {
      ProviderMark(providerID: ProviderID(rawValue: service), size: Self.size)
    } else if reserve {
      Color.clear.frame(width: Self.size, height: Self.size)
    }
  }
}

/// Everything the cards draw: the chosen period and grouping, and the year behind the heatmap.
struct OverviewDataset: Equatable {
  static let maxSeries = 6

  let period: UsagePeriod
  let grouping: UsageGrouping
  /// UTC days, or for Today the start of each local hour (ISO 8601).
  let days: [String]
  /// Series run only over the hours that have begun; the rest of `days` is still to come.
  let series: [OverviewSeries]
  let totals: UsageTotals
  let yearDays: [String]
  let yearTotals: [Int64]
  /// Each tool's share of those days, most tokens first (a model counts for its first tool).
  let yearTools: [OverviewYearTool]
  /// Token cuts between the four non-empty heat levels.
  let heatCuts: [Int64]

  var yearTokens: Int64 { yearTotals.reduce(0, +) }
  var hourly: Bool { period == .today }

  /// A tooltip or axis title for one bucket: "3 PM" for Today, else "Nov 23".
  func bucketTitle(_ index: Int) -> String {
    hourly ? OverviewHour.label(days[index]) : OverviewDay.short(days[index])
  }
  /// The weekday column of the first heatmap day.
  var yearOffset: Int { yearDays.first.map(OverviewDay.weekday) ?? 0 }
  /// A new run of every draw-in starts when this changes, not when numbers refresh.
  var drawKey: Int {
    var hasher = Hasher()
    hasher.combine(period)
    hasher.combine(grouping)
    return hasher.finalize()
  }

  func heatLevel(_ tokens: Int64) -> Int {
    tokens <= 0 ? 0 : 1 + heatCuts.reduce(0) { tokens > $1 ? $0 + 1 : $0 }
  }

  static func heatColor(_ level: Int) -> Color {
    level == 0 ? Color.primary.opacity(0.065) : AIMTheme.blue.opacity([0.26, 0.5, 0.76, 1][min(level, 4) - 1])
  }

  static func make(
    summary: UsageSummary, year: UsageSummary, accounts: [AccountRecord], hideEmails: Bool
  ) -> OverviewDataset {
    let named = Dictionary(accounts.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    let live = summary.groups.filter { $0.tokens > 0 }
    // Today: the hours still to come are left off, so the charts end at now instead of dropping to zero.
    let span = summary.startedHours ?? summary.days.count
    func cut(_ daily: [Int64]) -> [Int64] { Array(daily.prefix(span)) }
    var ranks: [String: Int] = [:]
    var taken = Set<Int>()
    var series: [OverviewSeries] = live.prefix(maxSeries).map { group in
      let service = group.services.first ?? ""
      let rank = ranks[service, default: 0]
      ranks[service] = rank + 1
      switch summary.grouping {
      case .account:
        let shared = OverviewDayDetail.sharedName(group.key)
        let label = shared ?? named[group.key]?.identity.accountLabel ?? "Removed account"
        return OverviewSeries(
          id: group.key,
          label: hideEmails && shared == nil && named[group.key]?.identity.label == nil && !EmailPrivacy.isPrivacyMode()
            ? EmailPrivacy.display(label, hide: true, showDomains: true, privacy: false) : label,
          color: OverviewPalette.account(service: service, rank: rank), tokens: group.tokens, daily: cut(group.daily),
          service: service.isEmpty ? nil : service)
      case .model, .project:
        return OverviewSeries(
          id: group.key, label: group.label, color: OverviewPalette.color(group.key, taken: &taken),
          tokens: group.tokens, daily: cut(group.daily))
      }
    }
    let rest = live.dropFirst(maxSeries)
    if !rest.isEmpty {
      let daily = (0..<min(span, summary.days.count)).map { index in rest.reduce(Int64(0)) { $0 + $1.daily[index] } }
      series.append(OverviewSeries(
        id: "other", label: "Other", color: OverviewPalette.other,
        tokens: rest.reduce(0) { $0 + $1.tokens }, daily: daily))
    }
    let active = year.dailyTotals.filter { $0 > 0 }.sorted()
    let cuts = [0.25, 0.5, 0.75].map { active.isEmpty ? Int64(0) : active[min(Int(Double(active.count) * $0), active.count - 1)] }
    var tools: [String: [Int64]] = [:]
    for group in year.groups {
      guard let service = group.services.first, !service.isEmpty else { continue }
      tools[service] = zip(tools[service] ?? group.daily.map { _ in 0 }, group.daily).map { $0 + $1 }
    }
    let yearTools = tools.map { OverviewYearTool(service: $0.key, daily: $0.value) }
      .sorted { ($1.daily.reduce(0, +), $0.service) < ($0.daily.reduce(0, +), $1.service) }
    return OverviewDataset(
      period: summary.period, grouping: summary.grouping, days: summary.days, series: series,
      totals: summary.totals, yearDays: year.days, yearTotals: year.dailyTotals, yearTools: yearTools, heatCuts: cuts)
  }

  // MARK: VoiceOver summaries

  private var periodName: String { hourly ? "Today" : "Last \(days.count) days" }
  private var noun: String {
    switch grouping {
    case .account: "account"
    case .model: "model"
    case .project: "project"
    }
  }

  private func tokenText(_ tokens: Int64) -> String { "\(UsagePresentation.formatTokens(tokens)) tokens" }

  var streamSummary: String {
    let busiest = totals.busiestDay.map { hourly ? ", most at \(OverviewHour.label($0))" : ", most on \(OverviewDay.short($0))" } ?? ""
    return "\(periodName), \(tokenText(totals.tokens)) by \(noun)\(busiest)"
  }

  var heatmapSummary: String {
    let top = yearTotals.enumerated().max { ($0.element, $1.offset) < ($1.element, $0.offset) }
    let busiest = top.flatMap { $0.element > 0 ? ", most on \(OverviewDay.short(yearDays[$0.offset]))" : nil } ?? ""
    return "Last 12 months, \(tokenText(yearTokens))\(busiest)"
  }

  var ridgeSummary: String {
    "\(hourly ? "Hourly" : "Daily") usage by \(noun). " + series.prefix(3).map { "\($0.label), \(tokenText($0.tokens))" }.joined(separator: ". ")
  }

  var waffleSummary: String {
    let cells = OverviewWaffle.cells(series.map(\.tokens))
    return "Share of tokens by \(noun). "
      + zip(series, cells).map { "\($0.label), \(OverviewWaffle.percent($1).dropLast()) percent" }.joined(separator: ". ")
  }

  /// The explanation under an empty chart.
  var emptyText: String {
    if grouping == .account, series.isEmpty, totals.tokens > 0 {
      return "By account needs history that belongs to one account. Claude Code profiles that share history show under Models and Projects."
    }
    return "No usage \(hourly ? "today" : "in the \(periodName.lowercased())"). Use Codex, Claude Code, or Grok Build and it shows here."
  }
}

/// Labels for Today's hour buckets, which `UsageSummary.days` names by their ISO 8601 start.
enum OverviewHour {
  /// The sources the hourly charts leave out, because they keep daily numbers only.
  static let missingNote = "Codex account totals, Droid, and provider charts keep only daily numbers, so they are not in the hourly charts."

  static func date(_ iso: String) -> Date? { ISO8601DateFormatter().date(from: iso) }

  /// "3 PM" (or "15" in a 24-hour locale) in the current time zone.
  static func label(_ iso: String) -> String {
    date(iso)?.formatted(.dateTime.hour()) ?? iso
  }

  /// The local hour of day, 0 to 23.
  static func hour(_ iso: String) -> Int? {
    date(iso).map { Calendar.current.component(.hour, from: $0) }
  }
}

/// What one chart frame shows. Saved numbers always win; a skeleton lasts only for the first moment
/// of a read, then plain words take over, so a long scan never leaves a page of moving blanks.
enum OverviewPhase: Equatable {
  case chart, skeleton
  /// A quiet frame with one line of text: still reading, nothing used, or a failed read.
  case note(String)

  /// How long a read may run before the skeletons turn into words and the update note shows.
  static let patience = Duration.milliseconds(1_500)
  /// The pause between two charts of the first reveal, and the fade between two phases.
  static let step = Duration.milliseconds(60)
  static let fade = 0.15
  static let chartCount = 4

  /// `hasData` is nil before the first snapshot. `revealed` is false while an earlier chart draws first.
  static func resolve(
    hasData: Bool?, revealed: Bool, reading: Bool, slow: Bool, failed: Bool, waiting: String, empty: String
  ) -> OverviewPhase {
    if hasData == true { return revealed ? .chart : .skeleton }
    if failed && !reading { return .note("Usage history couldn't be read.") }
    // Mid-read, nothing found yet is not the same as no usage.
    if hasData == nil || reading { return slow ? .note(waiting) : .skeleton }
    return .note(empty)
  }
}

/// The last dataset, so a page switch draws the charts in its first frame.
@MainActor enum OverviewCache {
  static var last: OverviewDataset?
}

// MARK: - Page

struct OverviewPage: View {
  @Environment(\.preparingPage) private var preparingPage
  @Environment(\.aimPageHeader) private var header
  private static let periodKey = "overviewPeriod"
  private static let groupingKey = "overviewGrouping"

  @ObservedObject var model: AccountViewModel
  /// Goes to another page; "Open Backup" uses it.
  let navigate: (AIManagerPage) -> Void
  @State private var highlight = OverviewHighlight()
  @State private var period: UsagePeriod
  @State private var grouping: UsageGrouping
  @State private var dataset: OverviewDataset?
  @State private var daySheet: OverviewDayPick?
  /// How many charts may draw. They come in one after another, top first; a warm page starts with all.
  @State private var revealed: Int
  /// The current read has run longer than `OverviewPhase.patience`.
  @State private var slow = false
  /// Bumped at local midnight, so an open page rebuilds Today for the new day.
  @State private var dayChanges = 0
  @AppStorage(EmailPrivacy.key) private var hideEmails = false
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false

  init(
    model: AccountViewModel,
    navigate: @escaping (AIManagerPage) -> Void = { page in
      AIManagerNavigation.request.post(page)
    }
  ) {
    self.model = model
    self.navigate = navigate
    let defaults = UserDefaults.standard
    var period = defaults.string(forKey: Self.periodKey).flatMap(UsagePeriod.init(rawValue:)) ?? .week
    var grouping = defaults.string(forKey: Self.groupingKey).flatMap(UsageGrouping.init(rawValue:)) ?? .account
    #if AI_MANAGER_PREVIEW
    // Preview screenshots: `--overview-period=month --overview-group=model`.
    period = PreviewArguments.value("overview-period").flatMap(UsagePeriod.init(rawValue:)) ?? period
    grouping = PreviewArguments.value("overview-group").flatMap(UsageGrouping.init(rawValue:)) ?? grouping
    #endif
    _period = State(initialValue: period == .year ? .week : period)
    _grouping = State(initialValue: grouping)
    _dataset = State(initialValue: OverviewCache.last)
    _revealed = State(initialValue: OverviewCache.last == nil && AIMMotion.isLive ? 0 : OverviewPhase.chartCount)
  }

  private var accounts: [AccountRecord] { model.status?.accounts ?? [] }
  /// No answer yet: before the first snapshot, or while a read runs.
  private var reading: Bool { model.isUsageHistoryLoading || (dataset == nil && !model.isUnavailable) }
  private var failed: Bool {
    dataset == nil ? model.isUnavailable
      : dataset?.yearTokens == 0 && model.usageHistory?.unavailableSources.contains("ledger") == true
  }
  /// Titles and notes name what the numbers on screen are, so a filter never labels the old charts
  /// with the new period while the new ones are built.
  private var shownPeriod: UsagePeriod { dataset?.period ?? period }
  private var shownGrouping: UsageGrouping { dataset?.grouping ?? grouping }

  private struct LoadKey: Equatable {
    var period: UsagePeriod
    var grouping: UsageGrouping
    var snapshot: Int
    var accounts: [UUID]
    var names: [String?]
    var hideEmails: Bool
    var privacyMode: Bool
    var dayChanges: Int
  }

  var body: some View {
    AIMScrollPage {
      if model.hasLoaded && !model.isBusy && !model.isUsageHistoryLoading
        && (model.usageHistory != nil || model.isUnavailable) && accounts.isEmpty
        && (model.usageHistory?.pointCount ?? 0) == 0 {
        OverviewEmptyCard(model: model)
      } else {
        openPage
      }
    }
    // The header draws above the scrolling part, on the same color, so no seam shows between them.
    .environment(\.aimPageHeader, AnyView(
      header.frame(maxWidth: .infinity)
        .background { OverviewOpen.page.padding(.horizontal, -AIMTheme.pageMargin) }))
    .background(OverviewOpen.page)
    // Keyed on hasLoaded: a cold launch shows this page before the accounts load, and the load
    // guard refuses until then; an unkeyed task would not run again until a page change.
    .task(id: preparingPage || !model.isMainWindowOpen ? nil : model.hasLoaded) {
      if !preparingPage, !Task.isCancelled { await model.loadUsageHistory() }
    }
    .task(id: preparingPage || !model.isMainWindowOpen ? nil : LoadKey(
      period: period, grouping: grouping, snapshot: model.usageHistoryVersion,
      accounts: accounts.map(\.id), names: accounts.map(\.identity.label), hideEmails: hideEmails, privacyMode: privacyMode, dayChanges: dayChanges)
    ) { if !preparingPage, model.isMainWindowOpen { await rebuild() } }
    .onChange(of: model.usageHistory == nil) { _, empty in
      if empty {
        dataset = nil
        revealed = AIMMotion.isLive ? 0 : OverviewPhase.chartCount
      }
    }
    // The first reveal only: totals at once, then one chart at a time, so four draw-ins never start
    // in the same frame. A filter or a refresh keeps every chart in place.
    .task(id: dataset != nil) {
      guard dataset != nil else { return }
      while revealed < OverviewPhase.chartCount {
        revealed += 1
        try? await Task.sleep(for: OverviewPhase.step)
        if Task.isCancelled { return }
      }
    }
    .task(id: preparingPage ? nil : reading) {
      slow = false
      guard !preparingPage, reading else { return }
      try? await Task.sleep(for: OverviewPhase.patience)
      if !Task.isCancelled { slow = true }
    }
    // The system posts this at local midnight (and after a clock or time zone change), on any thread.
    .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
      guard !preparingPage else { return }
      dayChanges += 1
      Task { await model.loadUsageHistory(maxAge: 0) }
    }
    .onChange(of: period) { _, value in UserDefaults.standard.set(value.rawValue, forKey: Self.periodKey) }
    .onChange(of: grouping) { _, value in UserDefaults.standard.set(value.rawValue, forKey: Self.groupingKey) }
    .sheet(item: $daySheet) { pick in
      OverviewDaySheet(
        pick: pick, load: { await model.loadUsageDay($0) }, accounts: accounts, hideEmails: hideEmails,
        close: { daySheet = nil })
        .tint(AIMTheme.passiveIcon)
    }
  }

  /// A click on a heatmap day with usage opens its sheet; a day without tokens opens nothing.
  private func openDay(_ day: String) {
    guard let dataset, let index = dataset.yearDays.firstIndex(of: day), dataset.yearTotals[index] > 0 else { return }
    NotificationCenter.default.post(name: OverviewHover.endAll, object: nil)
    daySheet = OverviewDayPick(day: day, tokens: dataset.yearTotals[index])
  }

  /// Summarizes the snapshot off the main actor. The old charts stay in place until it ends.
  private func rebuild() async {
    guard let snapshot = model.usageHistory else { return }
    let (period, grouping, accounts, hideEmails) = (period, grouping, accounts, hideEmails)
    // Demo data is built around a fixed clock; Today must read that clock's day, not the real one.
    #if AI_MANAGER_PREVIEW
    let now = model.isDemo ? DemoData.now : Date()
    #else
    let now = Date()
    #endif
    let (summary, year) = await Task.detached(priority: .userInitiated) {
      (snapshot.summary(period: period, grouping: grouping, now: now), snapshot.summary(period: .year, grouping: .model))
    }.value
    guard !Task.isCancelled, model.isMainWindowOpen else { return }
    let built = OverviewDataset.make(summary: summary, year: year, accounts: accounts, hideEmails: hideEmails)
    dataset = built
    OverviewCache.last = built
  }

  // MARK: Sections

  /// One open page: no cards, one left and one right line for all text, and the two time charts from
  /// edge to edge. The gaps alone group the parts.
  private var openPage: some View {
    VStack(alignment: .leading, spacing: 0) {
      head.padding(.horizontal, OverviewOpen.innerInset)
      noteLine.padding(.horizontal, OverviewOpen.innerInset)
      // Above the parts after it, so a tooltip never draws under them.
      slot(order: 1, height: OverviewStreamChart.height, bleed: true, hasData: { !$0.series.isEmpty },
        waiting: (dataset?.yearTokens ?? 0) > 0
          ? "No saved usage for this period yet. Still reading recent activity."
          : "Reading your usage history. The first read can take a few minutes.") {
        OverviewStreamChart(dataset: $0, highlight: highlight)
      }
      .zIndex(2)
      // Its line's fill reaches the page margin; the text inside keeps the text line.
      OverviewResets(model: model, highlight: highlight).padding(.top, 14).zIndex(1)
      section("Activity", note: "last 12 months, all accounts", top: 28) {
        slot(order: 2, height: nil, hasData: { $0.yearTokens > 0 },
          waiting: "Your last 12 months will show here.", empty: "No activity in the last 12 months.") {
          OverviewHeatmap(dataset: $0, onSelect: openDay)
        }
      }
      section("Trends", note: "by \(noun), each to its own peak", top: 40) {
        slot(order: 3, height: 300, bleed: true, hasData: { !$0.series.isEmpty },
          waiting: "The trend of each \(noun) will show here.") { OverviewRidgeline(dataset: $0) }
      }
      section("Share of tokens", note: "by \(noun)", top: 40) {
        slot(order: 4, height: nil, waffle: true, hasData: { !$0.series.isEmpty },
          waiting: "The share of each \(noun) will show here.") { OverviewWaffleChart(dataset: $0) }
      }
      OverviewBackups(model: model) { navigate(.maintenance) }
        .padding(.horizontal, OverviewOpen.innerInset).padding(.top, 40)
    }
    // The scroll page adds 12 pt above and 20 pt below: 4 and 44 in total.
    .padding(.top, -8)
    .padding(.bottom, 24)
  }

  private func section<Content: View>(
    _ title: String, note: String, top: CGFloat, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(title).aimText(.section).accessibilityAddTraits(.isHeader)
        Text(note).aimText(.secondary)
      }
      .padding(.horizontal, OverviewOpen.innerInset)
      content()
    }
    .padding(.top, top)
  }

  private var noun: String {
    switch shownGrouping {
    case .account: "account"
    case .model: "model"
    case .project: "project"
    }
  }

  /// The gap between the totals and the chart. It keeps its height, so the notes in it move nothing.
  private var noteLine: some View {
    HStack(spacing: AIMTheme.sectionSpacing) {
      if shownPeriod == .today {
        Text("Codex account totals, Droid, and provider charts have no hourly data.")
          .aimText(.secondary).lineLimit(1)
          .help(OverviewHour.missingNote)
      }
      Spacer(minLength: 0)
      updateNote
    }
    .frame(height: 18)
  }

  /// Shows only when saved numbers are on screen and a read runs on.
  private var updateNote: some View {
    ZStack {
      if model.usageHistoryRefreshFailed, (dataset?.yearTokens ?? 0) > 0 {
        Text("Refresh failed. Showing saved usage.").aimText(.secondary).lineLimit(1)
      } else if model.isUsageHistoryLoading, slow, (dataset?.yearTokens ?? 0) > 0 {
        Text("Saved usage, updating…").aimText(.secondary).lineLimit(1)
          .help("These numbers were saved earlier. Switch is reading recent activity and updates them when it finishes.")
          .transition(.opacity)
      }
    }
    .animation(AIMMotion.fade(OverviewPhase.fade), value: model.isUsageHistoryLoading && slow)
  }

  /// The totals on the left and the two filters on the right, on one line.
  private var head: some View {
    // A zero found mid-read or after a failed read is not a real zero.
    let unknown = dataset == nil || ((reading || failed) && dataset?.totals.tokens == 0)
    let totals = unknown ? nil : dataset?.totals
    let loading = unknown && reading && !slow
    let pending: String? = unknown ? (reading ? "Still reading" : "Couldn't be read") : nil
    return OverviewHeadLayout {
      HStack(alignment: .top, spacing: OverviewHeadLayout.factGap) {
        OverviewFact(label: "Tokens", value: totals.map { UsagePresentation.formatTokens($0.tokens) },
          detail: pending ?? (shownPeriod == .today ? "Today so far" : "In the last \(shownPeriod.days) days"),
          minWidth: 56, loading: loading)
        OverviewFact(label: "Estimated cost", value: totals?.costUSD.map(UsagePresentation.formatCurrency),
          detail: pending ?? "API-rate estimate, not billed", minWidth: 84, loading: loading)
        OverviewFact(label: "Active accounts", value: totals.map { "\($0.activeAccounts)" },
          detail: pending ?? (shownPeriod == .today ? "With usage today" : "With usage in this period"),
          minWidth: 84, loading: loading)
        OverviewFact(label: shownPeriod == .today ? "Busiest hour" : "Busiest day",
          value: totals?.busiestDay.map(shownPeriod == .today ? OverviewHour.label : OverviewDay.short),
          detail: pending ?? totals.map { $0.busiestDay == nil ? "No usage yet" : "\(UsagePresentation.formatTokens($0.busiestDayTokens)) tokens" } ?? "",
          minWidth: 68, loading: loading)
      }
      HStack(spacing: AIMTheme.rowSpacing) {
        AIMSegmentedPicker(
          options: [UsagePeriod.today, .week, .month], selection: $period, accessibilityLabel: "Period"
        ) {
          switch $0 {
          case .today: "Today"
          case .week: "Week"
          default: "Month"
          }
        }
        AIMSegmentedPicker(
          options: UsageGrouping.allCases, selection: $grouping, accessibilityLabel: "Group by"
        ) {
          switch $0 {
          case .account: "Accounts"
          case .model: "Models"
          case .project: "Projects"
          }
        }
      }
    }
  }

  /// A chart in a slot of fixed height, so loading and an empty group never move the page. A `bleed`
  /// chart spans the window's content from edge to edge; its labels keep the text margin.
  private func slot<Chart: View>(
    order: Int, height: CGFloat?, waffle: Bool = false, bleed: Bool = false,
    hasData: (OverviewDataset) -> Bool, waiting: String,
    empty: String? = nil, @ViewBuilder chart: @escaping (OverviewDataset) -> Chart
  ) -> some View {
    // With tokens in the period, an empty grouping is final: its own text explains it, not "still reading".
    let phase = OverviewPhase.resolve(
      hasData: dataset.map(hasData), revealed: revealed >= order,
      reading: reading && (dataset?.totals.tokens ?? 0) == 0, slow: slow, failed: failed,
      waiting: waiting, empty: empty ?? dataset?.emptyText ?? "")
    return OverviewSlot(dataset: dataset, phase: phase, height: height, waffle: waffle, bleed: bleed, chart: chart)
      // Out of the scroll page's margin, or in to the text margin.
      .padding(.horizontal, bleed ? -AIMTheme.pageMargin : OverviewOpen.innerInset)
      .uiLint(.item)
  }
}

/// The totals and the filters share one line, their bottoms level; a narrow page puts the filters
/// under the totals. The width alone decides, so a new number never moves the filters.
private struct OverviewHeadLayout: Layout {
  static let factGap: CGFloat = 34
  private static let height: CGFloat = 48, gap: CGFloat = 24, rowGap: CGFloat = 12
  /// The least the four totals need.
  private static let factsWidth: CGFloat = 394

  private func stacks(_ width: CGFloat, _ filters: CGSize) -> Bool {
    width < Self.factsWidth + Self.gap + filters.width
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 916, filters = subviews[1].sizeThatFits(.unspecified)
    return CGSize(width: width, height: Self.height + (stacks(width, filters) ? Self.rowGap + filters.height : 0))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let filters = subviews[1].sizeThatFits(.unspecified), stacked = stacks(bounds.width, filters)
    let room = stacked ? bounds.width : bounds.width - filters.width - Self.gap
    subviews[0].place(
      at: CGPoint(x: bounds.minX, y: bounds.minY + Self.height), anchor: .bottomLeading,
      proposal: ProposedViewSize(width: room, height: nil))
    subviews[1].place(
      at: CGPoint(x: stacked ? bounds.minX : bounds.maxX, y: bounds.maxY),
      anchor: stacked ? .bottomLeading : .bottomTrailing, proposal: .unspecified)
  }
}

/// A chart's frame: the chart when it has data, a skeleton for a moment, or a line of text that says
/// why there is no chart. All three keep the same size and cross-fade in place. A nil height sizes
/// the chart itself.
private struct OverviewSlot<Chart: View>: View {
  let dataset: OverviewDataset?
  let phase: OverviewPhase
  let height: CGFloat?
  var waffle = false
  /// The chart runs edge to edge; the block that stands in for it keeps the text margin.
  var bleed = false
  let chart: (OverviewDataset) -> Chart

  var body: some View {
    ZStack {
      if let dataset, phase == .chart {
        chart(dataset).transition(.opacity)
      } else {
        placeholder.padding(.horizontal, bleed ? OverviewOpen.inset : 0).transition(.opacity)
      }
    }
    .animation(AIMMotion.fade(OverviewPhase.fade), value: phase)
    .frame(maxWidth: .infinity)
    .frame(height: height)
  }

  @ViewBuilder private var placeholder: some View {
    let block = ZStack {
      if case .note(let text) = phase {
        RoundedRectangle(cornerRadius: AIMTheme.tileRadius, style: .continuous).fill(AIMTheme.tileFill)
        Text(text).aimText(.secondary).multilineTextAlignment(.center)
          .padding(.horizontal, 24)
      } else {
        AIMSkeleton()
      }
    }
    .accessibilityElement(children: .combine)
    if waffle {
      // The waffle sizes itself from its width: the same split, with nothing in it, keeps the height.
      OverviewWaffleSplit { Color.clear; Color.clear }.background(block)
    } else if height == nil {
      // The heatmap sizes itself from its width: keep its grid shape and legend row while empty.
      VStack(spacing: OverviewHeatmap.legendSpacing) {
        block.aspectRatio(OverviewHeatmap.aspect, contentMode: .fit)
        Color.clear.frame(height: OverviewHeatmap.legendHeight)
      }
    } else {
      block
    }
  }
}

/// One total: its name, then the number. What the number means is in the tooltip and in VoiceOver.
private struct OverviewFact: View {
  let label: String
  let value: String?
  let detail: String
  /// Room for a usual number, so a new one does not push the totals after it.
  let minWidth: CGFloat
  let loading: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label).aimText(.secondary).lineLimit(1)
      Text(value ?? "–").aimText(.title).monospacedDigit().lineLimit(1)
        // Mount the first real number directly. Roll only between two available values.
        .aimRolling(value).id(value != nil).uiLint(.number)
        .opacity(loading ? 0 : 1)
        .overlay(alignment: .leading) {
          if loading { AIMSkeleton().frame(width: 52, height: 15) }
        }
    }
    .frame(minWidth: minWidth, alignment: .leading)
    .contentShape(Rectangle())
    .help(value.map { "\($0). \(detail)" } ?? detail)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label)
    .accessibilityValue(loading ? "Loading" : [value ?? "Not available", detail].filter { !$0.isEmpty }.joined(separator: ", "))
  }
}

// MARK: - Empty state

private struct OverviewEmptyCard: View {
  @ObservedObject var model: AccountViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
      Text("Add your first account").aimText(.section).accessibilityAddTraits(.isHeader)
      Text(AccountViewModel.noLiveLoginText).aimText(.secondary)
      AIMButton(title: "Add Account", icon: .plus, tone: .primary, disabled: model.isBusy) {
        Task { await model.beginAddAccount() }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, OverviewOpen.innerInset)
  }
}
