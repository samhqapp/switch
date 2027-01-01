import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

enum AccountsDockMotion {
  static let open = 0.25
  static let close = 0.20
  static let fade = 0.12
  /// How far the content travels when another account takes the dock.
  static let travel: CGFloat = 14

  static func curve(_ duration: Double) -> Animation { .timingCurve(0.22, 1, 0.36, 1, duration: duration) }
}

/// What the dock showed last. The outgoing content reads the direction while it leaves, so a quick change of
/// mind still moves the right way. A plain class: a change here never redraws anything by itself.
@MainActor final class AccountsReel {
  private(set) var id: UUID?
  /// 1 when the new account sits lower in the list, -1 when higher, 0 when the dock opens or closes.
  private(set) var direction: CGFloat = 0
  /// Where the bars stood, so the new account's bars run from there.
  private(set) var startShares: [Double] = []
  private var shares: [Double] = []

  func show(_ next: UUID?, shares nextShares: [Double], order: () -> [UUID]) {
    if next != id {
      direction = 0
      startShares = []
      if let id, let next {
        let ids = order()
        if let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: next) { direction = to > from ? 1 : -1 }
        startShares = shares
      }
      id = next
    }
    shares = nextShares
  }
}

/// "Follows the list": the old account leaves one way, the next one arrives from the other.
private struct AccountsReelTransition: Transition {
  let reel: AccountsReel
  let reduceMotion: Bool

  func body(content: Content, phase: TransitionPhase) -> some View {
    let travel = reduceMotion ? 0 : MainActor.assumeIsolated { reel.direction } * AccountsDockMotion.travel
    content
      .offset(y: phase == .willAppear ? travel : phase == .didDisappear ? -travel : 0)
      .opacity(phase.isIdentity ? 1 : 0)
  }
}

/// The details of one account in a sheet over the bottom of the list, flush with both edges. The list keeps its
/// layout and only scrolls (`AIMScrollPage.cover`). Another account changes the content of the same dock;
/// Details makes it taller for the full usage, activity and files.
struct AccountsDock: View {
  let account: AccountRecord?
  @ObservedObject var model: AccountViewModel
  let showsUsed: Bool
  /// From `height(expanded:pageHeight:)`: the page leaves the same room below its list.
  let height: CGFloat
  @Binding var expanded: Bool
  let order: () -> [UUID]
  let step: (Int) -> Void
  let close: () -> Void
  let delete: (AccountRecord) -> Void

  @State private var reel = AccountsReel()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// The pane in a short window, and above the full details. Otherwise the graph takes the room up to `tallPane`.
  static let paneHeight: CGFloat = 300
  static let tallPane: CGFloat = 420
  static let radius: CGFloat = 5
  static let fill = AIMTheme.dynamic(light: .white, dark: NSColor(hex: 0x29292B))

  /// Leaves at least 200 pt for the page header and the list, unless the window is too short for that.
  static func height(expanded: Bool, pageHeight: CGFloat) -> CGFloat {
    expanded
      ? paneHeight + min(max(pageHeight - paneHeight - 200, 160), 420)
      : min(max(pageHeight - 200, paneHeight), tallPane)
  }

