import AIManagerCore
import SwiftUI
import SwitchAppModel

enum UsagePresentation {
  struct Fact: Identifiable, Equatable {
    let label: String
    let value: String
    var help: String? = nil
    var id: String { label }
  }

  struct ActivityDay: Identifiable, Equatable {
    let date: Date
    let tokens: Int64
    var id: Date { date }
  }

  static func accountFacts(_ snapshot: CodexAccountUsageSnapshot) -> [Fact] {
    var facts: [Fact] = []
    if let allowed = snapshot.rateLimits?.ordinaryUsageAllowed {
      facts.append(Fact(label: "Ordinary usage", value: allowed ? "Available" : "Restricted"))
    }
    if snapshot.account != nil {
      facts.append(Fact(label: "Authentication", value: "Signed in"))
    } else if let required = snapshot.requiresOpenAIAuthentication {
      facts.append(Fact(
        label: "Authentication", value: required ? "Sign-in required" : "Not required"))
    }
    if let fact = resetCreditsFact(snapshot.extras?.resetCredits) { facts.append(fact) }
    if let balance = snapshot.extras?.creditsBalance, !hasBucketCredits(snapshot),
       let text = CodexCreditsText.text(balance: balance) {
      facts.append(Fact(label: "Credits", value: text))
    }
    return facts
  }

  /// "Reset credits: 2" with the soonest expiry; the tooltip lists every expiry.
  static func resetCreditsFact(_ credits: CodexResetCredits?) -> Fact? {
    credits.map { Fact(label: "Reset credits", value: $0.summary, help: $0.expiryList) }
  }

  private static func hasBucketCredits(_ snapshot: CodexAccountUsageSnapshot) -> Bool {
    let buckets = [snapshot.rateLimits?.defaultBucket].compactMap { $0 }
      + (snapshot.rateLimits.map { Array($0.buckets.values) } ?? [])
    return buckets.contains { credits($0.credits) != nil }
  }

  static func summaryFacts(_ summary: CodexUsageSummarySnapshot?) -> [Fact] {
    guard let summary else { return [] }
    var facts: [Fact] = []
    if let value = summary.lifetimeTokens {
      facts.append(Fact(label: "Lifetime", value: formatTokens(value)))
    }
    if let value = summary.peakDailyTokens {
      facts.append(Fact(label: "Peak day", value: formatTokens(value)))
    }
    if let value = summary.currentStreakDays {
      facts.append(Fact(label: "Current streak", value: formatDays(value)))
    }
    if let value = summary.longestStreakDays {
      facts.append(Fact(label: "Longest streak", value: formatDays(value)))
    }
    if let value = summary.longestRunningTurnSeconds {
      facts.append(Fact(label: "Longest turn", value: formatDuration(value)))
    }
    return facts
  }

  static func credits(_ credits: CodexCreditsSnapshot?) -> String? {
    guard let credits else { return nil }
    if credits.unlimited == true { return "Unlimited" }
    if let balance = nonempty(credits.balance) {
      // Codex sends a fixed-point string such as "796.4009760000".
      return CodexCreditsText.text(balance: balance) ?? balance
    }
    if let hasCredits = credits.hasCredits { return hasCredits ? "Available" : "None" }
    return nil
  }

  static func spendControl(_ reached: Bool?) -> String? {
    reached.map { $0 ? "Reached" : "Not reached" }
  }

  static func hasWindow(_ window: CodexRateLimitWindowSnapshot?) -> Bool {
    window?.usedPercent != nil
  }

  static func hasContent(_ bucket: CodexRateLimitBucketSnapshot) -> Bool {
    hasWindow(bucket.primary) || hasWindow(bucket.secondary) || credits(bucket.credits) != nil
      || spendControl(bucket.spendControlReached) != nil
  }

  static func hasRateLimits(_ bucket: CodexRateLimitBucketSnapshot) -> Bool {
    hasWindow(bucket.primary) || hasWindow(bucket.secondary)
  }

