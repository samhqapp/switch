import AIManagerCore
import SwiftUI
import SwitchAppModel

/// One limit's readings, cut into its windows (reset to reset) and the times Switch has no reading for.
struct LimitPlot: Equatable {
  struct Reading: Equatable {
    let date: Date
    /// Percent left, 0 to 100.
    let left: Double
    let reset: Date?
  }

  /// Readings that follow each other without a gap. The last one holds until `end`.
  struct Run: Equatable {
    var readings: [Reading]
    var end: Date
  }

  struct Cycle: Equatable {
    let start: Date
    let end: Date
    let runs: [Run]
    let low: Reading
  }

  let cycles: [Cycle]
  let gaps: [DateInterval]
  let start: Date
  let end: Date
  let now: Date
  let count: Int

  /// `minutes` is the length of the limit's window, 0 when the service does not say.
  init?(readings all: [Reading], minutes: Int, now: Date) {
    let length = Double(minutes) * 60
    let isShort = minutes > 0 && minutes <= 1_440
    let from = now.addingTimeInterval(-Self.range(minutes: minutes))
    // A longer silence than this is a real gap, not the pause between two checks.
    let pause: TimeInterval = isShort ? 3.4 * 3_600 : 7 * 3_600
    let readings = all.filter { $0.date >= from && $0.date <= now }.sorted { $0.date < $1.date }
    guard let first = readings.first, let last = readings.last else { return nil }

    var groups: [[Reading]] = []
    for reading in readings {
      if let previous = groups.last?.last, !Self.isReset(from: previous, to: reading) {
        groups[groups.count - 1].append(reading)
      } else {
        groups.append([reading])
      }
    }

    var cycles: [Cycle] = []
    for (index, group) in groups.enumerated() {
      guard let head = group.first, let tail = group.last, let low = group.min(by: { $0.left < $1.left }) else { continue }
      let next = groups.indices.contains(index + 1) ? groups[index + 1].first?.date : nil
      var end = next ?? now
      if let reset = tail.reset, next == nil || reset < end { end = reset }
      end = max(end, tail.date)
      var start = head.date
      if length > 0, let reset = tail.reset {
        start = min(start, max(reset.addingTimeInterval(-length), cycles.last?.end ?? .distantPast))
      }

      var runs: [Run] = []
      for reading in group {
        if let previous = runs.last?.readings.last, reading.date.timeIntervalSince(previous.date) <= pause {
          runs[runs.count - 1].readings.append(reading)
          runs[runs.count - 1].end = reading.date
        } else {
          runs.append(Run(readings: [reading], end: reading.date))
        }
      }
      let held = min(end, now)
      if !runs.isEmpty, held > tail.date, (next ?? now).timeIntervalSince(tail.date) <= pause {
        runs[runs.count - 1].end = held
      }
      cycles.append(Cycle(start: start, end: end, runs: runs, low: low))
    }

    let start = max(cycles.first?.start ?? first.date, from)
    var gaps: [DateInterval] = []
    let edges = [start] + readings.map(\.date) + [now]
    for (before, after) in zip(edges, edges.dropFirst()) where after.timeIntervalSince(before) > pause {
      gaps.append(DateInterval(start: before, end: after))
    }

    self.cycles = cycles
    self.gaps = gaps
    self.start = start
    self.end = max(cycles.last?.end ?? now, now, last.date.addingTimeInterval(60))
    self.now = now
    self.count = readings.count
  }

  /// Three days of a short limit, four weeks of a weekly one, three months of a monthly one.
  private static func range(minutes: Int) -> TimeInterval {
    if minutes > 0, minutes <= 1_440 { return 3 * 86_400 }
    return (minutes > 0 && minutes <= 8 * 1_440 ? 28 : 92) * 86_400
  }

  /// The old window ended, or the service gave the limit back early. An unused window moves its reset time
  /// with every check, so a later reset alone is no new window.
  private static func isReset(from old: Reading, to new: Reading) -> Bool {
    if let reset = old.reset, new.date >= reset { return true }
    let gain = new.left - old.left
    if gain >= 10 { return true }
    guard gain > 1, let before = old.reset, let after = new.reset else { return false }
    return after.timeIntervalSince(before) > 3_600
  }

  /// The reading that holds at `date`, nil in a gap.
  func reading(at date: Date) -> Reading? {
    for cycle in cycles {
      for run in cycle.runs {
        guard let first = run.readings.first, date >= first.date, date <= run.end else { continue }
        return run.readings.last { $0.date <= date }
      }
    }
    return nil
  }
}

