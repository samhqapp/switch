import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

// MARK: - Names and limits

extension AccountIdentity {
  private var hasEmail: Bool { email?.isEmpty == false }

  /// The Accounts page names a login by its email. A login with no email shows its name in the same place
  /// and style. Both follow Hide email addresses, Show email domains and Privacy mode.
  var loginLabel: String {
    guard let email, hasEmail else { return accountLabel }
    return EmailPrivacy.display(email)
  }

  /// What the Copy button copies: the real email, else the real name.
  var copiedLogin: String { hasEmail ? email ?? "" : realAccountLabel }
  var copyLoginTitle: String { hasEmail ? "Copy email" : "Copy name" }
}

/// How one limit reads in the list and in the dock.
struct AccountLimit: Identifiable {
  let window: UsageWindow

  /// A limit with 10% or less left is red.
  static let lowUsed = 90.0

  var id: String { window.id }
  var used: Double { min(max(window.usedPercent ?? 0, 0), 100) }
  var isLow: Bool { used >= Self.lowUsed }
  var title: String { TrayPresentation.displayTitle(window.title) }

  private var name: TrayPresentation.WindowName {
    TrayPresentation.windowName(minutes: window.windowMinutes, title: window.title)
  }

  /// A limit for one model group, such as "Weekly Fable".
  var isForOneModel: Bool { name.pool != nil }

  /// 0 for limits that reset within a day, 1 for longer ones.
  var preferredSlot: Int {
    if let minutes = window.windowMinutes { return minutes <= 1_440 ? 0 : 1 }
    return ["Weekly", "Monthly"].contains(name.label) ? 1 : 0
  }

  /// One word for the narrow column: "Weekly", "Fable", "Pro".
  var word: String {
    if let pool = name.pool { return pool }
    var words = title.split(separator: " ")
    if words.count > 1, let last = words.last, ["models", "tokens", "requests"].contains(last.lowercased()) {
      words.removeLast()
    }
    return words.joined(separator: " ")
  }

  func share(showsUsed: Bool) -> Double { (showsUsed ? used : 100 - used) / 100 }

  func percent(showsUsed: Bool) -> String { OverviewFormat.percent(window, showsUsed: showsUsed) }

  /// "4d", "3h", "12m": the time to the reset in its biggest unit.
  func shortReset(now: Date) -> String? {
    guard let reset = window.resetsAt, reset > now else { return nil }
    let minutes = Int(reset.timeIntervalSince(now) / 60)
    if minutes >= 1_440 { return "\(minutes / 1_440)d" }
    if minutes >= 60 { return "\(minutes / 60)h" }
    return "\(max(minutes, 1))m"
  }

  /// The full sentence behind the short column, for the tooltip and VoiceOver.
  func sentence(showsUsed: Bool, now: Date) -> String {
    let amount = "\(title): \(percent(showsUsed: showsUsed)) \(showsUsed ? "used" : "left")"
    guard let reset = window.resetsAt else { return amount }
    let time = OverviewFormat.compactReset(reset, now: now, usedPercent: window.usedPercent)
    return reset <= now ? "\(amount). \(time)" : "\(amount), resets \(time)"
  }

  @MainActor static func all(for account: AccountRecord, model: AccountViewModel) -> [AccountLimit] {
    AccountUsageSummary.windows(for: account, model: model)
      .filter { $0.usedPercent != nil }.map(AccountLimit.init)
  }

  /// The same kind of limit always takes the same column. Whole-account limits choose first; a limit for one
  /// model takes the last column when its own is taken. The dock shows every limit, also a fourth one.
  static func columns(_ limits: [AccountLimit]) -> [AccountLimit?] {
    var columns = [AccountLimit?](repeating: nil, count: 3)
    for limit in limits.filter({ !$0.isForOneModel }) + limits.filter(\.isForOneModel) {
      let order = [limit.preferredSlot, 2] + columns.indices
      if let free = order.first(where: { columns[$0] == nil }) { columns[free] = limit }
    }
    return columns
  }

