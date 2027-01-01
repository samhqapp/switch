import AIManagerCore
import AppKit
import ServiceManagement
import SwiftUI
import SwitchAppModel

struct SettingsPage: View {
  @ObservedObject var model: AccountViewModel
  /// Sparkle's own key behind `SPUUpdater.automaticallyDownloadsUpdates`; its update window does not show it.
  @AppStorage("SUAutomaticallyUpdate") private var autoUpdate = false
  @StateObject private var launchAtLogin = LaunchAtLoginSettings()
  @StateObject private var notificationPermission = QuotaNotificationPermission()
  @AppStorage(ProviderStatusPoller.enabledKey) private var checkProviderStatus = true
  @AppStorage(EmailPrivacy.key) private var hideEmails = false
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false
  @AppStorage(EmailPrivacy.domainsKey) private var showEmailDomains = false
  @AppStorage(AppearanceOverride.key) private var windowAppearance = "system"
  @AppStorage("launchPlace") private var launchPlace = "last"
  @AppStorage(QuotaNotificationSettings.almostOutKey) private var notifyAlmostOut = false
  @AppStorage(QuotaNotificationSettings.paceKey) private var notifyPace = false
  @AppStorage(QuotaNotificationSettings.availableAgainKey) private var notifyAvailable = false
  @AppStorage(QuotaNotificationSettings.signInAgainKey) private var notifySignIn = false
  @AppStorage(AIManagerWindowBehavior.minimizeToTrayKey) private var minimizeToTray = false
  @AppStorage(MenuBarUsagePreferences.defaultKey) private var defaultShowUsage = true
  @AppStorage(MenuBarTokenPeriod.preferenceKey) private var menuTokenPeriod = MenuBarTokenPeriod.sinceReset
  @AppStorage(MenuBarServicePreferences.onePerServiceKey) private var onePerService = false
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showUsageAsUsed = false
  @AppStorage(ResetDisplay.exactKey) private var resetIsExact = false
  @AppStorage(ResetDisplay.hourFormatKey) private var hourFormat = HourFormat.auto
  @AppStorage(Fmt.numberFormatKey) private var numberFormat = "us"
  @AppStorage(PopoverRefreshPreference.key) private var refreshOnOpen = false
  @AppStorage(ICloudStatsPreference.key) private var syncStats = false
  @AppStorage(ICloudStatsPreference.unavailableKey) private var syncStatsFailed = false
  @AppStorage(AutoSwitchPreferences.enabledKey) private var autoSwitch = false
  @AppStorage(AutoSwitchPreferences.thresholdKey) private var autoSwitchThreshold = AutoSwitch.thresholds[0]
  @AppStorage(AutoSwitchPreferences.runningCLIsKey) private var autoSwitchCLIs = AutoSwitchPreferences.RunningCLIs.restart.rawValue
  @AppStorage(AutoSwitchPreferences.resumeMessageKey) private var autoSwitchResume = AutoSwitch.defaultResumeMessage
  @AppStorage(SettingsCategory.key) private var categoryRaw = ""
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(UsageReminder.scopeKey) private var reminderScope = UsageReminder.Scope.weeklyAndMonthly.rawValue
  @AppStorage(UsageReminder.weeklyDaysKey) private var reminderWeeklyDays = UsageReminder.defaultWeeklyDays
  @AppStorage(UsageReminder.monthlyDaysKey) private var reminderMonthlyDays = UsageReminder.defaultMonthlyDays
  @AppStorage(UsageReminder.mutedKey) private var reminderMuted = ""
  private static func daysText(_ days: Int) -> String { days == 1 ? "1 day" : "\(days) days" }
  /// "System (12L, 340Cr)" on an English (India) Mac: the same two numbers in the Mac's own style.
  static var systemNumberLabel: String {
    let sample = [1_200_000, 3_400_000_000].map { UsagePresentation.formatTokens($0, locale: .autoupdatingCurrent) }
    return "System (\(sample.joined(separator: ", ")))"
  }
  @FocusState private var resumeFocused: Bool
  @State private var confirmsReset = false
  @State private var resetCount = 0
  /// The toolbar search text. Rows and sections that do not match it are left out.
  var query = ""

