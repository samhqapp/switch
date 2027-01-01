import AIManagerCore
import SwiftUI

/// The days with usage around the open day, from the totals the chart already has.
struct OverviewDayNearby: Equatable {
  /// Days with tokens, oldest first. Always holds the open day.
  let active: [String]
  let totals: [String: Int64]
  let day: String

  init(totals: [String: Int64], day: String, tokens: Int64) {
    var totals = totals.filter { $0.value > 0 && OverviewDay.epoch($0.key) != nil }
    if totals[day] == nil { totals[day] = tokens }
    self.totals = totals
    self.day = day
    active = totals.keys.sorted()
  }

  var previous: String? { active.last { $0 < day } }
  var next: String? { active.first { $0 > day } }

  /// The calendar days the bars show: 31 at most, in fixed pages from the newest day, so a step to the
  /// next day moves the mark and not the bars. A day without usage keeps its empty place.
  static let page = 31
  var shown: [String] {
    guard let first = active.first.flatMap(OverviewDay.epoch), let last = active.last.flatMap(OverviewDay.epoch),
          let open = OverviewDay.epoch(day) else { return [day] }
    let end = last - (last - open) / Self.page * Self.page
    return (max(first, end - Self.page + 1)...end).map {
      ClaudeActivitySummary.dayName(Date(timeIntervalSince1970: Double($0) * 86_400))
    }
  }
}

/// One small bar for each day; a click opens that day.
struct OverviewDayTimeline: View {
  static let barHeight: CGFloat = 44

  let nearby: OverviewDayNearby
  let open: (String) -> Void

  var body: some View {
    let days = nearby.shown
    let top = Double(days.compactMap { nearby.totals[$0] }.max() ?? 1)
    VStack(spacing: 4) {
      HStack(alignment: .bottom, spacing: 2) {
        ForEach(days, id: \.self) { day in
          if let tokens = nearby.totals[day] {
            OverviewDayTimelineBar(
              day: day, tokens: tokens, height: max(Self.barHeight * Double(tokens) / max(top, 1), 2),
              selected: day == nearby.day) { open(day) }
          } else {
            Color.clear.frame(maxWidth: .infinity).accessibilityHidden(true)
          }
        }
      }
      .frame(height: Self.barHeight)
      HStack {
        Text(OverviewDay.short(days.first ?? nearby.day))
        Spacer(minLength: 8)
        if days.count > 1 { Text(OverviewDay.short(days.last ?? nearby.day)) }
      }
      .aimText(.secondary).lineLimit(1)
      .accessibilityHidden(true)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Tokens per day")
  }
}

private struct OverviewDayTimelineBar: View {
  let day: String
  let tokens: Int64
  let height: CGFloat
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let name = "\(OverviewDay.long(day)), \(UsagePresentation.formatTokens(tokens)) tokens"
    Button(action: action) {
      RoundedRectangle(cornerRadius: 2, style: .continuous)
        .fill(AIMTheme.blue.opacity(selected ? 1 : (hovering ? 0.7 : 0.36)))
        .frame(height: height)
        // The whole column takes the click, so a short bar is as easy to hit as a tall one.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .contentShape(Rectangle())
    }
    .buttonStyle(OverviewRowButtonStyle())
    .onHover { hovering = $0 }
    .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
    .animation(AIMMotion.fade(AIMMotion.hover), value: selected)
    .help(name)
    .accessibilityLabel(name)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
