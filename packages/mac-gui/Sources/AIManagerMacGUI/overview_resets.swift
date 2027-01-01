import AIManagerCore
import SwiftUI
import SwitchAppModel

// The parts of the open Overview page that sit straight on the page, with no card: its colors and
// margins, the "Next resets" line that opens a timeline in place, and the recent backups.

// MARK: - Open page

enum OverviewOpen {
  /// White in light, the shared dark page color in dark. The page header takes it too.
  static let page = AIMTheme.dynamic(light: .white, dark: AIMTheme.darkPageColor)
  /// Text and controls start this far from the page's edge; charts that bleed ignore it.
  static let inset: CGFloat = 32
  /// `inset`, seen from inside the scroll page's own margin.
  static let innerInset = inset - AIMTheme.pageMargin
}

/// The series a pointer names from outside the big chart: a legend name or a reset row. Only the
/// chart reads it, so a hover never redraws the page.
@MainActor @Observable final class OverviewHighlight {
  var key: String?
}

// MARK: - Next resets

/// The time axis of the open timeline. Its first half is the next 24 hours and its second half is the
/// days after, or today's dots would sit on one spot.
struct OverviewResetAxis: Equatable {
  /// Whole days on the axis. Odd, so the label at three quarters is a whole day too.
  let days: Int

  init(now: Date, end: Date) {
    let needed = Int((max(end.timeIntervalSince(now), 0) / 86_400).rounded(.up))
    days = max(needed % 2 == 0 ? needed + 1 : needed, 3)
  }

  /// 0 is now, 0.5 is one day, 1 is `days`.
  func position(_ reset: Date, now: Date) -> Double {
    let ahead = max(reset.timeIntervalSince(now), 0) / 86_400
    return ahead <= 1 ? ahead / 2 : min(0.5 + (ahead - 1) / Double(days - 1) / 2, 1)
  }

  var labels: [String] { ["Now", "12 hours", "1 day", "\((days + 1) / 2) days", "\(days) days"] }
}

/// One line with the three soonest resets. A click opens every account's resets below it.
struct OverviewResets: View {
  @ObservedObject var model: AccountViewModel
  let highlight: OverviewHighlight

  private static let openKey = "overviewResetsOpen"
  private static let shownCount = 3
  @State private var open = UserDefaults.standard.bool(forKey: Self.openKey)
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  // Read below, so a change in Settings shows at once.
  @AppStorage(EmailPrivacy.key) private var hideEmails = false
  @AppStorage(EmailPrivacy.domainsKey) private var showDomains = false
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false
  @AppStorage(ResetDisplay.exactKey) private var exact = false
  @AppStorage(ResetDisplay.hourFormatKey) private var hourFormat = ""

  var body: some View {
    let _ = hourFormat
    TimelineView(.periodic(from: .now, by: 60)) { context in
      let accounts = model.status?.accounts ?? []
      let timeline = ResetTimeline(
        accounts.map { ($0.id, AccountUsageSummary.windows(for: $0, model: model)) }, now: context.date)
      let named = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let lines = timeline.rows.compactMap { row in
        named[row.id].map { account in
          OverviewResetLine(
            row: row, providerID: account.identity.providerID,
            name: account.identity.displayLabel(privacy: privacyMode, hide: hideEmails, showDomains: showDomains))
        }
      }
      let shown = open && !lines.isEmpty
      VStack(alignment: .leading, spacing: 0) {
        header(lines, now: context.date)
        // The height is known before it opens, so the page below moves once, together with the reveal.
        ZStack(alignment: .top) {
          if shown {
            OverviewResetTimeline(lines: lines, timeline: timeline, exact: exact, highlight: highlight)
              .transition(.opacity)
          }
        }
        .frame(maxWidth: .infinity)
        .frame(height: shown ? OverviewResetTimeline.height(rows: lines.count) : 0, alignment: .top)
      }
    }
  }