  private var runningCLIs: Binding<AutoSwitchPreferences.RunningCLIs> {
    Binding(
      get: { AutoSwitchPreferences.RunningCLIs(rawValue: autoSwitchCLIs) ?? .restart },
      set: { autoSwitchCLIs = $0.rawValue })
  }
  /// The current value at the end of a category's row in the list.
  private func summary(_ category: SettingsCategory) -> String {
    switch category {
    case .general: return launchAtLogin.isOn ? "Opens at login" : "Opened by you"
    case .appearance: return windowAppearance.capitalized
    case .menuBar: return GlobalShortcutPreferences.load()?.display ?? "No shortcut"
    case .accounts:
      if privacyMode { return "Privacy mode" }
      return hideEmails ? "Emails hidden" : showEmailDomains ? "Full address" : "Short address"
    case .autoSwitch: return autoSwitch ? "At \(autoSwitchThreshold)% left" : "Off"
    case .notifications:
      let on = [notifyAlmostOut, notifyPace, notifyAvailable, notifySignIn].filter { $0 }.count
      return on > 0 ? "\(on) on" : "Off"
    case .backup: return "In \(AIManagerPage.maintenance.title)"
    case .data: return "4 folders"
    }
  }

  private func open(_ category: SettingsCategory) {
    if category == .backup { AppSearch.open(.maintenance) } else { categoryRaw = category.rawValue }
  }

  /// Content slides in a little from the side it lives on; the old content only fades.
  private func slide(from x: CGFloat) -> AnyTransition {
    guard !reduceMotion, query.isEmpty else { return .opacity }
    return .asymmetric(insertion: .offset(x: x).combined(with: .opacity), removal: .opacity)
  }

  private var shortcutRow: some View {
    LabeledContent {
      ShortcutRecorder().id(resetCount)
    } label: {
      Text(SettingsCopy.menuShortcut)
      settingDetail(SettingsCopy.menuShortcutHelp)
    }
  }

