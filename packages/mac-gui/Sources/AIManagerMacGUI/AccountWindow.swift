import AIManagerCore
import AppKit
import CoreServices
import ServiceManagement
import SwiftUI
import SwitchAppModel

enum AIManagerLaunchContext {
  static func shouldShowMainWindow(
    arguments: [String] = ProcessInfo.processInfo.arguments,
    event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent
  ) -> Bool {
    !arguments.contains("--background") && !launchedAsLoginItem(event: event)
  }

  enum MainWindow: Equatable { case none, now, onFirstActivation }

  /// A launch that finishes inactive (`open -g`) waits for the first activation (Dock click,
  /// Command-Tab, reopen): a window shown over the front app catches the owner's next click and
  /// makes Switch the front app.
  static func mainWindow(
    arguments: [String] = ProcessInfo.processInfo.arguments,
    event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent,
    isActive: Bool
  ) -> MainWindow {
    guard shouldShowMainWindow(arguments: arguments, event: event) else { return .none }
    return isActive ? .now : .onFirstActivation
  }

  static func launchedAsLoginItem(
    event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent
  ) -> Bool {
    event?.eventID == AEEventID(kAEOpenApplication)
      && event?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
  }
}

/// The main window: a standard titled window with traffic lights over a full-size content view. It
/// has no toolbar bar; the content draws its own top row.
@MainActor final class AIManagerWindow: NSWindow {
  /// The width is fixed at 1200 pt; only the height resizes, from 800 pt up to the screen.
  static let defaultSize = NSSize(width: 1200, height: 900)
  static let minimumSize = NSSize(width: 1200, height: 800)
  static let maximumSize = NSSize(width: 1200, height: CGFloat.greatestFiniteMagnitude)
  static let frameAutosaveName = "AIManagerMainWindow"
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  private weak var pageHost: AIMHostingView?

  /// A wheel goes straight to the page's `AIMHostingView`, which picks the scroll view under the
  /// pointer. Through the normal path SwiftUI first hit-tests the whole page to find a target, then
  /// forwards the event to the same place, on every wheel tick.
  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, attachedSheet == nil, let host = wheelHost() {
      host.scrollWheel(with: event)
      return
    }
    super.sendEvent(event)
  }

  private func wheelHost() -> AIMHostingView? {
    if let host = pageHost, host.window === self, !host.isHiddenOrHasHiddenAncestor { return host }
    pageHost = contentView.flatMap(AIMHostingView.visible(in:))
    return pageHost
  }

  /// SwiftUI resets the content minimum while it lays out; the window never reports less.
  override var contentMinSize: NSSize {
    get {
      let size = super.contentMinSize
      return NSSize(
        width: max(size.width, Self.minimumSize.width), height: max(size.height, Self.minimumSize.height))
    }
    set { super.contentMinSize = newValue }
  }

  /// The same for the maximum: the width never grows past 1200 pt.
  override var contentMaxSize: NSSize {
    get { NSSize(width: Self.maximumSize.width, height: super.contentMaxSize.height) }
    set { super.contentMaxSize = newValue }
  }
}

enum AIManagerWindowBehavior {
  static let minimizeToTrayKey = "minimizeToTray"

  static func hidesOnMinimize(defaults: UserDefaults = .standard) -> Bool {
    defaults.bool(forKey: minimizeToTrayKey)
  }

  @MainActor static func minimize(_ window: NSWindow?, defaults: UserDefaults = .standard) {
    guard let window else { return }
    if hidesOnMinimize(defaults: defaults) {
      window.orderOut(nil)
    } else {
      window.miniaturize(nil)
    }
  }
}

@MainActor
final class AIManagerWindowController<Content: View>: NSWindowController, NSWindowDelegate {
  private let placementDefaults: UserDefaults
  private var preserveUnavailableDisplayPlacement = false
  private var unavailableDisplayFallbackFrame: NSRect?
  /// Runs after the window closes or hides to the menu bar, so the owner can release it and its pages.
  var onHide: (() -> Void)?
  var onMiniaturize: ((Bool) -> Void)?

  func windowDidMiniaturize(_ notification: Notification) { onMiniaturize?(true) }
  func windowDidDeminiaturize(_ notification: Notification) { onMiniaturize?(false) }

