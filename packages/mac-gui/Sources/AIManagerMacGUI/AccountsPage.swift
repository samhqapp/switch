import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

/// The selected account's parts below its card, one at a time. The last pick is remembered.
enum AccountTab: String, CaseIterable {
  case usage = "Usage", activity = "Activity", files = "Files"
  static let key = "accountsTab"
}

/// The account list (drag to reorder) on the open page, and the dock with one account's details over its bottom.
/// A click only inspects an account; only a Switch button changes the account in use.
struct AccountsPage: View {
  @ObservedObject var model: AccountViewModel
  let query: String
  var openCleanup: () -> Void = {}
  @State private var pendingDeletion: AccountRecord?
  /// The selection restored at launch, which must not open the dock.
  @State private var restoredID: UUID?
  /// The account that Switch just put in use. The model selects it a moment later, which must not open the dock.
  @State private var switchedID: UUID?
  /// The dock also shows usage, activity and files.
  @State private var showsFullDetails = false
  @Environment(\.aimPageHeader) private var header
  @AppStorage(EmailPrivacy.key) private var hideEmails = false
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false

  private var accounts: [AccountRecord] {
    AccountSearch.filter(model.status?.accounts ?? [], query: query, hideEmails: hideEmails)
  }
  private var loading: Bool {
    !model.hasLoaded || (model.isBusy && model.status?.accounts.isEmpty != false)
  }

  var body: some View {
    let accounts = self.accounts
    let open = accounts.first { $0.id == model.inspectedAccountID }
    GeometryReader { geometry in
      let dockHeight = AccountsDock.height(
        expanded: showsFullDetails, pageHeight: geometry.size.height,
        showsDisk: open.map { AccountDisk.isKnown($0.identity.providerID) } ?? true)
      ZStack(alignment: .bottom) {
        // The dock floats over the list: the list keeps its layout and its place.
        AIMScrollPage(cover: open == nil ? 0 : dockHeight) {
          list(accounts)
          VStack(spacing: 0) {
            ChatIndexLine(store: model.manualRefresh)
            SavedChatsCard(model: model, openCleanup: openCleanup)
          }
          AccountsSettingsMatches(query: query, accountCount: accounts.count)
        }
        AccountsDock(
          account: open, model: model, showsUsed: showsUsed, height: dockHeight, expanded: $showsFullDetails,
          order: listOrder, step: step, close: { model.inspectedAccountID = nil },
          delete: { prepareDeletion(of: $0) })
      }
    }
    .clipped()
    // The same open page as Home: the header sits on the page's own color, so no seam shows.
    .environment(\.aimPageHeader, AnyView(
      header.frame(maxWidth: .infinity)
        .background { OverviewOpen.page.padding(.horizontal, -AIMTheme.pageMargin) }))
    .background(OverviewOpen.page)
    .environment(\.aimPageFadeKey, query)
    .accountDeletionAlert(model: model, pending: $pendingDeletion)
    .accountRenameAlert(model: model)
    .sheet(isPresented: $model.comparingResets) {
      ResetTimelineSheet(model: model) { model.comparingResets = false }
    }
    // The page restores its selection once per launch, then remembers each change.
    .onChange(of: model.hasLoaded, initial: true) { _, loaded in
      guard loaded, !AIMPlace.accountsFocusRestored else { return }
      AIMPlace.accountsFocusRestored = true
      let ids = model.status?.accounts.map(\.id) ?? []
      if let saved = AIMPlace.accountsFocus(in: ids), saved != model.selectedAccountID {
        restoredID = saved
        model.selectedAccountID = saved
      }
    }
    // A search that filters the open account out, or its deletion, closes the dock.
    .onChange(of: accounts.map(\.id)) { _, ids in
      if let open = model.inspectedAccountID, !ids.contains(open) { model.inspectedAccountID = nil }
    }
    // Before the selection below: one update can change both.
    .onChange(of: defaultIDs) { old, new in switchedID = old.isEmpty ? nil : new.subtracting(old).first }
    .onChange(of: model.selectedAccountID) { old, id in
      if AIMPlace.accountsFocusRestored { AIMPlace.saveAccountsFocus(id) }
      followSelection(from: old, to: id)
    }
  }