  var body: some View {
    let filter = SettingsFilter(query)
    let category = SettingsCategory(stored: categoryRaw)
    // Without a search, only the open category's sections show; a search finds rows in every category.
    let shows = { (section: String, owner: SettingsCategory) in
      filter.shows(section: section) && (!filter.showsAll || owner == category)
    }
    let push = slide(from: 16)
    AIMScrollPage {
      Group {
      if filter.showsAll {
        ZStack(alignment: .top) {
          if let category {
            SettingsCategoryHeader(title: category.title) { categoryRaw = "" }
              .transition(push)
          } else {
            SettingsCategoryList(value: { summary($0) }, open: { open($0) })
              .transition(slide(from: -16))
          }
        }
        .background { SettingsScrollReset(place: categoryRaw) }
      }
      if shows("General", .general) {
        AIMSection("General".whenSearching(filter)) {
          if filter.shows("login") { launchAtLoginRow }
          if filter.shows("tray") {
            Toggle(isOn: $minimizeToTray) {
              Text("Minimize to menu bar")
              settingDetail("Hide the window and keep Switch available from its menu-bar icon.")
            }
          }
          if filter.shows("place") {
            LabeledContent {
              AIMPopUp(
                options: ["last", "overview"], selection: $launchPlace,
                accessibilityLabel: "When Switch opens", label: { $0 == "last" ? "Last place" : AIManagerPage.overview.title })
            } label: {
              Text("When Switch opens")
              settingDetail("Choose the page shown when Switch starts.")
            }
          }
          // The search index lists it under General; the open category shows it under Menu bar.
          if !filter.showsAll, filter.shows("shortcut") { shortcutRow }
          if filter.shows("version") {
            LabeledContent {
              Text(SwitchAbout.installedVersion.isEmpty ? "Unknown" : SwitchAbout.installedVersion)
                .aimText(.secondary)
                .uiLint(.align("version-value", .end))
            } label: {
              Text(SettingsCopy.version)
              settingDetail(SettingsCopy.versionHelp)
            }
          }
          if filter.shows("auto-update") {
            Toggle(isOn: $autoUpdate) {
              Text(SettingsCopy.autoUpdate)
              settingDetail(SettingsCopy.autoUpdateHelp)
            }
          }
        }
        .transition(push)
      }
      if shows("Appearance", .appearance) {
        AIMSection("Appearance".whenSearching(filter)) {
          if filter.shows("appearance") {
            LabeledContent {
              AIMSegmentedPicker(
                options: ["system", "light", "dark"], selection: $windowAppearance,
                accessibilityLabel: "Appearance", label: { $0.capitalized })
            } label: {
              Text("Appearance")
              settingDetail("Choose the window and menu bar appearance.")
            }
          }
          if filter.shows("percent") {
            LabeledContent {
              AIMSegmentedPicker(
                options: [false, true], selection: $showUsageAsUsed,
                accessibilityLabel: "Usage percentage", label: { $0 ? "Used" : "Left" })
            } label: {
              Text("Usage percentage")
              settingDetail("Show the share left or the share used in every usage view.")
            }
          }
          if filter.shows("reset-times") {
            LabeledContent {
              AIMSegmentedPicker(
                options: [false, true], selection: $resetIsExact,
                accessibilityLabel: "Reset time format", label: { $0 ? "Exact time" : "Countdown" })
            } label: {
              Text(SettingsCopy.resetTimes)
              settingDetail(SettingsCopy.resetTimesHelp)
            }
          }
          if filter.shows("hours") {
            LabeledContent {
              AIMSegmentedPicker(
                options: HourFormat.allCases, selection: $hourFormat,
                accessibilityLabel: "Hour format", label: \.label)
            } label: {
              Text(SettingsCopy.timeFormat)
              settingDetail(SettingsCopy.timeFormatHelp)
            }
          }
          if filter.shows("numbers") {
            LabeledContent {
              AIMPopUp(
                options: ["us", "system"], selection: $numberFormat,
                accessibilityLabel: SettingsCopy.numberFormat,
                label: { $0 == "system" ? Self.systemNumberLabel : "US English (1.2M, 3.4B)" })
            } label: {
              Text(SettingsCopy.numberFormat)
              settingDetail(SettingsCopy.numberFormatHelp)
            }
          }
        }
        .transition(push)
      }
      if shows("Auto switch", .autoSwitch) {
        AIMSection("Auto switch".whenSearching(filter)) {
          if filter.shows("auto") {
            Toggle(isOn: $autoSwitch) {
              Text(SettingsCopy.autoSwitch)
              settingDetail(SettingsCopy.autoSwitchHelp)
            }
          }
          if filter.shows("auto-threshold") {
            LabeledContent {
              AIMPopUp(
                options: AutoSwitch.thresholds, selection: $autoSwitchThreshold,
                accessibilityLabel: SettingsCopy.autoSwitchThreshold, label: { "\($0)% left" })
            } label: {
              Text(SettingsCopy.autoSwitchThreshold)
              settingDetail(SettingsCopy.autoSwitchThresholdHelp)
            }
            .disabled(!autoSwitch)
          }
          if filter.shows("auto-clis") {
            LabeledContent {
              AIMPopUp(
                options: AutoSwitchPreferences.RunningCLIs.allCases, selection: runningCLIs,
                accessibilityLabel: SettingsCopy.autoSwitchRunningCLIs, label: \.label)
            } label: {
              Text(SettingsCopy.autoSwitchRunningCLIs)
              settingDetail(SettingsCopy.autoSwitchRunningCLIsHelp)
            }
            .disabled(!autoSwitch)
          }
          if filter.shows("auto-resume") {
            LabeledContent {
              TextField(SettingsCopy.autoSwitchResume, text: $autoSwitchResume, prompt: Text("No message"))
                .textFieldStyle(.plain)
                .aimFieldChrome(focused: resumeFocused, width: 320)
                .focused($resumeFocused)
            } label: {
              Text(SettingsCopy.autoSwitchResume)
              settingDetail(SettingsCopy.autoSwitchResumeHelp)
            }
            .disabled(!autoSwitch)
          }
        }
        .transition(push)
      }
      if shows("Accounts", .accounts) {
        AIMSection("Accounts".whenSearching(filter)) {
          if filter.shows("domain") {
            Toggle(isOn: $showEmailDomains) {
              Text("Show full email addresses")
              settingDetail("Show the full address, including the domain ending such as .com or .co.uk.")
            }
            .disabled(privacyMode)
          }
          if filter.shows("hide-email") {
            Toggle(isOn: $hideEmails) {
              Text(SettingsCopy.hideEmails)
              settingDetail(SettingsCopy.hideEmailsHelp)
            }
            .disabled(privacyMode)
          }
          if filter.shows("privacy") {
            Toggle(isOn: $privacyMode) {
              Text(SettingsCopy.privacyMode)
              Text(SettingsCopy.privacyModeHelp).aimText(.help)
            }
          }
          if filter.shows("status") {
            Toggle(isOn: $checkProviderStatus) {
              Text(SettingsCopy.checkProviderStatus)
              settingDetail(SettingsCopy.checkProviderStatusHelp)
            }
          }
          if filter.shows("claude-shell") {
            Toggle(isOn: Binding(
              get: { model.claudeShellIntegrationOn },
              set: { enabled in Task { await model.setClaudeShellIntegration(enabled) } })
            ) {
              Text(SettingsCopy.claudeShell)
              settingDetail(SettingsCopy.claudeShellHelp)
              if let error = model.claudeShellIntegrationError {
                Text(error).aimText(.help, tint: AIMTheme.red)
              }
            }
          }
        }
        .transition(push)
      }
      if shows("Menu bar", .menuBar) {
        AIMSection("Menu bar".whenSearching(filter)) {
          if filter.shows("menu-usage") {
            Toggle(isOn: $defaultShowUsage) {
              Text("Show account usage")
              settingDetail(SettingsCopy.showAccountUsageHelp)
            }
          }
          if filter.shows("menu-one-per-service") {
            Toggle(isOn: $onePerService) {
              Text(SettingsCopy.onePerService)
              settingDetail(SettingsCopy.onePerServiceHelp)
            }
          }
          if filter.shows("menu-tokens") {
            LabeledContent {
              AIMPopUp(
                options: MenuBarTokenPeriod.allCases, selection: $menuTokenPeriod,
                accessibilityLabel: "Menu bar token period", label: \.label)
            } label: {
              Text("Token summary")
              settingDetail("Choose the period shown beside each account’s usage.")
            }
          }
          if filter.shows("menu-refresh") {
            Toggle(isOn: $refreshOnOpen) {
              Text(SettingsCopy.refreshOnOpen)
              settingDetail(SettingsCopy.refreshOnOpenHelp)
            }
          }
        }
        .transition(push)
      }
      if filter.showsAll, category == .menuBar {
        AIMSection { shortcutRow }.transition(push)
      }
      if shows(SettingsCopy.notificationsTitle, .notifications) {
        AIMSection("Notifications".whenSearching(filter)) {
          ForEach(Array(SettingsCopy.notificationRows.enumerated()), id: \.offset) { _, row in
            if filter.shows("notify.\(row.key)") {
              Toggle(isOn: notificationBinding(row.key)) {
                Text(row.title)
                settingDetail(row.help)
              }
            }
          }
          if notificationPermission.isDenied, notifyAlmostOut || notifyPace || notifyAvailable || notifySignIn {
            LabeledContent {
              AIMButton(title: "Open System Settings", action: notificationPermission.openSystemSettings)
            } label: {
              Label("Notifications are turned off for Switch in System Settings.",
                    systemImage: AIMIcon.Name.warning.symbol)
                .foregroundStyle(AIMTheme.amber)
            }
          }
        }
        .transition(push)
      }
      if shows(SettingsCopy.reminderTitle, .notifications) {
        AIMSection(SettingsCopy.reminderTitle) {
          if filter.shows("reminder.scope") {
            LabeledContent {
              AIMSegmentedPicker(
                options: UsageReminder.Scope.allCases.map(\.rawValue), selection: $reminderScope,
                accessibilityLabel: SettingsCopy.reminderScope,
                label: { UsageReminder.Scope(rawValue: $0)?.label ?? $0 })
            } label: {
              Text(SettingsCopy.reminderScope)
              settingDetail(SettingsCopy.reminderScopeHelp)
            }
          }
          if filter.shows("reminder.weekly") {
            LabeledContent {
              AIMStepper(value: $reminderWeeklyDays, range: UsageReminder.weeklyDayRange,
                         accessibilityLabel: SettingsCopy.reminderWeekly, label: Self.daysText)
            } label: {
              Text(SettingsCopy.reminderWeekly)
              settingDetail(SettingsCopy.reminderWeeklyHelp)
            }
          }
          if filter.shows("reminder.monthly") {
            LabeledContent {
              AIMStepper(value: $reminderMonthlyDays, range: UsageReminder.monthlyDayRange,
                         accessibilityLabel: SettingsCopy.reminderMonthly, label: Self.daysText)
                .disabled(reminderScope == UsageReminder.Scope.weekly.rawValue)
            } label: {
              Text(SettingsCopy.reminderMonthly)
              settingDetail(SettingsCopy.reminderMonthlyHelp)
            }
          }
          // One switch per limit group, folded by service; "Never remind for" in the popover turns one off.
          if filter.shows("reminder.groups") {
            let muted = Set(reminderMuted.split(separator: "\n").map(String.init))
            let groups = MenuBarReminder.groups(muted: muted)
            if !groups.isEmpty { ReminderGroupList(groups: groups, muted: muted) }
          }
        }
        .transition(push)
      }
      }
      // Owner pick A1: Settings row labels are Label (14 pt); their help lines are Help.
      .font(AIMTextRole.label.font)
      .settingsColumn()
      if filter.showsAll, category == .general {
        SwitchAboutSettings().settingsColumn().transition(push)
      }
      Group {
      if shows(SettingsCopy.iCloudTitle, .data) {
        AIMSection(SettingsCopy.iCloudTitle) {
          Toggle(isOn: $syncStats) {
            Text(SettingsCopy.iCloudStats)
            // Shown in full, never cut to one line: it says what leaves this Mac.
            Text(SettingsCopy.iCloudStatsHelp).aimText(.help).fixedSize(horizontal: false, vertical: true)
            if syncStats, syncStatsFailed {
              Text(SettingsCopy.iCloudStatsUnavailable).aimText(.help, tint: AIMTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        .transition(push)
      }
      if shows("Data locations", .data) {
        AIMSection("Data locations".whenSearching(filter)) {
          if filter.shows("data.codex") {
            DataLocationRow(
              title: "Codex home",
              detail: "Settings, plugins, conversations, and databases stay here when accounts change.",
              path: model.paths.defaultHome.path
            ) {
              model.showDataLocation(model.paths.defaultHome, name: "Codex home")
            }
          }
          if filter.shows("data.codex-vault") {
            DataLocationRow(
              title: "Codex account vault",
              detail: "Private copies of each Codex sign-in (auth.json).",
              path: model.paths.credentialStore.path
            ) {
              model.showDataLocation(model.paths.credentialStore, name: "Codex account vault")
            }
          }
          if filter.shows("data.grok") {
            DataLocationRow(
              title: "Grok Build home",
              detail: "Grok configuration, rules, plugins, sessions, and the active login.",
              path: model.paths.grokHome.path
            ) {
              model.showDataLocation(model.paths.grokHome, name: "Grok Build home")
            }
          }
          if filter.shows("data.grok-vault") {
            DataLocationRow(
              title: "Grok Build account vault",
              detail: "Private copies of each Grok subscription sign-in.",
              path: model.paths.grokCredentialStore.path
            ) {
              model.showDataLocation(model.paths.grokCredentialStore, name: "Grok Build account vault")
            }
          }
        }
        .transition(push)
      }
      if shows("Reset", .data) {
        AIMSection("Reset".whenSearching(filter)) {
          LabeledContent {
            AIMButton(title: "Reset settings…", tone: .danger) { confirmsReset = true }
          } label: {
            Text(SettingsCopy.resetSettings)
            settingDetail(SettingsCopy.resetSettingsHelp)
          }
        }
        .transition(push)
      }
      }
      .font(AIMTextRole.label.font)
      .settingsColumn()
      SettingsSearchCards(model: model, query: query).settingsColumn()
      #if AI_MANAGER_PREVIEW
      if model.isDemo, filter.showsAll, category == .data {
        AIMSection("Demo states") {
          HStack(spacing: AIMTheme.rowSpacing) {
            AIMButton(title: "Sample accounts") { model.reset(to: .demo) }
            AIMButton(title: "Empty state") { model.reset(to: .empty) }
            AIMButton(title: "Issues and backups") { model.reset(to: .allStates) }
            Spacer()
          }
          HStack(spacing: AIMTheme.rowSpacing) {
            AIMButton(title: "Refresh demo data", icon: .refresh, disabled: model.isBusy) {
              Task { await model.refresh() }
            }
            Spacer()
            AIMButton(title: "Show demo error", tone: .danger) { model.showDemoError() }
          }
        }
        .settingsColumn()
      }
      #endif
    }
    .environment(\.aimPageFadeKey, query + categoryRaw)
    .sheet(isPresented: $confirmsReset) {
      AIMAppSheet(
        icon: .app, title: "Reset every setting to its default?", actionTitle: "Reset settings", tone: .danger,
        action: {
          confirmsReset = false
          resetSettings()
        },
        cancel: { confirmsReset = false }
      ) {
        AIMSheetMessage(text: "Accounts, saved sign-ins, and Open at Login stay as they are.")
      }
    }
    .onChange(of: checkProviderStatus) { model.providerStatusSettingChanged() }
    .onChange(of: showEmailDomains) { model.objectWillChange.send() }
    .task {
      await launchAtLogin.refresh()
      await notificationPermission.refresh()
      await model.loadClaudeShellIntegration()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task {
        await launchAtLogin.refresh()
        await notificationPermission.refresh()
      }
    }
  }

  private func resetSettings() {
    SettingsReset.reset()
    GlobalShortcut.shared.apply(nil)
    resetCount += 1
    model.providerStatusSettingChanged()
  }

  /// A toggle that asks macOS for notification permission the first time it turns on.
  private func notificationBinding(_ key: String) -> Binding<Bool> {
    let stored: Binding<Bool>
    switch key {
    case QuotaNotificationSettings.almostOutKey: stored = $notifyAlmostOut
    case QuotaNotificationSettings.paceKey: stored = $notifyPace
    case QuotaNotificationSettings.availableAgainKey: stored = $notifyAvailable
    default: stored = $notifySignIn
    }
    return Binding(
      get: { stored.wrappedValue },
      set: { enabled in
        stored.wrappedValue = enabled
        if enabled { notificationPermission.requestIfNeeded() }
      })
  }

  @ViewBuilder private var launchAtLoginRow: some View {
    Toggle(isOn: Binding(
      get: { launchAtLogin.isOn },
      set: launchAtLogin.setEnabled)
    ) {
      Text("Open at Login")
      settingDetail(launchAtLogin.detail)
    }
    .disabled(!launchAtLogin.canChange)
    if launchAtLogin.requiresApproval {
      LabeledContent("Approval needed") {
        AIMButton(title: "Open Login Items", action: launchAtLogin.openLoginItems)
      }
    }
  }
}

/// A one-line setting description. Its tooltip shows the full text when the line truncates.
private func settingDetail(_ text: String) -> some View {
  Text(text).aimText(.help).lineLimit(1).help(text)
}

/// "Limit groups": an inset card with one folded row per service; a click opens that service's switches.
/// All services start folded, except a lone service, which starts open.
private struct ReminderGroupList: View {
  static let maxHeight: CGFloat = 186
  let groups: [String]
  let muted: Set<String>
  /// Services whose open state differs from the default.
  @State private var flipped: Set<String> = []
  @State private var contentHeight: CGFloat = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let services = MenuBarReminder.byService(groups)
    let shape = RoundedRectangle(cornerRadius: AIMTheme.tileRadius, style: .continuous)
    VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text(SettingsCopy.reminderGroups)
          settingDetail(SettingsCopy.reminderGroupHelp)
        }
        Spacer()
        Text(Self.onText(groups, muted)).aimText(.secondary).monospacedDigit()
      }
      AIMScrollView(name: "reminder-groups", edgeFade: AIMTheme.cardColor) {
        AIMRows(titled: false) {
          ForEach(services, id: \.service.rawValue) { entry in
            let open = (services.count == 1) != flipped.contains(entry.service.rawValue)
            serviceRow(entry.service, entry.groups, open: open)
            if open {
              ForEach(entry.groups, id: \.self) { group in
                Toggle(isOn: Binding(get: { !muted.contains(group) },
                                     set: { UsageReminder.setMuted(group, !$0, defaults: .standard) })) {
                  Text(MenuBarReminder.poolTitle(group))
                }
                .padding(.leading, AIMTheme.groupIndent)
              }
            }
          }
        }
        .toggleStyle(AIMToggleStyle())
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
          // The first measure sets the size; later ones (a service opens or closes) ease to it.
          if contentHeight == 0 || reduceMotion { contentHeight = height } else {
            withAnimation(.easeOut(duration: AIMMotion.hover * 2)) { contentHeight = height }
          }
        }
      }
      .frame(height: min(contentHeight, Self.maxHeight))
      .background(Color(nsColor: AIMTheme.cardColor), in: shape)
      .clipShape(shape)
      .aimBorder(AIMTheme.cardBorder, in: shape)
    }
  }

  private func serviceRow(_ service: ProviderID, _ groups: [String], open: Bool) -> some View {
    // The label is shorter than its row, so the button also takes the row's own padding.
    AIMSmallButton(grow: AIMTheme.rowSpacing) {
      withAnimation(reduceMotion ? nil : .easeOut(duration: AIMMotion.hover * 2)) {
        flipped.formSymmetricDifference([service.rawValue])
      }
    } label: {
      HStack(spacing: AIMTheme.rowSpacing) {
        AIMIcon(name: .chevron).aimFont(.secondary).foregroundStyle(.secondary)
          .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
        ProviderMark(providerID: service, size: 16)
        Text(service.guiName)
        Spacer()
        Text(Self.onText(groups, muted)).aimText(.secondary).monospacedDigit()
      }
    }
    .buttonStyle(.plain)
    .focusEffectDisabled()
    .background { AIMCopyCursor(enabled: true).padding(-AIMTheme.rowSpacing).allowsHitTesting(false) }
    .accessibilityValue(open ? "Expanded" : "Collapsed")
  }

  /// "9 of 11 on".
  static func onText(_ groups: [String], _ muted: Set<String>) -> String {
    "\(groups.filter { !muted.contains($0) }.count) of \(groups.count) on"
  }
}