  var body: some View {
    let isOpen = account != nil
    let _ = reel.show(
      account?.id, shares: account.map { shares(of: $0) } ?? [], order: order)
    ZStack(alignment: .bottom) {
      if let account {
        sheet(account)
          // Its shadow leaves the page with it.
          .transition(reduceMotion ? .opacity : .offset(y: height + 40))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .animation(motion(isOpen ? AccountsDockMotion.open : AccountsDockMotion.close), value: isOpen)
    .background { AccountsDockKeys(isOpen: isOpen, step: step, close: close) }
    .onChange(of: isOpen) { _, open in if !open { expanded = false } }
    .allowsHitTesting(isOpen)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(account.map { "Account details, \($0.identity.loginLabel)" } ?? "Account details")
    .accessibilityHidden(!isOpen)
  }

  private func sheet(_ account: AccountRecord) -> some View {
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: Self.radius, topTrailingRadius: Self.radius, style: .continuous)
    return ZStack(alignment: .top) {
      VStack(spacing: 0) {
        AccountsDockPane(
          account: account, model: model, expanded: expanded, toggleDetails: { expanded.toggle() },
          delete: { delete(account) })
          .frame(height: expanded ? Self.paneHeight : height)
        if expanded {
          AccountsDockDetails(account: account, model: model, delete: { delete(account) })
            .frame(height: height - Self.paneHeight)
            .transition(.opacity)
        }
      }
      .id(account.id)
      .transition(AccountsReelTransition(reel: reel, reduceMotion: reduceMotion))
    }
    .frame(maxWidth: .infinity)
    .animation(motion(AccountsDockMotion.open), value: account.id)
    .frame(height: height, alignment: .top)
    // Outside the moving content, so it stands still while the accounts change.
    .overlay(alignment: .top) { StorageCloseButton(action: close).accessibilityLabel("Close details") }
    .background(Self.fill)
    .clipShape(shape)
    // Only the top edge and its two corners: the sides and the bottom run into the window.
    .overlay {
      Color.clear.aimBorder(AIMTheme.cardBorder, in: shape)
        .mask(alignment: .top) { Rectangle().frame(height: Self.radius) }
        .allowsHitTesting(false)
    }
    .background(shape.fill(Self.fill).shadow(color: .black.opacity(0.14), radius: 14, y: -4))
    .animation(reduceMotion ? nil : motion(AccountsDockMotion.open), value: height)
  }

  /// Reduce Motion: nothing moves or resizes, the content only fades.
  private func motion(_ duration: Double) -> Animation? {
    guard AIMMotion.isLive else { return nil }
    return reduceMotion ? AIMMotion.fade(AccountsDockMotion.fade) : AccountsDockMotion.curve(duration)
  }

  private func shares(of account: AccountRecord) -> [Double] {
    AccountLimit.all(for: account, model: model).map { $0.share(showsUsed: showsUsed) }
  }
}

// MARK: - The pane

/// The chosen limit over time, then the facts and the actions. The list behind it already names the account.
private struct AccountsDockPane: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let expanded: Bool
  let toggleDetails: () -> Void
  let delete: () -> Void
  @Environment(\.aimCopyPath) private var copyPath
  @State private var showsInTray: Bool
  /// The limit picked in the menu, nil for the default one.
  @State private var pickedLimit: String?

  init(
    account: AccountRecord, model: AccountViewModel, expanded: Bool,
    toggleDetails: @escaping () -> Void, delete: @escaping () -> Void
  ) {
    self.account = account
    self.model = model
    self.expanded = expanded
    self.toggleDetails = toggleDetails
    self.delete = delete
    _showsInTray = State(initialValue: Self.isInTray(account.id))
  }

  private static let inset: CGFloat = 24

  private var providerID: ProviderID { account.identity.providerID }
  private var name: String { account.identity.loginLabel }
  private var inUse: Bool { model.status?.isDefault(account) == true }
  private var signedOut: Bool { model.needsSignIn(account) }
  private var needsRepair: Bool {
    model.status?.linkedSettingsDivergences.contains { $0.accountID == account.id } == true
  }

  private static func isInTray(_ id: UUID) -> Bool { !MenuBarServicePreferences.hiddenAccounts().contains(id) }