  private var defaultIDs: Set<UUID> {
    guard let status = model.status else { return [] }
    return Set(status.accounts.filter(status.isDefault).map(\.id))
  }

  @ViewBuilder private func list(_ accounts: [AccountRecord]) -> some View {
    if !accounts.isEmpty {
      TimelineView(.periodic(from: .now, by: 60)) { context in
        AccountsList(
          accounts: accounts, model: model, openID: model.inspectedAccountID, now: context.date,
          hideEmails: hideEmails, showsUsed: showsUsed, canReorder: query.isEmpty,
          inspect: toggle,
          onMove: query.isEmpty
            ? { id, target in Task { await model.moveAccount(id, to: target) } } : nil,
          contextMenu: { AnyView(accountContextMenu(for: $0)) })
      }
    } else if loading {
      AIMLoadingRows(count: 3)
    } else if !query.isEmpty, model.status?.accounts.isEmpty == false {
      Text("No accounts match “\(query)”.").aimText(.body).foregroundStyle(.secondary)
        .padding(.horizontal, OverviewOpen.innerInset).padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      EmptyAccountView(model: model)
    }
  }

  /// The accounts from top to bottom, as the list shows them.
  private func listOrder() -> [UUID] {
    AccountsRowLayout.grouped(accounts, serviceOrder: MenuBarServicePreferences.order())
      .flatMap(\.accounts).map(\.id)
  }

  /// A click on the open account closes the dock; a click on another one shows it there.
  private func toggle(_ id: UUID) {
    if model.inspectedAccountID == id { model.inspectedAccountID = nil } else { inspect(id) }
  }

  private func inspect(_ id: UUID) {
    switchedID = nil
    model.inspectedAccountID = id
    model.selectedAccountID = id
  }

  /// Up and Down walk the list with the dock open.
  private func step(_ offset: Int) {
    let ids = listOrder()
    guard let open = model.inspectedAccountID, let index = ids.firstIndex(of: open),
      ids.indices.contains(index + offset) else { return }
    inspect(ids[index + offset])
  }

  /// A selection made elsewhere (an added or a checked account) shows its details. Switching the account
  /// in use, a deletion, and the restored selection move the selection too, and leave the dock alone.
  private func followSelection(from old: UUID?, to id: UUID?) {
    let restored = restoredID, switched = switchedID
    restoredID = nil
    switchedID = nil
    guard let old, let id, id != restored, id != switched, id != model.inspectedAccountID,
      let accounts = model.status?.accounts, accounts.contains(where: { $0.id == old }),
      accounts.contains(where: { $0.id == id }) else { return }
    model.inspectedAccountID = id
  }

  @ViewBuilder
  private func accountContextMenu(for account: AccountRecord) -> some View {
    let isDefault = model.status?.isDefault(account) == true
    Button(isDefault ? AccountActionCopy.usingDefault : AccountActionCopy.use) {
      Task { await model.switchDefault(to: account.id) }
    }
    .disabled(model.isBusy)
    if AccountMenuItems.canSignInAgain(account.identity.providerID) {
      Button("Sign in again") { Task { await model.beginSignIn(for: account.id) } }
        .disabled(model.isBusy)
    }
    if account.usesGenericDetail {
      Button("Refresh usage") {
        Task { await model.refreshAnyUsage(accountID: account.id) }
      }
      .disabled(model.isBusy || model.providerUsage[account.id]?.isRefreshing == true)
    } else {
      Button(
        isDefault
          ? AccountActionCopy.open(account.identity.providerID)
          : AccountActionCopy.useAndOpen(account.identity.providerID)
      ) {
        Task { await model.openAccount(account.id) }
      }
      .disabled(model.isBusy)
      Button(AccountActionCopy.check) {
        Task { await model.checkAccount(account.id) }
      }
      .disabled(model.isBusy)
      Button(account.identity.providerID == .claudeCode ? "Copy config path" : AccountActionCopy.copyAuthPath) {
        model.copySavedAuthPath(for: account.id)
      }
    }
    PauseUsageToggle(accountID: account.id)
    Button("Rename…") { model.renamingAccountID = account.id }
      .disabled(model.isBusy || !model.canRename(account))
    Divider()
    Button("Move up") {
      if let target = model.adjacentAccountID(to: account.id, offset: -1) {
        Task { await model.moveAccount(account.id, to: target) }
      }
    }.disabled(model.isBusy || model.adjacentAccountID(to: account.id, offset: -1) == nil)
    Button("Move down") {
      if let target = model.adjacentAccountID(to: account.id, offset: 1) {
        Task { await model.moveAccount(account.id, to: target) }
      }
    }.disabled(model.isBusy || model.adjacentAccountID(to: account.id, offset: 1) == nil)
    Divider()
    Button(AccountActionCopy.delete, role: .destructive) {
      prepareDeletion(of: account)
    }
    .disabled(model.isBusy || !model.canDeleteAccount(account.id))
  }

