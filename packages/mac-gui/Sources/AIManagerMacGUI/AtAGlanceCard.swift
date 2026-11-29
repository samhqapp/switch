import AIManagerCore
import SwiftUI
import SwitchAppModel

/// The card, the collapsed popover and Choose Bars share the service's ordered picks.
enum AtAGlance {
  /// The account with these usage values and picks, as the popover sees it (for the checks).
  static func account(_ id: UUID, _ provider: ProviderID, _ usage: ProviderUsage,
                      _ choices: MenuBarBarChoices) -> MenuBarAccountSnapshot? {
    account(id, provider, MenuBarUsageSnapshot(providerUsage: usage), choices)
  }

  static func account(_ id: UUID, _ provider: ProviderID, _ snapshot: MenuBarUsageSnapshot?,
                      _ choices: MenuBarBarChoices) -> MenuBarAccountSnapshot? {
    guard let snapshot else { return nil }
    var account = MenuBarAccountSnapshot(id: id, identity: "", detail: "", isVerified: true, isActive: true,
      usage: snapshot, providerID: provider, identityIsFormatted: true)
    account.barChoices = choices
    return account
  }

  /// The card uses each bar's full title, so it needs no popover headings.
  static func lines(_ account: MenuBarAccountSnapshot) -> [MenuBarPresentation.Line] {
    MenuBarPresentation.lines(for: account).filter { !$0.isHeading }
  }

  struct Row: Identifiable, Equatable {
    struct ID: Hashable {
      let key: String?
      let window: String?
      var occurrence = 0
    }
    let id: ID
    let line: MenuBarPresentation.Line
    var key: String? { id.key }
  }

  static func rows(_ account: MenuBarAccountSnapshot) -> [Row] {
    var counts: [Row.ID: Int] = [:]
    return lines(account).map { line in
      var id = Row.ID(key: line.key, window: line.sourceWindow?.id)
      let occurrence = counts[id, default: 0]
      counts[id] = occurrence + 1
      id.occurrence = occurrence
      return Row(id: id, line: line)
    }
  }

  /// The bar keys the card shows now.
  static func keys(_ account: MenuBarAccountSnapshot) -> [String] {
    lines(account).compactMap(\.key)
  }

  /// Preserve unavailable picks when editing. The first edit includes the bars shown by default.
  static func picks(_ choices: MenuBarBarChoices, shown: [String]) -> [String] {
    if choices.pickList, !choices.order.isEmpty { return choices.order }
    return shown + choices.glance.filter { $0.value && !shown.contains($0.key) }.map(\.key).sorted()
  }

  /// Puts a bar at a glance before `target`, or at the end. Moving a card bar is the same call.
  static func insert(_ key: String, before target: String?, shown: [String],
                     _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    var keys = picks(choices, shown: shown).filter { $0 != key }
    keys.insert(key, at: target.flatMap { keys.firstIndex(of: $0) } ?? keys.endIndex)
    return write(keys, choices)
  }

  /// Removing the final pick restores the default bars.
  static func remove(_ key: String, shown: [String], _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    write(picks(choices, shown: shown).filter { $0 != key }, choices)
  }

  static func insert(_ key: String, before target: String?, _ account: MenuBarAccountSnapshot) -> MenuBarBarChoices {
    insert(key, before: target, shown: keys(account), account.barChoices)
  }

  static func remove(_ key: String, _ account: MenuBarAccountSnapshot) -> MenuBarBarChoices {
    remove(key, shown: keys(account), account.barChoices)
  }

  /// Only the explicit pick list is stored; the old per-bar glance switches give way to it.
  private static func write(_ keys: [String], _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    var choices = choices
    var seen = Set<String>()
    choices.order = keys.filter { seen.insert($0).inserted }
    choices.glance = [:]
    choices.pickList = !keys.isEmpty
    return choices
  }

