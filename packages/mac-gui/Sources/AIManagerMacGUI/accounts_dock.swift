import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

enum AccountsDockMotion {
  static let open = 0.26
  static let close = 0.20
  static let fade = 0.12
  /// How far the content travels when another account takes the dock.
  static let travel: CGFloat = 44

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

/// The details of one account, below the list. The list gives way, so nothing is covered. Another account
/// changes the content of the same dock; Details makes it taller for the full usage, activity and files.
struct AccountsDock: View {
  let account: AccountRecord?
  @ObservedObject var model: AccountViewModel
  let showsUsed: Bool
  let pageHeight: CGFloat
  let order: () -> [UUID]
  let step: (Int) -> Void
  let close: () -> Void
  let delete: (AccountRecord) -> Void

  @State private var reel = AccountsReel()
  @State private var expanded = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let height: CGFloat = 184
  /// The sidebar's gray, as a solid color.
  static let fill = AIMTheme.dynamic(light: NSColor(hex: 0xECECEF), dark: NSColor(hex: 0x2B2B2D))

  /// The full details leave at least 200 pt for the page header and the list.
  private var detailHeight: CGFloat { min(max(pageHeight - Self.height - 200, 160), 420) }

  var body: some View {
    let isOpen = account != nil
    let height = isOpen ? Self.height + (expanded ? detailHeight : 0) : 0
    let _ = reel.show(
      account?.id, shares: account.map { shares(of: $0) } ?? [], order: order)
    ZStack(alignment: .top) {
      if let account {
        VStack(spacing: 0) {
          AccountsDockPane(
            account: account, model: model, showsUsed: showsUsed, startShares: reel.startShares,
            expanded: expanded, toggleDetails: { expanded.toggle() }, close: close, delete: { delete(account) })
            .frame(height: Self.height)
          if expanded {
            AccountsDockDetails(account: account, model: model, delete: { delete(account) })
              .frame(height: detailHeight)
              .transition(.opacity)
          }
        }
        .id(account.id)
        .transition(AccountsReelTransition(reel: reel, reduceMotion: reduceMotion))
      }
    }
    .frame(maxWidth: .infinity)
    .animation(contentAnimation, value: account?.id)
    .frame(height: height, alignment: .top)
    .background(Self.fill)
    .overlay(alignment: .top) { if isOpen { AIMHairline() } }
    .clipped()
    .animation(
      reduceMotion || !AIMMotion.isLive
        ? nil : AccountsDockMotion.curve(isOpen ? AccountsDockMotion.open : AccountsDockMotion.close),
      value: height)
    .background { AccountsDockKeys(isOpen: isOpen, step: step, close: close) }
    .onChange(of: isOpen) { _, open in if !open { expanded = false } }
    .allowsHitTesting(isOpen)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Account details")
    .accessibilityHidden(!isOpen)
  }

  /// Reduce Motion: nothing moves or resizes, the content only fades.
  private var contentAnimation: Animation? {
    guard AIMMotion.isLive else { return nil }
    if reduceMotion { return AIMMotion.fade(AccountsDockMotion.fade) }
    return AccountsDockMotion.curve(account == nil ? AccountsDockMotion.close : AccountsDockMotion.open)
  }

  private func shares(of account: AccountRecord) -> [Double] {
    AccountLimit.all(for: account, model: model).map { $0.share(showsUsed: showsUsed) }
  }
}

// MARK: - The 184 pt pane

private struct AccountsDockPane: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let showsUsed: Bool
  let startShares: [Double]
  let expanded: Bool
  let toggleDetails: () -> Void
  let close: () -> Void
  let delete: () -> Void
  @Environment(\.aimCopyPath) private var copyPath
  @State private var showsInTray: Bool