  private func prepareDeletion(of account: AccountRecord) {
    model.requestDeletion(of: account, into: $pendingDeletion)
  }
}
/// Drag-to-reorder math for the Accounts list.
enum AccountReorder {
  /// The account to move and the account whose position it takes, or nil when nothing changes.
  /// `destination` is SwiftUI's insertion offset in the list before the move.
  static func move(
    accountIDs: [UUID], from source: IndexSet, to destination: Int
  ) -> (accountID: UUID, targetID: UUID)? {
    guard source.count == 1, let from = source.first, accountIDs.indices.contains(from),
          (0...accountIDs.count).contains(destination) else { return nil }
    let to = destination > from ? destination - 1 : destination
    guard to != from, accountIDs.indices.contains(to) else { return nil }
    return (accountIDs[from], accountIDs[to])
  }
}

struct AccountListRow: View {
  let account: AccountRecord, selected: Bool, isDefault: Bool
  /// Open incident of the account's provider; a dot shows beside the provider name when it is minor or worse.
  var providerStatus: ProviderStatusEntry? = nil
  /// Only changes when "Hide email addresses" does, so the row redraws.
  var hidesEmails = false
  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      AccountCell(account: account, hideEmails: hidesEmails, providerStatus: providerStatus)
      Spacer(minLength: 4)
      if isDefault {
        AIMIcon(name: .check).aimText(.body).foregroundStyle(AIMTheme.green)
          .help("Default account")
      }
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityValue(
      [isDefault ? "Default account" : "Not the default account",
       ProviderStatusDot.text(providerStatus).map { "Provider status: \($0)" }]
        .compactMap { $0 }.joined(separator: ". "))
  }
}
private struct EmptyAccountView: View {
  @ObservedObject var model: AccountViewModel
  var body: some View {
    AIMDetailPage {
      AIMSection("Account") {
        if !model.hasLoaded {
          HStack(spacing: AIMTheme.rowSpacing) {
            ProgressView().controlSize(.small)
            Text("Loading accounts…").aimText(.body)
          }
        } else {
          VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
            Text("Add your first account").aimText(.section)
            Text(AccountViewModel.noLiveLoginText).aimText(.secondary)
            AIMButton(title: "Add Account", icon: .plus, tone: .primary, disabled: model.isBusy) {
              Task { await model.beginAddAccount() }
            }
          }
        }
      }
    }
  }
}