  init(title: String, rootView: Content, placementDefaults: UserDefaults = .standard) {
    self.placementDefaults = placementDefaults
    let defaultSize = AIManagerWindow.defaultSize
    let window = AIManagerWindow(
      contentRect: NSRect(origin: .zero, size: defaultSize),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.title = title
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .none
    // An empty unified toolbar makes macOS center the traffic lights in a 52 pt bar.
    let toolbar = NSToolbar(identifier: "SwitchWindowToolbar")
    toolbar.showsBaselineSeparator = false
    window.toolbar = toolbar
    window.toolbarStyle = .unified
    let host = NSHostingController(rootView: rootView)
    host.sizingOptions = []
    window.contentViewController = host
    window.contentMinSize = AIManagerWindow.minimumSize
    window.contentMaxSize = AIManagerWindow.maximumSize
    window.collectionBehavior.insert(.fullScreenNone)
    window.isReleasedWhenClosed = false
    // A new window opens 900 pt tall, or the screen's visible height when that is shorter, never below 800.
    let visibleHeight = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? defaultSize.height
    window.setContentSize(
      NSSize(width: defaultSize.width, height: max(AIManagerWindow.minimumSize.height, min(defaultSize.height, visibleHeight))))
    let restoreOutcome = AIManagerWindowPlacement.restore(
      window, autosaveName: AIManagerWindow.frameAutosaveName, defaults: placementDefaults)
    if restoreOutcome != .restored { window.center() }
    super.init(window: window)
    preserveUnavailableDisplayPlacement = restoreOutcome == .savedDisplayUnavailable
    unavailableDisplayFallbackFrame = preserveUnavailableDisplayPlacement ? window.frame : nil
    window.delegate = self
    // The yellow button follows the "Minimize to Menubar" setting like Window > Minimize.
    let minimizeButton = window.standardWindowButton(.miniaturizeButton)
    minimizeButton?.target = self
    minimizeButton?.action = #selector(minimizeFromButton(_:))
  }
  @available(*, unavailable) required init?(coder: NSCoder) { nil }

  @objc private func minimizeFromButton(_ sender: Any?) { minimize() }

  func minimize() {
    AIManagerWindowBehavior.minimize(window)
    if AIManagerWindowBehavior.hidesOnMinimize() {
      savePlacement()
      onHide?()
    }
  }

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    let minimum = sender.frameRect(forContentRect: NSRect(origin: .zero, size: AIManagerWindow.minimumSize)).size
    return NSSize(width: minimum.width, height: max(frameSize.height, minimum.height))
  }

  /// The green button zooms to the screen's full visible height and keeps the width and x position.
  func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
    let minimumHeight = window.frameRect(forContentRect: NSRect(origin: .zero, size: AIManagerWindow.minimumSize)).height
    return NSRect(
      x: window.frame.minX, y: newFrame.minY, width: window.frame.width, height: max(newFrame.height, minimumHeight))
  }

  func windowDidMove(_ notification: Notification) { windowFrameDidChange() }

  func windowDidEndLiveResize(_ notification: Notification) { windowFrameDidChange() }

  /// Zoom resizes without a live drag.
  func windowDidResize(_ notification: Notification) {
    if window?.inLiveResize != true { windowFrameDidChange() }
  }

  private func windowFrameDidChange() {
    if preserveUnavailableDisplayPlacement,
      let fallback = unavailableDisplayFallbackFrame,
      framesMatch(window?.frame, fallback)
    {
      return
    }
    preserveUnavailableDisplayPlacement = false
    unavailableDisplayFallbackFrame = nil
    savePlacement()
  }

  func windowWillClose(_ notification: Notification) {
    savePlacement()
    onHide?()
  }

  func savePlacement() {
    guard !preserveUnavailableDisplayPlacement, let window else { return }
    AIManagerWindowPlacement.save(window, defaults: placementDefaults)
  }

  private func framesMatch(_ left: NSRect?, _ right: NSRect) -> Bool {
    guard let left else { return false }
    return abs(left.minX - right.minX) < 1 && abs(left.minY - right.minY) < 1
      && abs(left.width - right.width) < 1 && abs(left.height - right.height) < 1
  }

  func present() {
    guard let window else { return }
    if window.isMiniaturized { window.deminiaturize(nil) }
    showWindow(nil)
    window.makeKeyAndOrderFront(nil)
  }
}