  /// Applies an edit to the service's picks as stored right now, so an open window never writes a stale
  /// copy back over another window's edit.
  @discardableResult
  static func update(_ provider: ProviderID, defaults: UserDefaults = .standard,
                     _ change: (MenuBarBarChoices) -> MenuBarBarChoices) -> MenuBarBarChoices {
    let current = MenuBarBarPreferences.choices(for: provider, defaults: defaults)
    let new = change(current)
    if new != current { MenuBarBarPreferences.set(new, for: provider, defaults: defaults) }
    return new
  }
}

extension View {
  @ViewBuilder func usageBarDrag(_ key: String?, provider: ProviderID, window: UsageWindow? = nil) -> some View {
    if let key {
      modifier(GlanceBarDrag(key: key, provider: provider, window: window))
    } else {
      self
    }
  }
}

@MainActor @Observable private final class GlanceDragState {
  struct Carry {
    let key: String
    let rowID: AtAGlance.Row.ID?
    var fromCard: Bool { rowID != nil }
    let line: MenuBarPresentation.Line
    let provider: ProviderID
    let start: CGRect
    let rows: [AtAGlance.Row.ID: CGRect]
    let canCopy: Bool
  }

  var account: MenuBarAccountSnapshot?
  var lines: [AtAGlance.Row] = []
  var carry: Carry?
  var translation: CGSize = .zero
  var targeted = false
  @ObservationIgnored var cardFrame: CGRect = .zero
  @ObservationIgnored var frames: [AtAGlance.Row.ID: CGRect] = [:]
  @ObservationIgnored private var savedLines: [AtAGlance.Row] = []
  @ObservationIgnored private var slot: Int?

  func display(_ snapshot: MenuBarAccountSnapshot?) {
    guard account != snapshot else { return }
    cancel()
    account = snapshot
    savedLines = snapshot.map(AtAGlance.rows) ?? []
    lines = savedLines
  }

  func move(_ key: String, provider: ProviderID, rowID: AtAGlance.Row.ID?, window: UsageWindow?, start: CGRect,
            value: DragGesture.Value, reduceMotion: Bool) {
    guard let account, !account.showsPrompt, provider == account.providerID, !cardFrame.isEmpty else { return }
    if carry == nil {
      let line: MenuBarPresentation.Line
      if let rowID, let row = savedLines.first(where: { $0.id == rowID }) {
        line = row.line
      } else {
        guard MenuBarPresentation.barTitles([account]).contains(key) else { return }
        var all = account
        all.barChoices = MenuBarBarChoices()
        if window == nil, let reported = MenuBarPresentation.lines(for: all, expanded: true).first(where: { $0.key == key }) {
          line = reported
        } else {
          line = .init(label: key, used: nil, resetsAt: nil, minutes: nil, balance: nil, key: key, sourceWindow: window)
        }
      }
      let canCopy = rowID == nil && !AtAGlance.picks(account.barChoices, shown: savedLines.compactMap(\.key)).contains(key)
      carry = Carry(key: key, rowID: rowID, line: line, provider: provider, start: start, rows: frames, canCopy: canCopy)
      slot = savedLines.firstIndex { $0.id == rowID }
    }
    guard let carry, carry.key == key, carry.rowID == rowID else { return }
    translation = value.translation
    let inside = cardFrame.contains(value.location)
    targeted = inside && carry.canCopy
    guard inside, let rowID, let from = savedLines.firstIndex(where: { $0.id == rowID }) else { return }
    let center = carry.start.midY + translation.height
    var to = from
    var nearest = CGFloat.infinity
    for (index, line) in savedLines.enumerated() {
      guard let frame = carry.rows[line.id] else { continue }
      let distance = abs(frame.midY - center)
      if distance < nearest {
        nearest = distance
        to = index
      }
    }
    guard to != slot else { return }
    slot = to
    let next: [AtAGlance.Row]
    if savedLines[to].key == key {
      next = savedLines
    } else {
      let other = savedLines[to].key
      let target: String?
      if to < from {
        target = other
      } else {
        let last = savedLines.lastIndex { $0.key == other } ?? to
        target = savedLines.dropFirst(last + 1).first { $0.key != key }?.key
      }
      var preview = account
      preview.barChoices = AtAGlance.insert(key, before: target, account)
      next = AtAGlance.rows(preview)
    }
    withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.85)) { lines = next }
  }

  func end(at location: CGPoint) {
    guard let carry else { return }
    defer { cancel() }
    guard cardFrame.contains(location) else {
      if carry.fromCard { remove(carry.key) }
      return
    }
    let target: String?
    if carry.fromCard {
      guard lines != savedLines, let index = lines.lastIndex(where: { $0.key == carry.key }) else { return }
      target = lines.dropFirst(index + 1).first?.key
    } else {
      target = savedLines.first { row in frames[row.id].map { location.y < $0.midY } ?? false }?.key
    }
    edit { current in
      let shown = AtAGlance.keys(current)
      let picked = AtAGlance.picks(current.barChoices, shown: shown).contains(carry.key)
      guard carry.fromCard == picked else { return current.barChoices }
      return AtAGlance.insert(carry.key, before: target, shown: shown, current.barChoices)
    }
  }

  func remove(_ key: String) {
    edit { current in
      let shown = AtAGlance.keys(current)
      guard shown.contains(key) else { return current.barChoices }
      return AtAGlance.remove(key, shown: shown, current.barChoices)
    }
  }

  private func edit(_ change: (MenuBarAccountSnapshot) -> MenuBarBarChoices) {
    guard var snapshot = account else { return }
    let choices = AtAGlance.update(snapshot.providerID) { fresh in
      snapshot.barChoices = fresh
      return change(snapshot)
    }
    snapshot.barChoices = choices
    display(snapshot)
  }

  func cancel() {
    carry = nil
    targeted = false
    if lines != savedLines { lines = savedLines }
  }
}