  static func emptyUsageTitle(failure: String?, needsSignIn: Bool) -> String {
    if needsSignIn { return "Sign in to see usage" }
    return failure.map { "Couldn't check usage: \($0)" } ?? "Not checked yet"
  }

  static func activityDays(
    _ rows: [CodexDailyUsageSnapshot],
    endingAt endDate: Date,
    dayCount: Int
  ) -> [ActivityDay] {
    let calendar = activityCalendar
    let end = calendar.startOfDay(for: endDate)
    let count = min(max(dayCount, 1), 366)
    let start = calendar.date(byAdding: .day, value: -(count - 1), to: end) ?? end
    var tokensByDay: [Date: Int64] = [:]
    for row in rows {
      guard let startDate = nonempty(row.startDate),
            let date = activityDate(startDate),
            let tokens = row.tokens,
            date >= start,
            date <= end
      else { continue }
      let value = max(0, tokens)
      let current = tokensByDay[date, default: 0]
      let (sum, overflow) = current.addingReportingOverflow(value)
      tokensByDay[date] = overflow ? Int64.max : sum
    }
    return (0..<count).compactMap { offset in
      guard let date = calendar.date(byAdding: .day, value: offset, to: start) else { return nil }
      return ActivityDay(date: date, tokens: tokensByDay[date, default: 0])
    }
  }

  static func exactTokens(_ value: Int64) -> String {
    value.grouped
  }

  static func activityWeeks(for days: [ActivityDay]) -> [[ActivityDay?]] {
    guard let first = days.first else { return [] }
    let weekday = activityCalendar.component(.weekday, from: first.date)
    var padded = Array(repeating: Optional<ActivityDay>.none, count: weekday - 1)
    padded.append(contentsOf: days.map(Optional.some))
    while !padded.count.isMultiple(of: 7) { padded.append(nil) }
    return stride(from: 0, to: padded.count, by: 7).map {
      Array(padded[$0..<$0 + 7])
    }
  }

  static func nonempty(_ value: String?) -> String? {
    guard let value else { return nil }
    let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return result.isEmpty ? nil : result
  }

  static func formatTokens(_ value: Int64, locale: Locale = Fmt.locale()) -> String {
    value.formatted(.number.notation(.compactName).locale(locale))
  }

  /// Always US dollars in US style, whatever the number format.
  static func formatCurrency(_ value: Double) -> String {
    if value >= 1_000 {
      return "$" + (value / 1_000).formatted(
        .number.precision(.fractionLength(0...1)).locale(Fmt.usEnglish)) + "K"
    }
    return "$" + value.formatted(
      .number.precision(.fractionLength(value < 10 ? 0...2 : 0...0)).locale(Fmt.usEnglish))
  }

  private static func formatDays(_ value: Int64) -> String {
    "\(value) day\(value == 1 ? "" : "s")"
  }

  private static func formatDuration(_ seconds: Int64) -> String {
    Duration.seconds(seconds).formatted(
      .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
  }

  private static let activityCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
  }()

  private static func activityDate(_ value: String) -> Date? {
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3,
          let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
          let date = activityCalendar.date(from: DateComponents(
            calendar: activityCalendar, timeZone: activityCalendar.timeZone,
            year: year, month: month, day: day))
    else { return nil }
    let components = activityCalendar.dateComponents([.year, .month, .day], from: date)
    return components.year == year && components.month == month && components.day == day
      ? date : nil
  }
}

struct UsageActivityCalendar: View {
  /// The remembered activity range (UserDefaults), shared by every account.
  static let periodKey = "usageTokenPeriod"
  let rows: [CodexDailyUsageSnapshot]
  @ObservedObject var model: AccountViewModel
  /// This account's own token history for the split bar (`accountSplit`), so it counts what the heatmap counts.
  var split: ClaudeActivitySummary? = nil

