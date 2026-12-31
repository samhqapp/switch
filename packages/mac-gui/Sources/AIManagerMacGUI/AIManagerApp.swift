import AppKit
import AIManagerCore
import Combine

/// Advance missed deadlines together after sleep, leaving each cadence anchored to launch.
struct UsageRefreshSchedule {
    private let start: Date
    private var lastTick: Date
    private let intervals: [UsageRefreshSource: TimeInterval] = [
        .codex: AccountManager.usageRefreshInterval, .provider: ProviderUsagePolicy.interval
    ]

    init(start: Date) {
        self.start = start
        lastTick = start
    }

    private func next(_ interval: TimeInterval) -> Date {
        let elapsed = lastTick.timeIntervalSince(start)
        return start.addingTimeInterval((floor(elapsed / interval) + 1) * interval)
    }

    var nextFire: Date { intervals.values.map(next).min()! }

    mutating func takeDue(at now: Date) -> Set<UsageRefreshSource> {
        let due = Set(intervals.compactMap { next($0.value) <= now ? $0.key : nil })
        lastTick = max(lastTick, now)
        return due
    }
}

@MainActor
final class AIManagerAppDelegate: NSObject, NSApplicationDelegate {
    private lazy var model = AccountViewModel(paths: .environment())
    private var windowController: AIManagerWindowController<AccountWindow>?
    private var statusItemController: AIManagerStatusItemController?
    private var menuController: AIManagerMenuController?
    private var instanceActivationObserver: NSObjectProtocol?
    private var activityTask: Task<Void, Never>?
    private var restoreHistory = false
    private var pressure: DispatchSourceMemoryPressure?
    private var modelObservers = Set<AnyCancellable>()
    private var reminderTimer: Timer?
    private var usageTimer: Timer?
    private var quotaNotifier: QuotaNotifier?
    private var autoSwitch: AutoSwitchController?
    /// Set by a background launch (`open -g`): the main window waits for the first activation.
    private var presentsWindowOnActivation = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        EventLog.standard.recordStart(event: "app_start", version: SwitchAbout.installedVersion)
        CrashReports.start()
        AppQuit.shared.installQuitEventHandler()
        Permissions.start()
        AIMNativeFocusPolicy.install()
        NSApp.disableRelaunchOnLogin()
        let notifier = QuotaNotifier(model: model) { [weak self] in
            self?.presentWindow()
            NSApp.activate(ignoringOtherApps: true)
        }
        quotaNotifier = notifier
        autoSwitch = AutoSwitchController(model: model) { notifier.inputs() }
        model.messagePoster = ActionMessage.post
        model.problemPoster = ActionMessage.postProblem
        model.presentDroidConfirm = AIMAppSheetPresenter.confirmDroid
        model.usageSurfacesVisible = { [weak self] in
            let window = self?.windowController?.window
            return (window?.isVisible == true && window?.isMiniaturized == false)
                || self?.statusItemController?.isPopoverShown == true
        }
        instanceActivationObserver = DistributedNotificationCenter.default().addObserver(
            forName: AIManagerSingleInstance.activationNotification(
                bundleIdentifier: AIManagerSingleInstance.bundleIdentifier()),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.presentWindow()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        let statusItemController = AIManagerStatusItemController(
            snapshot: menuBarSnapshot(),
            actions: MenuBarPopoverActions(
                openMainWindow: { [weak self] in
                    self?.presentWindow()
                    NSApp.activate(ignoringOtherApps: true)
                },
                switchAccount: { [weak self] accountID in
                    guard let self else { throw MenuBarActionError.appUnavailable }
                    try await self.switchAccountFromMenuBar(accountID)
                },
                refreshUsage: { [weak self] in await self?.refreshEnabledUsage() },
                refreshUsageOnOpen: { [weak self] in await self?.refreshEnabledUsage(automatic: true) },
                openSettings: { [weak self] in self?.menuController?.showSettings(nil) },
                quit: { AppQuit.shared.terminate(nil) },
                openTool: { [weak self] accountID in await self?.model.openAccount(accountID) },
                refreshAccount: { [weak self] accountID in await self?.refreshUsage(of: accountID) },
                signInAccount: { [weak self] accountID in await self?.model.beginSignIn(for: accountID) },
                allowAccessAccount: { [weak self] accountID in await self?.model.allowDroidUsageAccess(accountID: accountID) }
            ))
        self.statusItemController = statusItemController
        GlobalShortcut.shared.onTrigger = { [weak statusItemController] in
            statusItemController?.togglePopoverFromShortcut()
        }
        GlobalShortcut.shared.apply(GlobalShortcutPreferences.load())
        applyAppearance()
        DefaultsChanges.publisher(for: [AppearanceOverride.key])
            .sink { [weak self] in self?.applyAppearance() }
            .store(in: &modelObservers)
        MenuBarChanges.publisher(status: model.$status, providers: model.$providerUsage, price: model.$apiPrice)
            .sink { [weak self] in self?.updateMenuBar() }
            .store(in: &modelObservers)
        Publishers.CombineLatest3(
            model.$providerUsage.map { $0.values.contains(where: \.isRefreshing) },
            model.$usageRefreshAccountID.map { $0 != nil },
            model.$isRefreshingDroidConversations)
            .map { $0 || $1 || $2 }
            .removeDuplicates()
            .sink { [weak self] in self?.statusItemController?.setBusy($0) }
            .store(in: &modelObservers)
        scheduleUsage(UsageRefreshSchedule(start: Date()))
        let menuController = AIManagerMenuController(
            applicationName: AIManagerBrand.bundleDisplayName(),
            checkForUpdates: { Updates.checkForUpdates() },
            addAccount: { [weak self] in self?.addAccountFromMenuBar() },
            advancedImport: { [weak self] in self?.advancedImport() },
            closeWindow: { [weak self] in self?.windowController?.window?.close() },
            minimizeWindow: { [weak self] in self?.windowController?.minimize() },
            presentWindow: { [weak self] in self?.presentWindow() },
            canChangeAccounts: { [weak self] in self?.model.isBusy == false },
            refreshNow: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.model.isBusy {
                        await self.refreshEnabledUsage()
                    } else {
                        await self.model.refresh(additionalUsageAccountIDs: self.menuUsageAccountIDs())
                    }
                }
            }
        )
        self.menuController = menuController
        menuController.install()
        model.isMainWindowOpen = false
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.model.isMainWindowOpen, let pending = self.model.windowRelease {
                    pending.cancel()
                    self.model.releaseWindowState()
                } else {
                    DispatchQueue.global(qos: .utility).async { malloc_zone_pressure_relief(nil, 0) }
                }
            }
        }
        pressure.activate()
        self.pressure = pressure
        switch AIManagerLaunchContext.mainWindow(isActive: NSApp.isActive) {
        case .now: presentWindow()
        case .onFirstActivation: presentsWindowOnActivation = true
        case .none: break
        }
        startActivity(load: model.load, watch: { [model] in await model.watchTokenUsage() })
        installAgentSkill()
        Updates.start()
    }

    /// The skill names this app's own command line tool. `historyHelper` is nil for test and preview homes.
    private func installAgentSkill() {
        guard let cli = model.historyHelper else { return }
        Task.detached(priority: .utility) {
            try? AgentSkill.install(cli: cli, home: FileManager.default.homeDirectoryForCurrentUser)
        }
    }

    func startActivity(load: @escaping @MainActor () async -> Void, watch: @escaping @MainActor () async -> Void) {
        guard activityTask == nil else { return }
        activityTask = Task {
            await load()
            guard !Task.isCancelled else { return }
            await watch()
        }
    }

    /// The main window and its pages exist only while it is shown: closing it, or hiding it to the
    /// menu bar, releases them. A login launch builds no window until one is asked for.
    private func presentWindow() {
        presentsWindowOnActivation = false
        resumeWindow()
        if let windowController {
            windowController.present()
            return
        }
        let controller = AIManagerWindowController(
            title: AIManagerBrand.bundleDisplayName(),
            rootView: AccountWindow(model: model)
        )
        controller.onMiniaturize = { [weak self] minimized in
            if minimized { self?.suspendWindow() }
            else if !NSApp.isHidden { self?.resumeWindow() }
        }
        controller.onHide = { [weak self, weak controller] in
            // Release after AppKit finishes closing or hiding, unless the window was shown again.
            DispatchQueue.main.async {
                guard let self, let controller, self.windowController === controller,
                      controller.window?.isVisible != true else { return }
                self.windowController = nil
                self.restoreHistory = false
                OverviewCache.last = nil
                self.model.mainWindowClosed()
            }
        }
        windowController = controller
        controller.present()
        // Build the view graph now, so a page request posted right after this call reaches the window.
        controller.window?.contentView?.layoutSubtreeIfNeeded()
    }

    private func suspendWindow() {
        guard windowController != nil, model.isMainWindowOpen else { return }
        restoreHistory = model.usageHistory != nil || model.isUsageHistoryLoading
        OverviewCache.last = nil
        model.mainWindowClosed()
    }

    private func resumeWindow() {
        model.mainWindowOpened()
        if restoreHistory {
            restoreHistory = false
            Task { await model.loadUsageHistory() }
        }
    }

    func applicationDidHide(_ notification: Notification) { suspendWindow() }

    func applicationDidUnhide(_ notification: Notification) {
        if windowController?.window?.isMiniaturized == false { resumeWindow() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if presentsWindowOnActivation { presentWindow() }
        Task { await model.reloadAfterActivation() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { presentWindow() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        pressure?.cancel()
        usageTimer?.invalidate()
        activityTask?.cancel()
        windowController?.savePlacement()
        if let instanceActivationObserver {
            DistributedNotificationCenter.default().removeObserver(instanceActivationObserver)
        }
    }

    private func scheduleUsage(_ schedule: UsageRefreshSchedule) {
        let timer = Timer(fire: schedule.nextFire, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                var schedule = schedule
                let due = schedule.takeDue(at: Date())
                self.scheduleUsage(schedule)
                Task { await self.model.refreshAutomaticUsage(onCadence: true, sources: due) }
            }
        }
        // Lets macOS batch the wake with other timers; the 3 and 5 minute paces do not need the second.
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        usageTimer = timer
    }

    /// Refresh the accounts that have usage enabled in the popover.
    private func refreshEnabledUsage(automatic: Bool = false) async {
        await model.refreshAnyUsage(accountIDs: menuUsageAccountIDs(), automatic: automatic)
    }

    private func menuUsageAccountIDs() -> [UUID] {
        model.status?.accounts.filter {
            MenuBarUsagePreferences.showsUsage(for: $0.id) && $0.identity.providerID.supportsMenuUsageRefresh
        }.map(\.id) ?? []
    }

    /// The popover row menu's refresh: one account.
    private func refreshUsage(of accountID: UUID) async {
        guard model.status?.accounts.first(where: { $0.id == accountID })?.identity.providerID
            .supportsMenuUsageRefresh == true else { return }
        await model.refreshAnyUsage(accountID: accountID)
    }

    // Both sheets hang on the main window, so a closed window opens first.
    private func advancedImport() {
        guard !model.isBusy else { return }
        presentWindow()
        Task { await model.beginAdvancedImport() }
    }

    private func addAccountFromMenuBar() {
        guard !model.isBusy else { return }
        presentWindow()
        Task { await model.beginAddAccount() }
    }

    private func applyAppearance() {
        let mode = AppearanceOverride.mode
        let appearance: NSAppearance?
        let usesDarkIcon: Bool?
        switch mode {
        case "light":
            appearance = NSAppearance(named: .aqua)
            usesDarkIcon = false
        case "dark":
            appearance = NSAppearance(named: .darkAqua)
            usesDarkIcon = true
        default:
            appearance = nil
            usesDarkIcon = nil
        }
        NSApp.appearance = appearance
        statusItemController?.updateAppearance(appearance)
        AIManagerBrand.installApplicationIcon(dark: usesDarkIcon)
    }

    private func switchAccountFromMenuBar(_ accountID: UUID) async throws {
        guard let account = model.status?.accounts.first(where: {
            $0.id == accountID && MenuBarAccountBuilder.canSwitch($0)
        }) else {
            throw MenuBarActionError.accountUnavailable
        }
        if model.status?.defaultAccountID(for: account.identity.providerID) == accountID { return }
        await model.switchDefault(to: accountID)
        guard model.status?.defaultAccountID(for: account.identity.providerID) == accountID else {
            throw MenuBarActionError.switchFailed(model.errorMessage)
        }
    }

    private func updateMenuBar() {
        statusItemController?.update(snapshot: menuBarSnapshot())
    }

    private func menuBarSnapshot() -> MenuBarSnapshot {
        guard let status = model.status else { return .empty }
        let providerUsage = model.providerUsage
        let result = MenuBarSnapshot(
            accounts: status.accounts.map { account in
                MenuBarAccountBuilder.account(account, status: status, usageState: providerUsage[account.id],
                    apiPrice: model.apiPrice)
            },
            lastRefreshedAt: providerUsage.values.compactMap { $0.codexSnapshot?.fetchedAt ?? $0.usage?.fetchedAt }.max(),
            serviceOrder: MenuBarServicePreferences.order(),
            hiddenServices: MenuBarServicePreferences.hiddenServices(),
            hiddenAccounts: MenuBarServicePreferences.hiddenAccounts(),
            onePerService: MenuBarServicePreferences.showsOnePerService())
        scheduleReminderRefresh(result.accounts)
        return result
    }

    /// The reminder's "52h" and its start depend on the clock, not only on new usage: rebuild the snapshot
    /// when the next one changes. Every rebuild comes back here and sets the next timer.
    private func scheduleReminderRefresh(_ accounts: [MenuBarAccountSnapshot]) {
        reminderTimer?.invalidate()
        reminderTimer = nil
        // Rolling token totals change at UTC midnight even when no account is due for a refresh.
        let midnight = Date(timeIntervalSince1970: (floor(Date().timeIntervalSince1970 / 86_400) + 1) * 86_400)
        let next = min(MenuBarReminder.nextChange(accounts) ?? midnight, midnight)
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                if Date() >= midnight { await self?.model.loadCachedUsage() }
                self?.updateMenuBar()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        reminderTimer = timer
    }

}

private enum MenuBarActionError: LocalizedError {
    case appUnavailable
    case accountUnavailable
    case switchFailed(String?)

    var errorDescription: String? {
        switch self {
        case .appUnavailable:
            return "Switch is unavailable."
        case .accountUnavailable:
            return "Check this account before switching."
        case .switchFailed(let detail):
            return detail ?? "Switch could not change the account."
        }
    }
}

@main
enum AIManagerApp {
    @MainActor
    static func main() {
        let bundleIdentifier = AIManagerSingleInstance.bundleIdentifier()
        let background = CommandLine.arguments.contains("--background")
        let lock = background
            ? AIManagerInstanceLock(bundleIdentifier: bundleIdentifier)
            : AIManagerSingleInstance.acquireOrActivate(bundleIdentifier: bundleIdentifier)
        guard let instanceLock = lock else { return }
        let application = NSApplication.shared
        let delegate = AIManagerAppDelegate()
        // Task Manager and the Dock discover apps at launch. Launch context controls window visibility.
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        withExtendedLifetime((delegate, instanceLock)) {
            application.run()
        }
    }
}
