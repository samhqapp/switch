import AIManagerCore
import SwiftUI
import SwitchAppModel

/// The At a glance card and the Usage groups: pure rules over the service's Choose Bars picks
/// (`MenuBarBarChoices`), so the card, the popover's collapsed row and Choose Bars read one store.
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

  /// The popover's name for a Codex Usage bar: "<bucket> <period>" in a model bucket, the period alone in
  /// the main one.
  static func codexKey(_ period: String, bucket: CodexRateLimitBucketSnapshot, fallbackName: String,
                       isMain: Bool) -> String {
    isMain ? period : "\(CodexBucketNaming.title(id: bucket.id, name: bucket.name, model: bucket.model, fallback: fallbackName)) \(period)"
  }

  /// The card's rows: exactly the popover's collapsed row, headings included.
  static func lines(_ account: MenuBarAccountSnapshot) -> [MenuBarPresentation.Line] {
    MenuBarPresentation.lines(for: account)
  }

  /// The bar keys the card shows now.
  static func keys(_ account: MenuBarAccountSnapshot) -> [String] {
    lines(account).filter { !$0.isHeading }.compactMap(\.key)
  }

  /// The pick list to edit: the stored one (bars not reported now stay in it), then any bar shown by
  /// default. Empty picks start from what shows.
  static func picks(_ choices: MenuBarBarChoices, shown: [String]) -> [String] {
    choices.order + shown.filter { !choices.order.contains($0) }
  }

  /// Puts a bar at a glance before `target`, or at the end. Moving a card bar is the same call.
  static func insert(_ key: String, before target: String?, shown: [String],
                     _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    var keys = picks(choices, shown: shown).filter { $0 != key }
    keys.insert(key, at: target.flatMap { keys.firstIndex(of: $0) } ?? keys.endIndex)
    return write(keys, choices)
  }

  /// Takes a bar off the glance row. The last shown bar stays, like Choose Bars.
  static func remove(_ key: String, shown: [String], _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    guard shown.contains(where: { $0 != key }) else { return choices }
    return write(picks(choices, shown: shown).filter { $0 != key }, choices)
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

  /// A card bar dropped on Usage leaves the card. Shared by every service's Usage section.
  @MainActor static func removeFromCard(_ items: [String], _ account: AccountRecord, _ model: AccountViewModel) -> Bool {
    guard let title = items.first.flatMap({ Self.title($0, glancePrefix) }),
          let glance = MenuBarAccountBuilder.account(account, model) else { return false }
    update(account.identity.providerID) { fresh in
      var current = glance
      current.barChoices = fresh
      return remove(title, current)
    }
    return true
  }

  struct Group: Equatable {
    /// "" is the main pool.
    let pool: String
    let titles: [String]
  }

  /// Usage's groups: the main pool first, then each pool in reported order, then new groups. A group
  /// whose bars all moved out stays, so bars can move back.
  static func groups(_ titles: [String], _ choices: MenuBarBarChoices) -> [Group] {
    func natural(_ title: String) -> String { MenuBarPresentation.windowName(minutes: nil, title: title).pool ?? "" }
    func pool(_ title: String) -> String { choices.pools[title] ?? natural(title) }
    var pools = [""]
    for title in titles {
      for id in [natural(title), pool(title)] where !pools.contains(id) {
        pools.append(id)
      }
    }
    pools += choices.groups.filter { !pools.contains($0) }
    return pools.map { id in Group(pool: id, titles: titles.filter { pool($0) == id }) }
  }

  static func name(_ pool: String, provider: ProviderID, _ choices: MenuBarBarChoices) -> String {
    pool.isEmpty ? choices.names[""] ?? provider.guiName : MenuBarPresentation.groupName(pool, choices)
  }

  static func rename(_ pool: String, to name: String, _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    var choices = choices
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    choices.names[pool] = name.isEmpty ? nil : name
    return choices
  }

  static func newGroup(_ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    var choices = choices
    let id = (1...).lazy.map { "group-\($0)" }.first { !choices.groups.contains($0) }!
    choices.groups.append(id)
    return choices
  }

  static func move(_ title: String, to pool: String, _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    var choices = choices
    choices.pools[title] = pool
    return choices
  }

  /// Drag payloads: a Usage bar is "bar:<title>", an At a glance bar is "glance:<title>".
  static let barPrefix = "bar:", glancePrefix = "glance:"
  static func title(_ payload: String, _ prefix: String) -> String? {
    payload.hasPrefix(prefix) ? String(payload.dropFirst(prefix.count)) : nil
  }
}

