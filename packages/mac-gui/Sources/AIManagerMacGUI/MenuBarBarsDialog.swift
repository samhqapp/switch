import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

/// Choose Bars: which usage bars one service shows in the popover's collapsed row and expanded row.
/// A small window, so it opens the same way from the popover and from the Accounts page.
@MainActor
enum MenuBarBarsDialog {
  /// The popover store, set by the status item: the dialog reads the service's accounts from it.
  static weak var store: MenuBarPopoverStore?
  private static var window: NSWindow?

  static func show(_ provider: ProviderID) {
    guard let store else { return }
    window?.close()
    let host = NSHostingController(rootView: MenuBarBarsSheet(provider: provider, store: store) {
      Self.window?.close()
    }.focusEffectDisabled(!AIMFocus.showsSystemRings))
    host.sizingOptions = [.preferredContentSize]
    let window = NSWindow(contentViewController: host)
    window.styleMask = [.titled, .closable, .fullSizeContentView]
    window.title = "Bars for \(provider.guiName)"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isMovableByWindowBackground = true
    window.isReleasedWhenClosed = false
    window.backgroundColor = AIMTheme.pageColor
    window.identifier = NSUserInterfaceItemIdentifier("menu-bar-bars")
    window.center()
    Self.window = window
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }
}

struct MenuBarBarsSheet: View {
  let provider: ProviderID
  @ObservedObject var store: MenuBarPopoverStore
  let close: () -> Void
  @State private var choices: MenuBarBarChoices
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false
  private typealias P = MenuBarPresentation
  static let eyeWidth: CGFloat = 84

  init(provider: ProviderID, store: MenuBarPopoverStore, choices: MenuBarBarChoices? = nil,
       close: @escaping () -> Void) {
    self.provider = provider
    self.store = store
    self.close = close
    _choices = State(initialValue: choices ?? MenuBarBarPreferences.choices(for: provider))
  }

  private var accounts: [MenuBarAccountSnapshot] { accounts(choices) }

  private func accounts(_ choices: MenuBarBarChoices) -> [MenuBarAccountSnapshot] {
    store.snapshot.accounts.filter { $0.providerID == provider && $0.usage != nil }.map {
      var account = $0
      account.barChoices = choices
      return account
    }
  }