  var body: some View {
    let limits = AccountLimit.all(for: account, model: model)
    let limit = limits.first { $0.id == pickedLimit } ?? Self.mainLimit(limits)
    return VStack(spacing: 0) {
      controls(limits, shown: limit).frame(height: 44).padding(.top, 4).padding(.horizontal, Self.inset)
      TimelineView(.periodic(from: .now, by: 60)) { context in
        VStack(spacing: 8) {
          Group {
            if let limit {
              AccountLimitGraph(account: account, model: model, limit: limit, now: context.date)
            } else {
              missingLimits
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          facts(now: context.date)
        }
        .padding(.horizontal, Self.inset)
        .padding(.bottom, 6)
      }
      actions
        .padding(.horizontal, Self.inset - AccountsDockActionStyle.inset)
        .frame(height: 44)
        .overlay(alignment: .top) { AIMHairline() }
    }
    .onDefaultsChange(for: MenuBarChanges.serviceKeys) { showsInTray = Self.isInTray(account.id) }
  }

  /// Which limit the graph shows on the left, the main action on the right. Both stay clear of the grabber.
  private func controls(_ limits: [AccountLimit], shown: AccountLimit?) -> some View {
    HStack(spacing: StorageCloseButton.size.width + 16) {
      Group {
        if let shown { limitMenu(limits, shown: shown) } else { Color.clear.frame(height: 1) }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      ViewThatFits(in: .horizontal) {
        mainActions(compact: false)
        mainActions(compact: true)
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
    }
  }

  private func mainActions(compact: Bool) -> some View {
    HStack(spacing: 8) {
      openAction(compact: compact)
      mainAction
    }
  }

  /// `compact` leaves the app's name to the tooltip and VoiceOver.
  @ViewBuilder private func openAction(compact: Bool) -> some View {
    if !account.usesGenericDetail {
      let title = inUse ? AccountActionCopy.open(providerID) : AccountActionCopy.useAndOpen(providerID)
      Button(compact ? (inUse ? "Open" : "Switch & Open") : title) {
        Task { await model.openAccount(account.id) }
      }
      .buttonStyle(AIMPushButtonStyle())
      .disabled(model.isBusy || (!inUse && !account.canSwitchDefault))
      .help(title)
      .accessibilityLabel(title)
    } else if let dashboard = ProviderCatalog.spec(providerID)?.dashboard {
      AIMButton(title: "Open dashboard", disabled: model.isBusy) { model.openDashboard(dashboard) }
    }
  }

  /// The same choice as the row's button, as the one prominent action here. The account in use can be
  /// signed out too, and its row has no button.
  @ViewBuilder private var mainAction: some View {
    let width: CGFloat = 84
    switch OverviewFormat.rowAction(for: account, model: model) {
    case .isDefault where signedOut, .signIn:
      SignInButton(account: account, model: model, width: width, title: "Sign in")
    case .allowAccess:
      AllowAccessButton(account: account, model: model)
    case .switchTo:
      Button(AccountActionCopy.use) { Task { await model.switchDefault(to: account.id) } }
        .buttonStyle(AIMPushButtonStyle(prominent: true, width: width))
        .disabled(model.isBusy || !account.canSwitchDefault)
        .accessibilityLabel("Switch \(providerID.guiName) to \(name)")
    case .isDefault, .none:
      EmptyView()
    }
  }

  // MARK: Limits

  /// The longest limit: monthly, then weekly. A limit for the whole account goes before one for a single model.
  private static func mainLimit(_ limits: [AccountLimit]) -> AccountLimit? {
    let longest = limits.map { AccountLimitHistory.duration($0.window) }.max()
    let candidates = limits.filter { AccountLimitHistory.duration($0.window) == longest }
    return candidates.first { !$0.isForOneModel } ?? candidates.first
  }

  /// Every limit of the account. The short ones, such as the 5-hour Session, have their own part below.
  @ViewBuilder private func limitMenu(_ limits: [AccountLimit], shown: AccountLimit) -> some View {
    if limits.count == 1 {
      Text(shown.title).aimText(.heading).lineLimit(1).help(shown.title)
    } else {
      let long = limits.filter { !Self.isShort($0) }
      let short = limits.filter(Self.isShort)
      Menu {
        ForEach(long) { limitChoice($0, shown: shown) }
        if !short.isEmpty {
          Section("Short limits") { ForEach(short) { limitChoice($0, shown: shown) } }
        }
      } label: {
        HStack(spacing: 6) {
          Text(shown.title).lineLimit(1)
          Image(systemName: "chevron.down").aimFont(.secondary).foregroundStyle(.secondary)
        }
      }
      .menuStyle(.button)
      .buttonStyle(AIMPushButtonStyle())
      .menuIndicator(.hidden)
      .help("Choose the limit to show")
      .accessibilityLabel("Limit")
      .accessibilityValue(shown.title)
    }
  }

  private static func isShort(_ limit: AccountLimit) -> Bool {
    let minutes = AccountLimitHistory.duration(limit.window)
    return minutes > 0 && minutes <= 1_440
  }

  private func limitChoice(_ limit: AccountLimit, shown: AccountLimit) -> some View {
    Toggle(
      "\(limit.title), \(limit.percent(showsUsed: false)) left",
      isOn: Binding(get: { limit.id == shown.id }, set: { _ in pickedLimit = limit.id }))
  }

  private var missingLimits: some View {
    let missing = AccountLimit.missing(for: account, model: model)
    return VStack(spacing: 2) {
      HStack(spacing: 5) {
        Text(missing.text).aimText(.body).foregroundStyle(.secondary).lineLimit(1).help(missing.detail)
        if let help = missing.help { HelpMark(text: help) }
      }
      if missing.detail != missing.text, !signedOut {
        Text(missing.detail).aimText(.secondary).lineLimit(2).multilineTextAlignment(.center).help(missing.detail)
      }
    }
  }

  // MARK: Facts

  private func facts(now: Date) -> some View {
    HStack(alignment: .top, spacing: 24) {
      VStack(alignment: .leading, spacing: 0) {
        fact("Login") {
          HStack(spacing: 8) {
            Text(loginState).aimText(.body).lineLimit(1)
            if needsRepair { repairButton }
          }
        }
        fact("Checked") { Text(checked(now: now)).aimText(.body).lineLimit(1) }
      }
      VStack(alignment: .leading, spacing: 0) {
        fact("Last 7 days") { Text(weekTokens(now: now)).aimText(.body).monospacedDigit().lineLimit(1) }
        fact("Saved at") { AIMCopyablePath(path: account.credentialFile.path) }
      }
    }
  }

  private var repairButton: some View {
    AIMSmallButton(grow: 3) { if !expanded { toggleDetails() } } label: {
      Label("Needs repair", systemImage: AIMIcon.Name.warning.symbol)
        .aimText(.secondary, tint: AIMTheme.amber).lineLimit(1)
    }
    .buttonStyle(.plain)
    .help("Account data needs repair. Show the files to repair")
    .accessibilityLabel("Account data needs repair")
  }

  private func fact<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
    HStack(spacing: 12) {
      Text(label).aimText(.body).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
      value().frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(height: 24)
    .accessibilityElement(children: .combine)
  }

  private var loginState: String {
    let usesKey = ProviderChoices.isAPIKeyProvider(providerID)
    if signedOut { return usesKey ? "API key rejected" : "Signed out" }
    if model.needsDroidAccess(account) { return "Waiting for access" }
    if let attention = account.verification.state.attentionLabel { return attention }
    return usesKey ? "API key" : "Signed in"
  }

  /// This account's own tokens. Not every tool reports them for one account.
  private func weekTokens(now: Date) -> String {
    let daily = model.dailyUsage(for: account.id)
    let tokens: Int64?
    if !daily.isEmpty {
      tokens = MenuBarTokenPeriod.weekly.tokens(in: daily, usage: model.usage(for: account.id), now: now)
    } else if let total = model.providerUsage[account.id]?.menuTotals[.weekly] {
      tokens = total
    } else if let own = model.tokenActivity[account.id.uuidString.lowercased()] {
      tokens = (0..<7).reduce(Int64(0)) { sum, day in
        let name = ClaudeActivitySummary.dayName(now.addingTimeInterval(Double(-day) * 86_400))
        return sum + (own.history[name]?.tokens ?? 0)
      }
    } else {
      tokens = nil
    }
    return tokens.map { "\(UsagePresentation.formatTokens($0)) tokens" } ?? "Not reported"
  }

  private func checked(now: Date) -> String {
    let state = model.providerUsage[account.id]
    if state?.isRefreshing == true { return "Checking…" }
    guard let date = state?.checkedAt else { return "Not checked yet" }
    if now.timeIntervalSince(date) < 60 { return "Just now" }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .full
    return formatter.localizedString(for: date, relativeTo: now)
  }

  // MARK: Actions

  /// The less common actions in one quiet row. More holds the rest. A narrow dock shows only their icons.
  private var actions: some View {
    ViewThatFits(in: .horizontal) {
      actionRow(compact: false)
      actionRow(compact: true)
    }
  }

  private func actionRow(compact: Bool) -> some View {
    HStack(spacing: 4) {
      // A signed-out account has Sign in at the top.
      if !signedOut, ProviderChoices.canSignInAgain(providerID) {
        action("Sign in again", "arrow.right.to.line", compact: compact) {
          Task { await model.beginSignIn(for: account.id) }
        }
        .disabled(model.isBusy)
      }
      action("Refresh limits", AIMIcon.Name.refresh.symbol, compact: compact) {
        Task { await model.refreshAnyUsage(accountID: account.id) }
      }
      .disabled(model.isBusy || model.providerUsage[account.id]?.isRefreshing == true)
      action(account.identity.copyLoginTitle, AIMIcon.Name.copy.symbol, compact: compact) {
        _ = copyPath(account.identity.copiedLogin)
      }
      action("Rename", "pencil", compact: compact) { model.renamingAccountID = account.id }
        .disabled(model.isBusy || !model.canRename(account))
      action(
        showsInTray ? "Hide from menu bar" : "Show in menu bar", showsInTray ? "eye.slash" : "eye",
        widest: "Hide from menu bar", compact: compact
      ) {
        MenuBarServicePreferences.toggleAccountVisibility(account.id)
        showsInTray = Self.isInTray(account.id)
      }
      action(
        expanded ? "Hide details" : "Details", AIMIcon.Name.chart.symbol, widest: "Hide details",
        compact: compact, perform: toggleDetails)
      AccountMoreMenu(account: account, model: model, delete: delete)
        .environment(\.aimControlHeight, 24)
      Spacer(minLength: 12)
      Button(role: .destructive, action: delete) {
        Label("Delete", systemImage: AIMIcon.Name.trash.symbol)
      }
      .buttonStyle(AccountsDockActionStyle(danger: true))
      .disabled(model.isBusy || !model.canDeleteAccount(account.id))
      .help(AccountActionCopy.delete)
    }
  }

  /// `widest` holds the place of the longer of two titles, so the row stands still when the title changes.
  /// `compact` shows the icon alone; the title stays as the tooltip and for VoiceOver.
  private func action(
    _ title: String, _ symbol: String, widest: String? = nil, compact: Bool, perform: @escaping () -> Void
  ) -> some View {
    let icon = AIMSwapIcon(symbol: symbol).foregroundStyle(.secondary).frame(width: 15)
    return Button(action: perform) {
      if compact {
        icon
      } else {
        Label {
          ZStack(alignment: .leading) {
            if let widest { Text(widest).hidden() }
            Text(title)
          }
        } icon: {
          icon
        }
      }
    }
    .buttonStyle(AccountsDockActionStyle())
    .help(title)
    .accessibilityLabel(title)
  }
}

/// A small action with no face until the pointer or the keyboard is on it.
private struct AccountsDockActionStyle: ButtonStyle {
  static let inset: CGFloat = 8
  var danger = false

  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, danger: danger) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    let danger: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
      configuration.label
        .labelStyle(AIMButtonLabelStyle())
        .aimFont(.body).lineLimit(1).fixedSize()
        .foregroundStyle(danger ? AIMTheme.red : Color.primary)
        .opacity(isEnabled ? 1 : 0.45)
        .padding(.horizontal, AccountsDockActionStyle.inset)
        .frame(height: 24)
        .background {
          ZStack {
            shape.fill(AIMTheme.focusTint).opacity(focused && isEnabled ? 1 : 0)
            shape.fill(AIMTheme.rowHover).opacity(hovering && isEnabled ? 1 : 0)
            shape.fill(AIMTheme.rowHover).opacity(configuration.isPressed ? 1 : 0)
          }
        }
        .contentShape(shape)
        .onHover { hovering = $0 }
        .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
    }
  }
}

// MARK: - Full details

/// Everything the account pages show: usage, activity and files, one at a time. The last pick is remembered.
private struct AccountsDockDetails: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let delete: () -> Void
  @AppStorage(AccountTab.key) private var tab = AccountTab.usage