  private func header(_ lines: [OverviewResetLine], now: Date) -> some View {
    Button {
      withAnimation(reduceMotion || !AIMMotion.isLive ? nil : AIMMotion.fade(0.2)) { open.toggle() }
      UserDefaults.standard.set(open, forKey: Self.openKey)
      highlight.key = nil
    } label: {
      HStack(spacing: 22) {
        Text("Next resets").aimText(.section).fixedSize()
        if lines.isEmpty {
          if model.hasLoaded {
            Text("No upcoming resets reported yet.").aimText(.secondary).lineLimit(1)
          } else {
            AIMSkeleton().frame(width: 320, height: 12)
          }
        }
        ForEach(lines.prefix(Self.shownCount)) { line in
          HStack(spacing: 7) {
            ProviderMark(providerID: line.providerID, size: 14)
            Text(line.name).aimText(.body).lineLimit(1).truncationMode(.middle).help(line.name)
            Text(line.wait(line.row.windows[0], now: now, exact: exact))
              .aimText(.secondary).monospacedDigit().fixedSize()
          }
        }
        Spacer(minLength: 0)
        if !lines.isEmpty {
          AIMIcon(name: .chevron).aimFont(.secondary).foregroundStyle(AIMTheme.secondaryInk)
            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
        }
      }
      .padding(.horizontal, OverviewOpen.innerInset)
      .frame(height: 40)
      .contentShape(Rectangle())
    }
    .buttonStyle(OverviewLineStyle())
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .disabled(lines.isEmpty)
    .accessibilityLabel("Next resets")
    .accessibilityValue(summary(lines, now: now))
    .accessibilityHint(lines.isEmpty ? "" : "Shows the resets of every account")
  }

  private func summary(_ lines: [OverviewResetLine], now: Date) -> String {
    guard !lines.isEmpty else { return model.hasLoaded ? "No upcoming resets reported yet" : "Loading" }
    let soonest = lines.prefix(Self.shownCount).map {
      "\($0.name), \($0.providerID.guiName), \(OverviewFormat.compactReset($0.row.windows[0].resetsAt ?? now, now: now, exact: exact))"
    }
    return ([open ? "Expanded" : "Collapsed"] + soonest).joined(separator: ". ")
  }
}

/// A full-width line that acts as a button: a quiet fill on hover, press and keyboard focus.
private struct OverviewLineStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isFocused) private var focused
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
      configuration.label
        .background {
          ZStack {
            shape.fill(AIMTheme.rowHover).opacity(enabled && (hovering || configuration.isPressed) ? 1 : 0)
            shape.fill(AIMTheme.focusTint).opacity(enabled && focused ? 1 : 0)
          }
          .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
        }
        .background { AIMCopyCursor(enabled: enabled).allowsHitTesting(false) }
        .onHover { inside in
          if inside && AIMScrollBarModel.isScrolling { return }
          hovering = inside
        }
    }
  }
}

/// One account's resets that are still ahead, with the name the privacy settings allow.
private struct OverviewResetLine: Identifiable, Equatable {
  let row: ResetTimeline.Row
  let providerID: ProviderID
  let name: String
  var id: UUID { row.id }

  /// "2h 5m", or the clock time when Settings shows exact times.
  func wait(_ window: UsageWindow, now: Date, exact: Bool) -> String {
    guard let reset = window.resetsAt else { return "" }
    let text = OverviewFormat.compactReset(reset, now: now, exact: exact, usedPercent: window.usedPercent)
    return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
  }
}

/// One row for each account: its name, then a rail with a dot at each reset. One pointer handler
/// serves every dot, and a row's hover also picks out the account's band in the chart above.
private struct OverviewResetTimeline: View {
  let lines: [OverviewResetLine]
  let timeline: ResetTimeline
  let exact: Bool
  let highlight: OverviewHighlight
  @State private var hover: OverviewHover?
  @State private var hoveredRow: Int?
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false

  private static let rowHeight: CGFloat = 28
  private static let top: CGFloat = 8, axisHeight: CGFloat = 18, bottom: CGFloat = 4
  private static let nameWidth: CGFloat = 200
  /// How close to a dot the pointer must be to name it.
  private static let reach: CGFloat = 9