  /// The account's own token_usage summary when some day in it has a split. Nil hides the bar: the
  /// all-accounts split already shows in the activity card below.
  static func accountSplit(_ activity: [String: ClaudeActivitySummary], accountID: UUID) -> ClaudeActivitySummary? {
    activity[accountID.uuidString.lowercased()].flatMap { $0.history.values.contains { TokenKind.isSplit($0.counts) } ? $0 : nil }
  }
  @AppStorage(UsageActivityCalendar.periodKey) private var storedPeriod = CodexTokenPeriod.yearly.rawValue
  @State private var selectedDate: Date?
  @State private var projects: [CodexProjectDailyActivity] = []
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var period: CodexTokenPeriod { CodexTokenPeriod(rawValue: storedPeriod) ?? .yearly }

  private var splitTitle: String {
    let name = switch period {
    case .today, .yesterday: period.label
    case .weekly: "Last 7 days"
    case .monthly: "Last 30 days"
    case .yearly: "Last 365 days"
    }
    return "\(name) by type"
  }

  var body: some View {
    let range = period.dateRange(endingAt: Date())
    let endDate = range?.upperBound ?? Date()
    let days = UsagePresentation.activityDays(rows, endingAt: endDate, dayCount: period.dayCount)
    let maximumTokens = days.lazy.map(\.tokens).max() ?? 0
    let selectedDay = days.first { $0.date == selectedDate }
    let weeks = UsagePresentation.activityWeeks(for: days)
    VStack(alignment: .leading, spacing: AIMTheme.sectionSpacing) {
      TokenStatistic(
        period: period,
        tokens: period.tokens(in: rows, endingAt: Date()),
        price: model.apiPrice, selected: selectedDay)
      if period.dayCount <= 7 {
        HStack(spacing: 6) {
          ForEach(days) { day in
            VStack(spacing: 5) {
              Text(day.date.formatted(.dateTime.weekday(.narrow)))
                .aimText(.secondary)
              ActivityCell(
                day: day, maximumTokens: maximumTokens,
                selected: selectedDate == day.date, size: 18
              ) { selectedDate = day.date }
            }
          }
          Spacer()
        }
      } else {
        // The calendar shrinks its cells to fit narrow windows.
        ViewThatFits(in: .horizontal) {
          ForEach([cellSize, 8, 7, 6, 5], id: \.self) { size in
            HStack(alignment: .top, spacing: 0) {
              ActivityHeatmap(weeks: weeks, maximumTokens: maximumTokens,
                selectedDate: selectedDate, size: size) { selectedDate = $0 }
              Spacer(minLength: 0)
            }
          }
        }
      }
      if let range, let counts = split?.counts(from: range.lowerBound, through: range.upperBound),
         TokenKind.isSplit(counts) {
        TokenSplitBar(title: splitTitle, counts: counts)
      }
      if !projects.isEmpty {
        VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
          Text("Projects in this Codex home")
            .aimText(.body)
            .help("Recorded from local conversation token events. These shared-home totals are separate from account usage.")
          ForEach(projects, id: \.project) { project in
            HStack(spacing: AIMTheme.sectionSpacing) {
              if project.project.hasPrefix("/") {
                AIMCopyablePath(path: project.project)
              } else { Text(project.project).aimText(.body) }
              Spacer()
              Text("\(UsagePresentation.exactTokens(project.tokens)) tokens")
                .aimText(.secondary).monospacedDigit()
              if !project.isComplete {
                AIMIcon(name: .info).aimFont(.secondary).foregroundStyle(AIMTheme.amber)
                  .help("Some source records are incomplete. Previously recorded totals were retained.")
              }
            }
          }
        }
      }
    }
    .animation(reduceMotion ? nil : .easeOut(duration: AIMMotion.state), value: period)
    .onChange(of: storedPeriod) { _, _ in
      if let selectedDate, !days.contains(where: { $0.date == selectedDate }) {
        self.selectedDate = nil
      }
    }
    .onChange(of: model.selectedAccountID) { _, _ in
      selectedDate = nil
      projects = []
    }
    .task(id: selectedDate) {
      projects = []
      guard let selectedDate else { return }
      let result = await model.projectActivity(on: selectedDate)
      guard !Task.isCancelled else { return }
      projects = result
    }
  }

  private var cellSize: CGFloat { period == .yearly ? 9 : 13 }
}