struct AccountDetail: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let tab: AccountTab
  let delete: () -> Void
  @AppStorage(EmailPrivacy.key) private var hideEmails = false
  private var issues: [LinkedSettingsDivergence] {
    model.status?.linkedSettingsDivergences.filter { $0.accountID == account.id } ?? []
  }
  var body: some View {
    AIMDetailPage {
      repair
      switch tab {
      case .usage:
        // The card hides itself when the popover shows no bars for this account.
        ProviderGlancePanel(accountID: account.id)
        ProviderUsagePanel(account: account, model: model, tab: .usage)
        if account.identity.providerID == .droid { DroidUsageKeyPanel(account: account, model: model) }
      case .activity:
        ProviderUsagePanel(account: account, model: model, tab: .activity)
        if account.identity.providerID == .claudeCode {
          ClaudeActivityPanel(model: model)
        } else if account.identity.providerID == .droid {
          ClaudeActivityPanel(model: model, providerID: .droid)
          if !model.droidMissions.isEmpty { DroidMissionsCard(model: model) }
        } else {
          ClaudeActivityPanel(model: model, providerID: account.identity.providerID, accountID: account.id)
        }
      case .files:
        files
      }
    }
    .modifier(GlanceDragScope(account: account, model: model))
  }

  @ViewBuilder private var files: some View {
      AIMSection("Account details") {
        DetailRow(label: account.identity.providerID == .claudeCode ? "Profile config" : "Saved sign-in",
                  value: account.credentialFile.path)
        DetailRow(label: "Source", value: account.source.path)
        DetailRow(
          label: "\(account.identity.providerID.guiName) home",
          value: account.identity.providerID == .claudeCode ? account.home.path
            : account.identity.providerID == .droid ? model.paths.droidHome.path
            : account.identity.providerID == .grokBuild
              ? model.paths.grokHome.path : model.paths.defaultHome.path)
        DetailRow(
          label: "Imported",
          value: account.importedAt.formatted(date: .abbreviated, time: .shortened))
        DetailRow(
          label: "Last used",
          value: account.lastUsedAt?.formatted(date: .abbreviated, time: .shortened)
            ?? "Not launched yet")
      }
  }

  /// Shows on every tab: broken account data comes before anything else.
  @ViewBuilder private var repair: some View {
      if !issues.isEmpty {
        AIMSection("Account data needs repair") {
          ForEach(issues) { issue in
            HStack(spacing: AIMTheme.sectionSpacing) {
              AIMIcon(name: .warning).aimText(.body).foregroundStyle(AIMTheme.amber)
              VStack(alignment: .leading, spacing: 2) {
                AIMCopyablePath(path: issue.relativePath)
                AIMCopyablePath(path: issue.localPath.path)
              }
              Spacer()
              WarningCopyButton(label: "Copy repair warning") {
                model.copyWarnings([
                  "Account data needs repair: \(issue.relativePath)\nLocation: \(issue.localPath.path)"
                ])
              }
              AIMButton(title: "Back up and repair", tone: .danger, disabled: model.isBusy) {
                Task { await model.repairLinkedSetting(issue) }
              }
            }
          }
        }
      }
  }
}

// MARK: - Focus and data

enum OverviewFocus {
  /// The default account that was switched most recently, else the first account.
  static func defaultAccountID(in status: ManagerStatus?) -> UUID? {
    guard let status else { return nil }
    let ordered = status.accounts.enumerated().filter { status.isDefault($0.element) }.sorted { left, right in
      let first = left.element.lastUsedAt ?? .distantPast
      let second = right.element.lastUsedAt ?? .distantPast
      return first != second ? first > second : left.offset < right.offset
    }
    return ordered.first?.element.id ?? status.accounts.first?.id
  }
}

enum OverviewFormat {
  /// "in 6d 8h", "in 1h 45m", or the exact time without its "Resets" prefix.
  static func compactReset(
    _ reset: Date, now: Date = Date(), exact: Bool? = nil, usedPercent: Double? = nil
  ) -> String {
    if reset <= now { return ResetDisplay.pastText(usedPercent: usedPercent) }
    if exact ?? ResetDisplay.isExact() {
      return UsageResetLabel.text(until: reset, now: now, exact: true)
        .replacingOccurrences(of: "Resets ", with: "")
    }
    let minutes = Int(max(0, reset.timeIntervalSince(now)) / 60)
    if minutes == 0 { return "in <1m" }
    let days = minutes / 1_440, hours = (minutes % 1_440) / 60, rest = minutes % 60
    if days > 0 { return "in \(days)d \(hours)h" }
    if hours > 0 { return "in \(hours)h \(rest)m" }
    return "in \(rest)m"
  }

  enum RowAction { case isDefault, signIn, allowAccess, switchTo, none }