  var body: some View {
    let states = MenuBarBarsState.rows(accounts, choices)
    let glanceCount = states.filter(\.glance).count
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: AIMTheme.sectionSpacing) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Bars for \(provider.guiName)").aimText(.section)
          Text("Pick the bars the menu bar shows for this service.").aimText(.secondary)
        }
        preview
        VStack(spacing: 0) {
          HStack(spacing: 0) {
            Text("Bar").frame(maxWidth: .infinity, alignment: .leading)
            Text("At a glance").frame(width: Self.eyeWidth)
            Text("Expanded").frame(width: Self.eyeWidth)
          }
          .aimText(.caption, tint: P.secondaryInk)
          .padding(.horizontal, 12).frame(height: 26)
          ForEach(Array(states.enumerated()), id: \.element.title) { index, state in
            AIMHairline()
            HStack(spacing: 0) {
              Text(TrayPresentation.displayTitle(state.title)).aimText(.body).lineLimit(1).truncationMode(.tail)
                .help(TrayPresentation.displayTitle(state.title))
                .frame(maxWidth: .infinity, alignment: .leading)
              eye(state.glance, view: "at a glance", title: state.title,
                disabled: state.glance && glanceCount == 1 ? "One bar always stays at a glance" : nil) {
                save { MenuBarBarsState.toggleGlance(state.title, on: !state.glance, accounts($0), $0) }
              }
              eye(state.expanded, view: "expanded", title: state.title,
                disabled: state.glance ? "Bars at a glance also show when expanded" : nil) {
                save { fresh in
                  var fresh = fresh
                  fresh.expanded[state.title] = !state.expanded
                  return fresh
                }
              }
            }
            .padding(.horizontal, 12).frame(height: 32)
            .background(index.isMultiple(of: 2) ? Color.clear : AIMTheme.rowHover)
          }
        }
        .background(AIMTheme.container, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .aimBorder(AIMTheme.controlBorder, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        if states.isEmpty {
          Text("No usage yet. Bars show here once usage arrives.").aimText(.secondary)
        }
      }
      .padding(AIMTheme.pageMargin)
      .padding(.top, 12)
      .frame(maxWidth: .infinity, alignment: .leading)
      AIMHairline()
      HStack(spacing: AIMTheme.rowSpacing) {
        // Resets the bars only; the Usage group names and moves stay.
        AIMButton(title: "Reset to Default", disabled: choices == Self.barsReset(choices)) { save(Self.barsReset) }
        Spacer()
        AIMButton(title: "Done", tone: .primary, action: close)
          .keyboardShortcut(.defaultAction)
      }
      .padding(AIMTheme.cardInset)
    }
    .frame(width: 440)
    .fixedSize(horizontal: false, vertical: true)
    .background(AIMTheme.page)
    .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
      let stored = MenuBarBarPreferences.choices(for: provider)
      if stored != choices { choices = stored }  // the Accounts page renamed or moved bars
    }
  }

  /// Every edit applies to the picks as stored now, so this window never writes a stale copy back.
  private func save(_ change: (MenuBarBarChoices) -> MenuBarBarChoices) {
    choices = AtAGlance.update(provider, change)
  }

  /// Resets the bars only; the Usage group names and moves stay.
  static func barsReset(_ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    MenuBarBarChoices(names: choices.names, pools: choices.pools, groups: choices.groups)
  }

  /// The collapsed row of the first account (the default one first) with the picks applied.
  @ViewBuilder private var preview: some View {
    let account = accounts.first(where: \.isActive) ?? accounts.first
    let lines = account.map { P.lines(for: $0) } ?? []
    if let account, !lines.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        Text("At a glance").aimText(.caption, tint: P.secondaryInk)
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
          HStack(spacing: 6) {
            Text(line.isHeading ? (line.label ?? "") : (P.displayLabel(line) ?? ""))
              .aimText(line.isHeading ? .caption : .secondary, tint: P.secondaryInk).lineLimit(1)
              .frame(width: 72, alignment: .leading)
            if !line.isHeading {
              if let balance = line.balance {
                Text(balance).aimText(.secondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
              } else {
                UsageBar(usedPercent: line.used.map(Double.init), showsUsed: showsUsed, providerID: account.providerID)
                  .frame(height: UsageBar.height)
                Text(line.used.map { "\(UsagePercentagePreferences.displayedPercentage(forUsed: $0, showsUsed: showsUsed))%" } ?? "—")
                  .aimText(.secondary, tint: P.secondaryInk).monospacedDigit()
                  .frame(width: P.percentWidth, alignment: .trailing)
              }
            } else { Spacer(minLength: 0) }
          }
          .frame(height: P.lineHeight)
        }
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(AIMTheme.container, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .aimBorder(AIMTheme.controlBorder, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .accessibilityElement(children: .combine)
      .accessibilityLabel("Preview")
    }
  }

  private func eye(_ shown: Bool, view: String, title: String, disabled: String?,
                   toggle: @escaping () -> Void) -> some View {
    let help = disabled ?? "\(shown ? "Hide" : "Show") \(title) \(view)"
    return Button(action: toggle) {
      Image(systemName: shown ? "eye" : "eye.slash")
        .foregroundStyle(shown ? Color.accentColor : P.secondaryInk)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(AIMIconButtonStyle())
    .focusEffectDisabled()
    .disabled(disabled != nil)
    .opacity(disabled != nil ? 0.5 : 1)
    .help(help)
    .accessibilityLabel("\(title) \(view)")
    .accessibilityValue(shown ? "Shown" : "Hidden")
    .frame(width: Self.eyeWidth)
  }
}

/// Each bar's two eyes as the popover applies them (pure, for the dialog and the checks).
enum MenuBarBarsState {
  struct Row: Equatable { let title: String; let glance: Bool; let expanded: Bool }

  static func rows(_ accounts: [MenuBarAccountSnapshot], _ choices: MenuBarBarChoices) -> [Row] {
    let glance = Set(shown(accounts, choices))
    return MenuBarPresentation.barTitles(accounts).map { title in
      Row(title: title, glance: glance.contains(title),
        expanded: glance.contains(title) || choices.expanded[title] ?? true)
    }
  }

  /// The bars the popover shows at a glance for these accounts, read from its own collapsed rows.
  static func shown(_ accounts: [MenuBarAccountSnapshot], _ choices: MenuBarBarChoices) -> [String] {
    var keys: [String] = []
    for account in accounts {
      var account = account
      account.barChoices = choices
      for key in AtAGlance.keys(account) where !keys.contains(key) { keys.append(key) }
    }
    return keys
  }

  /// Turns one bar's glance eye on or off, over the picks as stored now.
  static func toggleGlance(_ title: String, on: Bool, _ accounts: [MenuBarAccountSnapshot],
                           _ choices: MenuBarBarChoices) -> MenuBarBarChoices {
    let shown = shown(accounts, choices)
    return on ? AtAGlance.insert(title, before: nil, shown: shown, choices)
      : AtAGlance.remove(title, shown: shown, choices)
  }
}
