import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

// MARK: - Card 1: focused account

struct FocusedAccountCard: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let now: Date
  let hideEmails: Bool
  let showsUsed: Bool
  let delete: () -> Void
  @Environment(\.aimCopyPath) private var copyPath

  private var providerID: ProviderID { account.identity.providerID }
  private var name: String { account.identity.accountLabel }
  private var isDefault: Bool { model.status?.isDefault(account) == true }

  /// The right side keeps this width whatever the account shows, so nothing moves between accounts.
  static let usageWidth: CGFloat = 300

  var body: some View {
    let window = AccountUsageSummary.windows(for: account, model: model).first { $0.usedPercent != nil }
    AIMCard {
      VStack(alignment: .leading, spacing: AIMTheme.cardInset) {
        HStack(alignment: .center, spacing: AIMTheme.cardInset) {
          HStack(spacing: 12) {
            ProviderMark(providerID: providerID, size: 44)
            VStack(alignment: .leading, spacing: 2) {
              Text(name).aimText(.title).lineLimit(1).truncationMode(.middle)
                .help(name)
                .accessibilityAddTraits(.isHeader)
              HStack(spacing: AIMTheme.rowSpacing) {
                Text(providerID.guiName).aimText(.secondary)
                incidentBadge
                statusBadge
              }
              .frame(height: 18)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          AIMHairline(vertical: true).frame(height: 44)
          UsageWindowBlock(
            window: window, providerID: providerID, showsUsed: showsUsed, now: now,
            note: AccountUsageSummary.reason(for: account, model: model).short,
            noteHelp: AccountUsageSummary.reason(for: account, model: model).help)
            .frame(width: Self.usageWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Focused account")
        actionRow
      }
      .padding(AIMTheme.cardInset)
    }
  }

  private var actionRow: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      HStack(spacing: AIMTheme.rowSpacing) {
        if model.needsSignIn(account) {
          if ProviderChoices.canSignInAgain(providerID) {
            SignInButton(account: account, model: model)
          }
        } else if isDefault {
          Button(AccountActionCopy.usingDefault) {}
            .buttonStyle(AIMPushButtonStyle())
            .disabled(true)
            .accessibilityLabel(AccountActionCopy.usingDefault)
            .accessibilityHint("This account is already the default.")
        } else {
          Button(AccountActionCopy.use) { Task { await model.switchDefault(to: account.id) } }
            .buttonStyle(AIMPushButtonStyle(prominent: true))
            .disabled(model.isBusy || !account.canSwitchDefault)
        }
        if !account.usesGenericDetail {
          Button {
            Task { await model.openAccount(account.id) }
          } label: {
            Label(
              isDefault ? AccountActionCopy.open(providerID) : AccountActionCopy.useAndOpen(providerID),
              systemImage: AIMIcon.Name.play.symbol)
          }
          .buttonStyle(AIMPushButtonStyle())
          .disabled(model.isBusy)
        } else if let dashboard = ProviderCatalog.spec(providerID)?.dashboard {
          // Generic accounts open their provider's dashboard, as their detail page used to.
          Button {
            model.openDashboard(dashboard)
          } label: {
            Label("Open dashboard", systemImage: AIMIcon.Name.arrowRight.symbol)
          }
          .buttonStyle(AIMPushButtonStyle())
          .disabled(model.isBusy)
        }
      }
      .uiLint(.actions)
      Spacer(minLength: AIMTheme.rowSpacing)
      HStack(spacing: AIMTheme.rowSpacing) {
        if model.needsDroidAccess(account) {
          AllowAccessButton(account: account, model: model)
        }
        Button { _ = copyPath(account.identity.realAccountLabel) } label: {
          Label("Copy", systemImage: AIMIcon.Name.copy.symbol)
        }
        .buttonStyle(AIMPushButtonStyle())
        .help("Copy the account name")
        AccountMoreMenu(account: account, model: model, delete: delete)
      }
      .uiLint(.actions)
    }
  }

  /// A provider incident: a small orange "Incident" badge with the incident text as its tooltip.
  /// The hero keeps its one green Active dot; table rows show the small dot instead.
  @ViewBuilder private var incidentBadge: some View {
    if let text = ProviderStatusDot.text(model.providerStatus[providerID]) {
      Badge(text: "Incident", tint: AIMTheme.amber)
        .help(text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Provider status")
        .accessibilityValue(text)
    }
  }

  /// A green "Active" dot for a healthy default account, else the attention state.
  @ViewBuilder private var statusBadge: some View {
    if model.needsSignIn(account), ProviderChoices.isAPIKeyProvider(providerID) {
      Badge(text: "API key rejected", tint: VerificationState.needsSignIn.color)
    } else if let attention = account.verification.state.attentionLabel {
      Badge(text: attention, tint: account.verification.state.color)
    } else if model.providerUsage[account.id]?.needsSignIn == true {
      Badge(text: "Needs sign-in", tint: VerificationState.needsSignIn.color)
    } else if isDefault {
      HStack(spacing: 5) {
        Circle().fill(AIMTheme.green).frame(width: 8, height: 8)
        Text("Active").aimText(.secondary)
      }
      .accessibilityElement(children: .combine)
    }
  }
}

// MARK: - Card 2: accounts table

/// The accounts table: rows share `AIMColumns.accounts` and the card's 16 inset, with no header row.
/// An indented outline: each provider has a 32 pt header (brand tile, name, count) and its accounts
/// sit 24 pt in, joined to the tile by a guide line with an elbow at each row. Clicking a row
/// focuses it. `onMove` turns on drag-and-drop reordering.
struct AccountsTableCard: View {
  let accounts: [AccountRecord]
  let query: String
  @ObservedObject var model: AccountViewModel
  let focusedID: UUID?
  let now: Date
  let hideEmails: Bool
  let showsUsed: Bool
  let focus: (UUID) -> Void
  let delete: (AccountRecord) -> Void
  var loading = false
  var onMove: ((UUID, UUID) -> Void)? = nil
  var contextMenu: ((AccountRecord) -> AnyView)? = nil
  /// Taller rows scroll inside the card, so a long list leaves room for the account below it.
  var maxRowsHeight: CGFloat? = nil

  static let group = "accounts"
  @State private var hover = AccountsRowHover()
  @State private var serviceOrder = MenuBarServicePreferences.order()
  @State private var hiddenServices = MenuBarServicePreferences.hiddenServices()
  @State private var hiddenAccounts = MenuBarServicePreferences.hiddenAccounts()
  @State private var serviceReorder = ServiceReorderState()

  var body: some View {
    let cap = maxRowsHeight.flatMap { AccountsRowLayout(groups: groups).height > $0 ? $0 : nil }
    AIMCard(title: "Accounts", scrolls: cap != nil, bottomInset: 0) {
      if loading && accounts.isEmpty {
        AIMLoadingRows(count: 1, rowHeight: AIMTheme.groupHeaderHeight)
        AIMLoadingRows(count: 2, indent: AIMTheme.groupIndent)
          .padding(.bottom, AIMTheme.tableEndInset)
      } else if accounts.isEmpty {
        Text(query.isEmpty ? "No accounts yet." : "No accounts match “\(query)”.")
          .aimText(.secondary).aimRow().padding(.bottom, AIMTheme.tableEndInset)
      } else if let cap {
        AIMScrollView(name: "accounts-list", edgeFade: AIMTheme.cardColor) {
          rows.accessibilityElement(children: .contain).accessibilityLabel("Accounts")
        }
        .frame(height: cap)
      } else {
        rows
          .accessibilityElement(children: .contain)
          .accessibilityLabel("Accounts")
      }
    }
    .onDefaultsChange(for: MenuBarChanges.serviceKeys) {
      let order = MenuBarServicePreferences.order()
      let hidden = MenuBarServicePreferences.hiddenServices()
      let hiddenRows = MenuBarServicePreferences.hiddenAccounts()
      if serviceReorder.source == nil && serviceOrder != order { serviceOrder = order }
      if hiddenServices != hidden { hiddenServices = hidden }
      if hiddenAccounts != hiddenRows { hiddenAccounts = hiddenRows }
    }
    .environment(serviceReorder)
    .onChange(of: serviceReorder.order) { _, order in serviceOrder = order }
  }

  private var groups: [(provider: ProviderID, accounts: [AccountRecord])] {
    AccountsRowLayout.grouped(accounts, serviceOrder: serviceOrder)
  }

  /// The 32 pt header above a group: a 16 pt brand tile, the provider name, and the count as plain "×2".
  private func groupHeader(_ provider: ProviderID, count: Int) -> some View {
    ServiceGroupHeader(provider: provider, providers: model.status?.accounts.map(\.identity.providerID) ?? [],
      showsInTray: !hiddenServices.contains(provider), count: count, canReorder: query.isEmpty)
    .equatable()
    .padding(.horizontal, AIMTheme.cardInset)
    .frame(height: AIMTheme.groupHeaderHeight)
    // The first 4 pt of the guide line, under the brand tile; the rows draw the rest.
    .overlay(alignment: .bottomLeading) {
      Rectangle().fill(AIMTheme.guideLine).frame(width: 1, height: 4)
        .padding(.leading, AIMTheme.cardInset + 7.5).allowsHitTesting(false).accessibilityHidden(true)
    }
  }

  /// One flat list (each group's header, then its accounts) of fixed-height rows. Groups sit 6 pt
  /// apart (top padding on a header); separators and guide pieces are overlays, so a group is exactly
  /// its header plus 36 pt for each account. The last row also carries the card's bottom inset.
  /// The stack, not each row, owns the pointer: one hover and one drop target find the row from its y
  /// (`AccountsRowLayout`, the same constants), so a row has no hover, drag or drop site of its own.
  private var rows: some View {
    let groups = self.groups
    let layout = AccountsRowLayout(groups: groups)
    return VStack(spacing: 0) {
      ForEach(Array(groups.enumerated()), id: \.element.provider) { groupIndex, group in
        VStack(spacing: 0) {
        groupHeader(group.provider, count: group.accounts.count)
          .padding(.top, groupIndex > 0 ? AIMTheme.groupGap : 0)
        ForEach(Array(group.accounts.enumerated()), id: \.element.id) { index, account in
          let isLast = groupIndex == groups.count - 1 && index == group.accounts.count - 1
          AccountsTableRow(
            account: account, model: model, selected: account.id == focusedID, now: now,
            hideEmails: hideEmails, showsUsed: showsUsed, showsInTray: !hiddenAccounts.contains(account.id),
            focus: { focus(account.id) }, delete: { delete(account) },
            onMove: onMove, contextMenu: contextMenu)
            .overlay(alignment: .top) {
              if index > 0 { AIMRowSeparator(indent: AIMTheme.groupIndent).allowsHitTesting(false) }
            }
            .overlay(alignment: .topLeading) {
              AccountsGuide(isLastInGroup: index == group.accounts.count - 1)
            }
            .padding(.bottom, isLast ? AIMTheme.tableEndInset : 0)
        }
        }
        .modifier(ServiceGroupReorder(provider: group.provider,
          leadingInset: groupIndex > 0 ? AIMTheme.groupGap : 0))
      }
    }
    .frame(height: layout.height, alignment: .top)
    #if AI_MANAGER_PREVIEW
    .coordinateSpace(.named(AccountsRowLayout.space))
    #endif
    .environment(hover)
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      switch phase {
      case .active(let point): hover.point(layout.entry(atY: point.y)?.id)
      case .ended: hover.point(nil)
      }
    }
    // A scroll ends the hover (the rows slide under a still pointer); the next pointer move sets it.
    .onReceive(NotificationCenter.default.publisher(for: OverviewHover.endAll)) { _ in hover.point(nil) }
    .modifier(AccountsRowDrop(layout: layout, hover: hover, model: model, onMove: onMove))
  }
}

/// Where each account row sits in the table, from the constants the rows are built with: a group's
/// header, then `rowHeight` for each account, groups `groupGap` apart, `tableEndInset` at the end.
struct AccountsRowLayout {
  struct Entry { let id: UUID; let provider: ProviderID; let minY: CGFloat }
  let entries: [Entry]
  let height: CGFloat

  /// Saved service order first; new services follow their first saved account.
  static func grouped(_ accounts: [AccountRecord], serviceOrder: [ProviderID] = []) -> [(provider: ProviderID, accounts: [AccountRecord])] {
    var order: [ProviderID] = []
    var byProvider: [ProviderID: [AccountRecord]] = [:]
    for account in accounts {
      let provider = account.identity.providerID
      if byProvider[provider] == nil { order.append(provider) }
      byProvider[provider, default: []].append(account)
    }
    return MenuBarServicePreferences.orderedProviders(order, order: serviceOrder).map { ($0, byProvider[$0] ?? []) }
  }

  /// The headerless Accounts list passes its own gaps; the defaults are the outline table's.
  init(
    groups: [(provider: ProviderID, accounts: [AccountRecord])], header: CGFloat = AIMTheme.groupHeaderHeight,
    groupGap: CGFloat = AIMTheme.groupGap, rowGap: CGFloat = 0, endInset: CGFloat = AIMTheme.tableEndInset
  ) {
    var y: CGFloat = 0
    var entries: [Entry] = []
    for (index, group) in groups.enumerated() {
      if index > 0 { y += groupGap }
      y += header
      for (row, account) in group.accounts.enumerated() {
        if row > 0 { y += rowGap }
        entries.append(Entry(id: account.id, provider: group.provider, minY: y))
        y += AIMTheme.rowHeight
      }
    }
    self.entries = entries
    height = groups.isEmpty ? 0 : y + endInset
  }

  /// The account row at a y in the table (nil over a header, a gap, or the end inset).
  func entry(atY y: CGFloat) -> Entry? {
    entries.last { $0.minY <= y }.flatMap { y < $0.minY + AIMTheme.rowHeight ? $0 : nil }
  }

  /// Where the insertion line shows: the top edge when the carried account moves up to the row,
  /// the bottom edge when it moves down.
  static func insertionEdge(from: Int, to: Int) -> VerticalEdge { from > to ? .top : .bottom }
}

#if AI_MANAGER_PREVIEW
/// The contract check reads each row's real frame (in the table's own space) to compare with the layout.
extension AccountsRowLayout {
  @MainActor static var measured: [UUID: CGRect] = [:]
  /// Rows report their frames only while a check measures them; a probe on every row costs layout.
  @MainActor static var probing = false
  static let space = "accounts-rows"
}
#endif

/// The row under the pointer and the row a drag would land on. Rows read it in tiny views of their own
/// (the hover fill, the grip, the insertion line), so a change redraws two rows, not the table.
@MainActor @Observable final class AccountsRowHover {
  private(set) var hoveredID: UUID?
  private(set) var drop: (id: UUID, edge: VerticalEdge)?

  func point(_ id: UUID?) { if hoveredID != id { hoveredID = id } }
  func target(_ next: (id: UUID, edge: VerticalEdge)?) {
    if drop?.id != next?.id || drop?.edge != next?.edge { drop = next }
  }
}

/// The account the pointer is carrying, set when a drag from a row grip starts.
@MainActor enum AccountReorderDrag {
  static var source: UUID?
}

/// Reorder by dropping a grip drag on the table: one drop target for all rows. The row and edge come
/// from the pointer's y; only an account of the carried account's own provider is a target.
struct AccountsRowDrop: ViewModifier {
  let layout: AccountsRowLayout
  let hover: AccountsRowHover
  let model: AccountViewModel
  let onMove: ((UUID, UUID) -> Void)?

  func body(content: Content) -> some View {
    if let onMove {
      content.onDrop(of: [.plainText], delegate: Delegate(layout: layout, hover: hover, model: model, onMove: onMove))
    } else {
      content
    }
  }

  struct Delegate: DropDelegate {
    let layout: AccountsRowLayout
    let hover: AccountsRowHover
    let model: AccountViewModel
    let onMove: (UUID, UUID) -> Void

    func validateDrop(info: DropInfo) -> Bool {
      AccountReorderDrag.source != nil
    }

    private func provider(of id: UUID) -> ProviderID? {
      model.status?.accounts.first { $0.id == id }?.identity.providerID
    }

    /// The row a drop at `y` lands on, and the edge its line shows on.
    private func landing(atY y: CGFloat, source: UUID?) -> (id: UUID, edge: VerticalEdge)? {
      guard let source, let row = layout.entry(atY: y), row.id != source,
            provider(of: source) == row.provider, let accounts = model.status?.accounts,
            let from = accounts.firstIndex(where: { $0.id == source }),
            let to = accounts.firstIndex(where: { $0.id == row.id }) else { return nil }
      return (row.id, AccountsRowLayout.insertionEdge(from: from, to: to))
    }

    func dropEntered(info: DropInfo) { hover.target(landing(atY: info.location.y, source: AccountReorderDrag.source)) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
      hover.target(landing(atY: info.location.y, source: AccountReorderDrag.source))
      return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { hover.target(nil) }

    func performDrop(info: DropInfo) -> Bool {
      hover.target(nil)
      let source = AccountReorderDrag.source
      AccountReorderDrag.source = nil
      guard let target = landing(atY: info.location.y, source: source),
            let item = info.itemProviders(for: [.plainText]).first else { return false }
      // The carried account's id travels in the drag; a drop of anything else moves nothing.
      _ = item.loadObject(ofClass: NSString.self) { object, _ in
        guard let id = (object as? String).flatMap(UUID.init(uuidString:)), id == source else { return }
        Task { @MainActor in onMove(id, target.id) }
      }
      return true
    }
  }
}

/// The outline piece of one account row: a 1 pt line from the row's top to its middle (to its
/// bottom unless it is the group's last row), and a 10 pt elbow at the row's center that stops
/// 6.5 pt short of the name. One path, so the crossing is not drawn twice. The header draws the
/// first 4 pt, under the brand tile.
private struct AccountsGuide: View {
  let isLastInGroup: Bool

  var body: some View {
    Canvas { context, _ in
      let x = AIMTheme.cardInset + 7.5
      let row = AIMTheme.rowHeight
      var guide = Path(CGRect(x: x, y: 0, width: 1, height: isLastInGroup ? row / 2 : row))
      guide.addRect(CGRect(x: x, y: row / 2, width: 10, height: 1))
      context.fill(guide, with: .color(AIMTheme.guideLine))
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

private struct AccountsTableRow: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let selected: Bool
  let now: Date
  let hideEmails: Bool
  let showsUsed: Bool
  let showsInTray: Bool
  let focus: () -> Void
  let delete: () -> Void
  let onMove: ((UUID, UUID) -> Void)?
  let contextMenu: ((AccountRecord) -> AnyView)?

  @FocusState private var keyboardFocus: Bool
  private var name: String { account.identity.accountLabel }

  /// Why the usage cell has no bar, from the state the model already keeps.
  private var usageReason: String {
    let reason = AccountUsageSummary.reason(for: account, model: model).short
    return reason == "Couldn't check" ? "Couldn't check usage" : reason
  }

  var body: some View {
    let columns = AIMColumns.accounts
    let group = AccountsTableCard.group
    let window = AccountUsageSummary.windows(for: account, model: model).first { $0.usedPercent != nil }
    let isDefault = model.status?.isDefault(account) == true
    let percent = OverviewFormat.percent(window, showsUsed: showsUsed)
    #if AI_MANAGER_PREVIEW
    let previewHover = PreviewArguments.value("hover-account") == account.id.uuidString
    #else
    let previewHover = false
    #endif
    let row = AIMTableRow(
      highlighted: selected, focused: keyboardFocus, previewHovering: previewHover, indent: AIMTheme.groupIndent,
      hoverID: account.id
    ) {
      // The group header above says the provider; a status dot follows the name only for an incident.
      HStack(spacing: AIMTheme.rowSpacing) {
        Text(name).aimText(.body).lineLimit(1).truncationMode(.middle)
          .help(name)
        ProviderStatusDot(entry: model.providerStatus[account.identity.providerID], size: 6)
        if account.autoImported {
          let note = "Added automatically from the \(account.identity.providerID.guiName) login on this Mac."
          Image(systemName: "info.circle")
            .aimText(.secondary)
            .help(note)
            .accessibilityLabel(note)
        }
        Spacer(minLength: 0)
        AccountRowEye(account: account, name: name, showsInTray: showsInTray)
      }
      .aimColumn(columns[0], group: group)
      // The bar and "83% · 6d 19h"; with no window, the reason fills the cell instead.
      HStack(spacing: AIMTheme.rowSpacing) {
        if let window {
          UsageBar(usedPercent: window.usedPercent, showsUsed: showsUsed,
            providerID: account.identity.providerID).frame(minWidth: 40)
          HStack(spacing: 0) {
            Text(percent).aimText(.body).monospacedDigit().aimRolling(percent).uiLint(.number)
            if let reset = window.resetsAt {
              let text = OverviewFormat.compactReset(reset, now: now, usedPercent: window.usedPercent)
              Text(" · " + (text.hasPrefix("in ") ? String(text.dropFirst(3)) : text))
                .aimText(.body).foregroundStyle(.secondary)
            }
          }
          .lineLimit(1)
          .frame(width: 104, alignment: .trailing)
          .help(percent + (window.resetsAt.map { " · " + OverviewFormat.compactReset($0, now: now, usedPercent: window.usedPercent) } ?? ""))
        } else {
          let reason = AccountUsageSummary.reason(for: account, model: model)
          Text(usageReason).aimText(.secondary).lineLimit(1)
            .help(reason.help ?? reason.full)
          if let help = reason.help { HelpMark(text: help) }
        }
      }
      .accessibilityElement(children: .combine)
      .aimColumn(columns[1], group: group)
      HStack(spacing: AIMTheme.rowSpacing) {
        switch OverviewFormat.rowAction(for: account, model: model) {
        case .isDefault:
          Button("Default") {}
            .buttonStyle(AIMPushButtonStyle(width: AIMTheme.rowButtonWidth))
            .disabled(true)
            .accessibilityLabel(AccountActionCopy.usingDefault)
            .accessibilityHint("This account is already the default.")
        case .signIn:
          SignInButton(account: account, model: model, prominent: false, width: AIMTheme.rowButtonWidth, title: "Sign in")
        case .allowAccess:
          AllowAccessButton(account: account, model: model, width: AIMTheme.rowButtonWidth, title: "Allow")
        case .switchTo:
          Button(AccountActionCopy.use) { Task { await model.switchDefault(to: account.id) } }
            .buttonStyle(AIMPushButtonStyle(width: AIMTheme.rowButtonWidth))
            .disabled(model.isBusy || !account.canSwitchDefault)
        case .none:
          Color.clear.frame(width: AIMTheme.rowButtonWidth, height: AIMTheme.rowControlHeight)
            .accessibilityHidden(true)
        }
        AccountMoreMenu(account: account, model: model, delete: delete)
      }
      .uiLint(.actions)
      .aimColumn(columns[2], group: group)
    }
    row
      .contentShape(Rectangle())
      .onTapGesture(perform: focus)
      // Keyboard focus only (Tab with Full Keyboard Access): a click selects, it never focuses.
      .focusable(true, interactions: .activate)
      .focused($keyboardFocus)
      .onKeyPress(.return) { focus(); return .handled }
      .contextMenu {
        if let contextMenu { contextMenu(account) } else {
          AccountMenuItems(account: account, model: model, delete: delete)
        }
      }
      .overlay(alignment: .leading) { if onMove != nil { AccountRowGrip(account: account) } }
      .overlay { if onMove != nil { AccountRowInsertion(id: account.id) } }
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
      .accessibilityElement(children: .contain)
      .accessibilityLabel(name)
      .accessibilityValue(isDefault ? "Default account" : "Not the default account")
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityAction(named: "Focus account", focus)
      // A resting eye is fully clear, which takes it out of accessibility (a barely visible one
      // made the page switch 170 ms slower), so the row carries its action.
      .accessibilityAction(named: showsInTray ? "Hide icon from menu bar" : "Show icon in menu bar") {
        MenuBarServicePreferences.toggleAccountVisibility(account.id)
      }
  }
}

/// The account eye of a table row; it reads the shared hover, so a hover change redraws two eyes.
struct AccountRowEye: View {
  let account: AccountRecord
  let name: String
  let showsInTray: Bool
  @Environment(AccountsRowHover.self) private var hover: AccountsRowHover?

  var body: some View {
    AccountTrayEye(accountID: account.id, name: name, showsInTray: showsInTray,
      hovered: hover?.hoveredID == account.id)
  }
}

/// The grip of the hovered row: it sits in the card padding left of the guide line and fades in on
/// row hover. Only the hovered row builds one, so at most one drag source exists. Dragging it carries
/// the account to `AccountsRowDrop`.
struct AccountRowGrip: View {
  let account: AccountRecord
  var name: String? = nil
  var leading: CGFloat = 4
  var height: CGFloat = AIMTheme.rowHeight
  @Environment(AccountsRowHover.self) private var hover: AccountsRowHover?

  var body: some View {
    let shown = hover?.hoveredID == account.id
    ZStack {
      if shown {
        AccountGrip(account: account, name: name ?? account.identity.accountLabel, leading: leading, height: height)
          .transition(.opacity)
      }
    }
    .animation(AIMMotion.fade(AIMMotion.hover), value: shown)
  }
}

private struct AccountGrip: View {
  let account: AccountRecord
  let name: String
  let leading: CGFloat
  let height: CGFloat
  @State private var gripHover = false
  @State private var cursorPushed = false

  /// Pushes the open hand once per hover and pops it exactly once, whichever way the hover ends.
  private func setGripHover(_ inside: Bool) {
    gripHover = inside
    guard inside != cursorPushed else { return }
    cursorPushed = inside
    if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
  }

  var body: some View {
    Image(systemName: "line.3.horizontal")
      .aimText(.secondary)
      .foregroundStyle(gripHover ? .secondary : .tertiary)
      .frame(width: 18, height: height)
      .contentShape(Rectangle())
      .padding(.leading, leading)
      .onHover { setGripHover($0) }
      // The grip leaves with the row's hover, which can end this hover without a callback.
      .onDisappear { setGripHover(false) }
      .onDrag {
        AccountReorderDrag.source = account.id
        NSCursor.closedHand.set()
        return NSItemProvider(object: account.id.uuidString as NSString)
      } preview: {
        Text(name).aimText(.body).lineLimit(1)
          .padding(.horizontal, 10).frame(height: AIMTheme.controlHeight)
          .background(AIMTheme.controlFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
      }
      .help("Drag to reorder")
      .accessibilityHidden(true)  // Move up and Move down in the account menu do the same.
  }
}

/// The 2 pt blue line where a dragged account lands: the row's top edge when it moves up to the row,
/// its bottom edge when it moves down. Only the target row builds one.
struct AccountRowInsertion: View {
  let id: UUID
  var leading: CGFloat = AIMTheme.cardInset - 8 + AIMTheme.groupIndent
  var trailing: CGFloat = AIMTheme.cardInset - 8
  @Environment(AccountsRowHover.self) private var hover: AccountsRowHover?

  var body: some View {
    let edge = hover?.drop?.id == id ? hover?.drop?.edge : nil
    ZStack {
      if let edge {
        Capsule().fill(AIMTheme.blue).frame(height: 2)
          .padding(.leading, leading).padding(.trailing, trailing)
          .offset(y: edge == .bottom ? 1 : -1)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .bottom ? .bottom : .top)
          .transition(.opacity)
          .allowsHitTesting(false).accessibilityHidden(true)
      }
    }
    .animation(AIMMotion.fade(AIMMotion.hover), value: edge == nil)
    .allowsHitTesting(false)
  }
}

/// The account cell of every account list: a 20-point icon tile, the name in Body, and the
/// provider (with its status dot) in Secondary.
struct AccountCell: View {
  let account: AccountRecord
  var hideEmails = false
  var providerStatus: ProviderStatusEntry? = nil

  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      ProviderMark(providerID: account.identity.providerID, size: 20)
      VStack(alignment: .leading, spacing: 0) {
        Text(account.identity.accountLabel)
          .aimText(.body).lineLimit(1).truncationMode(.middle)
          .help(account.identity.accountLabel)
        HStack(spacing: 5) {
          Text(account.identity.providerID.guiName).aimText(.secondary).lineLimit(1)
            .help(account.identity.providerID.guiName)
          ProviderStatusDot(entry: providerStatus, size: 6)
        }
      }
    }
  }
}

/// One usage window with a fixed reset-line slot. Missing usage has a grey reason capsule.
struct UsageWindowBlock: View {
  let window: UsageWindow?
  let providerID: ProviderID
  let showsUsed: Bool
  let now: Date
  var note: String? = nil
  /// Shown as a small "?" tooltip after the note.
  var noteHelp: String? = nil
  var spacing: CGFloat = 6
  /// The label of a block with no window.
  static let emptyTitle = "Usage"

  private var value: String {
    guard let window else { return "–" }
    return window.usedPercent.map {
      UsagePercentagePreferences.label(forUsed: Int($0.rounded()), showsUsed: showsUsed)
    } ?? "–"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: spacing) {
      HStack(spacing: AIMTheme.rowSpacing) {
        Text(window.map { TrayPresentation.displayTitle($0.title) } ?? Self.emptyTitle).aimText(.body).lineLimit(1)
          .help(window.map { TrayPresentation.displayTitle($0.title) } ?? Self.emptyTitle)
        Spacer(minLength: AIMTheme.rowSpacing)
        if window != nil {
          Text(value).aimText(.body).monospacedDigit().lineLimit(1).aimRolling(value)
            .help(value)
            .flipsUsedAndLeft(showsUsed).uiLint(.number)
        } else {
          Text(note ?? "Not checked yet").aimText(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.secondary.opacity(0.08), in: Capsule()).lineLimit(1)
            .help(noteHelp ?? note ?? "Not checked yet")
          if let noteHelp { HelpMark(text: noteHelp) }
        }
      }
      .frame(height: 18)
      if window == nil {
        DottedUsageTrack()
      } else {
        UsageBar(usedPercent: window?.usedPercent, showsUsed: showsUsed, providerID: providerID)
      }
      if let reset = window?.resetsAt {
        ResetTimeText(reset: reset, now: now, usedPercent: window?.usedPercent).lineLimit(1)
      } else {
        // An empty line keeps the reset line's height.
        Text(" ").aimText(.secondary).lineLimit(1)
      }
    }
    .accessibilityElement(children: .combine)
  }
}
