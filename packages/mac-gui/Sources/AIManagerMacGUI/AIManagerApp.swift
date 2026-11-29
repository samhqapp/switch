import AppKit
import AIManagerCore
import Combine

@MainActor
private final class AIManagerAppDelegate: NSObject, NSApplicationDelegate {
    private let model = AccountViewModel(paths: .environment())
    private var windowController: AIManagerWindowController<AccountWindow>?
    private var statusItemController: AIManagerStatusItemController?
    private var menuController: AIManagerMenuController?
    private var instanceActivationObserver: NSObjectProtocol?
    private var appearanceObserver: NSObjectProtocol?
    private var modelObservers = Set<AnyCancellable>()
    private var reminderTimer: Timer?
    private var quotaNotifier: QuotaNotifier?
    private var autoSwitch: AutoSwitchController?
    /// Set by a background launch (`open -g`): the main window waits for the first activation.
    private var presentsWindowOnActivation = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        EventLog.standard.recordStart(event: "app_start", version: UpdateChecker.installedVersion)
        CrashReports.start()
        Permissions.start()
        AIMNativeFocusPolicy.install()
        NSApp.disableRelaunchOnLogin()
        AIManagerBrand.installApplicationIcon()
        let notifier = QuotaNotifier(model: model) { [weak self] in
            self?.presentWindow()
            NSApp.activate(ignoringOtherApps: true)
        }
        quotaNotifier = notifier
        autoSwitch = AutoSwitchController(model: model) { notifier.inputs() }
        model.messagePoster = ActionMessage.post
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
            snapshot: menuBarSnapshot(
                status: model.status,
                usageSnapshots: model.usageSnapshots,
                dailyUsage: model.retainedDailyUsage,
                apiPrice: model.apiPrice),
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
                openSettings: { [weak self] in self?.menuController?.showSettings(nil) },
                quit: { NSApp.terminate(nil) },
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
        appearanceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self, weak statusItemController] _ in
            Task { @MainActor [weak self, weak statusItemController] in
                guard let self else { return }
                self.applyAppearance()
                statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: self.model.status,
                    usageSnapshots: self.model.usageSnapshots,
                    dailyUsage: self.model.retainedDailyUsage,
                    apiPrice: self.model.apiPrice))
            }
        }
        model.$status
            .sink { [weak self, weak statusItemController] status in
                guard let self else { return }
                statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: status,
                    usageSnapshots: self.model.usageSnapshots,
                    dailyUsage: self.model.retainedDailyUsage,
                    apiPrice: self.model.apiPrice))
            }
            .store(in: &modelObservers)
        model.$usageSnapshots
            .sink { [weak self, weak statusItemController] usageSnapshots in
                guard let self else { return }
                statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: self.model.status,
                    usageSnapshots: usageSnapshots,
                    dailyUsage: self.model.retainedDailyUsage,
                    apiPrice: self.model.apiPrice))
            }
            .store(in: &modelObservers)
        model.$retainedDailyUsage
            .sink { [weak self, weak statusItemController] dailyUsage in
                guard let self else { return }
                statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: self.model.status,
                    usageSnapshots: self.model.usageSnapshots,
                    dailyUsage: dailyUsage,
                    apiPrice: self.model.apiPrice))
            }
            .store(in: &modelObservers)
        model.$providerUsage
            .sink { [weak self, weak statusItemController] providerUsage in
                guard let self else { return }
                statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: self.model.status,
                    usageSnapshots: self.model.usageSnapshots,
                    dailyUsage: self.model.retainedDailyUsage,
                    apiPrice: self.model.apiPrice,
                    providerUsage: providerUsage))
            }
            .store(in: &modelObservers)
        model.$apiPrice
            .sink { [weak self, weak statusItemController] apiPrice in
                guard let self else { return }
                statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: self.model.status,
                    usageSnapshots: self.model.usageSnapshots,
                    dailyUsage: self.model.retainedDailyUsage,
                    apiPrice: apiPrice))
            }
            .store(in: &modelObservers)
        Timer.publish(
            every: AccountViewModel.usageRefreshInterval,
            on: .main,
            in: .common
        )
        .autoconnect()
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.model.refreshAutomaticUsage(onCadence: true)
            }
        }
        .store(in: &modelObservers)
        // Other providers keep their own five-minute cadence.
        Timer.publish(every: ProviderUsagePolicy.interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.model.refreshProviderUsage(onCadence: true)
                }
            }
            .store(in: &modelObservers)
        let menuController = AIManagerMenuController(
            applicationName: AIManagerBrand.bundleDisplayName(),
            addAccount: { [weak self] in self?.addAccountFromMenuBar() },
            advancedImport: { [weak self] in self?.advancedImport() },
            closeWindow: { [weak self] in self?.windowController?.window?.close() },
            minimizeWindow: { [weak self] in self?.windowController?.minimize() },
            presentWindow: { [weak self] in self?.presentWindow() },
            canChangeAccounts: { [weak self] in self?.model.isBusy == false },
            refreshNow: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.model.isBusy { await self.model.refresh() }
                    await self.refreshEnabledUsage()
                }
            }
        )
        self.menuController = menuController
        menuController.install()
        switch AIManagerLaunchContext.mainWindow(isActive: NSApp.isActive) {
        case .now: presentWindow()
        case .onFirstActivation: presentsWindowOnActivation = true
        case .none: break
        }
        Task { await model.load() }
        UpdateChecker.shared.start()
    }

    /// The main window and its pages exist only while it is shown: closing it, or hiding it to the
    /// menu bar, releases them. A login launch builds no window until one is asked for.
    private func presentWindow() {
        presentsWindowOnActivation = false
        NSApp.setActivationPolicy(.regular)
        if let windowController {
            windowController.present()
            return
        }
        let controller = AIManagerWindowController(
            title: AIManagerBrand.bundleDisplayName(),
            rootView: AccountWindow(model: model)
        )
        controller.onHide = { [weak self, weak controller] in
            // Release after AppKit finishes closing or hiding, unless the window was shown again.
            DispatchQueue.main.async {
                guard let self, let controller, self.windowController === controller,
                      controller.window?.isVisible != true else { return }
                self.windowController = nil
            }
        }
        windowController = controller
        controller.present()
        // Build the view graph now, so a page request posted right after this call reaches the window.
        controller.window?.contentView?.layoutSubtreeIfNeeded()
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
        windowController?.savePlacement()
        if let instanceActivationObserver {
            DistributedNotificationCenter.default().removeObserver(instanceActivationObserver)
        }
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
    }

    /// The popover's refresh: usage for every account that shows in the menu bar.
    private func refreshEnabledUsage() async {
        let accounts = model.status?.accounts.filter {
            MenuBarUsagePreferences.showsUsage(for: $0.id)
        } ?? []
        for account in accounts where account.identity.providerID == .codex {
            await model.refreshUsage(accountID: account.id)
        }
        await model.refreshProviderUsage(accountIDs: accounts.filter {
            $0.identity.providerID != .codex
                && ProviderCatalog.spec($0.identity.providerID) != nil
        }.map(\.id))
    }

    /// The popover row menu's refresh: one account.
    private func refreshUsage(of accountID: UUID) async {
        guard let account = model.status?.accounts.first(where: { $0.id == accountID }) else { return }
        if account.identity.providerID == .codex {
            await model.refreshUsage(accountID: accountID)
        } else if ProviderCatalog.spec(account.identity.providerID) != nil {
            await model.refreshProviderUsage(accountIDs: [accountID])
        }
    }

    private func advancedImport() {
        guard !model.isBusy else { return }
        Task { await model.beginAdvancedImport() }
    }

    private func addAccountFromMenuBar() {
        guard !model.isBusy else { return }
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

    private func menuBarSnapshot(
        status: ManagerStatus?,
        usageSnapshots: [UUID: CodexAccountUsageSnapshot],
        dailyUsage: [UUID: [CodexDailyUsageSnapshot]],
        apiPrice: CodexAPIPrice?,
        providerUsage: [UUID: ProviderUsageState]? = nil
    ) -> MenuBarSnapshot {
        guard let status else { return .empty }
        let providerUsage = providerUsage ?? model.providerUsage
        let result = MenuBarSnapshot(
            accounts: status.accounts.map { account in
                MenuBarAccountBuilder.account(account, status: status, providerUsage: providerUsage,
                    usageSnapshots: usageSnapshots, dailyUsage: dailyUsage, apiPrice: apiPrice)
            },
            lastRefreshedAt: (usageSnapshots.values.map(\.fetchedAt)
                + providerUsage.values.compactMap { $0.usage?.fetchedAt }).max(),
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
        guard let next = MenuBarReminder.nextChange(accounts) else { return }
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.statusItemController?.update(snapshot: self.menuBarSnapshot(
                    status: self.model.status,
                    usageSnapshots: self.model.usageSnapshots,
                    dailyUsage: self.model.retainedDailyUsage,
                    apiPrice: self.model.apiPrice))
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
        application.setActivationPolicy(background ? .accessory : .regular)
        application.delegate = delegate
        withExtendedLifetime((delegate, instanceLock)) {
            application.run()
        }
    }
}
