import AIManagerCore
import SwiftUI

// The dates Home shows: Today, Week and Month as segments, then a calendar button whose popover has
// the long presets and a custom range. Days are the history's UTC `yyyy-MM-dd` days.

// MARK: - Range

enum OverviewRange: Hashable, Sendable {
  case today, week, month, sixMonths, year, all
  /// Both days included, oldest first.
  case custom(from: String, through: String)

  static let segments: [OverviewRange] = [.today, .week, .month]
  static let presets: [OverviewRange] = [.sixMonths, .year, .all]
  private static let separator = ".."

  init(_ period: UsagePeriod) {
    switch period {
    case .today: self = .today
    case .week: self = .week
    case .month: self = .month
    case .year: self = .year
    }
  }

  /// The saved form. The first four match the `UsagePeriod` names older versions saved.
  init?(saved: String) {
    switch saved {
    case "today": self = .today
    case "week": self = .week
    case "month": self = .month
    case "year": self = .year
    case "sixMonths": self = .sixMonths
    case "all": self = .all
    default:
      let days = saved.components(separatedBy: Self.separator)
      guard days.count == 2, days[0] <= days[1],
            days.allSatisfy({ day in OverviewDates.epoch(valid: day) != nil }) else { return nil }
      self = .custom(from: days[0], through: days[1])
    }
  }

  var saved: String {
    switch self {
    case .today: "today"
    case .week: "week"
    case .month: "month"
    case .year: "year"
    case .sixMonths: "sixMonths"
    case .all: "all"
    case .custom(let from, let through): from + Self.separator + through
    }
  }

  /// Chosen in the calendar, so its labels name dates, never weekdays.
  var isDated: Bool { !Self.segments.contains(self) }

  /// The period the summary is filed under. Month carries the ranges that have no period of their own.
  var period: UsagePeriod {
    switch self {
    case .today: .today
    case .week: .week
    case .year: .year
    case .month, .sixMonths, .all, .custom: .month
    }
  }

  /// The days to ask the history for. Nil: the period's own days. An empty start: the first saved day.
  func bounds(today: String) -> (from: String?, through: String?) {
    switch self {
    case .today, .week, .month, .year: return (nil, nil)
    case .sixMonths: return (OverviewDates.sixMonthsStart(today: today), today)
    case .all: return ("", today)
    case .custom(let from, let through):
      let end = min(through, today)
      return (min(from, end), end)
    }
  }

  var title: String {
    switch self {
    case .today: "Today"
    case .week: "Week"
    case .month: "Month"
    case .sixMonths: "Last 6 months"
    case .year: "Last year"
    case .all: "All time"
    case .custom(let from, let through): OverviewDates.span(from, through)
    }
  }

  /// Completes a sentence: "No usage in the last 7 days".
  var phrase: String {
    switch self {
    case .today: "today"
    case .week: "in the last 7 days"
    case .month: "in the last 30 days"
    case .sixMonths: "in the last 6 months"
    case .year: "in the last year"
    case .all: "in all saved history"
    case .custom(let from, let through): from == through ? "on \(title)" : "in \(title)"
    }
  }
}

enum OverviewDates {
  /// Days since 1970 of a real calendar day; nil for text such as "2026-02-31".
  static func epoch(valid day: String) -> Int? {
    OverviewDay.epoch(day).flatMap { name($0) == day ? $0 : nil }
  }

  static func name(_ epoch: Int) -> String {
    ClaudeActivitySummary.dayName(Date(timeIntervalSince1970: Double(epoch) * 86_400))
  }

  static func year(_ day: String) -> String { String(day.prefix(4)) }

  /// "Mar 2, 2025"
  static func dated(_ day: String) -> String { "\(OverviewDay.short(day)), \(year(day))" }

  /// "Nov 1 – Nov 20, 2026", with both years when they differ, or the whole date of one day.
  static func span(_ from: String, _ through: String) -> String {
    if from == through { return OverviewDay.long(from) }
    return "\(year(from) == year(through) ? OverviewDay.short(from) : dated(from)) – \(dated(through))"
  }

