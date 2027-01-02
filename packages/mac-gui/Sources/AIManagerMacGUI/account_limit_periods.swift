import SwiftUI
import SwitchAppModel

/// Places each reset period of a limit side by side, the newest at the left. Inside a period, time runs from
/// left to right. Nothing is ever joined across a reset.
struct LimitPeriods: Equatable {
  struct Section: Equatable {
    let cycle: LimitPlot.Cycle
    let left: CGFloat
    let width: CGFloat

    var right: CGFloat { left + width }
    private var span: TimeInterval { max(cycle.end.timeIntervalSince(cycle.start), 60) }

    func x(_ date: Date) -> CGFloat {
      left + min(max(CGFloat(date.timeIntervalSince(cycle.start) / span), 0), 1) * width
    }
    func date(at x: CGFloat) -> Date {
      cycle.start.addingTimeInterval(Double(min(max((x - left) / max(width, 1), 0), 1)) * span)
    }
  }

  let sections: [Section]

  init(plot: LimitPlot, width: CGFloat) {
    let cycles = Array(plot.cycles.suffix(plot.isShort ? 20 : 6).reversed())
    let gap: CGFloat = plot.isShort ? 5 : 14
    let spans = cycles.map { max($0.end.timeIntervalSince($0.start), 60) }
    let total = spans.reduce(0, +)
    let room = max(width - gap * CGFloat(max(cycles.count - 1, 0)), CGFloat(cycles.count))
    // A period that just started still gets room for its curve, but never more than half of the chart.
    let share = total > 0 ? room * CGFloat((spans.first ?? 0) / total) : room
    let first = cycles.count < 2 ? room : max(share, min(plot.isShort ? 90 : 120, room / 2))
    let rest = max(total - (spans.first ?? 0), 1)

    var left: CGFloat = 0
    sections = cycles.indices.map { index in
      let size = index == 0 ? first : (room - first) * CGFloat(spans[index] / rest)
      defer { left += size + gap }
      return Section(cycle: cycles[index], left: left, width: size)
    }
  }

  func section(at x: CGFloat) -> Section? {
    sections.min { distance($0, x) < distance($1, x) }
  }

  /// The nearest real check to `x`, nil where Switch has no reading.
  func reading(at x: CGFloat) -> LimitPlot.Reading? {
    guard let section = section(at: x),
      let run = section.cycle.runs.first(where: { run in
        guard let first = run.readings.first, let last = run.readings.last else { return false }
        return x >= section.x(first.date) - 7 && x <= section.x(last.date) + 7
      }) else { return nil }
    return run.readings.min { abs(section.x($0.date) - x) < abs(section.x($1.date) - x) }
  }

  private func distance(_ section: Section, _ x: CGFloat) -> CGFloat {
    max(section.left - x, x - section.right, 0)
  }
}

extension LimitPlot {
  /// What a finished period used by its last check. `isExact` is false when that check came long before the
  /// reset: the real number can only be higher.
  struct Used: Equatable {
    let percent: Int
    let isExact: Bool
  }

  /// Nil for the period that still runs.
  func used(in cycle: Cycle) -> Used? {
    guard cycle.isComplete, let last = cycle.runs.last?.readings.last else { return nil }
    return Used(
      percent: Int((100 - last.left).rounded()), isExact: cycle.end.timeIntervalSince(last.date) <= pause)
  }

  /// The checks the curve passes through: the first one, the last one of each step, and the last one.
  static func knots(_ readings: [Reading], from start: Date, step: TimeInterval) -> [Reading] {
    guard let first = readings.first else { return [] }
    var result = [first]
    var slot: Int?
    for reading in readings.dropFirst() where reading.date > first.date {
      let next = Int((reading.date.timeIntervalSince(start) / max(step, 1)).rounded(.down))
      if next == slot { result[result.count - 1] = reading } else { result.append(reading) }
      slot = next
    }
    return result
  }
}

