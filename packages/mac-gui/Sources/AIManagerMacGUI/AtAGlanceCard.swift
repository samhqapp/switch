import AIManagerCore
import SwiftUI
import SwitchAppModel

/// The At a glance card and the Usage groups: pure rules over the service's Choose Bars picks
/// (`MenuBarBarChoices`), so the card, the popover's collapsed row and Choose Bars read one store.
enum AtAGlance {
  /// The account as the popover sees it, with the service's picks.
  static func account(_ id: UUID, _ provider: ProviderID, _ usage: ProviderUsage,
                      _ choices: MenuBarBarChoices) -> MenuBarAccountSnapshot? {
    guard let snapshot = MenuBarUsageSnapshot(providerUsage: usage) else { return nil }
    var account = MenuBarAccountSnapshot(id: id, identity: "", detail: "", isVerified: true, isActive: true,
      usage: snapshot, providerID: provider, identityIsFormatted: true)
    account.barChoices = choices
    return account
  }

  /// The card's bars: exactly the popover's collapsed row, headings left out.
  static func lines(_ account: MenuBarAccountSnapshot) -> [MenuBarPresentation.Line] {
    MenuBarPresentation.lines(for: account).filter { !$0.isHeading && $0.key != nil }
  }

  /// Puts a bar in the card before `target`, or at the end. Moving a card bar is the same call.
  static func insert(_ key: String, before target: String?, _ account: MenuBarAccountSnapshot) -> MenuBarBarChoices {
    var keys = lines(account).compactMap(\.key).filter { $0 != key }
    keys.insert(key, at: target.flatMap { keys.firstIndex(of: $0) } ?? keys.endIndex)
    return write(keys, account)
  }

  /// Takes a bar out of the card. The last bar stays, like Choose Bars.
  static func remove(_ key: String, _ account: MenuBarAccountSnapshot) -> MenuBarBarChoices {
    let keys = lines(account).compactMap(\.key).filter { $0 != key }
    return keys.isEmpty ? account.barChoices : write(keys, account)
  }

  /// Every bar's glance pick is written out, so the bars the card had by default stay in it.
  private static func write(_ keys: [String], _ account: MenuBarAccountSnapshot) -> MenuBarBarChoices {
    var choices = account.barChoices
    for title in MenuBarPresentation.barTitles([account]) { choices.glance[title] = keys.contains(title) }
    choices.order = keys
    return choices
  }

  struct Group: Equatable {
    /// "" is the main pool.
    let pool: String
    let titles: [String]
  }

  /// Usage's groups: the main pool first, then each pool in reported order, then empty new groups.
  static func groups(_ titles: [String], _ choices: MenuBarBarChoices) -> [Group] {
    func pool(_ title: String) -> String {
      choices.pools[title] ?? MenuBarPresentation.windowName(minutes: nil, title: title).pool ?? ""
    }
    var pools = [""]
    for title in titles where !pools.contains(pool(title)) { pools.append(pool(title)) }
    pools += choices.groups.filter { !pools.contains($0) }
    return pools.map { id in Group(pool: id, titles: titles.filter { pool($0) == id }) }
      .filter { !$0.titles.isEmpty || choices.groups.contains($0.pool) }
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

/// The At a glance card of one account, once its usage has bars. Its own view, so Usage keeps one height.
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
  /// Stale values never show beside a sign-in request, like Usage.
  private var usage: ProviderUsage? {
    let state = model.providerUsage[account.id]
    guard state?.needsSignIn != true, account.verification.state != .needsSignIn,
          let usage = state?.usage, usage.availability != .noPlan else { return nil }
    return usage
  }

  var body: some View {
    Group {
      if let usage, let glance = AtAGlance.account(account.id, provider, usage, choices) {
        AtAGlanceCard(account: glance, windows: usage.windows) { new in
          choices = new
          MenuBarBarPreferences.set(new, for: provider)
        }
      }
    }
    .onChange(of: provider) { _, provider in choices = MenuBarBarPreferences.choices(for: provider) }
    .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
      let stored = MenuBarBarPreferences.choices(for: provider)
      if stored != choices { choices = stored }  // Usage or Choose Bars changed them
    }
  }
}

/// A full-width card above Usage with the popover's collapsed bars. Drop a Usage bar on it to add a
/// copy, drag one of its bars out to remove it, drop on a bar to put the dragged one before it.
struct AtAGlanceCard: View {
  let account: MenuBarAccountSnapshot
  let windows: [UsageWindow]
  let save: (MenuBarBarChoices) -> Void
  @State private var isTargeted = false

  var body: some View {
    AIMSection("At a glance", accessory: { Text("Same bars as the menu bar popover").aimText(.secondary) }) {
      ForEach(AtAGlance.lines(account), id: \.key) { line in
        row(line)
          .contentShape(Rectangle())
          .draggable(AtAGlance.glancePrefix + (line.key ?? "")) {
            UsageDragChip(title: TrayPresentation.displayTitle(line.key ?? ""), adds: false)
          }
          .dropDestination(for: String.self) { items, _ in drop(items, before: line.key) }
      }
    }
    .overlay {
      RoundedRectangle(cornerRadius: AIMTheme.radius, style: .continuous)
        .strokeBorder(AIMTheme.blue, lineWidth: 2).opacity(isTargeted ? 1 : 0).allowsHitTesting(false)
    }
    .dropDestination(for: String.self) { items, _ in drop(items, before: nil) } isTargeted: { isTargeted = $0 }
  }

  @ViewBuilder private func row(_ line: MenuBarPresentation.Line) -> some View {
    if let window = windows.first(where: { $0.title == line.key }) {
      TimelineView(.periodic(from: .now, by: 60)) { context in
        ProviderWindowMeter(window: window, providerID: account.providerID, now: context.date)
      }
    } else {
      // Rows the popover adds beside the reported windows: monthly credits, the balance.
      LabeledContent(TrayPresentation.displayTitle(line.key ?? "")) {
        Text(line.balance ?? line.used.map { UsagePercentagePreferences.label(forUsed: $0, showsUsed: false) } ?? "–")
          .monospacedDigit()
      }
    }
  }

  private func drop(_ items: [String], before target: String?) -> Bool {
    guard let payload = items.first, let title = AtAGlance.title(payload, AtAGlance.barPrefix)
      ?? AtAGlance.title(payload, AtAGlance.glancePrefix), title != target else { return false }
    save(AtAGlance.insert(title, before: target, account))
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