  /// Six calendar months that end today: July 2 to January 1.
  static func sixMonthsStart(today: String) -> String {
    guard let end = OverviewDay.epoch(today),
          let back = ClaudeActivity.utc.date(
            byAdding: .month, value: -6, to: Date(timeIntervalSince1970: Double(end) * 86_400)) else { return today }
    return name(Int(back.timeIntervalSince1970 / 86_400) + 1)
  }

  /// Months since year 0, so the next and previous month are one apart.
  static func month(of epoch: Int) -> Int {
    let parts = name(epoch).split(separator: "-").compactMap { Int($0) }
    return parts.count == 3 ? parts[0] * 12 + parts[1] - 1 : 0
  }

  static func firstDay(ofMonth month: Int) -> Int {
    OverviewDay.epoch(String(format: "%04d-%02d-01", month / 12, month % 12 + 1)) ?? 0
  }

  /// A long range is drawn in weeks, then months, so the curves stay readable. Empty: one point a day.
  static func buckets(_ days: Int) -> [Range<Int>] {
    guard days > 45 else { return [] }
    let count = Int((Double(days) / (days <= 200 ? 7 : 30.4)).rounded())
    let cuts = (0...count).map { Int((Double($0 * days) / Double(count)).rounded()) }
    return zip(cuts, cuts.dropFirst()).map { $0..<$1 }
  }
}

// MARK: - Filter

/// The period control: three segments and a calendar button in one track, in the look of
/// `AIMSegmentedPicker`. The button takes the selected fill while a calendar range is on.
struct OverviewDateFilter: View {
  @Binding var range: OverviewRange
  /// The newest day with data, UTC.
  let today: String
  /// The oldest day on screen, which is where "All time" begins.
  let firstShown: String?
  @State private var open = false
  @Namespace private var indicator
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 2) {
      ForEach(OverviewRange.segments, id: \.self) { option in
        Button { select(option) } label: {
          face(selected: range == option) {
            Text(option.title).aimFont(.body).lineLimit(1).padding(.horizontal, 12)
          }
        }
        .buttonStyle(OverviewDateSegmentStyle())
        .accessibilityAddTraits(range == option ? .isSelected : [])
      }
      Button {
        NotificationCenter.default.post(name: OverviewHover.endAll, object: nil)
        open.toggle()
      } label: {
        face(selected: range.isDated) { AIMIcon(name: .calendar).aimFont(.body).frame(width: 32) }
      }
      .buttonStyle(OverviewDateSegmentStyle())
      .help(range.isDated ? range.title : "Choose dates")
      .accessibilityLabel("Choose dates")
      .accessibilityValue(range.isDated ? range.title : "")
      .accessibilityAddTraits(range.isDated ? .isSelected : [])
      .popover(isPresented: $open, arrowEdge: .bottom) {
        OverviewCalendar(range: range, shown: shown, today: OverviewDay.epoch(today) ?? 0) { choice in
          open = false
          select(choice)
        }
      }
    }
    .padding(2)
    .frame(height: AIMTheme.controlHeight)
    .background(AIMTheme.segmentTrack, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    .uiLint(.control)
    .fixedSize()
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Period")
  }

  private func select(_ option: OverviewRange) {
    withAnimation(AIMMotion.move(reduceMotion: reduceMotion)) { range = option }
  }

  private func face<Label: View>(selected: Bool, @ViewBuilder label: () -> Label) -> some View {
    let segment = RoundedRectangle(cornerRadius: 5, style: .continuous)
    return label()
      .foregroundStyle(Color.primary)
      .frame(height: AIMTheme.controlHeight - 4)
      .background {
        if selected {
          segment.fill(AIMTheme.segmentSelected)
            .aimBorder(AIMTheme.controlBorder, in: segment)
            .matchedGeometryEffect(id: "selected", in: indicator)
        }
      }
      .contentShape(segment)
  }

  /// The days the calendar marks: those of a calendar range only.
  private var shown: ClosedRange<Int>? {
    guard range.isDated, let end = OverviewDay.epoch(today) else { return nil }
    if range == .year { return (end - UsagePeriod.year.days + 1)...end }
    let bounds = range.bounds(today: today)
    let from = bounds.from.flatMap { $0.isEmpty ? firstShown : $0 }
    guard let first = from.flatMap(OverviewDay.epoch), let last = bounds.through.flatMap(OverviewDay.epoch),
          first <= last else { return nil }
    return first...last
  }
}

