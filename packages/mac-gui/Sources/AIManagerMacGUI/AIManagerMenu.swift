import AppKit
import Combine

/// Stable saved navigation identifiers in sidebar and View menu order. The raw values are saved
/// (`lastPage`), so a renamed page keeps its old raw value and changes only its `title`.
enum AIManagerPage: String, CaseIterable {
  case overview = "Overview"
  case accounts = "Accounts"
  case maintenance = "Maintenance"
  case settings = "Settings"

  var title: String {
    switch self {
    case .overview: "Home"
    case .maintenance: "Utilities"
    default: rawValue
    }
  }
}

enum AIManagerNavigation {
  struct PageEvent {
    fileprivate let name: Notification.Name

    var pages: some Publisher<AIManagerPage, Never> {
      NotificationCenter.default.publisher(for: name).compactMap { $0.object as? AIManagerPage }
    }

    func post(_ page: AIManagerPage) {
      NotificationCenter.default.post(name: name, object: page)
    }
  }

  static let request = PageEvent(name: Notification.Name("AIManagerNavigationRequest"))
  static let didShowPage = PageEvent(name: Notification.Name("AIManagerNavigationDidShowPage"))
  /// Command-K: focus the toolbar's account search field.
  static let focusSearch = Notification.Name("AIManagerNavigationFocusSearch")
}

@MainActor
final class AIManagerMenuController: NSObject, NSMenuItemValidation {
  private let applicationName: String
  /// Sparkle's "Check for Updates…"; acceptance builds have no Sparkle and pass nothing.
  private let checkForUpdates: () -> Void
  private let addAccount: () -> Void
  private let advancedImport: () -> Void
  private let closeWindow: () -> Void
  private let minimizeWindow: () -> Void
  private let presentWindow: () -> Void
  private let canChangeAccounts: () -> Bool
  private let refreshNow: () -> Void
  private let activateApplication: () -> Void

  init(
    applicationName: String,
    checkForUpdates: @escaping () -> Void = {},
    addAccount: @escaping () -> Void,
    advancedImport: @escaping () -> Void,
    closeWindow: @escaping () -> Void,
    minimizeWindow: @escaping () -> Void,
    presentWindow: @escaping () -> Void,
    canChangeAccounts: @escaping () -> Bool,
    refreshNow: @escaping () -> Void = {},
    activateApplication: (() -> Void)? = nil
  ) {
    self.refreshNow = refreshNow
    self.activateApplication = activateApplication ?? { NSApp.activate(ignoringOtherApps: true) }
    self.applicationName = applicationName
    self.checkForUpdates = checkForUpdates
    self.addAccount = addAccount
    self.advancedImport = advancedImport
    self.closeWindow = closeWindow
    self.minimizeWindow = minimizeWindow
    self.presentWindow = presentWindow
    self.canChangeAccounts = canChangeAccounts
  }

  func install() {
    let mainMenu = NSMenu()
    mainMenu.addItem(parentMenu(applicationName, items: applicationItems()))
    mainMenu.addItem(parentMenu("File", items: fileItems()))
    mainMenu.addItem(parentMenu("Edit", items: editItems()))
    mainMenu.addItem(parentMenu("View", items: viewItems()))

    let windowMenu = parentMenu("Window", items: windowItems())
    mainMenu.addItem(windowMenu)
    NSApp.windowsMenu = windowMenu.submenu

    let helpMenu = parentMenu("Help", items: helpItems())
    mainMenu.addItem(helpMenu)
    NSApp.helpMenu = helpMenu.submenu
    NSApp.mainMenu = mainMenu
  }

  @objc func showAbout(_ sender: Any?) { SwitchAbout.show() }
  /// The app ships no help book, so AppKit's own showHelp: only says that help is not available.
  @objc func openHelp(_ sender: Any?) { SwitchAbout.open(SwitchAbout.website) }
  @objc func askOnForum(_ sender: Any?) { SwitchAbout.open(SwitchAbout.forum) }
  @objc func emailSupport(_ sender: Any?) { SwitchAbout.open(SwitchAbout.support) }
  @objc func performCheckForUpdates(_ sender: Any?) { checkForUpdates() }
  @objc func showSettings(_ sender: Any?) { navigate(to: .settings) }
  @objc func showOverview(_ sender: Any?) { navigate(to: .overview) }
  @objc func showAccounts(_ sender: Any?) { navigate(to: .accounts) }
  @objc func showMaintenance(_ sender: Any?) { navigate(to: .maintenance) }
  @objc func focusSearch(_ sender: Any?) {
    presentWindow()
    activateApplication()
    NotificationCenter.default.post(name: AIManagerNavigation.focusSearch, object: nil)
  }
  @objc func performAddAccount(_ sender: Any?) { addAccount() }
  @objc func performAdvancedImport(_ sender: Any?) { advancedImport() }
  @objc func performRefresh(_ sender: Any?) { refreshNow() }
  @objc func performClose(_ sender: Any?) { closeWindow() }
  @objc func performMinimize(_ sender: Any?) { minimizeWindow() }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    [#selector(performAddAccount(_:)), #selector(performAdvancedImport(_:))].contains(menuItem.action)
      ? canChangeAccounts() : true
  }

