import AIManagerCore
import SwiftUI
import SwitchAppModel

// The parts of the open Overview page that sit straight on the page, with no card: its colors and
// margins, the "Next resets" timeline, and the recent backups.

// MARK: - Open page

enum OverviewOpen {
  /// White in light, the shared dark page color in dark. The page header takes it too.
  static let page = AIMTheme.dynamic(light: .white, dark: AIMTheme.darkPageColor)
  /// Text and controls start this far from the page's edge; charts that bleed ignore it.
  static let inset: CGFloat = 32
  /// `inset`, seen from inside the scroll page's own margin.
  static let innerInset = inset - AIMTheme.pageMargin
}

/// The series a pointer names from outside the big chart: a legend name or a reset label. Only the
/// chart reads it, so a hover never redraws the page.
@MainActor @Observable final class OverviewHighlight {
  var key: String?
}

// MARK: - Next resets

/// A time axis that ends at the last reset. Its first half is the next 24 hours and its second half is
/// the days after, or today's dots would sit on one spot.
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

/// Where the parts of the one shared timeline sit. Nothing here depends on the accounts, so the section
/// keeps its height and its dots never move when labels change.
private struct OverviewResetLayout {
  /// Accounts named at once: half above the line, half below it.
  static let named = 6
  static let labelHeight: CGFloat = 42
  static let rail: CGFloat = 68
  /// The middle of the axis text, and the end of the straight part of a leader that passes it.
  static let axis: CGFloat = 86, axisEnd: CGFloat = 96
  static let below: CGFloat = 118
  static let height = below + labelHeight
  /// How close to a dot the pointer must be to name it.
  static let reach: CGFloat = 9
  private static let columns = 3
  private static let gap: CGFloat = 24

  static let marks: [(label: String, days: Double)] = [("12 hours", 0.5), ("1 day", 1), ("7 days", 7), ("31 days", 31)]

  let width: CGFloat

  /// The first day takes 40% of the line, the rest of the week 35%, the rest of the month 25%.
  static func share(days: Double) -> Double {
    if days <= 1 { return max(days, 0) * 0.4 }
    if days <= 7 { return 0.4 + (days - 1) / 6 * 0.35 }
    return 0.75 + min(days - 7, 24) / 24 * 0.25
  }

  /// Dots stay whole at both ends of the line (their ring is 6 pt).
  func x(_ reset: Date, now: Date) -> CGFloat {
    let share = Self.share(days: reset.timeIntervalSince(now) / 86_400)
    return min(max(width * CGFloat(share), 6), max(width - 6, 6))
  }

  /// The soonest is above the line, the next one below it, and so on. Each side stays in time order.
  func slot(_ index: Int) -> CGRect {
    let each = max((width - Self.gap * CGFloat(Self.columns - 1)) / CGFloat(Self.columns), 0)
    return CGRect(
      x: CGFloat(index / 2) * (each + Self.gap), y: index % 2 == 0 ? 0 : Self.below,
      width: each, height: Self.labelHeight)
  }

  /// From a dot to the logo of its label.
  func leader(from x: CGFloat, to index: Int) -> Path {
    let slot = self.slot(index), end = slot.minX + 7
    return Path { path in
      path.move(to: CGPoint(x: x, y: Self.rail))
      if index % 2 == 0 {
        let middle = (Self.rail + slot.maxY) / 2
        path.addCurve(
          to: CGPoint(x: end, y: slot.maxY), control1: CGPoint(x: x, y: middle), control2: CGPoint(x: end, y: middle))
        path.addLine(to: CGPoint(x: end, y: slot.minY + 22))
      } else {
        let middle = (Self.axisEnd + slot.minY) / 2
        path.addLine(to: CGPoint(x: x, y: Self.axisEnd))
        path.addCurve(
          to: CGPoint(x: end, y: slot.minY), control1: CGPoint(x: x, y: middle), control2: CGPoint(x: end, y: middle))
      }
    }
  }
}

/// Every account's resets on one line, always open and always the same height.
struct OverviewResets: View {
  @ObservedObject var model: AccountViewModel
  let highlight: OverviewHighlight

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
      OverviewResetTimeline(
        lines: lines, timeline: timeline, exact: exact, hasLoaded: model.hasLoaded, highlight: highlight)
    }
  }
}

/// One account's resets that are still ahead, with the name the privacy settings allow.
struct OverviewResetLine: Identifiable, Equatable {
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

  func color(_ window: UsageWindow) -> Color {
    UsageBarColor.color(usedPercent: window.usedPercent, providerID: providerID) ?? UsageBarColor.neutral
  }
}