/// "Hanging bars": each window of the limit is one bar that hangs from the top, and its lower edge is what was
/// left at that time. A reset lifts it back to the top. Hatched time has no readings.
struct AccountLimitGraph: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let limit: AccountLimit
  let now: Date

  @State private var plot: LimitPlot?
  @State private var loadedSeries: String?

  private struct RefreshKey: Equatable {
    let id: UUID
    let hasCache: Bool
    let checkedAt: Date?
    let window: UsageWindow
    let minute: Int
    let fetchedAt: Date?
  }

  private var refreshKey: RefreshKey {
    RefreshKey(
      id: account.id, hasCache: model.usageCache != nil, checkedAt: model.providerUsage[account.id]?.checkedAt,
      window: limit.window, minute: Int(now.timeIntervalSince1970 / 60),
      fetchedAt: model.providerUsage[account.id]?.codexSnapshot?.fetchedAt)
  }

  var body: some View {
    let series = AccountLimitHistory.seriesID(limit.window)
    let ready = loadedSeries == series
    LimitPlotView(
      plot: ready ? plot : nil, isLoading: !ready, limit: limit, now: now,
      color: UsageBarColor.color(usedPercent: 0, providerID: account.identity.providerID) ?? UsageBarColor.neutral)
      .task(id: refreshKey) {
        let next = await Self.prepare(account.id, cache: model.usageCache, window: limit.window, now: now)
        guard !Task.isCancelled else { return }
        plot = next
        loadedSeries = series
      }
  }

  /// Only the chosen limit: its own series, never another model's or another window length.
  nonisolated private static func prepare(
    _ id: UUID, cache: CodexUsageStatisticsCache?, window: UsageWindow, now: Date
  ) async -> LimitPlot? {
    let samples = await AccountLimitHistory.load(accountID: id, cache: cache)
    guard !Task.isCancelled else { return nil }
    let series = AccountLimitHistory.seriesID(window)
    let readings = samples.compactMap { sample -> LimitPlot.Reading? in
      guard sample.seriesID == series else { return nil }
      return LimitPlot.Reading(date: sample.date, left: sample.remaining, reset: sample.window.resetsAt)
    }
    return LimitPlot(readings: readings, minutes: AccountLimitHistory.duration(window), now: now)
  }
}

private struct LimitPlotView: View {
  let plot: LimitPlot?
  let isLoading: Bool
  let limit: AccountLimit
  let now: Date
  let color: Color

  @AppStorage(ResetDisplay.hourFormatKey) private var hourFormat = HourFormat.auto.rawValue
  @State private var pointer: CGFloat?

  private var hours: HourFormat { HourFormat(rawValue: hourFormat) ?? .auto }