private final class WindowTarget: ObservableObject { weak var window: NSWindow? }
private final class WindowResolver: NSView {
  var resolve: ((NSWindow) -> Void)?
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let window { resolve?(window) }
  }
}
private struct WindowReader: NSViewRepresentable {
  let resolve: (NSWindow) -> Void
  func makeNSView(context: Context) -> WindowResolver {
    let view = WindowResolver()
    view.resolve = resolve
    return view
  }
  func updateNSView(_ view: WindowResolver, context: Context) {
    view.resolve = resolve
    if let window = view.window { resolve(window) }
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: WindowResolver, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions(by: .zero)
  }
}
extension AIManagerPage {
  /// SF Symbol shown in the sidebar.
  var icon: AIMIcon.Name {
    switch self {
    case .overview: .overview
    case .accounts: .account
    case .maintenance: .maintenance
    case .settings: .settings
    }
  }
}

/// Toolbar geometry and the account search the toolbar drives.
enum AIManagerToolbar {
  static let searchWidth = AIMTheme.toolbarSearchWidth
  static let searchPrompt = "Search accounts…"
}

/// Filters every account list (Overview table and Accounts list) by name, email, provider, and workspace.
enum AccountSearch {
  static func matches(_ account: AccountRecord, query: String, hideEmails: Bool = false) -> Bool {
    let terms = query.lowercased().split(whereSeparator: { $0.isWhitespace })
    guard !terms.isEmpty else { return true }
    let haystack = [
      account.identity.realAccountLabel, account.identity.email ?? "", account.identity.accountID ?? "",
      account.identity.userID ?? "",
      account.identity.providerID.guiName, account.identity.workspaceID ?? "",
    ].joined(separator: " ").lowercased()
    return terms.allSatisfy { haystack.contains($0) }
  }

  static func filter(_ accounts: [AccountRecord], query: String, hideEmails: Bool = false) -> [AccountRecord] {
    accounts.filter { matches($0, query: query, hideEmails: hideEmails) }
  }
}

/// The main window: a native sidebar (Overview, Accounts, Utilities, Settings), a
/// unified toolbar with account search, Add, and More, and the selected page.
struct AccountWindow: View {
  @ObservedObject var model: AccountViewModel
  @StateObject private var target = WindowTarget()
  @State private var page: AIManagerPage = .overview
  @State private var searchQuery = ""
  /// The drop-down row the arrow keys or the pointer are on; the first row after each new query.
  @State private var dropdownHighlight = 0
  @State private var dropdownHovered = false
  @State private var maintenanceSection: MaintenanceSection = .cleanup
  @FocusState private var searchFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(AppearanceOverride.key) private var appearanceMode = "system"
  @Environment(\.colorScheme) private var systemScheme
  private var themeOverride: ColorScheme? {
    appearanceMode == "dark" ? .dark : (appearanceMode == "light" ? .light : nil)
  }
  private var dark: Bool { (themeOverride ?? systemScheme) == .dark }

  /// A launch without an explicit page opens `launchPlace`: the last page and Maintenance tab
  /// (UserDefaults `lastPage`, `maintenanceTab`) or the Overview.
  init(
    model: AccountViewModel, initialPageIndex: Int? = nil, initialMaintenance: MaintenanceSection? = nil
  ) {
    self.model = model
    let pages = AIManagerPage.allCases
    if let initialPageIndex {
      _page = State(initialValue: pages.indices.contains(initialPageIndex) ? pages[initialPageIndex] : .overview)
    } else {
      _page = State(initialValue: AIMPlace.launchPage())
    }
    _maintenanceSection = State(initialValue: initialMaintenance ?? AIMPlace.maintenanceTab())
  }

