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
    /// The limit was reset after this window, or its reset time has passed.
    let isComplete: Bool
  }

  let cycles: [Cycle]
  let gaps: [DateInterval]
  let start: Date
  let end: Date
  let now: Date
  let count: Int
  /// A limit that resets within a day.
  let isShort: Bool
  /// A longer silence than this is a real gap, not the pause between two checks.
  let pause: TimeInterval

  /// `minutes` is the length of the limit's window, 0 when the service does not say.
  init?(readings all: [Reading], minutes: Int, now: Date) {
    let length = Double(minutes) * 60
    let isShort = minutes > 0 && minutes <= 1_440
    let from = now.addingTimeInterval(-Self.range(minutes: minutes))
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
      // The running window is drawn up to now: the time after it has no readings yet.
      end = max(min(end, next ?? now), tail.date)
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
      let isComplete = next != nil || tail.reset.map { $0 <= now } == true
      cycles.append(Cycle(start: start, end: end, runs: runs, low: low, isComplete: isComplete))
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
    self.isShort = isShort
    self.pause = pause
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

/// What is left of one limit: the words on the left, and on the right one small curve for each reset period,
/// the newest first. Empty time in a curve has no readings.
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
    AccountDockSection {
      Text("\(limit.percent(showsUsed: false)) left")
        .aimText(.heading, tint: limit.isLow ? AIMTheme.red : nil).monospacedDigit().lineLimit(1)
        .accessibilityLabel(limit.sentence(showsUsed: false, now: now))
      if let reset = limit.window.resetsAt {
        ResetTimeText(reset: reset, now: now, usedPercent: limit.window.usedPercent).lineLimit(1)
      }
      if let note = limit.window.detail ?? caption(ready ? plot : nil) {
        Text(note).aimText(.secondary).lineLimit(1).truncationMode(.tail).help(note)
      }
    } content: {
      LimitPlotView(
        plot: ready ? plot : nil, isLoading: !ready, title: limit.title,
        color: UsageBarColor.color(usedPercent: 0, providerID: account.identity.providerID) ?? UsageBarColor.neutral)
    }
    .task(id: refreshKey) {
      let next = await Self.prepare(account.id, cache: model.usageCache, window: limit.window, now: now)
      guard !Task.isCancelled else { return }
      plot = next
      loadedSeries = series
    }
  }

  private func caption(_ plot: LimitPlot?) -> String? {
    guard let plot else { return nil }
    if plot.count == 1 { return "One reading so far" }
    return plot.cycles.count > 1 ? "By reset, newest first" : nil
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

/// The curves, and the real reading nearest to the pointer.
private struct LimitPlotView: View {
  static let height: CGFloat = 72

  let plot: LimitPlot?
  let isLoading: Bool
  let title: String
  let color: Color

  @AppStorage(ResetDisplay.hourFormatKey) private var hourFormat = HourFormat.auto.rawValue
  @State private var pointer: CGFloat?

  private var hours: HourFormat { HourFormat(rawValue: hourFormat) ?? .auto }

  var body: some View {
    if let plot {
      LimitPeriodsCanvas(plot: plot, color: color, hours: hours).equatable()
        .overlay { marker(plot) }
        .frame(height: Self.height)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
          if case .active(let point) = phase { pointer = point.x } else { pointer = nil }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary(plot))
    } else if !isLoading {
      Text("No history yet. Switch adds a reading each time it checks this limit.")
        .aimText(.body).foregroundStyle(.secondary).lineLimit(2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func marker(_ plot: LimitPlot) -> some View {
    GeometryReader { geometry in
      let size = geometry.size
      if let pointer, pointer >= 0, pointer <= size.width {
        let periods = LimitPeriods(plot: plot, width: size.width)
        if let section = periods.section(at: pointer) {
          let reading = periods.reading(at: pointer)
          if let reading {
            Circle().fill(color).frame(width: 7, height: 7)
              .position(x: section.x(reading.date), y: LimitPeriodsCanvas.y(reading.left, height: size.height))
          }
          // On the half without the pointer, so it never covers the place it describes.
          Text(reading.map { "\(time($0.date)): \(Int($0.left.rounded()))% left" }
            ?? "\(time(section.date(at: pointer))): no readings")
            .aimText(.secondary, tint: .primary).monospacedDigit().lineLimit(1).fixedSize()
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(AccountsDock.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .frame(maxWidth: .infinity, alignment: pointer < size.width / 2 ? .trailing : .leading)
        }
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
    var text = "\(title), percent left over time, newest period first"
    for cycle in plot.cycles.reversed() {
      guard let used = plot.used(in: cycle) else { continue }
      let day = cycle.start.formatted(.dateTime.month(.abbreviated).day())
      text += ". From \(day): \(used.isExact ? "" : "at least ")\(used.percent)% used"
    }
    if !plot.gaps.isEmpty { text += ". Some times have no readings" }
    return text
  }
}