  var body: some View {
    VStack(spacing: 8) {
      GeometryReader { geometry in
        headline(hovered: plot.flatMap { hovered(in: $0, width: geometry.size.width) })
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .frame(height: 22)
      if let plot {
        LimitPlotCanvas(plot: plot, color: color, hours: hours).equatable()
          .overlay { crosshair(plot) }
          .contentShape(Rectangle())
          .onContinuousHover { phase in
            if case .active(let point) = phase { pointer = point.x } else { pointer = nil }
          }
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(summary(plot))
      } else {
        Text(isLoading ? "" : "No history yet. Switch adds a reading each time it checks this limit.")
          .aimText(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  private func headline(hovered: String?) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text("\(limit.percent(showsUsed: false)) left")
        .aimText(.heading, tint: limit.isLow ? AIMTheme.red : nil).monospacedDigit().fixedSize()
        .accessibilityLabel(limit.sentence(showsUsed: false, now: now))
      if let reset = limit.window.resetsAt {
        ResetTimeText(reset: reset, now: now, usedPercent: limit.window.usedPercent).fixedSize()
      }
      if let detail = limit.window.detail {
        Text(detail).aimText(.secondary).lineLimit(1).truncationMode(.tail).help(detail)
      }
      Spacer(minLength: 12)
      Text(hovered ?? note).aimText(.secondary).monospacedDigit().lineLimit(1)
        .accessibilityHidden(true)
    }
  }

  private var note: String {
    guard let plot else { return "" }
    return plot.count == 1 ? "One reading so far" : "Lower edge shows what was left"
  }

  // MARK: Pointer

  private func hovered(in plot: LimitPlot, width: CGFloat) -> String? {
    guard let pointer else { return nil }
    let scale = LimitPlotScale(plot: plot, size: CGSize(width: width, height: 1))
    guard pointer >= 0, pointer <= scale.width else { return nil }
    let date = scale.date(at: pointer)
    guard date <= plot.now else { return nil }
    guard let reading = plot.reading(at: date) else { return "\(time(date)): no readings" }
    return "\(time(reading.date)): \(Int(reading.left.rounded()))% left"
  }

  private func crosshair(_ plot: LimitPlot) -> some View {
    GeometryReader { geometry in
      let scale = LimitPlotScale(plot: plot, size: geometry.size)
      if let pointer, pointer >= 0, pointer <= scale.width, scale.date(at: pointer) <= plot.now {
        Rectangle().fill(Color.primary.opacity(0.35))
          .frame(width: 1, height: scale.height)
          .offset(x: pointer)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func time(_ date: Date) -> String {
    let day = date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    return "\(day), \(ResetDisplay.clockText(date, hourFormat: hours, timeZone: .current))"
  }

  private func summary(_ plot: LimitPlot) -> String {
    var text = "\(limit.title), percent left over time"
    if let low = plot.cycles.map(\.low).min(by: { $0.left < $1.left }) {
      text += ". Lowest \(Int(low.left.rounded()))% on \(time(low.date))"
    }
    if plot.cycles.count > 1 { text += ". \(plot.cycles.count) limit windows" }
    if !plot.gaps.isEmpty { text += ". Some times have no readings" }
    return text
  }
}

/// Time to x and percent left to y. The percent labels stand right of the bars, the dates below them.
private struct LimitPlotScale {
  static let gutter: CGFloat = 40
  static let axis: CGFloat = 18

  let start: Date
  let span: TimeInterval
  let width: CGFloat
  let height: CGFloat

  init(plot: LimitPlot, size: CGSize) {
    start = plot.start
    span = max(plot.end.timeIntervalSince(plot.start), 60)
    width = max(size.width - Self.gutter, 1)
    height = max(size.height - Self.axis, 1)
  }

  func x(_ date: Date) -> CGFloat {
    min(max(CGFloat(date.timeIntervalSince(start) / span), 0), 1) * width
  }
  func y(_ left: Double) -> CGFloat { CGFloat((100 - left) / 100) * height }
  func date(at x: CGFloat) -> Date { start.addingTimeInterval(Double(x / width) * span) }
}

private struct LimitPlotCanvas: View, Equatable {
  let plot: LimitPlot
  let color: Color
  let hours: HourFormat

  nonisolated static func == (a: Self, b: Self) -> Bool {
    a.plot == b.plot && a.color == b.color && a.hours == b.hours
  }

  var body: some View {
    Canvas { context, size in
      let scale = LimitPlotScale(plot: plot, size: size)
      for cycle in plot.cycles { drawTrack(cycle, scale, in: context) }
      for gap in plot.gaps { drawGap(gap, scale, in: context) }
      for cycle in plot.cycles { drawBar(cycle, scale, in: context) }
      drawScale(scale, in: context)
      drawDates(scale, in: context)
    }
  }

  private func box(_ cycle: LimitPlot.Cycle, _ scale: LimitPlotScale) -> CGRect {
    let left = scale.x(cycle.start)
    // Two points between neighbors, so each reset shows as a break.
    return CGRect(x: left, y: 0, width: max(scale.x(cycle.end) - left - 2, 3), height: scale.height)
  }

  private func drawTrack(_ cycle: LimitPlot.Cycle, _ scale: LimitPlotScale, in context: GraphicsContext) {
    let track = Path(roundedRect: box(cycle, scale), cornerRadius: 3, style: .continuous)
    context.fill(track, with: .color(AIMTheme.track.opacity(0.35)))
  }

  private func drawGap(_ gap: DateInterval, _ scale: LimitPlotScale, in context: GraphicsContext) {
    let left = scale.x(gap.start), right = scale.x(gap.end)
    guard right - left >= 3 else { return }
    let rect = CGRect(x: left, y: 0, width: right - left, height: scale.height)
    var hatch = Path()
    var x = left - scale.height
    while x < right {
      hatch.move(to: CGPoint(x: x, y: scale.height))
      hatch.addLine(to: CGPoint(x: x + scale.height, y: 0))
      x += 7
    }
    var clipped = context
    clipped.clip(to: Path(rect))
    clipped.stroke(hatch, with: .color(Color.primary.opacity(0.10)), lineWidth: 1)
    guard rect.width > 84 else { return }
    context.draw(label("No readings"), at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
  }

  private func drawBar(_ cycle: LimitPlot.Cycle, _ scale: LimitPlotScale, in context: GraphicsContext) {
    let bounds = box(cycle, scale)
    var clipped = context
    clipped.clip(to: Path(roundedRect: bounds, cornerRadius: 3, style: .continuous))
    for run in cycle.runs {
      guard let first = run.readings.first else { continue }
      // One fresh reading still shows, at least four points wide and inside its window.
      let end = max(scale.x(run.end), scale.x(first.date) + 4)
      let start = max(min(scale.x(first.date), bounds.maxX - 4), bounds.minX)
      var edge = Path()
      var y = level(first.left, scale)
      edge.move(to: CGPoint(x: start, y: y))
      for reading in run.readings.dropFirst() {
        let x = max(scale.x(reading.date), start)
        edge.addLine(to: CGPoint(x: x, y: y))
        y = level(reading.left, scale)
        edge.addLine(to: CGPoint(x: x, y: y))
      }
      edge.addLine(to: CGPoint(x: end, y: y))
      var fill = edge
      fill.addLine(to: CGPoint(x: end, y: 0))
      fill.addLine(to: CGPoint(x: start, y: 0))
      fill.closeSubpath()
      clipped.fill(fill, with: .color(color.opacity(0.45)))
      clipped.stroke(edge, with: .color(color), lineWidth: 2)
    }
    drawLow(cycle, bounds, scale, in: context)
  }

  /// The lowest value of the window, just below the bar, or inside it when the bar nearly reaches the floor.
  private func drawLow(
    _ cycle: LimitPlot.Cycle, _ bounds: CGRect, _ scale: LimitPlotScale, in context: GraphicsContext
  ) {
    guard bounds.width > 40, cycle.low.left < 99.5 else { return }
    let isLow = cycle.low.left <= 100 - AccountLimit.lowUsed
    let text = Text("\(Int(cycle.low.left.rounded()))%").font(AIMTextRole.caption.font.monospacedDigit())
      .foregroundStyle(isLow ? AIMTheme.red : Color.primary)
    let x = min(max(scale.x(cycle.low.date), bounds.minX + 20), bounds.maxX - 20)
    let y = level(cycle.low.left, scale)
    let fitsBelow = y + 18 <= scale.height
    context.draw(text, at: CGPoint(x: x, y: fitsBelow ? y + 4 : y - 4), anchor: fitsBelow ? .top : .bottom)
  }

  /// A full limit keeps a visible line at the top, an empty one at the floor.
  private func level(_ left: Double, _ scale: LimitPlotScale) -> CGFloat {
    min(max(scale.y(left), 1), scale.height - 1)
  }

  private func drawScale(_ scale: LimitPlotScale, in context: GraphicsContext) {
    let x = scale.width + LimitPlotScale.gutter
    context.draw(label("100%"), at: CGPoint(x: x, y: 0), anchor: .topTrailing)
    if scale.height > 60 {
      context.draw(label("50%"), at: CGPoint(x: x, y: scale.height / 2), anchor: .trailing)
    }
    context.draw(label("0%"), at: CGPoint(x: x, y: scale.height), anchor: .bottomTrailing)
  }

  private func drawDates(_ scale: LimitPlotScale, in context: GraphicsContext) {
    let y = scale.height + 4
    let nowX = scale.x(plot.now)
    if nowX < scale.width - 1 {
      var line = Path()
      line.move(to: CGPoint(x: nowX, y: 0))
      line.addLine(to: CGPoint(x: nowX, y: scale.height))
      context.stroke(
        line, with: .color(Color.primary.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
    }
    let nowLabelX = min(max(nowX, 14), scale.width - 14)
    context.draw(label("Now"), at: CGPoint(x: nowLabelX, y: y), anchor: .top)

    let perHour = scale.width / CGFloat(scale.span / 3_600)
    let steps = [1, 3, 6, 12, 24, 48, 96, 168, 336]
    let step = steps.first { CGFloat($0) * perHour >= 72 } ?? 672
    let calendar = Calendar.current
    var date = calendar.startOfDay(for: scale.start)
    while date <= plot.end {
      let x = scale.x(date)
      if date >= scale.start, x >= 24, x <= scale.width - 24, abs(x - nowLabelX) > 48 {
        context.draw(label(name(date, step: step)), at: CGPoint(x: x, y: y), anchor: .top)
      }
      let next = step < 24
        ? date.addingTimeInterval(Double(step) * 3_600) : calendar.date(byAdding: .day, value: step / 24, to: date)
      guard let next, next > date else { break }
      date = next
    }
  }

  private func name(_ date: Date, step: Int) -> String {
    if step < 24, Calendar.current.component(.hour, from: date) != 0 {
      return ResetDisplay.clockText(date, hourFormat: hours, timeZone: .current)
    }
    if step <= 24 { return date.formatted(.dateTime.weekday(.abbreviated)) }
    return date.formatted(.dateTime.month(.abbreviated).day())
  }

  private func label(_ string: String) -> Text {
    Text(string).font(AIMTextRole.caption.font.monospacedDigit()).foregroundStyle(Color.secondary)
  }
}