private struct DataLocationRow: View {
  let title: String
  let detail: String
  let path: String
  let reveal: () -> Void

  var body: some View {
    LabeledContent {
      AIMButton(title: "Reveal", icon: .folder, action: reveal)
    } label: {
      Text(title)
      settingDetail(detail)
      AIMCopyablePath(path: path)
    }
  }
}

private extension String {
  /// A card title for search results only. An open category already shows this name on top.
  func whenSearching(_ filter: SettingsFilter) -> String? { filter.showsAll ? nil : self }
}

@MainActor
final class LaunchAtLoginSettings: ObservableObject {
  @Published private(set) var status: SMAppService.Status = .notRegistered
  @Published private(set) var hasStatus = false
  @Published private(set) var errorMessage: String?
  private let service: SMAppService

  init(service: SMAppService = .mainApp) {
    self.service = service
  }

  var isOn: Bool {
    switch status {
    case .enabled, .requiresApproval: true
    default: false
    }
  }

  var canChange: Bool {
    guard hasStatus else { return false }
    return switch status {
    case .notFound: false
    default: true
    }
  }

  var requiresApproval: Bool {
    if case .requiresApproval = status { true } else { false }
  }

  var detail: String {
    if let errorMessage { return "Switch couldn’t update its login item: \(errorMessage)" }
    return Self.detail(for: status)
  }