  /// The last table column: "Allow access" for a Droid that waits for it (even the default one,
  /// whose usage stays blank until the owner allows it), the default marker, "Sign in" for a dead
  /// login whose provider supports sign-in again, none for an expired API-key or import-only
  /// account, else "Switch".
  @MainActor static func rowAction(for account: AccountRecord, model: AccountViewModel) -> RowAction {
    if model.needsDroidAccess(account) { return .allowAccess }
    if model.status?.isDefault(account) == true { return .isDefault }
    if model.needsSignIn(account) {
      return ProviderChoices.canSignInAgain(account.identity.providerID) ? .signIn : .none
    }
    return .switchTo
  }

  static func percent(_ window: UsageWindow?, showsUsed: Bool) -> String {
    guard let used = window?.usedPercent else { return "–" }
    return "\(UsagePercentagePreferences.displayedPercentage(forUsed: Int(used.rounded()), showsUsed: showsUsed))%"
  }
}

/// Refreshes the saved account through an isolated, account-scoped sign-in.
struct SignInButton: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  /// False in a list row, where the view's one prominent action sits elsewhere.
  var prominent = true
  /// A fixed width, so the button matches the disabled Default button in a table row.
  var width: CGFloat? = nil
  /// "Sign in again" on the focused card; a table row passes the short "Sign in".
  var title = "Sign in again"

  @ViewBuilder var body: some View {
    if ProviderChoices.canSignInAgain(account.identity.providerID) {
      Button(title) { Task { await model.beginSignIn(for: account.id) } }
        .buttonStyle(AIMPushButtonStyle(prominent: prominent, width: width))
        .disabled(model.isBusy)
        .accessibilityHint("Signs in to \(account.identity.providerID.guiName) again")
    }
  }
}

/// Lets Switch read a Droid login so its usage can load. The Accounts table row and the focused card share it.
struct AllowAccessButton: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  /// A fixed width in a table row, so the button matches the Default and Switch buttons.
  var width: CGFloat? = nil
  /// "Allow" in a table row, where the usage column already says "Allow access to see usage".
  var title = "Allow access"

  var body: some View {
    Button(title) { Task { await model.allowDroidUsageAccess(accountID: account.id) } }
      .buttonStyle(AIMPushButtonStyle(width: width))
      .disabled(model.isBusy || model.providerUsage[account.id]?.isRefreshing == true)
      .help("Allow Switch to read Droid's login for usage")
  }
}

extension AccountRecord {
  /// A verified account can become the default.
  var canSwitchDefault: Bool {
    switch verification.state {
    case .imported, .verifiedLocally, .verifiedWithCodex: true
    case .needsSignIn, .unsupported: false
    }
  }
}

enum AccountUsageSummary {
  struct EmptyReason {
    let short: String
    let full: String
    /// Shown as a small "?" tooltip beside `short`.
    var help: String? = nil
  }

  @MainActor static func reason(for account: AccountRecord, model: AccountViewModel) -> EmptyReason {
    let state = model.providerUsage[account.id]
    if model.needsSignIn(account) {
      let providerID = account.identity.providerID
      if ProviderChoices.canSignInAgain(providerID) {
        return EmptyReason(short: "Sign in to see usage", full: "Sign in to see usage")
      }
      let guidance = ProviderChoices.recoveryGuidance(for: providerID)
      let short = ProviderChoices.isAPIKeyProvider(providerID)
        ? "Replace API key"
        : "Sign in in \(providerID.guiName)"
      return EmptyReason(short: short, full: guidance, help: guidance)
    }
    if model.needsDroidAccess(account) {
      return EmptyReason(short: "Allow access to see usage", full: "Allow access to see usage")
    }
    if let failure = model.usageError(for: account) {
      if let help = AntigravityLimits.help(for: failure) {
        return EmptyReason(short: AntigravityLimits.short, full: "\(AntigravityLimits.short). \(help)", help: help)
      }
      return EmptyReason(short: "Couldn't check", full: "Couldn't check usage: \(failure)")
    }
    if state?.usage?.availability == .noPlan {
      return EmptyReason(short: "No Go plan", full: "No Go subscription on this key")
    }
    if state?.checkedAt != nil {
      return EmptyReason(short: "No usage available", full: "\(account.identity.providerID.guiName) reports no usage")
    }
    return EmptyReason(short: "Not checked yet", full: "Not checked yet")
  }