private struct OverviewDateSegmentStyle: ButtonStyle {
  @Environment(\.isFocused) private var focused
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.overlay {
      RoundedRectangle(cornerRadius: 5, style: .continuous).fill(focused ? AIMTheme.focusTint : Color.clear)
        .allowsHitTesting(false)
    }
  }
}

// MARK: - Calendar

/// The popover: the long presets on the left, one month on the right. The first click on a day starts
/// a range and the second ends it, in either order; the same day twice is a range of one day.
struct OverviewCalendar: View {
  let range: OverviewRange
  let shown: ClosedRange<Int>?
  /// Days since 1970, like every day in this view.
  let today: Int
  let pick: (OverviewRange) -> Void

  @State private var month: Int
  /// The first day of a range that waits for its last day.
  @State private var start: Int?
  /// The day under the pointer, or the one the arrow keys reached.
  @State private var over: Int?
  @State private var hoveredPreset: OverviewRange?
  @FocusState private var focused: Bool

  private static let cell = CGSize(width: 32, height: 30)
  private static let weekdays = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
  /// The ledger accepts dates starting at the Unix epoch.
  private static let oldest = 0

  init(range: OverviewRange, shown: ClosedRange<Int>?, today: Int, pick: @escaping (OverviewRange) -> Void) {
    self.range = range
    self.shown = shown
    self.today = today
    self.pick = pick
    _month = State(initialValue: OverviewDates.month(of: shown?.upperBound ?? today))
  }

  private var marked: ClosedRange<Int>? {
    guard let start else { return shown }
    let end = over ?? start
    return min(start, end)...max(start, end)
  }