extension View {
  /// A Usage bar the owner can drag onto the At a glance card. Every bar kind (a usage window, monthly
  /// credits, a balance) uses this one handler, keyed by the popover's name for the bar.
  @ViewBuilder func usageBarDrag(_ key: String?) -> some View {
    if let key {
      contentShape(Rectangle()).draggable(AtAGlance.barPrefix + key) {
        UsageDragChip(title: TrayPresentation.displayTitle(key), adds: true)
      }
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
  /// Bumped when the stored picks change, so the card redraws.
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
    return glance.showsPrompt || !AtAGlance.lines(glance).isEmpty ? glance : nil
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
      if stored != choices { choices = stored }  // Usage or Choose Bars changed them
    }
  }
}

/// A full-width card above Usage with the popover's collapsed row, drawn with the popover's own line view.
/// Drop a Usage bar on it to add a copy, drag one of its bars out to remove it, drop on a bar to put the
/// dragged one before it.
struct AtAGlanceCard: View {
  let account: MenuBarAccountSnapshot
  /// Edits the stored picks as they are at write time.
  let save: ((MenuBarBarChoices) -> MenuBarBarChoices) -> Void
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false
  @State private var isTargeted = false
  private typealias P = MenuBarPresentation

  var body: some View {
    AIMSection("At a glance", accessory: { Text("Same bars as the menu bar popover").aimText(.secondary) }) {
      if account.showsPrompt {
        Text(account.isVerified ? P.allowAccessSubtitle : P.signInSubtitle).aimText(.secondary)
      } else {
        TimelineView(.periodic(from: .now, by: 60)) { context in
          VStack(spacing: P.lineSpacing) {
            ForEach(Array(AtAGlance.lines(account).enumerated()), id: \.offset) { _, line in
              row(line, now: context.date)
            }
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

  @ViewBuilder private func row(_ line: P.Line, now: Date) -> some View {
    // The whole line is the content item, so the card's inset counts its full height, as in the popover.
    let view = MenuBarLine(line: line, account: account, now: now, showsUsed: showsUsed,
      labelWidth: P.labelColumnWidth(account, expanded: false)).uiLint(.item)
    if let key = line.key, !line.isHeading {
      view.contentShape(Rectangle())
        .draggable(AtAGlance.glancePrefix + key) {
          UsageDragChip(title: TrayPresentation.displayTitle(key), adds: false)
        }
        .dropDestination(for: String.self) { items, _ in drop(items, before: key) }
    } else {
      view
    }
  }

  private func drop(_ items: [String], before target: String?) -> Bool {
    guard let payload = items.first, let title = AtAGlance.title(payload, AtAGlance.barPrefix)
      ?? AtAGlance.title(payload, AtAGlance.glancePrefix), title != target else { return false }
    save { fresh in
      var current = account
      current.barChoices = fresh
      return AtAGlance.insert(title, before: target, current)
    }
    return true
  }
}

/// The drag image of a bar: its name with a green "+" (adds a copy) or a gray "−" (takes it out).
struct UsageDragChip: View {
  let title: String
  let adds: Bool

  var body: some View {
    HStack(spacing: 6) {
      Text(title).aimText(.body)
      Image(systemName: adds ? "plus.circle.fill" : "minus.circle.fill")
        .foregroundStyle(.white, adds ? AIMTheme.green : Color.gray)
    }
    .padding(.horizontal, 10).padding(.vertical, 6)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

/// A Usage group title. Double-click or "…" renames it in place for every account of the service.
struct UsageGroupTitle: View {
  let name: String
  let provider: ProviderID
  let rename: (String) -> Void
  @State private var isEditing = false
  @State private var text = ""
  @State private var isHovered = false
  @FocusState private var isFocused: Bool

  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      if isEditing {
        TextField("Group name", text: $text)
          .textFieldStyle(AIMSheetTextFieldStyle())
          .focused($isFocused)
          .frame(maxWidth: 200)
          .onSubmit(commit)
          .onExitCommand { isEditing = false }
          .onChange(of: isFocused) { _, focused in if !focused, isEditing { commit() } }
        Text("Renames it for every \(provider.guiName) account").aimText(.secondary)
        Spacer(minLength: 0)
      } else {
        Text(name).aimText(.section).lineLimit(1).onTapGesture(count: 2, perform: start)
        Spacer(minLength: 0)
        AIMIconButton(icon: .more, label: "Rename \(name)", action: start)
          .opacity(isHovered ? 1 : 0)
      }
    }
    .onHover { isHovered = $0 }
  }

  private func start() {
    text = name
    isEditing = true
    isFocused = true
  }

  private func commit() {
    isEditing = false
    if text != name { rename(text) }
  }
}