struct LimitPeriodsCanvas: View, Equatable {
  static let top: CGFloat = 5
  static let axis: CGFloat = 16

  let plot: LimitPlot
  let color: Color
  let hours: HourFormat

  nonisolated static func == (a: Self, b: Self) -> Bool {
    a.plot == b.plot && a.color == b.color && a.hours == b.hours
  }

  static func y(_ left: Double, height: CGFloat) -> CGFloat {
    top + CGFloat((100 - left) / 100) * max(height - axis - top, 1)
  }

  var body: some View {
    Canvas { context, size in
      let periods = LimitPeriods(plot: plot, width: size.width)
      let floor = size.height - Self.axis
      var datesEnd = -CGFloat.infinity
      for (index, section) in periods.sections.enumerated() {
        drawBase(section, floor, in: context)
        for run in section.cycle.runs { drawRun(run, section, size.height, in: context) }
        drawMissing(section, floor, in: context)
        drawUsed(section, floor, in: context)
        drawDate(section, index: index, periods, size, end: &datesEnd, in: context)
      }
      drawNow(periods, size.height, in: context)
    }
  }

  private func drawBase(_ section: LimitPeriods.Section, _ floor: CGFloat, in context: GraphicsContext) {
    let line = CGRect(x: section.left, y: floor, width: section.width, height: 1)
    context.fill(Path(line), with: .color(Color.primary.opacity(0.09)))
  }