  static func height(rows: Int) -> CGFloat { top + CGFloat(rows) * rowHeight + axisHeight + bottom }

  var body: some View {
    let axis = OverviewResetAxis(now: timeline.now, end: timeline.end)
    VStack(spacing: 0) {
      ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
        row(line, axis: axis, hovered: hoveredRow == index)
      }
      axisLabels(axis)
    }
    .padding(.top, Self.top)
    .padding(.bottom, Self.bottom)
    // While it opens, the rows show only as far as the height given so far; the tooltip is not cut.
    .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    .clipped()
    .overlay {
      GeometryReader { proxy in
        Color.clear.contentShape(Rectangle())
          .onContinuousHover { phase in
            switch phase {
            case .active(let point):
              if AIMScrollBarModel.isScrolling { return }
              track(point, width: proxy.size.width, axis: axis)
            case .ended: end()
            }
          }
          .overlay { OverviewTooltipLayer(hover: hover, size: proxy.size) }
      }
      .accessibilityHidden(true)
    }
    .endsHover { end() }
    .onDisappear { end() }
  }

  private func row(_ line: OverviewResetLine, axis: OverviewResetAxis, hovered: Bool) -> some View {
    HStack(spacing: 0) {
      HStack(spacing: 8) {
        ProviderMark(providerID: line.providerID, size: 14)
        Text(line.name).aimText(.body).lineLimit(1).truncationMode(.middle)
      }
      .padding(.trailing, 12)
      .frame(width: Self.nameWidth, alignment: .leading)
      rail(line, axis: axis)
    }
    .padding(.horizontal, OverviewOpen.innerInset)
    .frame(height: Self.rowHeight)
    .background {
      RoundedRectangle(cornerRadius: AIMTheme.tileRadius, style: .continuous)
        .fill(AIMTheme.rowHover).opacity(hovered ? 1 : 0)
        .animation(AIMMotion.fade(AIMMotion.hover), value: hovered)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(line.name), \(line.providerID.guiName)")
    .accessibilityValue(timeline.text(line.row, exact: exact))
  }

  private func rail(_ line: OverviewResetLine, axis: OverviewResetAxis) -> some View {
    Canvas { context, size in
      let middle = size.height / 2
      context.fill(
        Path(roundedRect: CGRect(x: 4, y: middle - 1, width: size.width - 8, height: 2), cornerRadius: 1),
        with: .color(AIMTheme.track))
      for window in line.row.windows {
        guard let reset = window.resetsAt else { continue }
        let x = Self.dotX(axis.position(reset, now: timeline.now), width: size.width)
        func dot(_ radius: CGFloat) -> Path {
          Path(ellipseIn: CGRect(x: x - radius, y: middle - radius, width: radius * 2, height: radius * 2))
        }
        // A ring in the page color keeps two close dots apart.
        context.fill(dot(6), with: .color(OverviewOpen.page))
        context.fill(dot(4), with: .color(
          UsageBarColor.color(usedPercent: window.usedPercent, providerID: line.providerID) ?? UsageBarColor.neutral))
      }
    }
  }

  private func axisLabels(_ axis: OverviewResetAxis) -> some View {
    Canvas { context, size in
      for (index, label) in axis.labels.enumerated() {
        let text = Text(label).font(AIMTextRole.secondary.font).foregroundStyle(AIMTheme.secondaryInk)
        let anchor: UnitPoint = index == 0 ? .topLeading : (index == axis.labels.count - 1 ? .topTrailing : .top)
        context.draw(text, at: CGPoint(x: size.width * CGFloat(index) / CGFloat(axis.labels.count - 1), y: 2), anchor: anchor)
      }
    }
    .frame(height: Self.axisHeight)
    .padding(.leading, Self.nameWidth)
    .padding(.horizontal, OverviewOpen.innerInset)
    .accessibilityHidden(true)
  }

  /// Dots stay whole at both ends of the rail (their ring is 6 pt).
  private static func dotX(_ position: Double, width: CGFloat) -> CGFloat {
    min(max(width * position, 6), max(width - 6, 6))
  }

  // MARK: Hover

  private func track(_ point: CGPoint, width: CGFloat, axis: OverviewResetAxis) {
    let index = Int(((point.y - Self.top) / Self.rowHeight).rounded(.down))
    guard lines.indices.contains(index) else { return end() }
    let line = lines[index]
    if hoveredRow != index { hoveredRow = index }
    let key = line.id.uuidString.lowercased()
    if highlight.key != key { highlight.key = key }

    let start = OverviewOpen.innerInset + Self.nameWidth
    let rail = width - start - OverviewOpen.innerInset
    // Every dot under the pointer: two windows that reset together share one spot.
    let near = line.row.windows.filter { window in
      guard let reset = window.resetsAt else { return false }
      return abs(start + Self.dotX(axis.position(reset, now: timeline.now), width: rail) - point.x) <= Self.reach
    }
    let next = near.isEmpty ? nil : OverviewHover(
      point: point,
      tip: OverviewTip(
        title: line.name, titleService: line.providerID.rawValue,
        rows: near.map { window in
          OverviewTip.Row(
            color: UsageBarColor.color(usedPercent: window.usedPercent, providerID: line.providerID) ?? UsageBarColor.neutral,
            label: TrayPresentation.displayTitle(window.title), value: value(window, line: line))
        }))
    if hover != next { hover = next }
  }

  /// "Resets in 2h 5m, 58% left".
  private func value(_ window: UsageWindow, line: OverviewResetLine) -> String {
    let reset = window.resetsAt.map {
      UsageResetLabel.text(until: $0, now: timeline.now, exact: exact, usedPercent: window.usedPercent)
    } ?? ""
    guard window.usedPercent != nil else { return reset }
    return "\(reset), \(OverviewFormat.percent(window, showsUsed: showsUsed)) \(showsUsed ? "used" : "left")"
  }

  private func end() {
    if hover != nil { hover = nil }
    if hoveredRow != nil {
      hoveredRow = nil
      highlight.key = nil
    }
  }
}