  @MainActor static func emptyWindows(for account: AccountRecord, model: AccountViewModel) -> [UsageWindow] {
    let cached = model.providerUsage[account.id]?.usage?.windows ?? []
    if !cached.isEmpty {
      return cached.map { UsageWindow(id: $0.id, title: $0.title, usedPercent: nil) }
    }
    if let windows = model.status?.accounts.lazy
      .filter({ $0.identity.providerID == account.identity.providerID })
      .compactMap({ model.providerUsage[$0.id]?.usage?.windows })
      .first(where: { !$0.isEmpty }) {
      return windows.map { UsageWindow(id: $0.id, title: $0.title, usedPercent: nil) }
    }
    return placeholder(for: account.identity.providerID).windows
  }

  static func placeholder(for providerID: ProviderID) -> (heading: String?, windows: [UsageWindow]) {
    let (heading, names): (String?, [String]) = switch providerID.rawValue {
    case "codex": ("Codex", ["Session", "Weekly"])
    case "claude-code", "grok-build": (nil, ["Session", "Weekly"])
    case "opencodego": (nil, ["5 hours", "Weekly", "Monthly"])
    case "droid": (nil, ["Standard tokens"])
    case "gemini-cli": (nil, ["Pro models", "Flash models"])
    default: (nil, ["Usage"])
    }
    return (heading, names.map { UsageWindow(id: $0, title: $0, usedPercent: nil) })
  }
  /// The visible usage windows of an account, primary first. Empty when usage is unknown or the
  /// account needs a new sign-in (stale values never sit beside that state).
  @MainActor static func windows(for account: AccountRecord, model: AccountViewModel) -> [UsageWindow] {
    model.needsSignIn(account) ? [] : model.accountWindows[account.id] ?? []
  }

}

// MARK: - Shared account actions

/// The items of an account's More menu and a table row's context menu: copy, menu-bar choice,
/// refresh, check, and delete.
struct AccountMenuItems: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let delete: () -> Void
  @Environment(\.aimCopyPath) private var copyPath

  static func canSignInAgain(_ providerID: ProviderID) -> Bool {
    ProviderChoices.canSignInAgain(providerID)
  }

  var body: some View {
    Button("Copy Name") { _ = copyPath(account.identity.realAccountLabel) }
    Button("Rename…") { model.renamingAccountID = account.id }
      .disabled(model.isBusy || !model.canRename(account))
    if !account.usesGenericDetail {
      Button(account.identity.providerID == .claudeCode ? "Copy Config Path" : AccountActionCopy.copyAuthPath) {
        model.copySavedAuthPath(for: account.id)
      }
    }
    Divider()
    AccountMenuBarItems(accountID: account.id).id(account.id)
    Divider()
    Button("Refresh Usage") { Task { await model.refreshAnyUsage(accountID: account.id) } }
      .disabled(model.isBusy)
    Button("Compare Resets") { model.comparingResets = true }
    PauseUsageToggle(accountID: account.id)
    if Self.canSignInAgain(account.identity.providerID) {
      Button("Sign in again") { Task { await model.beginSignIn(for: account.id) } }
        .disabled(model.isBusy)
    }
    if !account.usesGenericDetail {
      Button("Check Account") { Task { await model.checkAccount(account.id) } }
        .disabled(model.isBusy)
    }
    Divider()
    Button("Delete…", role: .destructive, action: delete)
      .disabled(model.isBusy || !model.canDeleteAccount(account.id))
  }
}

struct PauseUsageToggle: View {
  @AppStorage private var paused: Bool

  init(accountID: UUID) {
    _paused = AppStorage(wrappedValue: false, UsageRefreshPause.key(accountID))
  }

  var body: some View {
    Toggle("Pause Automatic Refresh", isOn: $paused)
  }
}

/// "Show in Popover" (a checkmark item) and "Use Settings Default".
struct AccountMenuBarItems: View {
  let accountID: UUID
  @AppStorage(MenuBarUsagePreferences.defaultKey) private var defaultShowUsage = true
  @State private var showsOverride: Bool?