  var body: some View {
    HStack(spacing: 0) {
      AIMSidebar(selection: page, select: show)
      // Each page draws the top row inside its own content, so the row and the cards share one
      // width whatever the scroll bar style is.
      pageView
        .environment(\.aimPageHeader, pageHeader)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AIMTheme.page)
        .overlay(alignment: .topTrailing) { searchDropdown }
    }
    // The content runs under the transparent title bar; the sidebar and top row clear the lights.
    .ignoresSafeArea()
    // No focus rings or effects: a click never draws one. Keyboard focus is a tint in each
    // control's own shape; system rings come back only with Full Keyboard Access or Increase Contrast.
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .sheet(isPresented: Binding(
      get: {
        #if AI_MANAGER_PREVIEW
        if CommandLine.arguments.contains("--contract-only") { return false }
        #endif
        return model.showImport
      },
      set: { if !$0 { model.closeAccountModal() } })
    ) {
      Group {
        switch model.accountModalMode {
        case .add: AddAccountFlow(model: model)
        case .advancedImport: ImportFlow(model: model)
        }
      }
      .frame(width: 680, height: 600)
      .interactiveDismissDisabled(model.isBusy)
      .environment(\.aimCopyPath, model.copyPathAction)
      .tint(AIMTheme.passiveIcon)
    }
    .environment(\.aimCopyPath, model.copyPathAction)
    .tint(AIMTheme.passiveIcon)
    .preferredColorScheme(themeOverride)
    .background(
      WindowReader { window in
        target.window = window
        applyAppearance(to: window)
      }
    )
    .onChange(of: dark) { _, _ in
      if let window = target.window { applyAppearance(to: window) }
    }
    #if AI_MANAGER_PREVIEW
    .onChange(of: appearanceMode, initial: true) { _, _ in
      AIManagerBrand.installApplicationIcon(dark: themeOverride.map { $0 == .dark })
    }
    #endif
    .onReceive(AIManagerNavigation.request.pages, perform: show)
    .onReceive(NotificationCenter.default.publisher(for: AIManagerNavigation.focusSearch)) { _ in
      searchFocused = true
    }
    .onChange(of: searchQuery) { dropdownHighlight = 0 }
    .onChange(of: maintenanceSection) { _, tab in
      UserDefaults.standard.set(tab.rawValue, forKey: AIMPlace.maintenanceTabKey)
    }
    .onChange(of: maintenanceSection, initial: true) { _, tab in AIMPlace.visibleMaintenance = tab }
    .onChange(of: page, initial: true) { _, shown in AIMPlace.visiblePage = shown }
  }

  private func show(_ next: AIManagerPage) {
    page = next
    UserDefaults.standard.set(next.rawValue, forKey: AIMPlace.lastPageKey)
    AIManagerNavigation.didShowPage.post(next)
  }

  private var pageView: some View {
    AIMVisitedPageHost(
      page: page, query: searchQuery, maintenance: maintenanceSection,
      busy: model.isBusy, loaded: model.hasLoaded, error: model.errorMessage,
      importing: model.showImport, searchFocused: searchFocused
    ) { requested in
      AnyView(content(for: requested).environment(\.aimPageName, requested.rawValue))
    }
  }

  @ViewBuilder private func content(for requested: AIManagerPage) -> some View {
      switch requested {
      case .overview:
        OverviewPage(model: model) { target in
          if target == .maintenance { maintenanceSection = .backup }
          show(target)
        }
      case .accounts:
        AccountsPage(model: model, query: searchQuery) {
          maintenanceSection = .cleanup
          show(.maintenance)
        }
      case .maintenance: MaintenancePage(model: model, section: $maintenanceSection)
      case .settings: SettingsPage(model: model, query: searchQuery)
      }
  }

  /// The content's top row, lightest to heaviest from left to right: Refresh (Home and Accounts),
  /// Add, More, then the 300 pt account search at the right edge. Command-K focuses the search.
  private var pageHeader: AnyView {
    AnyView(
      VStack(spacing: 0) {
        topBar
        if let error = model.displayedErrorMessage, !model.showImport {
          AIMPanel {
            ErrorBar(message: error, copy: { model.copyWarnings([error]) }) {
              model.errorMessage = nil
            }
          }
          .padding(.bottom, AIMTheme.cardGap)
        }
      })
  }

  private var topBar: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      Spacer(minLength: 0)
      HStack(spacing: AIMTheme.rowSpacing) {
        // At the left end: it is on Home and Accounts only, so the others keep their places.
        RefreshSplitButton(model: model, store: model.manualRefresh, disabled: model.isBusy || !model.hasLoaded)
        AIMAddAccountButton(page: page, disabled: model.isBusy || !model.hasLoaded) {
          Task { await model.beginAddAccount() }
        }
        AIMIconMenu(icon: .ellipsis, label: "More") {
          Button("Refresh All Usage") { Task { await model.refreshEverything() } }
            .disabled(model.isBusy)
          Button("Add Account") { Task { await model.beginAddAccount() } }
            .disabled(model.isBusy || !model.hasLoaded)
          Button("Advanced Import…") { Task { await model.beginAdvancedImport() } }
            .disabled(model.isBusy || !model.hasLoaded)
          Divider()
          Button("Settings") { show(.settings) }
        }
      }
      .uiLint(.actions)
      AIMSearchField(
        text: $searchQuery, focus: $searchFocused, prompt: AppSearch.prompt(for: page),
        label: AppSearch.label(for: page),
        onMove: AppSearch.dropdownPages.contains(page) ? { moveDropdownHighlight($0) } : nil,
        onSubmit: submitSearch)
    }
    .frame(height: AIMTheme.topBarHeight)
  }

  // MARK: Search drop-down (Overview, Maintenance)

  /// The drop-down shows while the field has focus (or the pointer is on the panel, since a click on a
  /// row first takes focus from the field) and the search has text.
  private var showsDropdown: Bool {
    AppSearch.dropdownPages.contains(page) && !AppSearch.isBlank(searchQuery)
      && (searchFocused || dropdownHovered || AppSearch.keepsDropdownOpen)
  }

  private var searchList: AppSearchList {
    AppSearchList(
      accounts: AppSearch.accounts(matching: searchQuery, in: model),
      settings: SettingsSearch.search(searchQuery))
  }

  private func moveDropdownHighlight(_ step: Int) {
    let count = searchList.rows.count
    guard count > 0 else { return }
    dropdownHighlight = min(max(dropdownHighlight + step, 0), count - 1)
  }

  private func chooseSearchRow(_ row: AppSearchRow) {
    searchFocused = false
    dropdownHovered = false
    switch row {
    case .account(let id):
      if let account = searchList.account(id) { AppSearch.open(account, in: model) }
    case .setting: show(.settings)
    case .showAll: show(.accounts)
    }
  }

  /// Return opens the highlighted drop-down row. On Accounts it shows the details of the
  /// selected account when it matches, else of the first match.
  private func submitSearch() {
    if showsDropdown {
      let rows = searchList.rows
      if rows.indices.contains(dropdownHighlight) { chooseSearchRow(rows[dropdownHighlight]) }
    } else if page == .accounts {
      let matches = AppSearch.accounts(matching: searchQuery, in: model)
      if !AppSearch.isBlank(searchQuery),
        let match = matches.first(where: { $0.id == model.selectedAccountID }) ?? matches.first {
        model.selectedAccountID = match.id
        model.inspectedAccountID = match.id
      }
    }
  }

  @ViewBuilder private var searchDropdown: some View {
    ZStack {
      if showsDropdown {
        AppSearchDropdown(
          list: searchList, highlight: dropdownHighlight,
          hover: { dropdownHighlight = $0 }, choose: chooseSearchRow
        )
        .onHover { dropdownHovered = $0 }
        .padding(.trailing, AIMTheme.pageMargin)
        .padding(.top, AppSearch.fieldBottom + AppSearch.dropdownGap)
        .transition(
          reduceMotion
            ? .opacity
            : .opacity.combined(with: .offset(y: -4)).combined(with: .scale(scale: 0.98, anchor: .top)))
      }
    }
    .animation(
      AIMMotion.isLive ? (showsDropdown ? AIMSearchMotion.panelIn : AIMSearchMotion.panelOut) : nil,
      value: showsDropdown)
  }

  private func applyAppearance(to window: NSWindow) {
    guard appearanceMode != "system" else {
      if window.appearance != nil { window.appearance = nil }
      return
    }
    let name: NSAppearance.Name = dark ? .darkAqua : .aqua
    if window.appearance?.name != name { window.appearance = NSAppearance(named: name) }
  }
}