  private func drawRun(
    _ run: LimitPlot.Run, _ section: LimitPeriods.Section, _ height: CGFloat, in context: GraphicsContext
  ) {
    let cycle = section.cycle
    let step = min(plot.isShort ? 3_600 : 86_400, cycle.end.timeIntervalSince(cycle.start) / 5)
    let points = LimitPlot.knots(run.readings, from: cycle.start, step: step)
      .map { CGPoint(x: section.x($0.date), y: Self.y($0.left, height: height)) }
    guard let first = points.first, let last = points.last else { return }
    guard last.x - first.x >= 1 else {
      let dot = CGRect(x: last.x - 1.5, y: last.y - 1.5, width: 3, height: 3)
      return context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.6)))
    }

    let curve = Self.curve(points)
    let floor = height - Self.axis
    var area = curve
    area.addLine(to: CGPoint(x: last.x, y: floor))
    area.addLine(to: CGPoint(x: first.x, y: floor))
    area.closeSubpath()
    context.fill(area, with: .linearGradient(
      Gradient(colors: [color.opacity(0.24), color.opacity(0)]),
      startPoint: CGPoint(x: 0, y: points.map(\.y).min() ?? Self.top), endPoint: CGPoint(x: 0, y: floor)))
    context.stroke(
      curve, with: .color(color.opacity(0.6)), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
  }

  /// A smooth line through every point that never goes above or below the two points it joins.
  static func curve(_ all: [CGPoint]) -> Path {
    var points: [CGPoint] = []
    for point in all where points.last.map({ point.x > $0.x }) ?? true { points.append(point) }
    var path = Path()
    guard let first = points.first else { return path }
    path.move(to: first)
    let slopes = zip(points, points.dropFirst()).map { ($1.y - $0.y) / ($1.x - $0.x) }
    func lean(_ index: Int) -> CGFloat {
      guard let after = index < slopes.count ? slopes[index] : slopes.last else { return 0 }
      let before = index > 0 ? slopes[index - 1] : after
      return before * after > 0 ? 2 * before * after / (before + after) : 0
    }
    for index in points.indices.dropFirst() {
      let a = points[index - 1], b = points[index]
      let third = (b.x - a.x) / 3
      path.addCurve(
        to: b, control1: CGPoint(x: a.x + third, y: a.y + lean(index - 1) * third),
        control2: CGPoint(x: b.x - third, y: b.y - lean(index) * third))
    }
    return path
  }

  // MARK: Words

  /// Large and soft in the bottom left corner of a finished period. The running one says nothing.
  private func drawUsed(_ section: LimitPeriods.Section, _ floor: CGFloat, in context: GraphicsContext) {
    guard let used = plot.used(in: section.cycle) else { return }
    let number = "\(used.percent)%"
    func large(_ text: String) -> Text {
      Text(text).font(AIMTextRole.title.font.weight(.medium).monospacedDigit())
    }
    func small(_ text: String) -> Text { Text(text).font(AIMTextRole.caption.font) }
    let choices = [
      used.isExact ? large(number) + small(" used") : small("At least ") + large(number) + small(" used"),
      large(used.isExact ? number : "\(number)+"),
      Text(used.isExact ? number : "\(number)+").font(AIMTextRole.caption.font.monospacedDigit()),
    ]
    for choice in choices {
      let text = context.resolve(choice.foregroundStyle(Color.primary.opacity(0.5)))
      let size = text.measure(in: CGSize(width: 1_000, height: 100))
      guard size.width + 4 <= section.width else { continue }
      return context.draw(text, at: CGPoint(x: section.left + 2, y: floor - 1), anchor: .bottomLeading)
    }
  }

  private func drawMissing(_ section: LimitPeriods.Section, _ floor: CGFloat, in context: GraphicsContext) {
    let cycle = section.cycle
    var edges = [cycle.start]
    for run in cycle.runs { edges += [run.readings.first?.date, run.readings.last?.date].compactMap { $0 } }
    edges.append(cycle.end)
    for index in stride(from: 0, to: edges.count - 1, by: 2)
    where edges[index + 1].timeIntervalSince(edges[index]) > plot.pause {
      let start = section.x(edges[index]), end = section.x(edges[index + 1])
      guard end - start > 76 else { continue }
      context.draw(label("No readings"), at: CGPoint(x: (start + end) / 2, y: (Self.top + floor) / 2), anchor: .center)
    }
  }

  private func drawDate(
    _ section: LimitPeriods.Section, index: Int, _ periods: LimitPeriods, _ size: CGSize,
    end: inout CGFloat, in context: GraphicsContext
  ) {
    for choice in dates(section.cycle, index: index, periods) {
      let text = context.resolve(label(choice))
      let width = text.measure(in: CGSize(width: 1_000, height: 100)).width
      let limit = plot.isShort ? size.width : min(section.right + 8, size.width)
      guard section.left >= end + 6, section.left + width <= limit else { continue }
      context.draw(text, at: CGPoint(x: section.left, y: size.height), anchor: .bottomLeading)
      end = section.left + width
      return
    }
  }

  /// The longest wording first. Short periods of one day share one date.
  private func dates(_ cycle: LimitPlot.Cycle, index: Int, _ periods: LimitPeriods) -> [String] {
    let day = Self.day(cycle.start)
    if !cycle.isComplete {
      let start = plot.isShort ? ResetDisplay.clockText(cycle.start, hourFormat: hours, timeZone: .current) : day
      return ["\(start) – now", "Now"]
    }
    if plot.isShort {
      let newer = index > 0 ? periods.sections[index - 1].cycle : nil
      return newer.map { $0.isComplete && Self.day($0.start) == day } == true ? [] : [day]
    }
    return ["\(day) – \(Self.day(cycle.end))", day]
  }

  private static func day(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day()) }

  private func drawNow(_ periods: LimitPeriods, _ height: CGFloat, in context: GraphicsContext) {
    guard let section = periods.sections.first, !section.cycle.isComplete,
      let last = section.cycle.runs.last?.readings.last,
      plot.now.timeIntervalSince(last.date) <= plot.pause else { return }
    let x = section.x(last.date), y = Self.y(last.left, height: height)
    context.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(color))
  }

  private func label(_ string: String) -> Text {
    Text(string).font(AIMTextRole.caption.font.monospacedDigit()).foregroundStyle(Color.secondary)
  }
}