struct ActivityHeatmap: View {
  let weeks: [[UsagePresentation.ActivityDay?]]
  let maximumTokens: Int64
  let selectedDate: Date?
  let size: CGFloat
  let select: (Date) -> Void
  @State private var hovered = CGPoint.zero
  @State private var pointerInside = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.isEnabled) private var isEnabled

  private var pitch: CGFloat { size + 3 }
  func day(at point: CGPoint) -> UsagePresentation.ActivityDay? {
    guard point.x >= 15, point.y >= 0 else { return nil }
    let column = Int((point.x - 15) / pitch), row = Int(point.y / pitch)
    guard weeks.indices.contains(column), (0..<7).contains(row),
      (point.x - 15).truncatingRemainder(dividingBy: pitch) < size,
      point.y.truncatingRemainder(dividingBy: pitch) < size else { return nil }
    return weeks[column][row]
  }

  func selection(after key: KeyEquivalent) -> Date? {
    let days = weeks.flatMap { $0 }.compactMap { $0 }
    guard !days.isEmpty else { return nil }
    let offset: Int
    switch key {
    case .leftArrow: offset = -7
    case .rightArrow: offset = 7
    case .upArrow: offset = -1
    case .downArrow: offset = 1
    default: return nil
    }
    let index = days.firstIndex { $0.date == selectedDate } ?? days.count - 1
    return days[min(max(index + offset, 0), days.count - 1)].date
  }

  var body: some View {
    let hoverDay = pointerInside && isEnabled ? day(at: hovered) : nil
    Canvas { context, _ in
      for row in [1, 3, 5] {
        context.draw(Text(row == 1 ? "M" : row == 3 ? "W" : "F")
          .font(AIMTextRole.secondary.font).foregroundStyle(.secondary),
          at: CGPoint(x: 5, y: CGFloat(row) * pitch + size / 2))
      }
      for (column, week) in weeks.enumerated() {
        for (row, day) in week.enumerated() {
          guard let day else { continue }
          let rect = CGRect(x: 15 + CGFloat(column) * pitch, y: CGFloat(row) * pitch,
                            width: size, height: size)
          let path = Path(roundedRect: rect, cornerRadius: max(1, size * 0.18))
          let intensity = maximumTokens > 0
            ? 0.24 + 0.70 * sqrt(Double(day.tokens) / Double(maximumTokens)) : 0
          context.fill(path, with: .color(day.tokens > 0
            ? AIMTheme.green.opacity(intensity) : AIMTheme.track))
          if selectedDate == day.date {
            context.stroke(path, with: .color(.primary), lineWidth: 1)
          }
        }
      }
    }
    .frame(width: 15 + CGFloat(weeks.count) * pitch - 3, height: 7 * pitch - 3)
    .uiLint(.item)
    .overlay(alignment: .topLeading) {
      RoundedRectangle(cornerRadius: max(1, size * 0.18))
        .fill(Color.primary).frame(width: size, height: size)
        .opacity(hoverDay == nil ? 0 : 0.07)
        .offset(x: 15 + floor(max(0, hovered.x - 15) / pitch) * pitch,
                y: floor(max(0, hovered.y) / pitch) * pitch)
        .allowsHitTesting(false)
    }
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      switch phase {
      case .active(let point):
        pointerInside = isEnabled && day(at: point) != nil
        if pointerInside { hovered = point }
      case .ended: pointerInside = false
      }
    }
    .gesture(SpatialTapGesture().onEnded { event in
      if isEnabled, let day = day(at: event.location) { select(day.date) }
    })
    .help(hoverDay.map {
      "\($0.date.formatted(date: .complete, time: .omitted)): \(UsagePresentation.exactTokens($0.tokens)) tokens"
    } ?? "Daily token activity. Select a day for details.")
    .focusable()
    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { event in
      guard isEnabled, let date = selection(after: event.key) else { return .ignored }
      select(date)
      return .handled
    }
    .accessibilityRepresentation {
      HStack(alignment: .top, spacing: 3) {
        ForEach(Array(weeks.enumerated()), id: \.offset) { _, week in
          VStack(spacing: 3) {
            ForEach(Array(week.enumerated()), id: \.offset) { _, day in
              if let day {
                Button { select(day.date) } label: { Color.clear.frame(width: size, height: size) }
                  .buttonStyle(.plain)
                  .accessibilityLabel(day.date.formatted(date: .complete, time: .omitted))
                  .accessibilityValue("\(UsagePresentation.exactTokens(day.tokens)) tokens")
                  .accessibilityAddTraits(selectedDate == day.date ? .isSelected : [])
              } else {
                Color.clear.frame(width: size, height: size).accessibilityHidden(true)
              }
            }
          }
        }
      }.padding(.leading, 15)
    }
  }
}