  /// What stands in place of the limits when there are none.
  @MainActor static func missing(
    for account: AccountRecord, model: AccountViewModel
  ) -> (text: String, detail: String, help: String?) {
    let reason = AccountUsageSummary.reason(for: account, model: model)
    if model.needsSignIn(account) {
      let text = ProviderChoices.isAPIKeyProvider(account.identity.providerID) ? reason.short : "Signed out"
      return (text, reason.full, reason.help)
    }
    let state = model.providerUsage[account.id]
    if model.needsDroidAccess(account) || model.usageError(for: account) != nil
      || state?.usage?.availability == .noPlan || state?.checkedAt == nil {
      return (reason.short, reason.full, reason.help)
    }
    return ("No reported limits", reason.full, nil)
  }
}

/// The bar of one limit: red when little is left, the tool's color for the account in use, else gray.
/// It runs from the value it had, so a change is visible. Reduce Motion sets it at once.
struct AccountLimitBar: View {
  let share: Double
  let color: Color
  let height: CGFloat
  @State private var drawn: Double
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let idle = AIMTheme.dynamic(light: NSColor(white: 0, alpha: 0.30), dark: NSColor(white: 1, alpha: 0.36))

  init(share: Double, color: Color, height: CGFloat) {
    self.share = share
    self.color = color
    self.height = height
    _drawn = State(initialValue: share)
  }

  static func color(_ limit: AccountLimit, inUse: Bool, providerID: ProviderID) -> Color {
    if limit.isLow { return AIMTheme.red }
    return inUse ? UsageBarColor.color(usedPercent: 0, providerID: providerID) ?? UsageBarColor.neutral : idle
  }

  var body: some View {
    GeometryReader { geometry in
      Capsule().fill(AIMTheme.track.opacity(0.5))
        .overlay(alignment: .leading) {
          if share > 0 || drawn > 0 {
            Capsule().fill(color).frame(width: max(height, geometry.size.width * drawn))
          }
        }
    }
    .frame(height: height)
    .accessibilityHidden(true)
    .onChange(of: share) { settle() }
  }

  private func settle() {
    guard drawn != share else { return }
    withAnimation(reduceMotion || !AIMMotion.isLive ? nil : AccountsDockMotion.curve(0.32)) { drawn = share }
  }
}

/// Switch, Sign in or Allow, in one fixed place. The list leaves it empty for the account in use, because the
/// check mark says it.
struct AccountRowAction: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel

  static let width: CGFloat = 76
  static let height: CGFloat = 24

  var body: some View {
    ZStack {
      switch OverviewFormat.rowAction(for: account, model: model) {
      case .signIn:
        SignInButton(account: account, model: model, prominent: false, width: Self.width, title: "Sign in")
      case .allowAccess:
        AllowAccessButton(account: account, model: model, width: Self.width, title: "Allow")
      case .switchTo:
        Button(AccountActionCopy.use) { Task { await model.switchDefault(to: account.id) } }
          .buttonStyle(AIMPushButtonStyle(width: Self.width))
          .disabled(model.isBusy || !account.canSwitchDefault)
          .accessibilityLabel("Switch \(account.identity.providerID.guiName) to \(account.identity.loginLabel)")
      case .isDefault, .none:
        EmptyView()
      }
    }
    .frame(width: Self.width, height: Self.height)
    .environment(\.aimControlHeight, Self.height)
  }
}

// MARK: - The list

enum AccountsListLayout {
  static let inset: CGFloat = 12
  static let gap: CGFloat = 12
  static let tool: CGFloat = 116
  static let limits: [CGFloat] = [134, 134, 126]
  static var limitsWidth: CGFloat { limits.reduce(0, +) + gap * CGFloat(limits.count - 1) }
  static let check: CGFloat = 13
  static let textLine: CGFloat = 20
  static let top: CGFloat = 5
  static let rowGap: CGFloat = 1
  static let groupGap: CGFloat = 10
  static let radius: CGFloat = 7