private struct GlanceCarryPreview: View {
  let drag: GlanceDragState

  var body: some View {
    GeometryReader { geometry in
      if let carry = drag.carry {
        let frame = geometry.frame(in: .global)
        glanceRow(carry.line, provider: carry.provider)
          .frame(width: carry.start.width, height: carry.start.height)
          .background(AIMTheme.card)
          .position(x: carry.start.midX + drag.translation.width - frame.minX,
                    y: carry.start.midY + drag.translation.height - frame.minY)
      }
    }
  }
}

private struct GlanceBarDrag: ViewModifier {
  let key: String
  let provider: ProviderID
  var rowID: AtAGlance.Row.ID?
  var window: UsageWindow?
  @Environment(GlanceDragState.self) private var drag: GlanceDragState?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var frame = CGRect.zero
  @GestureState private var dragging = false

  func body(content: Content) -> some View {
    content
      .opacity(rowID != nil && drag?.carry?.rowID == rowID ? 0 : 1)
      .contentShape(Rectangle())
      .serviceInteractionFrame("\(rowID != nil ? "glance" : "usage")-row-\(key)")
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
        frame = $0
        if let rowID { drag?.frames[rowID] = $0 }
      }
      .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
        .updating($dragging) { _, active, _ in active = true }
        .onChanged { update($0) }
        .onEnded { value in
          guard drag?.carry != nil else { return }
          update(value)
          drag?.end(at: value.location)
        })
      .onChange(of: dragging) { wasDragging, active in
        if wasDragging && !active && drag?.carry?.key == key && drag?.carry?.rowID == rowID { drag?.cancel() }
      }
  }

  private func update(_ value: DragGesture.Value) {
    drag?.move(key, provider: provider, rowID: rowID, window: window, start: frame, value: value, reduceMotion: reduceMotion)
  }
}

/// Both the card and Usage participate in this account detail's local gesture.
struct GlanceDragScope: ViewModifier {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  @State private var drag = GlanceDragState()