private struct ActivityCell: View {
  let day: UsagePresentation.ActivityDay
  let maximumTokens: Int64
  let selected: Bool
  let size: CGFloat
  let select: () -> Void
  private var fill: Color {
    guard day.tokens > 0, maximumTokens > 0 else {
      return AIMTheme.track
    }
    let intensity = 0.24 + 0.70 * sqrt(Double(day.tokens) / Double(maximumTokens))
    return AIMTheme.green.opacity(intensity)
  }

  var body: some View {
    Button(action: select) {
      RoundedRectangle(cornerRadius: max(1, size * 0.18))
        .fill(fill)
        .overlay {
          if selected {
            RoundedRectangle(cornerRadius: max(1, size * 0.18)).stroke(Color.primary, lineWidth: 1)
          }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .uiLint(.item)
    }
    .buttonStyle(.plain)
    .help("\(day.date.formatted(date: .complete, time: .omitted)): \(UsagePresentation.exactTokens(day.tokens)) tokens")
    .accessibilityLabel(day.date.formatted(date: .complete, time: .omitted))
    .accessibilityValue("\(UsagePresentation.exactTokens(day.tokens)) tokens")
  }
}

/// Rows in the Accounts usage section, including providers that report several named quota buckets.
@MainActor
struct UsagePanelContent {
  struct WindowRow: Identifiable, Equatable {
    let window: UsageWindow
    let dragKey: String
    var id: String { window.id }
  }

  struct WindowGroup: Identifiable {
    /// An ungrouped provider or monthly-credit row has no bucket key or heading.
    var id: String?
    var title: String?
    var model: String?
    var plan: String?
    var credits: String?
    var creditsKey: String?
    var spendControl: String?
    let rows: [WindowRow]
  }

  var groups: [WindowGroup] = []
  var hiddenRowIDs: [String] = []
  var cost: UsageCost?
  var charts: [UsageChart] = []
  var sections: [UsageSection] = []
  var facts: [UsagePresentation.Fact] = []
  var showsUnavailableLimits = false
  var fetchedAt: Date?
  var hasUsage: Bool { fetchedAt != nil }

