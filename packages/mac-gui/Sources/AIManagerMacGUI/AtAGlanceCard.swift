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
    choices.order = keys
    choices.glance = [:]
    choices.pickList = !keys.isEmpty
    return choices
  }

  /// Applies an edit to the service's picks as stored right now, so an open window never writes a stale
  /// copy back over another window's edit.
  @discardableResult
  static func update(_ provider: ProviderID, defaults: UserDefaults = .standard,
                     _ change: (MenuBarBarChoices) -> MenuBarBarChoices) -> MenuBarBarChoices {
    let new = change(MenuBarBarPreferences.choices(for: provider, defaults: defaults))
    MenuBarBarPreferences.set(new, for: provider, defaults: defaults)
    return new
  }

  static func barPrefix(_ provider: ProviderID) -> String { "bar:\(provider.rawValue):" }

  static func title(_ payload: String, _ prefix: String) -> String? {
    payload.hasPrefix(prefix) ? String(payload.dropFirst(prefix.count)) : nil
  }
}

extension View {
  @ViewBuilder func usageBarDrag(_ key: String?, provider: ProviderID) -> some View {
    if let key {
      contentShape(Rectangle()).draggable(AtAGlance.barPrefix(provider) + key)
    } else {
      self
    }
  }
}

/// The At a glance card of one account. The account comes from the same builder as the popover's, so
/// hidden rows, prompts and balances match. Its own view, so Usage keeps one height.
struct ProviderGlancePanel: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  @State private var choices: MenuBarBarChoices

  init(account: AccountRecord, model: AccountViewModel) {
    self.account = account
    self.model = model
    _choices = State(initialValue: MenuBarBarPreferences.choices(for: account.identity.providerID))
  }

  private var provider: ProviderID { account.identity.providerID }
  private var glance: MenuBarAccountSnapshot? {
    guard var glance = MenuBarAccountBuilder.account(account, model) else { return nil }
    glance.barChoices = choices
    return glance.showsPrompt || glance.usage != nil ? glance : nil
  }

  var body: some View {
    Group {
      if let glance {
        AtAGlanceCard(account: glance) { change in choices = AtAGlance.update(provider, change) }
      }
    }
    .onChange(of: provider) { _, provider in choices = MenuBarBarPreferences.choices(for: provider) }
    .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
      let stored = MenuBarBarPreferences.choices(for: provider)
      if stored != choices { choices = stored }
    }
  }
}

struct AtAGlanceCard: View {
  let account: MenuBarAccountSnapshot
  let save: ((MenuBarBarChoices) -> MenuBarBarChoices) -> Void
  @State private var isTargeted = false
  private var cardPrefix: String { "glance:\(account.id):" }

  var body: some View {
    AIMSection("At a glance") {
      if account.showsPrompt {
        Text(account.isVerified ? MenuBarPresentation.allowAccessSubtitle : MenuBarPresentation.signInSubtitle)
          .aimText(.secondary)
      } else {
        let lines = AtAGlance.lines(account)
        if lines.isEmpty {
          Text("Drag a bar from Usage to add it.").aimText(.secondary)
        }
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
          if let key = line.key {
            row(line)
              .contentShape(Rectangle())
              .contextMenu {
                Button("Remove from At a glance") { edit { AtAGlance.remove(key, $0) } }
              }
              .draggable(cardPrefix + key)
              .dropDestination(for: String.self) { items, _ in drop(items, before: key) }
          } else {
            row(line)
          }
        }
      }
    }
    .overlay {
      RoundedRectangle(cornerRadius: AIMTheme.radius, style: .continuous)
        .strokeBorder(AIMTheme.blue, lineWidth: 2).opacity(isTargeted ? 1 : 0).allowsHitTesting(false)
    }
    .dropDestination(for: String.self) { items, _ in drop(items, before: nil) } isTargeted: { isTargeted = $0 }
  }

  @ViewBuilder private func row(_ line: MenuBarPresentation.Line) -> some View {
    let title = line.key ?? MenuBarPresentation.balanceLabel
    if line.sourceWindow == nil, let balance = line.balance {
      UsageFact(label: title, value: balance)
    } else {
      let window = line.sourceWindow ?? UsageWindow(id: title, title: title,
        usedPercent: line.used.map(Double.init), resetsAt: line.resetsAt, windowMinutes: line.minutes)
      TimelineView(.periodic(from: .now, by: 60)) { context in
        ProviderWindowMeter(window: window, providerID: account.providerID, now: context.date)
      }
    }
  }

  private func edit(_ change: (MenuBarAccountSnapshot) -> MenuBarBarChoices) {
    save { fresh in
      var current = account
      current.barChoices = fresh
      return change(current)
    }
  }

  private func drop(_ items: [String], before target: String?) -> Bool {
    guard !account.showsPrompt, let payload = items.first else { return false }
    let source = AtAGlance.title(payload, AtAGlance.barPrefix(account.providerID))
    guard let key = source ?? AtAGlance.title(payload, cardPrefix), key != target,
          MenuBarPresentation.barTitles([account]).contains(key) else { return false }
    edit { current in
      if source != nil, AtAGlance.keys(current).contains(key) { return current.barChoices }
      return AtAGlance.insert(key, before: target, current)
    }
    return true
  }
}