/// A dot for every reset, and a label for six accounts at a time, each at its soonest reset. One pointer
/// handler serves all of them. A click keeps the note open. The note floats, so nothing ever moves.
struct OverviewResetTimeline: View {
  /// What a note is about. It names accounts and limits, not places, so it stays right when time passes.
  private enum Target: Equatable {
    case account(UUID)
    case dots([Spot])
  }

  private struct Spot: Equatable {
    let account: UUID
    let window: String
  }

  let lines: [OverviewResetLine]
  let timeline: ResetTimeline
  let exact: Bool
  let hasLoaded: Bool
  let highlight: OverviewHighlight
  @State private var hovered: Target?
  @State private var held: Target?
  @State private var page = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false

  /// The most limits one note lists, when many dots share a spot.
  private static let noteRows = 6

  private var lastPage: Int { max((lines.count - 1) / OverviewResetLayout.named, 0) }
  /// Accounts can go away while a later page shows.
  private var shownPage: Int { min(page, lastPage) }
  private var shown: [OverviewResetLine] {
    Array(lines.dropFirst(shownPage * OverviewResetLayout.named).prefix(OverviewResetLayout.named))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      head
      GeometryReader { proxy in
        if lines.isEmpty {
          if hasLoaded {
            Text("No upcoming resets reported yet.").aimText(.secondary)
          } else {
            AIMSkeleton().frame(width: 320, height: 12)
          }
        } else {
          content(OverviewResetLayout(width: proxy.size.width), size: proxy.size)
        }
      }
      .frame(height: OverviewResetLayout.height)
    }
    .padding(.top, 8)
    .padding(.bottom, 4)
    .padding(.horizontal, OverviewOpen.innerInset)
    .endsHover { end() }
    .onDisappear { end() }
  }

  // MARK: Head

  private var head: some View {
    HStack(spacing: 2) {
      Text("Next resets").aimText(.section).fixedSize().accessibilityAddTraits(.isHeader)
      Spacer(minLength: 12)
      if lastPage > 0 {
        let first = shownPage * OverviewResetLayout.named + 1, last = first + shown.count - 1
        Text("\(first == last ? "\(last)" : "\(first)-\(last)") of \(lines.count)")
          .aimText(.secondary).monospacedDigit().fixedSize().padding(.trailing, 6)
        AIMIconButton(icon: .chevron, label: "Earlier resets", disabled: shownPage == 0) { turn(-1) }
          .rotationEffect(.degrees(180)).frame(width: 24, height: 24)
        AIMIconButton(icon: .chevron, label: "Later resets", disabled: shownPage == lastPage) { turn(1) }
          .frame(width: 24, height: 24)
      }
    }
    .frame(height: 24)
  }

  private func turn(_ step: Int) {
    end()
    withAnimation(reduceMotion || !AIMMotion.isLive ? nil : AIMMotion.fade(0.16)) {
      page = min(max(shownPage + step, 0), lastPage)
    }
  }

  // MARK: Timeline

  private func content(_ layout: OverviewResetLayout, size: CGSize) -> some View {
    let target = hovered ?? held
    return ZStack(alignment: .topLeading) {
      leaders(layout).id(shownPage).transition(.opacity)
      rail(layout)
      OverviewNowMarker().offset(y: OverviewResetLayout.rail + 6)
      labels(layout, active: target).id(shownPage).transition(.opacity)
    }
    .frame(width: size.width, height: size.height, alignment: .topLeading)
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      switch phase {
      case .active(let point):
        if AIMScrollBarModel.isScrolling { return }
        hover(self.target(at: point, layout: layout))
      case .ended: hover(nil)
      }
    }
    // The labels are buttons and take their own clicks; this one serves the dots and the empty space.
    .gesture(SpatialTapGesture().onEnded { tap in hold(self.target(at: tap.location, layout: layout)) })
    .overlay {
      OverviewTooltipLayer(hover: note(target, layout: layout), size: size).accessibilityHidden(true)
    }
  }

  private func leaders(_ layout: OverviewResetLayout) -> some View {
    Canvas { context, _ in
      for (index, line) in shown.enumerated() {
        guard let window = line.row.windows.first, let reset = window.resetsAt else { continue }
        context.stroke(
          layout.leader(from: layout.x(reset, now: timeline.now), to: index),
          with: .color(line.color(window).opacity(0.6)), lineWidth: 1.25)
      }
    }
    .accessibilityHidden(true)
  }

  private func rail(_ layout: OverviewResetLayout) -> some View {
    let named = Set(shown.map(\.id))
    return Canvas { context, size in
      let middle = OverviewResetLayout.rail
      context.fill(
        Path(roundedRect: CGRect(x: 0, y: middle - 1, width: size.width, height: 2), cornerRadius: 1),
        with: .color(AIMTheme.track))

      for (index, mark) in OverviewResetLayout.marks.enumerated() {
        let text = context.resolve(
          Text(mark.label).font(AIMTextRole.secondary.font).foregroundStyle(AIMTheme.secondaryInk))
        let box = text.measure(in: size)
        let x = size.width * CGFloat(OverviewResetLayout.share(days: mark.days))
        let left = index == OverviewResetLayout.marks.count - 1 ? size.width - box.width : x - box.width / 2
        let frame = CGRect(x: left, y: OverviewResetLayout.axis - box.height / 2, width: box.width, height: box.height)
        // The page color behind the text keeps a leader from running through it.
        context.fill(Path(frame.insetBy(dx: -3, dy: 0)), with: .color(OverviewOpen.page))
        context.draw(text, in: frame)
      }

      // The dots that have a label come last, so they stay on top.
      for labelled in [false, true] {
        for line in lines {
          for (order, window) in line.row.windows.enumerated() {
            guard let reset = window.resetsAt, (order == 0 && named.contains(line.id)) == labelled else { continue }
            let x = layout.x(reset, now: timeline.now)
            func dot(_ radius: CGFloat) -> Path {
              Path(ellipseIn: CGRect(x: x - radius, y: middle - radius, width: radius * 2, height: radius * 2))
            }
            // A ring in the page color keeps two close dots apart.
            context.fill(dot(6), with: .color(OverviewOpen.page))
            context.fill(dot(4), with: .color(line.color(window).opacity(labelled ? 1 : 0.45)))
          }
        }
      }
    }
    .accessibilityHidden(true)
  }

  private func labels(_ layout: OverviewResetLayout, active: Target?) -> some View {
    ZStack(alignment: .topLeading) {
      ForEach(Array(shown.enumerated()), id: \.element.id) { index, line in
        let slot = layout.slot(index)
        Button { hold(.account(line.id)) } label: { label(line) }
          .buttonStyle(OverviewResetLabelStyle(active: names(active, line)))
          .focusEffectDisabled(!AIMFocus.showsSystemRings)
          .frame(width: slot.width, height: slot.height)
          .offset(x: slot.minX, y: slot.minY)
          .accessibilityLabel("\(line.name), \(line.providerID.guiName)")
          .accessibilityValue(timeline.text(line.row, exact: exact))
      }
    }
  }

  private func label(_ line: OverviewResetLine) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        ProviderMark(providerID: line.providerID, size: 14)
        Text(line.name).aimText(.body).lineLimit(1).truncationMode(.middle)
      }
      .frame(height: 20)
      if let window = line.row.windows.first {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text(line.wait(window, now: timeline.now, exact: exact))
            .aimText(.body).fontWeight(.semibold).monospacedDigit().lineLimit(1).layoutPriority(1)
          Text(TrayPresentation.displayTitle(window.title)).aimText(.secondary).lineLimit(1)
        }
        .padding(.leading, 20)
        .frame(height: 20)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
  }

  // MARK: Pointer

  private func target(at point: CGPoint, layout: OverviewResetLayout) -> Target? {
    for (index, line) in shown.enumerated() where layout.slot(index).contains(point) { return .account(line.id) }
    guard abs(point.y - OverviewResetLayout.rail) <= OverviewResetLayout.reach else { return nil }
    // Every dot under the pointer: resets at about the same time share one spot.
    let near = lines.flatMap { line in
      line.row.windows.compactMap { window -> Spot? in
        guard let reset = window.resetsAt,
          abs(layout.x(reset, now: timeline.now) - point.x) <= OverviewResetLayout.reach
        else { return nil }
        return Spot(account: line.id, window: window.id)
      }
    }
    return near.isEmpty ? nil : .dots(near)
  }

  private func hover(_ target: Target?) {
    if hovered != target { hovered = target }
    let key = target.flatMap(account)?.uuidString.lowercased()
    if highlight.key != key { highlight.key = key }
  }

  /// A click keeps a note open after the pointer leaves. The same click again, or one on empty space,
  /// lets it go.
  private func hold(_ target: Target?) { held = held == target ? nil : target }

  private func end() {
    if held != nil { held = nil }
    if hovered != nil { hover(nil) }
  }

  /// The one account a target is about, or nil when its dots belong to several.
  private func account(_ target: Target) -> UUID? {
    switch target {
    case .account(let id): return id
    case .dots(let spots):
      guard let first = spots.first?.account, spots.allSatisfy({ $0.account == first }) else { return nil }
      return first
    }
  }

  private func names(_ target: Target?, _ line: OverviewResetLine) -> Bool {
    switch target {
    case .account(let id): id == line.id
    case .dots(let spots): spots.contains { $0.account == line.id }
    case nil: false
    }
  }

  // MARK: Note

  /// It hangs from its label or dot, not from the pointer, so it holds still.
  private func note(_ target: Target?, layout: OverviewResetLayout) -> OverviewHover? {
    switch target {
    case nil: return nil
    case .account(let id):
      guard let index = shown.firstIndex(where: { $0.id == id }) else { return nil }
      let line = shown[index], slot = layout.slot(index)
      return OverviewHover(
        point: CGPoint(x: slot.midX, y: index % 2 == 0 ? slot.maxY : slot.minY),
        tip: tip(line.row.windows.map { (line, $0) }))
    case .dots(let spots):
      let found = spots.compactMap { spot -> (OverviewResetLine, UsageWindow)? in
        guard let line = lines.first(where: { $0.id == spot.account }),
          let window = line.row.windows.first(where: { $0.id == spot.window })
        else { return nil }
        return (line, window)
      }
      guard let reset = found.first?.1.resetsAt else { return nil }
      return OverviewHover(
        point: CGPoint(x: layout.x(reset, now: timeline.now), y: OverviewResetLayout.rail), tip: tip(found))
    }
  }

  private func tip(_ resets: [(OverviewResetLine, UsageWindow)]) -> OverviewTip {
    let owner = resets.first?.0
    let single = resets.allSatisfy { $0.0.id == owner?.id }
    return OverviewTip(
      title: single ? owner?.name ?? "" : "\(resets.count) resets",
      titleService: single ? owner?.providerID.rawValue : nil,
      rows: resets.prefix(Self.noteRows).map { line, window in
        let limit = TrayPresentation.displayTitle(window.title)
        return OverviewTip.Row(
          color: line.color(window), service: single ? nil : line.providerID.rawValue,
          label: single ? limit : "\(line.name), \(limit)", value: value(window))
      })
  }

  /// "Resets in 2h 5m, 58% left".
  private func value(_ window: UsageWindow) -> String {
    let reset = window.resetsAt.map {
      UsageResetLabel.text(until: $0, now: timeline.now, exact: exact, usedPercent: window.usedPercent)
    } ?? ""
    guard window.usedPercent != nil else { return reset }
    return "\(reset), \(OverviewFormat.percent(window, showsUsed: showsUsed)) \(showsUsed ? "used" : "left")"
  }
}