  private func navigate(to page: AIManagerPage) {
    presentWindow()
    activateApplication()
    AIManagerNavigation.request.post(page)
  }

  private func applicationItems() -> [NSMenuItem] {
    let services = NSMenu(title: "Services")
    let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
    servicesItem.submenu = services
    NSApp.servicesMenu = services
    return [
      item("About \(applicationName)", #selector(showAbout(_:)), target: self),
      item("Check for Updates…", #selector(performCheckForUpdates(_:)), target: self),
      .separator(),
      item("Settings…", #selector(showSettings(_:)), key: ",", target: self),
      .separator(),
      servicesItem,
      .separator(),
      item("Hide \(applicationName)", #selector(NSApplication.hide(_:)), key: "h", target: NSApp),
      item(
        "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), key: "h",
        modifiers: [.command, .option], target: NSApp),
      item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
      .separator(),
      item("Quit \(applicationName)", #selector(NSApplication.terminate(_:)), key: "q", target: AppQuit.shared),
    ]
  }

  private func fileItems() -> [NSMenuItem] {
    [
      item("Add Account…", #selector(performAddAccount(_:)), key: "n", target: self),
      item(
        "Advanced Import…", #selector(performAdvancedImport(_:)), key: "i",
        modifiers: [.command, .shift], target: self),
      .separator(),
      item("Close Window", #selector(performClose(_:)), key: "w", target: self),
    ]
  }

  private func editItems() -> [NSMenuItem] {
    [
      item("Undo", Selector(("undo:")), key: "z"),
      item("Redo", Selector(("redo:")), key: "Z"),
      .separator(),
      item("Cut", #selector(NSText.cut(_:)), key: "x"),
      item("Copy", #selector(NSText.copy(_:)), key: "c"),
      item("Paste", #selector(NSText.paste(_:)), key: "v"),
      item(
        "Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), key: "V",
        modifiers: [.command, .option, .shift]),
      item("Delete", #selector(NSText.delete(_:)), key: "\u{8}", modifiers: []),
      item("Select All", #selector(NSText.selectAll(_:)), key: "a"),
    ]
  }

  private func viewItems() -> [NSMenuItem] {
    [
      item("Refresh Usage", #selector(performRefresh(_:)), key: "r", target: self),
      .separator(),
      item("Search", #selector(focusSearch(_:)), key: "k", target: self),
      .separator(),
      item(AIManagerPage.overview.title, #selector(showOverview(_:)), key: "1", target: self),
      item("Accounts", #selector(showAccounts(_:)), key: "2", target: self),
      item("Utilities", #selector(showMaintenance(_:)), key: "3", target: self),
      item("Settings", #selector(showSettings(_:)), key: "4", target: self),
    ]
  }

  private func windowItems() -> [NSMenuItem] {
    [
      item("Minimize", #selector(performMinimize(_:)), key: "m", target: self),
      item("Zoom", #selector(NSWindow.performZoom(_:))),
      .separator(),
      item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), target: NSApp),
    ]
  }

  private func helpItems() -> [NSMenuItem] {
    [
      item("\(applicationName) Help", #selector(openHelp(_:)), key: "?", target: self),
      .separator(),
      item("Ask on the forum", #selector(askOnForum(_:)), target: self),
      item("Email support", #selector(emailSupport(_:)), target: self),
    ]
  }

  private func parentMenu(_ title: String, items: [NSMenuItem]) -> NSMenuItem {
    let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let submenu = NSMenu(title: title)
    items.forEach(submenu.addItem)
    parent.submenu = submenu
    return parent
  }

  private func item(
    _ title: String,
    _ action: Selector?,
    key: String = "",
    modifiers: NSEvent.ModifierFlags = .command,
    target: AnyObject? = nil
  ) -> NSMenuItem {
    let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
    menuItem.keyEquivalentModifierMask = modifiers
    menuItem.target = target
    return menuItem
  }
}