/// The top row's Add button: a square `plus` on every page, widened into "+ Add Account" on Accounts
/// so a new user can tell what it does. Each page draws its own top row, so the button follows the
/// page the window shows next (`didShowPage`) one run-loop turn later, once that page is on screen
/// and the change can animate. Reduce Motion swaps it at once. A cached page whose root is rebuilt
/// for a new `page` (a prewarmed Accounts page on its first visit) also follows `page`, in case that
/// page missed the notice.
struct AIMAddAccountButton: View {
  let page: AIManagerPage
  let disabled: Bool
  let action: () -> Void
  @State private var wide: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let title = "Add Account"
  static let motion = Animation.spring(duration: 0.32, bounce: 0.12)

  init(page: AIManagerPage, disabled: Bool, action: @escaping () -> Void) {
    self.page = page
    self.disabled = disabled
    self.action = action
    _wide = State(initialValue: page == .accounts)
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 0) {
        AIMIcon(name: .plus)
        Text(Self.title)
          .fixedSize()
          .padding(.leading, 5)
          .frame(width: wide ? nil : 0, alignment: .leading)
          .opacity(wide ? 1 : 0)
          .clipped()
      }
    }
    .buttonStyle(AIMPushButtonStyle(square: !wide))
    .fixedSize()
    .disabled(disabled)
    .help(Self.title)
    .accessibilityLabel(Self.title)
    .onReceive(AIManagerNavigation.didShowPage.pages) { shown in
      DispatchQueue.main.async {
        withAnimation(reduceMotion ? nil : Self.motion) { wide = shown == .accounts }
      }
    }
    .onChange(of: page) { _, shown in
      withAnimation(reduceMotion ? nil : Self.motion) { wide = shown == .accounts }
    }
  }
}