  init(accountID: UUID) {
    self.accountID = accountID
    _showsOverride = State(initialValue: MenuBarUsagePreferences.explicitValue(for: accountID))
  }

  var body: some View {
    Toggle("Show in Popover", isOn: Binding(
      get: { showsOverride ?? defaultShowUsage },
      set: { value in
        MenuBarUsagePreferences.setOverride(value, for: accountID)
        showsOverride = value
      }))
    Button("Use Settings Default") {
      MenuBarUsagePreferences.useDefault(for: accountID)
      showsOverride = nil
    }
    .disabled(showsOverride == nil)
  }
}

/// The More menu of an account: a square [⋯] button.
struct AccountMoreMenu: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let delete: () -> Void

  var body: some View {
    AIMIconMenu(icon: .ellipsis, label: "More actions") {
      AccountMenuItems(account: account, model: model, delete: delete)
    }
    .help("More actions for this account")
  }
}

/// All account deletion entry points use the same confirmation and delay.
struct AccountDeletionAlert: ViewModifier {
  @ObservedObject var model: AccountViewModel
  @Binding var pending: AccountRecord?

  func body(content: Content) -> some View {
    content.sheet(item: $pending) { account in
      AccountDeletionConfirmation(model: model, account: account, pending: $pending)
        .id(account.id)
    }
  }

  static func message(for account: AccountRecord, model: AccountViewModel) -> String {
    let removal = "Remove this account's saved sign-in from Switch. Conversations, settings, and usage stats stay."
    if model.status?.isDefault(account) == true,
       let replacement = model.deletionReplacement(for: account.id) {
      return "\(removal) \(replacement.identity.loginLabel) will become the default for new \(account.identity.providerID.guiName) sessions."
    }
    return removal
  }
}

extension View {
  func accountDeletionAlert(model: AccountViewModel, pending: Binding<AccountRecord?>) -> some View {
    modifier(AccountDeletionAlert(model: model, pending: pending))
  }

  func accountRenameAlert(model: AccountViewModel) -> some View {
    modifier(AccountRenameAlert(model: model))
  }
}

/// Renames any account with the owner's own name. Return saves, Esc cancels, an empty name goes back to
/// the automatic name.
struct AccountRenameAlert: ViewModifier {
  @ObservedObject var model: AccountViewModel
  @State private var name = ""

  private var account: AccountRecord? {
    model.status?.accounts.first { $0.id == model.renamingAccountID }
  }

  /// The name as shown now, for the title.
  private var shownName: String { account?.identity.accountLabel ?? "" }
  /// The field's start text; never an email, so an unchanged Return saves nothing.
  private var draft: String { account?.identity.renameDraft ?? "" }

  func body(content: Content) -> some View {
    content.sheet(isPresented: Binding(get: { account != nil }, set: { if !$0 { model.renamingAccountID = nil } })) {
      if let account {
        AIMAppSheet(
          icon: .provider(account.identity.providerID), title: "Rename \(shownName.isEmpty ? "account" : shownName)",
          subtitle: account.identity.providerID.guiName, actionTitle: "Rename",
          action: { save(account) }, cancel: { model.renamingAccountID = nil }
        ) {
          AIMSheetField(title: "Account name", text: $name, prompt: "Automatic name") { save(account) }
          AIMSheetHelp(text: "Leave it empty to use the automatic name. Its sign-in and default stay the same.")
        }
      }
    }
    .onChange(of: model.renamingAccountID, initial: true) { name = draft }
  }

  private func save(_ account: AccountRecord) {
    // Closing the sheet clears `renamingAccountID`, and the onChange above then resets `name`: read it first.
    let next = name, unchanged = draft
    model.renamingAccountID = nil
    guard next.trimmingCharacters(in: .whitespacesAndNewlines) != unchanged else { return }
    Task { await model.renameAccount(account.id, to: next) }
  }
}

extension AccountViewModel {
  /// Starts the delete confirmation.
  func requestDeletion(of account: AccountRecord, into pending: Binding<AccountRecord?>) {
    guard canDeleteAccount(account.id) else { return }
    pending.wrappedValue = account
  }
}