  var body: some View {
    VStack(spacing: 0) {
      AIMHairline()
      AIMSegmentedPicker(
        options: AccountTab.allCases, selection: $tab, accessibilityLabel: "Account details", label: \.rawValue)
        .padding(.vertical, 10)
      AIMScrollView(name: "account-details") {
        Group {
          if account.usesGenericDetail {
            ProviderAccountDetail(account: account, model: model, tab: tab, delete: delete)
          } else {
            AccountDetail(account: account, model: model, tab: tab, delete: delete)
          }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, AIMTheme.pageMargin)
      }
    }
  }
}

// MARK: - Keys

/// Esc closes the dock; Up and Down walk the list while it is open. Text fields, menus and sheets keep their keys.
private struct AccountsDockKeys: NSViewRepresentable {
  let isOpen: Bool
  let step: (Int) -> Void
  let close: () -> Void

  final class KeyView: NSView {
    var isOpen = false
    var step: (Int) -> Void = { _ in }
    var close: () -> Void = {}
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, self.handles(event) else { return event }
        return nil
      }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    private func handles(_ event: NSEvent) -> Bool {
      guard isOpen, let window, event.window === window, window.attachedSheet == nil,
        !(window.firstResponder is NSText),
        event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
      switch event.keyCode {
      case 53: close()
      case 125: step(1)
      case 126: step(-1)
      default: return false
      }
      return true
    }
  }

  func makeNSView(context: Context) -> KeyView { KeyView() }

  func updateNSView(_ view: KeyView, context: Context) {
    view.isOpen = isOpen
    view.step = step
    view.close = close
  }
}