extension EnvironmentValues {
  @Entry var preparingPage = false
}

/// Detached hosts keep their SwiftUI state without participating in layout, input, or accessibility.
struct AIMVisitedPageHost: NSViewRepresentable {
  let page: AIManagerPage
  let query: String
  let maintenance: MaintenanceSection
  let busy: Bool
  let loaded: Bool
  let error: String?
  let importing: Bool
  let searchFocused: Bool
  let content: (AIManagerPage) -> AnyView

  struct Inputs: Equatable {
    let query: String
    let maintenance: MaintenanceSection
    let busy: Bool
    let loaded: Bool
    let error: String?
    let importing: Bool
    let searchFocused: Bool
    // The cached root copies the hosted environment values, including temporary disabled states.
    let enabled: Bool
    let scheme: ColorScheme
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let contrast: ColorSchemeContrast
    let scale: CGFloat
    let direction: LayoutDirection
    let lintSuppressed: Bool
  }

  func makeNSView(context: Context) -> Container {
    let container = AIMConstraintNoticeStop.supported ? LocalConstraintContainer() : Container()
    container.identifier = NSUserInterfaceItemIdentifier("visited-page-host")
    return container
  }

  func updateNSView(_ container: Container, context: Context) {
    let environment = context.environment
    let inputs = Inputs(
      query: query, maintenance: maintenance, busy: busy, loaded: loaded, error: error,
      importing: importing, searchFocused: searchFocused, enabled: environment.isEnabled,
      scheme: environment.colorScheme,
      reduceMotion: environment.accessibilityReduceMotion,
      reduceTransparency: environment.accessibilityReduceTransparency,
      contrast: environment.colorSchemeContrast, scale: environment.displayScale,
      direction: environment.layoutDirection, lintSuppressed: environment.uiLintSuppressed)
    // The whole window environment is safe here: a page's root is built only when `inputs` change,
    // and the memory check (rebuilds included) shows no tracker growth. It also hides the window-less
    // values a cached page sees while detached, which ran every view of the page again on each switch.
    let base = AIMEnvironmentBox(environment)
    // No `.allowsHitTesting(active)`: a prewarmed page sits in the window only inside one synchronous
    // warmPage() call, so no event can reach it. Turning hit testing off there kept SwiftUI from building
    // the rows' native views and responders, and the first visit built them all, about 40 ms on Accounts.
    container.show(page, inputs: inputs) { requested, active in
      AnyView(content(requested).environment(\.preparingPage, !active)
        .environment(\.self, environment).environment(\.aimHostedBase, base)
        .ignoresSafeArea()
        .disabled(!active).accessibilityHidden(!active))
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions()
  }

  private final class LocalConstraintContainer: Container {
    private lazy var noticeStop = AIMConstraintNoticeStop(self)

    @objc(_informContainerThatSubviewsNeedUpdateConstraints)
    func informContainerThatSubviewsNeedUpdateConstraints() { noticeStop.run(for: Container.self) }
  }

  class Container: NSView {
    private var hosts: [AIManagerPage: AIMHostingView] = [:]
    private var inputs: [AIManagerPage: Inputs] = [:]
    private(set) var current: AIManagerPage?
    private var makePage: ((AIManagerPage, Bool) -> AnyView)?
    private var prewarmed: Set<AIManagerPage> = []
    private var latestInputs: Inputs?
    private var warming = false

    /// The search drop-down is SwiftUI content over this view; a click on it must reach the window's own hosting view.
    override func hitTest(_ point: NSPoint) -> NSView? {
      if AppSearch.isOverDropdown(windowPoint: superview?.convert(point, to: nil) ?? .zero, in: window) { return nil }
      return super.hitTest(point)
    }

    func show(_ page: AIManagerPage, inputs next: Inputs, root: @escaping (AIManagerPage, Bool) -> AnyView) {
      makePage = root
      latestInputs = next
      if !warming { needsLayout = true }
      let host: AIMHostingView
      if let existing = hosts[page] {
        host = existing
        let wasPrewarmed = prewarmed.remove(page) != nil
        if inputs[page] != next || wasPrewarmed { host.rootView = root(page, true) }
      } else {
        host = AIMHostingView(rootView: root(page, true))
        host.sizingOptions = []
        // Cached pages fill the container; attachment must not invalidate their safe area.
        host.safeAreaRegions = []
        host.focusRingType = .none
        host.autoresizingMask = [.width, .height]
        hosts[page] = host
      }
      inputs[page] = next
      guard current != page else { return }
      if let previous = current.flatMap({ hosts[$0] }) {
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: previous) {
          window?.makeFirstResponder(nil)
        }
        previous.removeFromSuperview()
      }
      current = page
      if host.frame != bounds { host.frame = bounds }
      addSubview(host)
    }

    override func layout() {
      super.layout()
      if let current, let host = hosts[current], host.frame != bounds { host.frame = bounds }
      if !warming, bounds.width > 0, bounds.height > 0 {
        warming = true
        scheduleWarmPage()
      }
    }

    private func scheduleWarmPage() {
      // Start after the first frame; warm one detached page per idle run-loop turn.
      RunLoop.main.perform(inModes: [.default]) { [weak self] in
        MainActor.assumeIsolated { self?.warmPage() }
      }
    }

    private func warmPage() {
      guard let makePage, let latestInputs,
        let page = AIManagerPage.allCases.first(where: { hosts[$0] == nil }) else { return }
      let host = AIMHostingView(rootView: makePage(page, false))
      host.sizingOptions = []
      host.safeAreaRegions = []
      host.focusRingType = .none
      host.autoresizingMask = [.width, .height]
      host.frame = bounds
      hosts[page] = host
      prewarmed.insert(page)
      inputs[page] = latestInputs
      // Hosting views realize their native controls only after joining a window.
      host.setAccessibilityHidden(true)
      host.frame.origin.x = bounds.maxX
      addSubview(host)
      host.layoutSubtreeIfNeeded()
      if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: bitmap)
      }
      host.removeFromSuperview()
      host.setAccessibilityHidden(false)
      host.frame = bounds
      scheduleWarmPage()
    }
  }
}