  var body: some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(spacing: 2) { ForEach(OverviewRange.presets, id: \.self) { preset($0) } }
        .frame(width: 118)
      VStack(spacing: 4) {
        header
        grid
        Text(status).aimText(.secondary).lineLimit(1).frame(height: 24)
      }
      .frame(width: Self.cell.width * 7)
    }
    .padding(12)
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Choose dates")
  }

  private func preset(_ option: OverviewRange) -> some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    return Button { pick(option) } label: {
      Text(option.title).aimText(.body).lineLimit(1)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .background(shape.fill(range == option ? AIMTheme.rowHighlight : Color.clear))
        .background(shape.fill(hoveredPreset == option ? AIMTheme.rowHover : Color.clear))
        .contentShape(shape)
    }
    .buttonStyle(OverviewDateSegmentStyle())
    .onHover { inside in
      if inside { hoveredPreset = option } else if hoveredPreset == option { hoveredPreset = nil }
    }
    .animation(AIMMotion.fade(AIMMotion.hover), value: hoveredPreset)
    .accessibilityAddTraits(range == option ? .isSelected : [])
  }

  // MARK: Month

  private var header: some View {
    let first = OverviewDates.name(OverviewDates.firstDay(ofMonth: month))
    return HStack {
      step(-1, "Previous month", enabled: month > OverviewDates.month(of: Self.oldest))
      Spacer()
      Text("\(OverviewDay.month(first)) \(OverviewDates.year(first))").aimText(.section).monospacedDigit()
      Spacer()
      step(1, "Next month", enabled: month < OverviewDates.month(of: today))
    }
    .frame(height: 28)
  }

  private func step(_ by: Int, _ label: String, enabled: Bool) -> some View {
    Button { month += by } label: {
      AIMIcon(name: .chevron).aimFont(.body).rotationEffect(.degrees(by < 0 ? 180 : 0))
        .frame(width: 20, height: 20)
    }
    .buttonStyle(AIMIconButtonStyle())
    .padding(.horizontal, 4)
    .opacity(enabled ? 1 : 0.35)
    .disabled(!enabled)
    .help(label)
    .accessibilityLabel(label)
  }

  /// Always six weeks, so the popover keeps its size from month to month.
  private var grid: some View {
    let first = OverviewDates.firstDay(ofMonth: month)
    let count = OverviewDates.firstDay(ofMonth: month + 1) - first
    let lead = OverviewDay.weekday(OverviewDates.name(first))
    return VStack(spacing: 0) {
      HStack(spacing: 0) {
        ForEach(Self.weekdays, id: \.self) { name in
          Text(name).aimText(.secondary).frame(width: Self.cell.width, height: Self.cell.height)
        }
      }
      .accessibilityHidden(true)
      ForEach(0..<6, id: \.self) { week in
        HStack(spacing: 0) {
          ForEach(0..<7, id: \.self) { column in
            let offset = week * 7 + column - lead
            if (0..<count).contains(offset) {
              day(first + offset, number: offset + 1)
            } else {
              Color.clear.frame(width: Self.cell.width, height: Self.cell.height)
            }
          }
        }
      }
    }
    .contentShape(Rectangle())
    .focusable()
    .focused($focused)
    .onAppear { focused = true }
    .onHover { inside in if !inside { over = nil } }
    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
      switch press.key {
      case .leftArrow: move(-1)
      case .rightArrow: move(1)
      case .upArrow: move(-7)
      default: move(7)
      }
      return .handled
    }
    .onKeyPress(keys: [.return, .space]) { _ in
      guard let over else { return .ignored }
      choose(over)
      return .handled
    }
  }

  private func day(_ day: Int, number: Int) -> some View {
    let enabled = (Self.oldest...today).contains(day)
    let inside = marked?.contains(day) == true
    let first = marked?.lowerBound == day, last = marked?.upperBound == day
    let end = inside && (first || last)
    let (left, right): (CGFloat, CGFloat) = (first ? 7 : 0, last ? 7 : 0)
    return Button { choose(day) } label: {
      Text("\(number)").aimFont(.body).monospacedDigit()
        .fontWeight(day == today ? .bold : .regular)
        .foregroundStyle(end ? Color.white : day == today ? AIMTheme.blue : Color.primary)
        .opacity(enabled ? 1 : 0.3)
        .frame(width: 28, height: 28)
        .background {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(end ? AIMTheme.blue : over == day && enabled ? AIMTheme.rowHover : Color.clear)
        }
        .frame(width: Self.cell.width)
        .background {
          if inside {
            UnevenRoundedRectangle(
              topLeadingRadius: left, bottomLeadingRadius: left, bottomTrailingRadius: right,
              topTrailingRadius: right, style: .continuous)
              .fill(AIMTheme.rowHighlight)
              // The band starts at the end day's own square, not at the gap beside it.
              .padding(.leading, first ? 2 : 0).padding(.trailing, last ? 2 : 0)
          }
        }
        .frame(height: Self.cell.height)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focusable(false)
    .disabled(!enabled)
    .onHover { if $0, enabled { over = day } }
    .accessibilityLabel(OverviewDay.long(OverviewDates.name(day)))
    .accessibilityAddTraits(inside ? .isSelected : [])
  }

  private var status: String {
    guard let marked else { return "Click the first day, then the last" }
    let (from, through) = (OverviewDates.name(marked.lowerBound), OverviewDates.name(marked.upperBound))
    if start != nil, from == through { return "\(OverviewDates.dated(from)), now the last day" }
    return OverviewDates.span(from, through)
  }

  private func choose(_ day: Int) {
    guard (Self.oldest...today).contains(day) else { return }
    guard let start else {
      start = day
      over = day
      return
    }
    pick(.custom(from: OverviewDates.name(min(start, day)), through: OverviewDates.name(max(start, day))))
  }

  /// The first arrow key lands on the newest marked day; the next ones move from there.
  private func move(_ by: Int) {
    let next = over.map { $0 + by } ?? start ?? shown?.upperBound ?? today
    let day = min(max(next, Self.oldest), today)
    over = day
    month = OverviewDates.month(of: day)
  }
}