  static func rows(_ groups: [(provider: ProviderID, accounts: [AccountRecord])]) -> AccountsRowLayout {
    AccountsRowLayout(groups: groups, header: 0, groupGap: groupGap, rowGap: rowGap, endInset: 0)
  }

  /// The row under the pointer. The 1 pt seam between two rows of one tool belongs to the row above it, as it
  /// does for a click. The gap between two tools has no row.
  static func hovered(atY y: CGFloat, in layout: AccountsRowLayout) -> UUID? {
    if let row = layout.entry(atY: y) { return row.id }
    guard let above = layout.entry(atY: y - rowGap), let below = layout.entry(atY: y + rowGap),
      above.provider == below.provider else { return nil }
    return above.id
  }
}

/// Every account on one line, grouped by tool, with no header row. The tool's name stands still beside its first
/// account. A click on a line opens its details and gives it a soft gray fill. A drag from any place but the
/// actions moves the whole tool.
struct AccountsList: View {
  let accounts: [AccountRecord]
  @ObservedObject var model: AccountViewModel
  let openID: UUID?
  let now: Date
  let hideEmails: Bool
  let showsUsed: Bool
  let canReorder: Bool
  let inspect: (UUID) -> Void
  /// Moves one account to another's place inside its tool: VoiceOver's Move up and Move down.
  let onMove: ((UUID, UUID) -> Void)?
  let contextMenu: (AccountRecord) -> AnyView

  @State private var hover = AccountsRowHover()
  @State private var serviceOrder = MenuBarServicePreferences.order()
  @State private var hiddenServices = MenuBarServicePreferences.hiddenServices()
  @State private var hiddenAccounts = MenuBarServicePreferences.hiddenAccounts()
  @State private var serviceReorder = ServiceReorderState()
  @FocusState private var focusedRow: UUID?
  /// Read here so a change in Settings redraws the names.
  @AppStorage(EmailPrivacy.domainsKey) private var showsDomains = false
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false