/// A standard button. `primary` is the prominent (accent) style and `danger` a destructive one.
enum ButtonTone { case normal, primary, danger }
struct AIMButton: View {
  let title: String
  var icon: AIMIcon.Name?
  var tone: ButtonTone = .normal
  var disabled = false
  var active = false
  let action: () -> Void

  var body: some View {
    Button(role: tone == .danger ? .destructive : nil, action: action) {
      if let icon {
        Label(title, systemImage: icon.symbol)
      } else {
        Text(title)
      }
    }
    .modifier(AIMButtonStyle(prominent: tone == .primary, danger: tone == .danger))
    .disabled(disabled)
    .help(title)
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}

/// The accent-filled prominent style for a primary action, else the bordered style.
struct AIMButtonStyle: ViewModifier {
  let prominent: Bool
  var danger = false
  func body(content: Content) -> some View {
    content.buttonStyle(AIMPushButtonStyle(prominent: prominent, danger: danger))
  }
}

/// An icon-only borderless button with an accessible name and a tooltip.
struct AIMIconButton: View {
  let icon: AIMIcon.Name
  let label: String
  var tone: ButtonTone = .normal
  var disabled = false
  var active = false
  let action: () -> Void
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    Button(role: tone == .danger ? .destructive : nil, action: action) {
      AIMIcon(name: icon).aimText(.body)
    }
    .buttonStyle(AIMIconButtonStyle())
    .foregroundStyle(tone == .danger ? AIMTheme.red : (active ? AIMTheme.blue : Color.secondary))
    .background {
      if icon == .copy { AIMCopyCursor(enabled: isEnabled && !disabled).allowsHitTesting(false) }
    }
    .disabled(disabled)
    .help(label)
    .accessibilityLabel(label)
  }
}