  init(state: ProviderUsageState?, needsSignIn: Bool) {
    guard !needsSignIn, let state else { return }
    if let snapshot = state.codexSnapshot {
      let main = snapshot.rateLimits.flatMap(MenuBarUsageSnapshot.mainBucket)
      for (key, bucket) in Self.limitBuckets(snapshot) {
        let modelKey = bucket == main ? nil : key
        let rows = bucket.windowRows(idPrefix: "\(key)/").map { row in
          WindowRow(window: row.usage, dragKey: MenuBarUsageSnapshot.codexKey(row.window, in: bucket, id: modelKey))
        }
        groups.append(WindowGroup(id: key, title: Self.title(of: bucket, key: key),
          model: bucket.model, plan: CodexPlanNames.display(UsagePresentation.nonempty(bucket.plan)),
          credits: UsagePresentation.credits(bucket.credits),
          creditsKey: MenuBarUsageSnapshot.codexCreditsKey(bucket, id: modelKey),
          spendControl: UsagePresentation.spendControl(bucket.spendControlReached), rows: rows))
        hiddenRowIDs += ["\(key)/primary", "\(key)/secondary"]
      }
      if let window = snapshot.extras?.monthlyCredits?.window {
        groups.append(WindowGroup(rows: [WindowRow(window: window, dragKey: window.title)]))
        hiddenRowIDs.append(window.id)
      }
      facts = UsagePresentation.accountFacts(snapshot) + UsagePresentation.summaryFacts(snapshot.usage)
      if !groups.isEmpty {
        fetchedAt = snapshot.fetchedAt
        showsUnavailableLimits = groups.allSatisfy { $0.rows.isEmpty }
      }
    } else if let usage = state.usage, usage.availability != .noPlan {
      cost = usage.cost.flatMap { ProviderCostRow.hasContent($0) ? $0 : nil }
      charts = usage.charts
      sections = usage.sections
      guard usage.windows.contains(where: { $0.usedPercent != nil }) || cost != nil
              || !sections.isEmpty || !charts.isEmpty else { return }
      if !usage.windows.isEmpty {
        groups = [WindowGroup(rows: usage.windows.map { WindowRow(window: $0, dragKey: $0.title) })]
      }
      hiddenRowIDs = usage.windows.map(\.id)
      fetchedAt = usage.fetchedAt
    }
  }

  private static func limitBuckets(_ snapshot: CodexAccountUsageSnapshot) -> [(String, CodexRateLimitBucketSnapshot)] {
    var result: [(String, CodexRateLimitBucketSnapshot)] = []
    var seen = Set<String>()
    if let limits = snapshot.rateLimits {
      if let bucket = limits.defaultBucket {
        let key = bucket.id ?? "default"
        if UsagePresentation.hasContent(bucket) {
          seen.insert(key)
          result.append((key, bucket))
        }
      }
      for (key, bucket) in limits.buckets.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
        let identity = bucket.id ?? key
        guard seen.insert(identity).inserted else { continue }
        if UsagePresentation.hasContent(bucket) { result.append((key, bucket)) }
      }
    }
    // Model buckets such as Spark from the ChatGPT backend, when the app-server did not list them.
    let titles = Set(result.map { Self.title(of: $0.1, key: $0.0) })
    for bucket in snapshot.extras?.additionalBuckets ?? [] {
      let key = MenuBarUsageSnapshot.codexExtraID(bucket)
      guard seen.insert(key).inserted, !titles.contains(Self.title(of: bucket, key: key)) else { continue }
      result.append((key, bucket))
    }
    return result
  }

  static func title(of bucket: CodexRateLimitBucketSnapshot, key: String) -> String {
    CodexBucketNaming.title(id: bucket.id, name: bucket.name, model: bucket.model, fallback: key)
  }
}

struct UsageUnavailableRow: View {
  let text: String
  var body: some View {
    ProviderWindowMeter(window: UsageWindow(id: "usage", title: "Usage", usedPercent: nil),
      providerID: .codex, now: Date()).help(text)
  }
}

struct EmptyUsageHeader: View {
  let reason: String
  var help: String? = nil
  let isRefreshing: Bool
  let disabled: Bool
  let refresh: () -> Void
  let copy: () -> Void

  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      Text(reason).aimText(.secondary).lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .trailing).help(help ?? reason)
      if let help { HelpMark(text: help) }
      AIMIconButton(icon: .refresh, label: "Check again", disabled: disabled || isRefreshing, action: refresh)
      AIMIconButton(icon: .copy, label: "Copy reason", action: copy)
    }
    .foregroundStyle(.secondary)
  }
}