  private struct Inputs: Equatable {
    let account: AccountRecord
    let active: Bool?
    let usage: ProviderUsageState?
    let codex: CodexAccountUsageSnapshot?
    let daily: [CodexDailyUsageSnapshot]?
    let price: CodexAPIPrice?
  }
  private struct Preferences: Equatable {
    let choices: MenuBarBarChoices
    let hidden: Set<String>
    let showsUsage: Bool
    let period: MenuBarTokenPeriod
  }
  @State private var preferences: Preferences?

  private var storedPreferences: Preferences {
    Preferences(choices: MenuBarBarPreferences.choices(for: account.identity.providerID),
      hidden: HiddenUsageRows.hidden(for: account.id), showsUsage: MenuBarUsagePreferences.showsUsage(for: account.id),
      period: MenuBarTokenPeriod.selected())
  }

  private func refresh(_ stored: Preferences) {
    preferences = stored
    drag.display(MenuBarAccountBuilder.account(account, model))
  }

  func body(content: Content) -> some View {
    let inputs = Inputs(account: account, active: model.status?.isDefault(account), usage: model.providerUsage[account.id],
      codex: model.usageSnapshots[account.id], daily: model.retainedDailyUsage[account.id], price: model.apiPrice)
    content
      .overlay { GlanceCarryPreview(drag: drag).allowsHitTesting(false).accessibilityHidden(true) }
      .environment(drag)
      .onChange(of: inputs, initial: true) { _, _ in refresh(storedPreferences) }
      .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
        let stored = storedPreferences
        if preferences != stored { refresh(stored) }
      }
  }
}

struct ProviderGlancePanel: View {
  let accountID: UUID
  @Environment(GlanceDragState.self) private var drag

  var body: some View {
    if let glance = drag.account, glance.id == accountID, glance.showsPrompt || glance.usage != nil {
      AtAGlanceCard(account: glance)
    }
  }
}

struct AtAGlanceCard: View {
  let account: MenuBarAccountSnapshot
  @Environment(GlanceDragState.self) private var drag

  var body: some View {
    AIMSection("At a glance") {
      if account.showsPrompt {
        Text(account.isVerified ? MenuBarPresentation.allowAccessSubtitle : MenuBarPresentation.signInSubtitle)
          .aimText(.secondary)
      } else {
        if drag.lines.isEmpty {
          Text("Drag a bar from Usage to add it.").aimText(.secondary)
        }
        ForEach(drag.lines) { row in
          let meter = glanceRow(row.line, provider: account.providerID)
          if let key = row.key {
            meter
              .contextMenu {
                Button("Remove from At a glance") { drag.remove(key) }
              }
              .modifier(GlanceBarDrag(key: key, provider: account.providerID, rowID: row.id))
          } else {
            meter
          }
        }
      }
    }
    .overlay {
      RoundedRectangle(cornerRadius: AIMTheme.radius, style: .continuous)
        .strokeBorder(AIMTheme.blue, lineWidth: 2).opacity(drag.targeted ? 1 : 0).allowsHitTesting(false)
    }
    .serviceInteractionFrame("glance-card")
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { drag.cardFrame = $0 }
    .onDisappear {
      drag.cardFrame = .zero
      drag.cancel()
    }
  }
}

@MainActor @ViewBuilder private func glanceRow(_ line: MenuBarPresentation.Line, provider: ProviderID) -> some View {
  let title = line.key ?? MenuBarPresentation.balanceLabel
  if line.sourceWindow == nil, let balance = line.balance {
    UsageFact(label: title, value: balance)
  } else {
    let window = line.sourceWindow ?? UsageWindow(id: title, title: title,
      usedPercent: line.used.map(Double.init), resetsAt: line.resetsAt, windowMinutes: line.minutes)
    TimelineView(.periodic(from: .now, by: 60)) { context in
      ProviderWindowMeter(window: window, providerID: provider, now: context.date)
    }
  }
}