  var body: some View {
    let _ = (showsDomains, privacyMode)
    let groups = AccountsRowLayout.grouped(accounts, serviceOrder: serviceOrder)
    let layout = AccountsListLayout.rows(groups)
    let providers = model.status?.accounts.map(\.identity.providerID) ?? []
    VStack(spacing: 0) {
      ForEach(Array(groups.enumerated()), id: \.element.provider) { index, group in
        let inset = index > 0 ? AccountsListLayout.groupGap : 0
        section(group, providers: providers)
          .background { AccountsDragFace(provider: group.provider) }
          .padding(.top, inset)
          .overlay(alignment: .top) { if index > 0 { AccountsDivider(provider: group.provider) } }
          .modifier(ServiceGroupReorder(provider: group.provider, leadingInset: inset))
      }
    }
    .frame(height: layout.height, alignment: .top)
    #if AI_MANAGER_PREVIEW
    .coordinateSpace(.named(AccountsRowLayout.space))
    #endif
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      switch phase {
      // Nothing behind the open dock reacts to the pointer.
      case .active(let point):
        hover.point(openID == nil ? AccountsListLayout.hovered(atY: point.y, in: layout) : nil)
      case .ended: hover.point(nil)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: OverviewHover.endAll)) { _ in hover.point(nil) }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Accounts")
    .environment(hover)
    .environment(serviceReorder)
    .onDefaultsChange(for: MenuBarChanges.serviceKeys) {
      let order = MenuBarServicePreferences.order()
      let hidden = MenuBarServicePreferences.hiddenServices()
      let hiddenRows = MenuBarServicePreferences.hiddenAccounts()
      if serviceReorder.source == nil && serviceOrder != order { serviceOrder = order }
      if hiddenServices != hidden { hiddenServices = hidden }
      if hiddenAccounts != hiddenRows { hiddenAccounts = hiddenRows }
    }
    .onChange(of: serviceReorder.order) { _, order in serviceOrder = order }
    // Keyboard focus follows the dock while the arrow keys walk the list.
    .onChange(of: openID) { _, id in
      if id != nil { hover.point(nil) }
      if focusedRow != nil, let id { focusedRow = id }
    }
  }

  private func section(
    _ group: (provider: ProviderID, accounts: [AccountRecord]), providers: [ProviderID]
  ) -> some View {
    // Each row carries the 1 pt seam below it, so a click there still finds a row.
    VStack(spacing: 0) {
      ForEach(group.accounts) { account in
        AccountsListRow(
          account: account, model: model, isOpen: account.id == openID, now: now, showsUsed: showsUsed,
          showsInTray: !hiddenAccounts.contains(account.id), move: move(account.id, in: group.accounts),
          seam: account.id == group.accounts.last?.id ? 0 : AccountsListLayout.rowGap, focusedRow: $focusedRow,
          inspect: { inspect(account.id) }, moveFocus: moveFocus, contextMenu: { contextMenu(account) })
      }
    }
    .overlay(alignment: .topLeading) {
      AccountsToolLabel(
        provider: group.provider, providers: providers, showsInTray: !hiddenServices.contains(group.provider),
        canReorder: canReorder, status: model.providerStatus[group.provider],
        open: { if let first = group.accounts.first { inspect(first.id) } })
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .contain)
    .accessibilityLabel(group.provider.guiName)
    .modifier(ServiceHeaderDrag(
      provider: group.provider, providers: providers, enabled: canReorder,
      actionsWidth: AccountsListLayout.inset + AccountRowAction.width))
  }

  /// Nil while a search hides accounts.
  private func move(_ id: UUID, in accounts: [AccountRecord]) -> ((Int) -> Void)? {
    guard let onMove else { return nil }
    return { offset in
      guard let index = accounts.firstIndex(where: { $0.id == id }),
        accounts.indices.contains(index + offset) else { return }
      onMove(id, accounts[index + offset].id)
    }
  }

  /// Up and Down on a focused line while the dock is closed. With the dock open, `AccountsDockKeys` walks.
  private func moveFocus(from id: UUID, by offset: Int) {
    let ids = AccountsRowLayout.grouped(accounts, serviceOrder: serviceOrder).flatMap(\.accounts).map(\.id)
    guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
    focusedRow = ids[index + offset]
  }
}

/// A thin line in the tool's own color, in the middle of the gap above its group. It fades at both ends and
/// leaves while a group is dragged.
private struct AccountsDivider: View {
  let provider: ProviderID
  @Environment(ServiceReorderState.self) private var reorder: ServiceReorderState?