/// A label of the timeline as a button: a quiet fill while it or its dot is pointed at, held, or focused.
private struct OverviewResetLabelStyle: ButtonStyle {
  let active: Bool

  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, active: active) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    let active: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
      configuration.label
        .contentShape(Rectangle())
        .background {
          ZStack {
            shape.fill(AIMTheme.rowHover).opacity(active || configuration.isPressed ? 1 : 0)
            shape.fill(AIMTheme.focusTint).opacity(focused ? 1 : 0)
          }
          .padding(.horizontal, -10)
          .animation(AIMMotion.fade(AIMMotion.hover), value: active)
        }
        .background { AIMCopyCursor(enabled: true).allowsHitTesting(false) }
    }
  }
}

/// "Now" in a small tag whose point touches the start of the line. It rises into place once.
private struct OverviewNowMarker: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var arrived = !AIMMotion.isLive

  var body: some View {
    Text("Now").font(AIMTextRole.caption.font.weight(.semibold)).foregroundStyle(OverviewOpen.page)
      .fixedSize()
      .padding(.horizontal, 6)
      .frame(height: 15)
      .padding(.top, OverviewNowTag.point)
      .background(AIMTextRole.helpInk, in: OverviewNowTag())
      // The ink is see-through; a leader must not show behind the word.
      .background(OverviewOpen.page, in: OverviewNowTag())
      .offset(y: arrived || reduceMotion ? 0 : 6)
      .opacity(arrived || reduceMotion ? 1 : 0)
      .onAppear {
        withAnimation(reduceMotion || !AIMMotion.isLive ? nil : AIMMotion.fade(AIMMotion.fill)) { arrived = true }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

/// A rounded tag with a small point on top, near its left end.
private struct OverviewNowTag: Shape {
  static let point: CGFloat = 5

  func path(in rect: CGRect) -> Path {
    let body = CGRect(x: rect.minX, y: rect.minY + Self.point, width: rect.width, height: rect.height - Self.point)
    var path = Path(roundedRect: body, cornerRadius: 4)
    path.move(to: CGPoint(x: rect.minX + 2, y: body.minY + 2))
    path.addLine(to: CGPoint(x: rect.minX + 6, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.minX + 10, y: body.minY + 2))
    path.closeSubpath()
    return path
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