  init(
    account: AccountRecord, model: AccountViewModel, showsUsed: Bool, startShares: [Double], expanded: Bool,
    toggleDetails: @escaping () -> Void, close: @escaping () -> Void, delete: @escaping () -> Void
  ) {
    self.account = account
    self.model = model
    self.showsUsed = showsUsed
    self.startShares = startShares
    self.expanded = expanded
    self.toggleDetails = toggleDetails
    self.close = close
    self.delete = delete
    _showsInTray = State(initialValue: Self.isInTray(account.id))
  }

  private static let line: CGFloat = 18
  private static let lineGap: CGFloat = 3
  /// Four lines of 18 pt with 3 pt between them.
  private static let middle: CGFloat = 81

  private var providerID: ProviderID { account.identity.providerID }
  private var name: String { account.identity.loginLabel }
  private var inUse: Bool { model.status?.isDefault(account) == true }
  private var signedOut: Bool { model.needsSignIn(account) }
  private var needsRepair: Bool {
    model.status?.linkedSettingsDivergences.contains { $0.accountID == account.id } == true
  }

  private static func isInTray(_ id: UUID) -> Bool { !MenuBarServicePreferences.hiddenAccounts().contains(id) }

  var body: some View {
    VStack(spacing: 12) {
      header.frame(height: 24)
      TimelineView(.periodic(from: .now, by: 60)) { context in
        GeometryReader { geometry in
          let left = (geometry.size.width - 32) * 1.35 / 2.35
          HStack(alignment: .top, spacing: 32) {
            limits(now: context.date).frame(width: max(left, 0), alignment: .topLeading)
            facts(now: context.date).frame(maxWidth: .infinity, alignment: .topLeading)
          }
        }
      }
      .frame(height: Self.middle)
      // More has every action that the short row leaves out.
      ViewThatFits(in: .horizontal) {
        actions(short: false)
        actions(short: true)
      }
      .frame(height: 24)
      .environment(\.aimControlHeight, 24)
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 14)
    .onDefaultsChange(for: MenuBarChanges.serviceKeys) { showsInTray = Self.isInTray(account.id) }
  }

  private var header: some View {
    HStack(spacing: 10) {
      ProviderMark(providerID: providerID, size: 22).help(providerID.guiName)
      Text(name).aimText(.heading).lineLimit(1).truncationMode(.middle).help(name)
        .accessibilityLabel("\(name), \(providerID.guiName)")
        .accessibilityAddTraits(.isHeader)
      ProviderStatusDot(entry: model.providerStatus[providerID], size: 6)
      if needsRepair {
        AIMSmallButton(grow: 3) { if !expanded { toggleDetails() } } label: {
          Label("Account data needs repair", systemImage: AIMIcon.Name.warning.symbol)
            .aimText(.secondary, tint: AIMTheme.amber)
        }
        .buttonStyle(.plain)
        .help("Show the files to repair")
      }
      Spacer(minLength: 0)
      AccountRowAction(account: account, model: model, saysInUse: true)
      // The button itself takes clicks only on its small icon; the space around the icon closes too.
      AIMIconButton(icon: .close, label: "Close details", action: close).frame(width: 24, height: 24)
        .contentShape(Rectangle().inset(by: -4))
        .onTapGesture(perform: close)
    }
  }

  // MARK: Limits

  @ViewBuilder private func limits(now: Date) -> some View {
    let limits = AccountLimit.all(for: account, model: model)
    if limits.isEmpty {
      let missing = AccountLimit.missing(for: account, model: model)
      VStack(alignment: .leading, spacing: Self.lineGap) {
        HStack(spacing: 5) {
          Text(missing.text).aimText(.body).foregroundStyle(.secondary).lineLimit(1).help(missing.detail)
          if let help = missing.help { HelpMark(text: help) }
        }
        .frame(height: Self.line)
        if missing.detail != missing.text, !signedOut {
          Text(missing.detail).aimText(.secondary).lineLimit(3).help(missing.detail)
        }
      }
    } else if limits.count > 4 {
      AIMScrollView { limitGrid(limits, now: now) }.frame(height: Self.middle)
    } else {
      limitGrid(limits, now: now)
    }
  }