/// A missing value keeps the real bar's four-point frame.
struct DottedUsageTrack: View {
  var body: some View {
    Canvas { context, size in
      var path = Path()
      path.move(to: CGPoint(x: 0, y: size.height / 2))
      path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
      context.stroke(path, with: .color(AIMTheme.track),
        style: StrokeStyle(lineWidth: 4, lineCap: .butt, dash: [4, 3]))
    }
    .frame(height: 4)
    .clipShape(Capsule())
    .accessibilityHidden(true)
  }
}

/// The Daily activity period, in the card's title row. It shares the remembered period with the calendar.
struct TokenPeriodPicker: View {
  @AppStorage(UsageActivityCalendar.periodKey) private var stored = CodexTokenPeriod.yearly.rawValue

  var body: some View {
    // Five periods are too many for a segmented control, so they sit in a pop-up menu.
    AIMPopUp(
      options: CodexTokenPeriod.allCases,
      selection: Binding(get: { CodexTokenPeriod(rawValue: stored) ?? .yearly }, set: { stored = $0.rawValue }),
      accessibilityLabel: "Token period", label: \.label)
  }
}

private struct TokenStatistic: View {
  let period: CodexTokenPeriod
  let tokens: Int64
  let price: CodexAPIPrice?
  /// The day picked in the calendar, shown on the right.
  var selected: UsagePresentation.ActivityDay?

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: AIMTheme.rowSpacing) {
      Text(UsagePresentation.formatTokens(tokens))
        .aimText(.body)
        .monospacedDigit()
      Text("tokens").aimText(.secondary)
      if let price {
        Text("·").aimText(.secondary)
        Text("≈\(UsagePresentation.formatCurrency(price.inputEquivalent(for: tokens))) API input rate")
          .aimText(.secondary)
          .lineLimit(1)
          .help("≈\(UsagePresentation.formatCurrency(price.inputEquivalent(for: tokens))) API input rate")
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      if let selected {
        Text(selected.date.formatted(date: .abbreviated, time: .omitted)).aimText(.secondary)
        Text("\(UsagePresentation.exactTokens(selected.tokens)) tokens").aimText(.body).monospacedDigit()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(period.label)
    .accessibilityValue(detail + (selected.map {
      ". Selected \($0.date.formatted(date: .complete, time: .omitted)): \(UsagePresentation.exactTokens($0.tokens)) tokens"
    } ?? ""))
    .help(detail)
  }

  private var detail: String {
    var value = "\(UsagePresentation.exactTokens(tokens)) tokens"
    guard let price else { return value }
    value += ". API equivalents for \(price.model): "
      + "input \(UsagePresentation.formatCurrency(price.inputEquivalent(for: tokens))), "
      + "cached input \(price.cachedInputEquivalent(for: tokens).map(UsagePresentation.formatCurrency) ?? "unavailable"), "
      + "output \(UsagePresentation.formatCurrency(price.outputEquivalent(for: tokens))). "
      + "These are rate comparisons, not billed spend."
    return value
  }
}

struct UsageFact: View {
  let label: String
  let value: String
  var help: String? = nil
  var body: some View {
    LabeledContent {
      Text(value).aimText(.secondary).monospacedDigit()
    } label: {
      Text(label).aimText(.body)
    }
    .help(help.map { "\(label): \(value). \($0)" } ?? "\(label): \(value)")
  }
}

/// One fact of a grouped form: the label in Body and the value on the trailing side. Paths use
/// the monospaced Secondary style and copy on click.
struct DetailRow: View {
  let label: String, value: String
  var body: some View {
    LabeledContent {
      // Paths use the system monospaced font; other values read in the system font.
      if value.hasPrefix("/") || value.hasPrefix("~/") {
        AIMCopyablePath(path: value)
      } else {
        Text(value).aimText(.secondary).lineLimit(1).truncationMode(.middle)
          .textSelection(.enabled).help(value)
      }
    } label: {
      Text(label).aimText(.body)
    }
  }
}