// MARK: - Recent backups

/// The last three backups and the way to the Backup page, with no card around them.
struct OverviewBackups: View {
  @ObservedObject var model: AccountViewModel
  @ObservedObject private var store: MaintenanceStore
  let openBackup: () -> Void

  init(model: AccountViewModel, openBackup: @escaping () -> Void) {
    self.model = model
    _store = ObservedObject(wrappedValue: model.maintenance)
    self.openBackup = openBackup
  }

  private var pending: Int { model.status?.pendingRecovery.count ?? 0 }

  var body: some View {
    let recent = store.recent
    let empty = store.isLoaded && recent.isEmpty
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text("Recent backups").aimText(.section).accessibilityAddTraits(.isHeader)
          if pending > 0 { Text("\(pending) interrupted").aimText(.secondary, tint: AIMTheme.amber) }
        }
        if empty {
          Text("No backups yet. Copy your chats and settings to a drive or folder you choose.").aimText(.secondary)
        } else if recent.isEmpty {
          AIMSkeleton().frame(width: 260, height: 14)
        } else {
          ForEach(recent) { line($0) }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if empty {
        AIMButton(title: "Set up a backup", tone: .primary, action: openBackup)
      } else {
        AIMButton(title: "Open Backup", icon: .database, action: openBackup)
      }
    }
    .task { store.start() }
  }

  private func line(_ backup: RecentBackup) -> some View {
    let date = backup.date.formatted(date: .abbreviated, time: .shortened)
    let text = "\(date) · \(MaintenanceStore.size(backup.bytes)) · \(backup.source)"
    let good = backup.state == "Complete" && !backup.isSafety
    return HStack(spacing: 6) {
      Text(text).aimText(.secondary).monospacedDigit().lineLimit(1).help(text)
      Text(backup.state).aimText(.secondary, tint: good ? nil : AIMTheme.amber).fixedSize()
    }
    .accessibilityElement(children: .combine)
  }
}