  private func limitGrid(_ limits: [AccountLimit], now: Date) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: Self.lineGap) {
      ForEach(Array(limits.enumerated()), id: \.element.id) { index, limit in
        let percent = limit.percent(showsUsed: showsUsed)
        GridRow {
          Text(limit.title).aimText(.body).lineLimit(1).help(limit.window.detail ?? limit.title)
          AccountLimitBar(
            share: limit.share(showsUsed: showsUsed),
            color: AccountLimitBar.color(limit, inUse: inUse, providerID: providerID), height: 4,
            from: startShares.indices.contains(index) ? startShares[index] : nil)
            .frame(minWidth: 40, maxWidth: .infinity)
          Text(percent).aimText(.body).foregroundStyle(limit.isLow ? AIMTheme.red : .primary)
            .fontWeight(inUse || limit.isLow ? .semibold : .medium)
            .monospacedDigit().fixedSize()
            .frame(minWidth: 37, alignment: .trailing)
            .flipsUsedAndLeft(showsUsed)
            .accessibilityLabel(limit.sentence(showsUsed: showsUsed, now: now))
          ZStack(alignment: .leading) {
            if let reset = limit.window.resetsAt {
              ResetTimeText(reset: reset, now: now, usedPercent: limit.window.usedPercent).lineLimit(1).fixedSize()
            }
          }
        }
        .frame(height: Self.line)
      }
    }
  }

  // MARK: Facts

  private func facts(now: Date) -> some View {
    VStack(alignment: .leading, spacing: Self.lineGap) {
      fact("Login") { Text(loginState).aimText(.body).lineLimit(1) }
      fact("Saved at") { AIMCopyablePath(path: account.credentialFile.path) }
      fact("Last 7 days") { Text(weekTokens(now: now)).aimText(.body).monospacedDigit().lineLimit(1) }
      fact("Checked") { Text(checked(now: now)).aimText(.body).lineLimit(1) }
    }
  }

  private func fact<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
    HStack(spacing: 10) {
      Text(label).aimText(.body).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
      value().frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(height: Self.line)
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

  private func actions(short: Bool) -> some View {
    HStack(spacing: 6) {
      AIMButton(title: expanded ? "Hide details" : "Details", action: toggleDetails)
      if !account.usesGenericDetail {
        AIMButton(
          title: inUse ? AccountActionCopy.open(providerID) : AccountActionCopy.useAndOpen(providerID),
          disabled: model.isBusy || (!inUse && !account.canSwitchDefault)
        ) { Task { await model.openAccount(account.id) } }
      } else if let dashboard = ProviderCatalog.spec(providerID)?.dashboard {
        AIMButton(title: "Open dashboard", disabled: model.isBusy) { model.openDashboard(dashboard) }
      }
      // A signed-out account has Sign in at the top.
      if !signedOut { SignInButton(account: account, model: model, prominent: false) }
      AIMButton(
        title: "Refresh", disabled: model.isBusy || model.providerUsage[account.id]?.isRefreshing == true
      ) { Task { await model.refreshAnyUsage(accountID: account.id) } }
      if !short {
        AIMButton(title: account.identity.copyLoginTitle) { _ = copyPath(account.identity.copiedLogin) }
        AIMButton(title: "Rename", disabled: model.isBusy || !model.canRename(account)) {
          model.renamingAccountID = account.id
        }
      }
      AIMButton(title: showsInTray ? "Hide from menu bar" : "Show in menu bar") {
        MenuBarServicePreferences.toggleAccountVisibility(account.id)
        showsInTray = Self.isInTray(account.id)
      }
      AccountMoreMenu(account: account, model: model, delete: delete)
      Spacer(minLength: 12)
      AIMButton(
        title: "Delete", tone: .danger, disabled: model.isBusy || !model.canDeleteAccount(account.id),
        action: delete)
    }
    .lineLimit(1)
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