  static func detail(for status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: "Open Switch in the menu bar when you sign in."
    case .enabled: "Switch opens in the menu bar when you sign in."
    case .requiresApproval: "Approval is required in System Settings before Switch can open at login."
    case .notFound: "This build cannot be registered as a login item."
    @unknown default: "Login-item status is unavailable."
    }
  }

  #if AI_MANAGER_PREVIEW
  /// A Preview build never registers a login item: it keeps the choice here. Run from an odd folder it
  /// would report `.notFound`, and the dimmed toggle (a group-opacity layer) made the Settings page
  /// switch check about 5 ms slower than the installed app, where the toggle is live.
  private var previewOn = false
  #endif

  func setEnabled(_ enabled: Bool) {
    errorMessage = nil
    #if AI_MANAGER_PREVIEW
    previewOn = enabled
    Task { await refresh(clearError: false) }
    return
    #else
    do {
      if enabled {
        try service.register()
      } else {
        try service.unregister()
      }
    } catch {
      errorMessage = error.localizedDescription
    }
    Task { await refresh(clearError: false) }
    #endif
  }

  func refresh(clearError: Bool = true) async {
    #if AI_MANAGER_PREVIEW
    let next = previewOn ? SMAppService.Status.enabled : .notRegistered
    #else
    let service = self.service
    let next = await Task.detached(priority: .utility) { service.status }.value
    #endif
    if status != next { status = next }
    if !hasStatus { hasStatus = true }
    if clearError, errorMessage != nil { errorMessage = nil }
  }

  func openLoginItems() {
    SystemSettingsGuide.open(.loginItems)
  }
}

// SettingsCopy (the shared Settings strings) lives in AppSearch.swift beside the search index.