  var body: some View {
    let color = (UsageBarColor.color(usedPercent: 0, providerID: provider) ?? UsageBarColor.neutral).opacity(0.34)
    let shown = reorder?.source == nil
    LinearGradient(
      stops: [.init(color: color.opacity(0), location: 0), .init(color: color, location: 0.35),
              .init(color: color, location: 0.65), .init(color: color.opacity(0), location: 1)],
      startPoint: .leading, endPoint: .trailing)
      .frame(height: 1)
      .padding(.horizontal, AccountsListLayout.inset)
      .offset(y: (AccountsListLayout.groupGap - 1) / 2)
      .opacity(shown ? 1 : 0)
      .animation(AIMMotion.fade(AIMMotion.hover), value: shown)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

/// The solid face of a group while it is dragged, so the rows below do not show through.
private struct AccountsDragFace: View {
  let provider: ProviderID
  @Environment(ServiceReorderState.self) private var reorder: ServiceReorderState?

  var body: some View {
    if reorder?.source == provider {
      RoundedRectangle(cornerRadius: AIMTheme.radius, style: .continuous)
        .fill(OverviewOpen.page)
        .shadow(color: .black.opacity(0.2), radius: 9, y: 6)
        .allowsHitTesting(false)
    }
  }
}

/// The logo and name of a tool, beside its first account. It keeps the service controls: the eye on hover and
/// the right-click menu.
private struct AccountsToolLabel: View {
  let provider: ProviderID
  let providers: [ProviderID]
  let showsInTray: Bool
  let canReorder: Bool
  let status: ProviderStatusEntry?
  let open: () -> Void
  @State private var hovered = false
  @FocusState private var eyeFocused: Bool
  @Environment(ServiceReorderState.self) private var reorder: ServiceReorderState?

  var body: some View {
    let help = showsInTray ? "Hide icon from menu bar" : "Show icon in menu bar"
    HStack(spacing: 8) {
      ProviderMark(providerID: provider, size: 18)
      HStack(spacing: 5) {
        Text(provider.guiName).aimText(.body).fontWeight(.semibold).lineLimit(1).help(provider.guiName)
        ProviderStatusDot(entry: status, size: 6)
      }
      Spacer(minLength: 0)
      AIMSmallButton(grow: 3) { MenuBarServicePreferences.toggleVisibility(provider) } label: {
        AIMSwapIcon(symbol: showsInTray ? "eye" : "eye.slash")
          .aimText(.secondary).imageScale(.small)
          .frame(width: AccountTrayEye.size, height: AccountTrayEye.size)
      }
      .buttonStyle(.plain)
      .focused($eyeFocused)
      .focusEffectDisabled()
      .foregroundStyle(.secondary)
      .opacity(hovered || eyeFocused ? 1 : showsInTray ? 0 : 0.5)
      .animation(.easeOut(duration: 0.18), value: hovered || eyeFocused)
      .animation(.easeOut(duration: 0.18), value: showsInTray)
      .help(help)
      .accessibilityLabel("\(help): \(provider.guiName)")
      .accessibilityIdentifier("service-eye-\(provider.rawValue)")
      .serviceInteractionFrame("service-eye-\(provider.rawValue)")
    }
    .frame(height: AccountsListLayout.textLine)
    .padding(.top, AccountsListLayout.top)
    .frame(width: AccountsListLayout.tool + AccountsListLayout.gap, height: AIMTheme.rowHeight, alignment: .top)
    .contentShape(Rectangle())
    .background(ServiceHeaderHover(provider: provider, hovered: $hovered))
    .onTapGesture(perform: open)
    .contextMenu {
      ServiceHeaderMenu(provider: provider, providers: providers, showsInTray: showsInTray,
        canReorder: canReorder, reorder: reorder)
    }
    .padding(.leading, AccountsListLayout.inset)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(provider.guiName)
    .accessibilityIdentifier("service-header-\(provider.rawValue)")
    .accessibilityAddTraits(.isHeader)
  }
}

private struct AccountsListRow: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let isOpen: Bool
  let now: Date
  let showsUsed: Bool
  let showsInTray: Bool
  let move: ((Int) -> Void)?
  /// The space to the next row of the same tool; it takes clicks for this row.
  let seam: CGFloat
  let focusedRow: FocusState<UUID?>.Binding
  let inspect: () -> Void
  let moveFocus: (UUID, Int) -> Void
  let contextMenu: () -> AnyView
  /// When this account came into use and its Switch button left.
  @State private var switchedAt = Date.distantPast

  private typealias Layout = AccountsListLayout
  private var providerID: ProviderID { account.identity.providerID }

  var body: some View {
    let name = account.identity.loginLabel
    let inUse = model.status?.isDefault(account) == true
    let limits = AccountLimit.all(for: account, model: model)
    let missing = limits.isEmpty ? AccountLimit.missing(for: account, model: model) : nil
    HStack(alignment: .top, spacing: Layout.gap) {
      Color.clear.frame(width: Layout.tool, height: 1)
      identity(name, inUse: inUse)
      Group {
        if let missing {
          HStack(spacing: 5) {
            Text(missing.text).aimText(.body).foregroundStyle(AIMTheme.secondaryInk).lineLimit(1)
              .help(missing.help ?? missing.detail)
            if let help = missing.help { HelpMark(text: help) }
          }
          .frame(width: Layout.limitsWidth, height: Layout.textLine, alignment: .leading)
        } else {
          HStack(alignment: .top, spacing: Layout.gap) {
            ForEach(Array(AccountLimit.columns(limits).enumerated()), id: \.offset) { index, limit in
              ZStack(alignment: .topLeading) {
                if let limit { cell(limit, inUse: inUse) }
              }
              .frame(width: Layout.limits[index], alignment: .topLeading)
            }
          }
        }
      }
      AccountRowAction(account: account, model: model)
        .contentShape(Rectangle())
        .onTapGesture(perform: tapAction)
        .frame(height: Layout.textLine)
    }
    .padding(.top, Layout.top)
    .padding(.horizontal, Layout.inset)
    .frame(height: AIMTheme.rowHeight, alignment: .top)
    .background { AccountsListRowFill(id: account.id) }
    .background { AccountsListRowSelection(isOpen: isOpen) }
    .aimKeyboardTint(focusedRow.wrappedValue == account.id, radius: Layout.radius)
    #if AI_MANAGER_PREVIEW
    .background {
      if AccountsRowLayout.probing {
        GeometryReader { proxy in
          Color.clear.onChange(of: proxy.frame(in: .named(AccountsRowLayout.space)), initial: true) { _, frame in
            AccountsRowLayout.measured[account.id] = frame
          }
        }
      }
    }
    #endif
    .padding(.bottom, seam)
    .contentShape(Rectangle())
    .onTapGesture(perform: inspect)
    .onChange(of: inUse) { _, now in if now { switchedAt = Date() } }
    // Keyboard focus only (Tab with Full Keyboard Access): a click never focuses.
    .focusable(true, interactions: .activate)
    .focused(focusedRow, equals: account.id)
    .focusEffectDisabled()
    .onKeyPress(keys: [.return, .space, .upArrow, .downArrow], action: handleKey)
    .contextMenu {
      Button(isOpen ? "Hide Details" : "Show Details", action: inspect)
      Divider()
      contextMenu()
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(name), \(providerID.guiName)")
    .accessibilityValue([
      inUse ? "In use" : nil, isOpen ? "Details shown" : nil, missing?.detail,
    ].compactMap { $0 }.joined(separator: ". "))
    .accessibilityAction(named: isOpen ? "Hide details" : "Show details", inspect)
    .accessibilityAction(named: showsInTray ? "Hide icon from menu bar" : "Show icon in menu bar") {
      MenuBarServicePreferences.toggleAccountVisibility(account.id)
    }
    .accessibilityActions {
      if let move {
        Button("Move up") { move(-1) }
        Button("Move down") { move(1) }
      }
    }
  }

  /// A click in the action column that its button did not take. The empty place opens the row like the rest of
  /// it. A dimmed button does nothing, and neither does the second click of a double-click on Switch.
  private func tapAction() {
    switch OverviewFormat.rowAction(for: account, model: model) {
    case .isDefault, .none:
      if Date().timeIntervalSince(switchedAt) > NSEvent.doubleClickInterval { inspect() }
    case .signIn, .allowAccess, .switchTo:
      break
    }
  }

  /// Only for the row itself: a focused button inside it keeps its own keys. A held Return or Space acts once.
  private func handleKey(_ press: KeyPress) -> KeyPress.Result {
    guard focusedRow.wrappedValue == account.id else { return .ignored }
    switch press.key {
    case .upArrow: moveFocus(account.id, -1)
    case .downArrow: moveFocus(account.id, 1)
    default: if press.phase == .down { inspect() }
    }
    return .handled
  }

  private func identity(_ name: String, inUse: Bool) -> some View {
    HStack(spacing: 9) {
      ZStack {
        if inUse {
          Image(systemName: AIMIcon.Name.check.symbol)
            .aimFont(.secondary).fontWeight(.bold)
            .foregroundStyle(UsageBarColor.color(usedPercent: 0, providerID: providerID) ?? UsageBarColor.neutral)
            .help("In use")
            .accessibilityLabel("In use")
        }
      }
      .frame(width: Layout.check)
      HStack(spacing: 6) {
        Text(name).aimText(.body).fontWeight(.regular)
          .lineLimit(1).truncationMode(.middle).help(name)
        if account.autoImported {
          let note = "Added automatically from the \(providerID.guiName) login on this Mac."
          Image(systemName: AIMIcon.Name.info.symbol).aimText(.secondary).help(note).accessibilityLabel(note)
        }
        Spacer(minLength: 0)
        AccountRowEye(account: account, name: name, showsInTray: showsInTray)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(height: Layout.textLine)
  }

  /// "18% Session 3h" with its bar below.
  private func cell(_ limit: AccountLimit, inUse: Bool) -> some View {
    let percent = limit.percent(showsUsed: showsUsed)
    let sentence = limit.sentence(showsUsed: showsUsed, now: now)
    return VStack(spacing: 2) {
      HStack(spacing: 4) {
        Text(percent).aimText(.body).foregroundStyle(limit.isLow ? AIMTheme.red : .primary)
          .fontWeight(inUse || limit.isLow ? .semibold : .medium)
          .monospacedDigit().fixedSize().aimRolling(percent)
          .frame(minWidth: 34, alignment: .leading)
        Text(limit.word).aimText(.body).foregroundStyle(AIMTheme.secondaryInk).lineLimit(1)
        Spacer(minLength: 0)
        if let time = limit.shortReset(now: now) {
          HStack(spacing: 3) {
            Image(systemName: "arrow.counterclockwise").aimFont(.caption).imageScale(.small)
            Text(time).aimText(.body).monospacedDigit()
          }
          .foregroundStyle(AIMTheme.secondaryInk)
          .fixedSize()
        }
      }
      .frame(height: Layout.textLine)
      AccountLimitBar(
        share: limit.share(showsUsed: showsUsed),
        color: AccountLimitBar.color(limit, inUse: inUse, providerID: providerID), height: 3)
    }
    .contentShape(Rectangle())
    .help(sentence)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(sentence)
  }
}

/// The hover fill. It reads the shared hover itself, so a move redraws two fills and no row.
private struct AccountsListRowFill: View {
  let id: UUID
  @Environment(AccountsRowHover.self) private var hover: AccountsRowHover?

  var body: some View {
    #if AI_MANAGER_PREVIEW
    let shown = hover?.hoveredID == id || PreviewArguments.value("hover-account") == id.uuidString
    #else
    let shown = hover?.hoveredID == id
    #endif
    RoundedRectangle(cornerRadius: AccountsListLayout.radius, style: .continuous)
      .fill(AIMTheme.rowHover)
      .opacity(shown ? 1 : 0)
      .animation(AIMMotion.fade(AIMMotion.hover), value: shown)
  }
}

/// The open line: a soft gray fill that fades out at both ends. The old line fades out while the new one fades in.
private struct AccountsListRowSelection: View {
  let isOpen: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let fill = AIMTheme.rowHover
    LinearGradient(
      stops: [.init(color: fill.opacity(0), location: 0), .init(color: fill, location: 0.24),
              .init(color: fill, location: 0.76), .init(color: fill.opacity(0), location: 1)],
      startPoint: .leading, endPoint: .trailing)
      .clipShape(RoundedRectangle(cornerRadius: AccountsListLayout.radius, style: .continuous))
      .opacity(isOpen ? 1 : 0)
      .animation(
        reduceMotion || !AIMMotion.isLive ? nil : isOpen ? AccountsDockMotion.curve(0.14) : .easeOut(duration: 0.12),
        value: isOpen)
      .allowsHitTesting(false)
  }
}