/// The Default badge for the default account, else "Switch" (the prominent button).
struct DefaultAccountButton: View {
  let isDefault: Bool
  var disabled = false
  /// False where another button on the screen is the primary action.
  var prominent = true
  let action: () -> Void

  var body: some View {
    if isDefault {
      Button("Default") {}
        .buttonStyle(AIMPushButtonStyle(width: AIMTheme.rowButtonWidth))
        .disabled(true)
        .accessibilityLabel(AccountActionCopy.usingDefault)
        .accessibilityHint("This account is already the default.")
    } else {
      Button(action: action) { Text(AccountActionCopy.use) }
        .modifier(AIMButtonStyle(prominent: prominent))
        .disabled(disabled)
    }
  }
}

enum AccountActionCopy {
  static let use = "Switch"
  static let usingDefault = "Using as default"
  static func open(_ providerID: ProviderID) -> String {
    "Open \(providerID == .codex ? "Codex" : providerID.displayName)"
  }
  static func useAndOpen(_ providerID: ProviderID) -> String {
    "Switch & Open \(providerID == .codex ? "Codex" : providerID.displayName)"
  }
  static let check = "Check account files"
  static let copyAuthPath = "Copy sign-in file path"
  static let delete = "Delete account"
}

struct WarningCopyButton: View {
  let label: String
  var showsTitle = false
  let action: () -> Void
  @State private var copied = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    AIMSmallButton(grow: 4) {
      action()
      withAnimation(reduceMotion ? nil : .easeOut(duration: AIMMotion.state)) { copied = true }
      Task {
        try? await Task.sleep(for: .milliseconds(900))
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: AIMMotion.state)) { copied = false }
      }
    } label: {
      HStack(spacing: 5) {
        // The check is smaller than the copy icon; the hidden one keeps the button's size.
        AIMIcon(name: .copy).hidden()
          .overlay { AIMSwapIcon(symbol: (copied ? AIMIcon.Name.check : .copy).symbol) }
        if showsTitle {
          Text(copied ? "Copied" : "Copy warnings")
        }
      }
      .aimFont(.body)
      .foregroundStyle(copied ? AIMTheme.green : AIMTheme.amber)
    }
    .buttonStyle(.borderless)
    .help(label)
    .accessibilityLabel(label)
  }
}

/// A notice row: an icon and a message in Body. Put it in a form Section or an `AIMPanel`.
struct Notice: View {
  let text: String, tone: Color
  var icon: AIMIcon.Name = .info
  var copy: (() -> Void)? = nil
  var body: some View {
    HStack(alignment: .top, spacing: AIMTheme.rowSpacing) {
      AIMIcon(name: icon).aimFont(.body).foregroundStyle(tone)
      Text(text).aimText(.body).textSelection(.enabled)
      Spacer()
      if let copy {
        WarningCopyButton(label: "Copy warning", action: copy)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}
struct ErrorBar: View {
  let message: String
  let copy: () -> Void
  let dismiss: () -> Void
  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      AIMIcon(name: .warning).aimFont(.body).foregroundStyle(AIMTheme.red)
      Text(message).aimText(.body).lineLimit(2).textSelection(.enabled)
        .help(message)
      Spacer()
      WarningCopyButton(label: "Copy error", action: copy)
      AIMButton(title: "Dismiss", action: dismiss)
    }.aimRow()
  }
}
