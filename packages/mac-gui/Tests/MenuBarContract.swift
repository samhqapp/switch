import AIManagerCore
import AppKit
import SwiftUI

/// Contract of the menu bar popover: 360 pt native layout, one row per Show in Menu Bar account,
/// window labels, bar colors, reset text, switching, footer actions, and the status item.
@MainActor
enum AIManagerMenuBarContract {
  private typealias P = MenuBarPresentation

  static func presentationFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    func account(
      _ name: String, usage: MenuBarUsageSnapshot? = nil, verified: Bool = true,
      active: Bool = false, shows: Bool = true, provider: ProviderID = .codex
    ) -> MenuBarAccountSnapshot {
      MenuBarAccountSnapshot(
        id: UUID(), identity: name, detail: "", isVerified: verified, isActive: active,
        usage: usage, showsUsage: shows, providerID: provider)
    }
    let now = Date()
    let twoWindows = MenuBarUsageSnapshot(
      usedPercentage: 24, secondaryUsedPercentage: 59,
      resetsAt: now.addingTimeInterval(3_600), secondaryResetsAt: now.addingTimeInterval(86_400),
      primaryMinutes: 300, secondaryMinutes: 10_080)
    let oneWindow = MenuBarUsageSnapshot(usedPercentage: 88, primaryLabel: "Weekly", primaryMinutes: 10_080)

    // Geometry.
    expect(MenuBarPopover.width == 360, "Menu-bar popover is not 360 points wide")
    expect(MenuBarPopover.footerHeight == 44 && MenuBarPopover.minimumHeight == 94,
      "Menu-bar footer or minimum height changed")
    expect(P.tileSize == 16 && P.groupHeaderHeight == 26, "Service header geometry changed")
    let two = account("a", usage: twoWindows), one = account("b", usage: oneWindow)
    expect(P.rowHeight(two) == 70 && P.rowHeight(one) == 52, "Row heights changed: \(P.rowHeight(two)) \(P.rowHeight(one))")
    expect(P.rowHeight(account("c")) == 30 && P.rowHeight(account("d", verified: false)) == 58,
      "A row with no usage is not the name alone, or a sign-in row is not one line below the name")
    expect(P.rowHeight(account("e", usage: twoWindows, shows: false)) == 0, "A hidden account still takes space")
    let withTokens = MenuBarUsageSnapshot(
      usedPercentage: 10, tokenPeriodLabel: "since reset", tokens: 1_000_000)
    expect(P.rowHeight(account("f", usage: withTokens)) == 52 + 18, "Token summary line has the wrong height")

    func size(_ accounts: [MenuBarAccountSnapshot], _ screen: CGFloat) -> NSSize {
      AIManagerStatusItemController.contentSize(accounts: accounts, visibleScreenHeight: screen)
    }
    let many = Array(repeating: two, count: 20)
    expect(size([], 900).height == 94, "Empty popover does not use its minimum height")
    expect(size([account("g", usage: twoWindows, shows: false)], 900).height == 94,
      "Hidden accounts leave blank space")
    expect(size([two], 900).height == 164 && size([two, one], 900).height == 224,
      "One or two rows do not fit exactly")
    expect(size([two, one], 300).height == 224 && size([one], 100).height == 94,
      "Small screens clip one or two rows below the minimum")
    expect(size(many, 900).height == 720, "Rows do not scroll at 80% of the screen height")
    expect(size(many, 2_000).height == 1_600, "A tall screen clips rows below its cap")
    expect(size(many, 601).height == 480, "The screen cap rounds beyond 80%")
    expect(size(many, 900).width == 360, "Popover width changes with its contents")
    for (count, height) in [(4, CGFloat(410)), (6, 626), (8, 782)] {
      let preview = MenuBarPopoverPreviewData.snapshot(accountCount: count)
      expect(preview.accounts.count == count && Set(preview.accounts.map(\.id)).count == count,
        "Popover preview lost accounts or repeats row IDs")
      expect(size(preview.accounts, 2_000).height == height, "Compact \(count)-account height is wrong")
    }
    let grouped = P.groups(MenuBarPopoverPreviewData.sixAccountSnapshot.accounts)
    expect(grouped.map { $0[0].providerID } == [.claudeCode, .codex, .grokBuild, .geminiCLI]
      && grouped.map(\.count) == [2, 2, 1, 1], "Service groups lost saved order")
    expect(grouped[0].map(\.identity) == MenuBarPopoverPreviewData.sixAccountSnapshot.accounts
      .filter { $0.providerID == .claudeCode }.map(\.identity), "Account order changed inside a service")

    // Window labels, content, and the header reset.
    func name(_ title: String, _ minutes: Int? = nil) -> P.WindowName { P.windowName(minutes: minutes, title: title) }
    expect(name("Session", 300) == .init(pool: nil, label: "Session")
      && name("5-hour", 300) == .init(pool: nil, label: "Session")
      && name("5 hours", 300) == .init(pool: nil, label: "Session")
      && name("Daily", 1_440) == .init(pool: nil, label: "Daily")
      && name("Monthly credits") == .init(pool: nil, label: "Monthly")
      && name("Credits") == .init(pool: nil, label: "Credits")
      && name("Pro", 1_440) == .init(pool: nil, label: "Pro")
      && name("30-day window") == .init(pool: nil, label: "30-day window"),
      "Window names are wrong")
    // The pool comes from the title for every provider: Droid Core, Claude and Codex models,
    // other services' "<pool> <period>" titles, and a pool's credits.
    expect(name("Core 5-hour", 300) == .init(pool: "Core", label: "Session")
      && name("Core weekly", 10_080) == .init(pool: "Core", label: "Weekly")
      && name("Core monthly") == .init(pool: "Core", label: "Monthly")
      && name("Weekly Opus", 10_080) == .init(pool: "Opus", label: "Weekly")
      && name("Spark Session", 300) == .init(pool: "Spark", label: "Session")
      && name("Spark 30-day window") == .init(pool: "Spark", label: "30-day window")
      && name("Premium weekly") == .init(pool: "Premium", label: "Weekly")
      && name("Spark credits") == .init(pool: "Spark", label: "Credits"),
      "Natural window names are wrong")
    // Droid's six windows: the main pool, then Core under its own heading; no repeated name in a pool.
    let droidSix = MenuBarUsageSnapshot(providerUsage: ProviderUsage(windows: [
      .init(id: "session", title: "5-hour", usedPercent: 10, windowMinutes: 300),
      .init(id: "weekly", title: "Weekly", usedPercent: 20, windowMinutes: 10_080),
      .init(id: "monthly", title: "Monthly", usedPercent: 30),
      .init(id: "factory-core-5h", title: "Core 5-hour", usedPercent: 40, windowMinutes: 300),
      .init(id: "factory-core-7d", title: "Core weekly", usedPercent: 50, windowMinutes: 10_080),
      .init(id: "factory-core-monthly", title: "Core monthly", usedPercent: 60)]))
    let droidRows = P.lines(for: account("droid", usage: droidSix), expanded: true)
    expect(droidRows.map(\.label) == ["Session", "Weekly", "Monthly", "Core", "Session", "Weekly", "Monthly"]
      && droidRows.map(\.isHeading) == [false, false, false, true, false, false, false],
      "Droid windows are not Session, Weekly, Monthly, then a Core heading over its own rows: \(droidRows.map(\.label))")
    for pool in [nil, "Core"] as [String?] {
      let labels = droidRows.filter { !$0.isHeading && $0.pool == pool }.map(\.label)
      expect(Set(labels).count == labels.count, "A pool repeats a row name: \(labels)")
    }
    expect(P.lines(for: account("droid", usage: droidSix)).map(\.label) == ["Session", "Weekly"],
      "A collapsed row keeps more than two usage rows or a heading without rows")
    // Choose Bars: picks by window title; no pick keeps the default rule, also for a bar it never saw.
    func picked(_ choices: MenuBarBarChoices, expanded: Bool = false) -> [String] {
      var droid = account("droid", usage: droidSix)
      droid.barChoices = choices
      return P.lines(for: droid, expanded: expanded).map { ($0.isHeading ? "#" : "") + ($0.key ?? $0.label ?? "") }
    }
    expect(picked(.init(expanded: ["Unknown": false])) == ["5-hour", "Weekly"]
      && picked(.init(expanded: ["Unknown": false]), expanded: true) == droidRows.map { ($0.isHeading ? "#" : "") + ($0.key ?? $0.label ?? "") },
      "A pick for an unknown bar changes the default rows")
    expect(picked(.init(glance: ["5-hour": false, "Core weekly": true])) == ["Weekly", "#Core", "Core weekly"],
      "At a glance picks are not applied: \(picked(.init(glance: ["5-hour": false, "Core weekly": true])))")
    expect(picked(.init(glance: ["Core weekly": true], expanded: ["Monthly": false, "Weekly": false]), expanded: true)
        == ["5-hour", "Weekly", "#Core", "Core 5-hour", "Core weekly", "Core monthly"],
      "Expanded picks drop a glance bar or keep a hidden one")
    let emptyPicks = MenuBarBarChoices(glance: ["Core weekly": true], pickList: true)
    expect(picked(emptyPicks) == ["5-hour", "Weekly"], "An empty pick list changes the default bars")
    let mixedPicks = MenuBarBarChoices(expanded: ["Weekly": false],
      order: ["Core weekly", "5-hour", "Core 5-hour", "Weekly"], pickList: true)
    var mixedDroid = account("droid", usage: droidSix)
    mixedDroid.barChoices = mixedPicks
    expect(picked(mixedPicks) == mixedPicks.order
      && P.lines(for: mixedDroid).map(\.label) == ["Core Weekly", "Session", "Core Session", "Weekly"],
      "Mixed picks lose their order or their natural names")
    expect(picked(mixedPicks, expanded: true) == picked(.init(), expanded: true),
      "Expanded picks change the natural group order or drop a picked bar")
    var absentDroid = mixedDroid
    absentDroid.barChoices = .init(order: ["Unknown"], pickList: true)
    expect(P.lines(for: absentDroid).isEmpty && P.canExpand(absentDroid)
      && P.lineExpansionHeight(absentDroid) == P.lineGap + CGFloat(droidRows.count) * P.lineHeight,
      "Unavailable picks fall back to default bars or prevent the full list from expanding")
    let emptyWindow = account("droid", usage: MenuBarUsageSnapshot(usedPercentage: nil,
      providerWindows: [.init(title: "Weekly", used: nil, resetsAt: nil, minutes: 10_080)]))
    expect(MenuBarBarsState.rows([emptyWindow], .init(order: ["Weekly"], pickList: true))
      == [.init(title: "Weekly", glance: true, expanded: true)],
      "Choose Bars loses a saved pick when its value is unavailable")
    let droidAccount = account("droid", usage: droidSix)
    let states = MenuBarBarsState.rows([droidAccount], .init(glance: ["5-hour": false]))
    expect(MenuBarBarsState.rows([droidAccount], .init()).map(\.glance) == [true, true, false, false, false, false]
      && states.map(\.title) == ["5-hour", "Weekly", "Monthly", "Core 5-hour", "Core weekly", "Core monthly"]
      && states.map(\.glance) == [false, true, false, false, false, false] && states.allSatisfy(\.expanded),
      "Choose Bars rows do not match the popover: \(states)")
    let barSuite = "switch-bars-\(UUID().uuidString)"
    let barDefaults = UserDefaults(suiteName: barSuite)!
    MenuBarBarPreferences.set(.init(glance: ["Weekly": false], expanded: ["Monthly": false]), for: .droid, defaults: barDefaults)
    expect(MenuBarBarPreferences.choices(for: .droid, defaults: barDefaults)
        == .init(glance: ["Weekly": false], expanded: ["Monthly": false])
      && MenuBarBarPreferences.choices(for: .codex, defaults: barDefaults).isDefault, "Bar picks do not persist per service")
    MenuBarBarPreferences.set(.init(), for: .droid, defaults: barDefaults)
    expect(barDefaults.object(forKey: MenuBarBarPreferences.key(.droid)) == nil, "Reset to Default leaves a stored pick")
    // At a glance: the card is the popover's collapsed row, and its edits are the service's bar picks.
    let droidUsage = ProviderUsage(windows: [
      .init(id: "session", title: "5-hour", usedPercent: 10, windowMinutes: 300),
      .init(id: "weekly", title: "Weekly", usedPercent: 20, windowMinutes: 10_080),
      .init(id: "monthly", title: "Monthly", usedPercent: 30),
      .init(id: "factory-core-5h", title: "Core 5-hour", usedPercent: 40, windowMinutes: 300),
      .init(id: "factory-core-7d", title: "Core weekly", usedPercent: 50, windowMinutes: 10_080)])
    func card(_ choices: MenuBarBarChoices) -> MenuBarAccountSnapshot {
      AtAGlance.account(UUID(), .droid, droidUsage, choices)!
    }
    func cardKeys(_ choices: MenuBarBarChoices) -> [String] { AtAGlance.lines(card(choices)).compactMap(\.key) }
    func popoverKeys(_ choices: MenuBarBarChoices) -> [String] {
      var row = account("droid", usage: MenuBarUsageSnapshot(providerUsage: droidUsage), provider: .droid)
      row.barChoices = choices
      return P.lines(for: row).filter { !$0.isHeading }.compactMap(\.key)
    }
    expect(cardKeys(.init()) == ["5-hour", "Weekly"] && cardKeys(.init()) == popoverKeys(.init()),
      "At a glance does not start as the collapsed popover row: \(cardKeys(.init()))")
    let exactWindow = UsageWindow(id: "session", title: "5-hour", usedPercent: 10.25,
      resetsAt: Date(timeIntervalSince1970: 1_800_000_000), windowMinutes: 300, detail: "41 / 400 requests")
    let exactCard = AtAGlance.account(UUID(), .droid, ProviderUsage(windows: [exactWindow]), .init())!
    let exactLine = AtAGlance.lines(exactCard).first
    expect(exactLine?.sourceWindow == exactWindow && exactLine?.used == 10,
      "The card loses the original percentage, detail, or reset from the usage window")
    let otherWindow = UsageWindow(id: "second-model", title: exactWindow.title, usedPercent: 55)
    let sameTitle = AtAGlance.account(UUID(), .droid, ProviderUsage(windows: [exactWindow, otherWindow]), .init())!
    expect(Set(AtAGlance.rows(sameTitle).map(\.id)).count == 2,
      "Give each same-title quota a distinct drag row while sharing its bar preference")
    let added = AtAGlance.insert("Core 5-hour", before: nil, card(.init()))
    let reordered = AtAGlance.insert("Core 5-hour", before: "5-hour", card(added))
    let removed = AtAGlance.remove("Weekly", card(reordered))
    expect(cardKeys(added) == ["5-hour", "Weekly", "Core 5-hour"], "Adding a bar to At a glance fails: \(cardKeys(added))")
    expect(P.barTitles([card(added)]) == P.barTitles([card(.init())]), "Adding a bar changes the available usage bars")
    expect(cardKeys(reordered) == ["Core 5-hour", "5-hour", "Weekly"], "Reordering At a glance fails: \(cardKeys(reordered))")
    expect(cardKeys(removed) == cardKeys(reordered).filter { $0 != "Weekly" }, "Removing a bar fails: \(cardKeys(removed))")
    let onlySession = AtAGlance.remove("Weekly", card(.init()))
    let cleared = MenuBarBarsState.toggleGlance("5-hour", on: false, [card(onlySession)], onlySession)
    expect(cleared.order.isEmpty && cardKeys(cleared) == ["5-hour", "Weekly"],
      "Removing the last pick does not restore the default bars")
    // A bar the service stops reporting stays picked for when it returns.
    let onlyWeekly = AtAGlance.remove("5-hour", card(.init()))
    let noWeekly = ProviderUsage(windows: droidUsage.windows.filter { $0.title != "Weekly" })
    let withoutWeekly = AtAGlance.account(UUID(), .droid, noWeekly, onlyWeekly)!
    let afterEdit = AtAGlance.insert("Monthly", before: nil, withoutWeekly)
    expect(onlyWeekly.order == ["Weekly"] && onlyWeekly.glance.isEmpty
        && AtAGlance.keys(withoutWeekly).isEmpty
        && afterEdit.order == ["Weekly", "Monthly"] && cardKeys(afterEdit) == ["Weekly", "Monthly"],
      "A bar that is not reported wipes the picks: \(afterEdit.order)")
    // Older picks: an order from card drags plus on/off switches. They show as before, and the first edit
    // moves them into the pick list, keeping a switched-on bar that is not reported right now.
    let legacy = MenuBarBarChoices(glance: ["5-hour": false, "Monthly": true, "Weekly": true],
      order: ["Monthly", "5-hour", "Weekly"])
    let legacyCard = AtAGlance.account(UUID(), .droid, noWeekly, legacy)!
    let migrated = AtAGlance.insert("5-hour", before: nil, legacyCard)
    let migratedCard = AtAGlance.account(UUID(), .droid, droidUsage, migrated)!
    expect(AtAGlance.keys(legacyCard) == ["Monthly"] && migrated.pickList && migrated.glance.isEmpty
        && migrated.order == ["Monthly", "Weekly", "5-hour"]
        && AtAGlance.keys(migratedCard) == ["Monthly", "Weekly", "5-hour"]
        && P.glanceKeys(["5-hour", "Weekly"], firstTwo: ["5-hour", "Weekly"], legacy) == ["Weekly"],
      "Older At a glance picks do not migrate: \(migrated.order) \(AtAGlance.keys(legacyCard))")
    for choices in [added, reordered, removed, cleared, absentDroid.barChoices] {
      expect(cardKeys(choices) == popoverKeys(choices)
        && MenuBarBarsState.shown([card(choices)], choices) == cardKeys(choices),
        "The popover's collapsed row or Choose Bars differs from At a glance")
    }
    MenuBarBarPreferences.set(removed, for: .droid, defaults: barDefaults)
    expect(MenuBarBarPreferences.choices(for: .droid, defaults: barDefaults) == removed
      && MenuBarBarPreferences.choices(for: .codex, defaults: barDefaults).isDefault,
      "At a glance edits do not persist per service")
    // Codex: the card reads the popover's Codex bars, and a dragged Usage bar names a bar the popover has.
    let codexMain = CodexRateLimitBucketSnapshot(id: "codex", name: "Codex", plan: "Plus", model: nil,
      primary: .init(usedPercent: 41, windowDurationMinutes: 300, resetsAt: nil),
      secondary: .init(usedPercent: 88, windowDurationMinutes: 10_080, resetsAt: nil),
      credits: nil, spendControlReached: nil)
    let spark = CodexRateLimitBucketSnapshot(id: "spark", name: "GPT-5.3-Codex-Spark", plan: nil, model: "spark",
      primary: .init(usedPercent: 63, windowDurationMinutes: 300, resetsAt: nil),
      secondary: nil, credits: nil, spendControlReached: nil)
    let codexUsage = MenuBarUsageSnapshot(bucket: codexMain, additionalBuckets: ["codex": codexMain, "spark": spark],
      fetchedAt: Date())
    let codexCard = AtAGlance.account(UUID(), .codex, codexUsage, .init())!
    var codexRow = account("codex", usage: codexUsage, provider: .codex)
    codexRow.barChoices = .init()
    let sparkKey = MenuBarUsageSnapshot.codexKey(spark.windowRows()[0].window, in: spark, id: "spark")
    let codexAdded = AtAGlance.account(UUID(), .codex, codexUsage, AtAGlance.insert(sparkKey, before: nil, codexCard))!
    expect(AtAGlance.lines(codexCard).compactMap(\.key) == P.lines(for: codexRow).filter { !$0.isHeading }.compactMap(\.key)
      && AtAGlance.keys(codexAdded).contains(sparkKey),
      "The Codex At a glance card differs from the popover: \(AtAGlance.keys(codexAdded))")
    // The card's account comes from the popover's builder: hidden rows, prompts, balances and credits match.
    let demo = AccountViewModel(scenario: .demo)
    if let record = demo.status?.accounts.first(where: { $0.identity.providerID == .droid }), let status = demo.status {
      func built(_ state: ProviderUsageState) -> MenuBarAccountSnapshot {
        var built = MenuBarAccountBuilder.account(record, status: status, usageState: state, apiPrice: nil)
        built.barChoices = .init()
        return built
      }
      let hiddenKey = HiddenUsageRows.key(for: record.id)
      UserDefaults.standard.set(HiddenUsageRows.encode(["session"]), forKey: hiddenKey)
      let hiddenCard = built(ProviderUsageState(usage: droidUsage))
      UserDefaults.standard.removeObject(forKey: hiddenKey)
      expect(!AtAGlance.keys(hiddenCard).contains("5-hour"), "A hidden usage row shows on At a glance")
      let access = built(ProviderUsageState(usage: droidUsage, needsKeychainAccess: true))
      expect(access.showsPrompt && AtAGlance.lines(access).isEmpty, "At a glance shows usage beside the access prompt")
      let balance = built(ProviderUsageState(usage: ProviderUsage(cost: UsageCost(balance: 12.4))))
      expect(AtAGlance.lines(balance).first?.balance?.isEmpty == false, "At a glance drops a balance-only account")
      var credits = built(ProviderUsageState(usage: ProviderUsage(windows: droidUsage.windows,
        cost: UsageCost(used: 20, limit: 100, period: "Monthly"))))
      credits.barChoices = AtAGlance.insert("Monthly credits", before: nil, credits)
      expect(AtAGlance.keys(credits).contains("Monthly credits"), "Monthly credits do not join At a glance")
    } else {
      expect(false, "The demo has no Droid account for the At a glance checks")
    }
    // An open window edits the picks as stored at write time, preserving another window's changes.
    MenuBarBarPreferences.set(.init(), for: .droid, defaults: barDefaults)
    let staleDialog = MenuBarBarPreferences.choices(for: .droid, defaults: barDefaults)
    AtAGlance.update(.droid, defaults: barDefaults) { _ in reordered }
    let afterToggle = AtAGlance.update(.droid, defaults: barDefaults) { fresh in
      var fresh = fresh
      fresh.expanded["Monthly"] = !(staleDialog.expanded["Monthly"] ?? true)
      return fresh
    }
    expect(afterToggle.order == reordered.order && afterToggle.expanded["Monthly"] == false,
      "A stale Choose Bars window erases the new order: \(afterToggle)")
    barDefaults.removePersistentDomain(forName: barSuite)
    if case .lines(let lines) = P.content(for: two) {
      expect(lines.map(\.label) == ["Session", "Weekly"] && lines.map(\.used) == [24, 59],
        "Two-window row lines are wrong")
    } else { failures.append("Two-window row has no lines") }
    if case .lines(let lines) = P.content(for: one) {
      expect(lines.count == 1 && lines[0].label == "Weekly", "A single window lost its label")
    } else { failures.append("Single-window row has no lines") }
    let providerWindows = account("provider", usage: MenuBarUsageSnapshot(
      usedPercentage: nil, providerWindows: [
        .init(title: "Session", used: 20, resetsAt: nil, minutes: 300),
        .init(title: "Weekly", used: nil, resetsAt: nil, minutes: 10_080),
        .init(title: "Monthly", used: 65, resetsAt: nil, minutes: 43_200)]),
      provider: .claudeCode)
    if case .lines(let lines) = P.content(for: providerWindows) {
      expect(lines.map(\.label) == ["Session", "Monthly"]
        && lines.map(\.used) == [20, 65], "An empty usage window still draws a bar")
    } else { failures.append("Provider windows have no lines") }
    let weeklyOnly = account("h", usage: MenuBarUsageSnapshot(usedPercentage: nil, secondaryUsedPercentage: 96))
    if case .lines(let lines) = P.content(for: weeklyOnly) {
      expect(lines.count == 1 && lines[0].label == "Weekly" && lines[0].used == 96, "Weekly-only row is wrong")
    } else { failures.append("Weekly-only row has no lines") }
    if case .lines(let lines) = P.content(for: account("i")) {
      expect(lines.isEmpty, "Unknown row invents a usage line")
    } else { failures.append("Unknown row has no line") }
    expect(P.content(for: account("j", verified: false)) == .signIn, "A sign-in row shows bars")
    let balance = account("k", usage: MenuBarUsageSnapshot(usedPercentage: nil, balanceText: "$12.40"))
    if case .lines(let lines) = P.content(for: balance) {
      expect(lines.first?.balance == "$12.40", "Balance-only row lost its balance")
    } else { failures.append("Balance-only row has no line") }
    expect(UsageBar.height == 4 && UsageBarColor.color(usedPercent: 90, providerID: .codex) == AIMTheme.red
      && UsageBarColor.color(usedPercent: 89, providerID: .codex) != AIMTheme.red,
      "Shared bar height or 90-percent threshold changed")

    // Reset text follows the Countdown or Exact-time setting.
    func countdown(_ interval: TimeInterval) -> String {
      P.resetText(now.addingTimeInterval(interval), now: now, exact: false)
    }
    expect(countdown(6 * 86_400 + 8 * 3_600 + 30) == "6d 8h" && countdown(3_600 + 45 * 60 + 30) == "1h 45m"
      && countdown(12 * 60 + 30) == "12m" && countdown(20) == "<1m" && countdown(-5) == "Not started"
      && P.resetText(now.addingTimeInterval(-5), now: now, exact: false, used: 40) == "Resetting…"
      && P.resetText(now.addingTimeInterval(-5), now: now, exact: true, used: 0) == "Not started",
      "Reset countdown text is wrong")
    let exactText = P.resetText(now.addingTimeInterval(2 * 3_600), now: now, exact: true, hourFormat: .twentyFour)
    expect(!exactText.isEmpty && !exactText.contains("Resets") && exactText.contains(":"),
      "Exact reset text is wrong: \(exactText)")

    // Arrow-key order.
    let ids = (0..<3).map { _ in UUID() }
    expect(P.neighbor(of: nil, in: ids, step: 1) == ids[0] && P.neighbor(of: nil, in: ids, step: -1) == ids[2]
      && P.neighbor(of: ids[0], in: ids, step: 1) == ids[1] && P.neighbor(of: ids[2], in: ids, step: 1) == ids[2]
      && P.neighbor(of: ids[0], in: ids, step: -1) == ids[0] && P.neighbor(of: nil, in: [], step: 1) == nil,
      "Arrow-key order is wrong")
    expect(P.openToolTitle(account("l")) == "Open Codex"
      && P.openToolTitle(account("m", provider: .claudeCode)) == "Open \(ProviderID.claudeCode.displayName)",
      "Open-tool titles are wrong")

    // The popover draws its rows: a fresh host (as the status item makes on every show) is not blank.
    // A tray-hidden account keeps its row and its usage in the popover.
    let six = MenuBarPopoverPreviewData.sixAccountSnapshot
    let trayHidden = six.accounts[1]
    let rowStore = MenuBarPopoverStore(
      snapshot: MenuBarSnapshot(accounts: six.accounts, hiddenAccounts: [trayHidden.id]),
      actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), visibleScreenHeight: 2_000)
    expect(rowStore.rows.count == six.accounts.count
      && rowStore.rows.contains { $0.id == trayHidden.id && $0.usage != nil },
      "A tray-hidden account lost its popover row or usage")
    let rowSize = NSSize(width: MenuBarPopover.width, height: rowStore.contentHeight)
    let rowHost = NSHostingView(rootView: MenuBarPopover(store: rowStore))
    let rowWindow = NSWindow(contentRect: NSRect(origin: .zero, size: rowSize), styleMask: .borderless,
      backing: .buffered, defer: false)
    rowWindow.isReleasedWhenClosed = false
    rowWindow.appearance = NSAppearance(named: .darkAqua)
    rowWindow.contentView = rowHost
    rowHost.frame = NSRect(origin: .zero, size: rowSize)
    rowHost.layoutSubtreeIfNeeded()
    if let bitmap = rowHost.bitmapImageRepForCachingDisplay(in: rowHost.bounds) {
      rowHost.cacheDisplay(in: rowHost.bounds, to: bitmap)
      let background = bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB)
      var inkRows = 0
      for y in 0..<bitmap.pixelsHigh where (0..<bitmap.pixelsWide).contains(where: { x in
        guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let background else { return false }
        return abs(pixel.redComponent - background.redComponent) + abs(pixel.greenComponent - background.greenComponent)
          + abs(pixel.blueComponent - background.blueComponent) > 0.3
      }) { inkRows += 1 }
      // Six accounts draw names, bars and headers on well over a quarter of the pixel rows.
      expect(inkRows * 4 > bitmap.pixelsHigh, "The popover drew no account rows (\(inkRows) of \(bitmap.pixelsHigh) lines)")
      if let path = ProcessInfo.processInfo.environment["AI_MANAGER_POPOVER_SHOTS"] {
        try? bitmap.representation(using: .png, properties: [:])?
          .write(to: URL(fileURLWithPath: path).appendingPathComponent("popover-rows.png"))
      }
    } else {
      failures.append("Popover row render is unavailable")
    }
    rowWindow.close()

    return failures
  }

  static func failures() async -> [String] {
    var failures = presentationFailures()
    failures.append(contentsOf: await storeFailures())
    // First among the hosted checks: it records frames, so it runs before other popover hosts exist.
    failures.append(contentsOf: layoutAgreementFailures())
    failures.append(contentsOf: hostedLayoutFailures())
    failures.append(contentsOf: valueAlignmentFailures())
    failures.append(contentsOf: polishFailures())
    failures.append(contentsOf: statusItemFailures())
    failures.append(contentsOf: await PopoverMotionCheck.failures())
    if let path = ProcessInfo.processInfo.environment["AI_MANAGER_POPOVER_SHOTS"] {
      failures.append(contentsOf: renderSnapshots(to: URL(fileURLWithPath: path)))
      failures.append(contentsOf: renderBarShots(to: URL(fileURLWithPath: path)))
    }
    return failures
  }

  /// Choose Bars proof: the Claude group before and after hiding Weekly at a glance (Weekly Fable shown
  /// instead), collapsed and expanded, and the dialog, in Light and Dark.
  private static func renderBarShots(to directory: URL) -> [String] {
    let picks = MenuBarBarChoices(glance: ["Weekly": false, "Weekly Fable": true], expanded: ["Monthly credits": false])
    func png(_ view: some View, _ size: NSSize, _ appearance: NSAppearance.Name, _ file: String) -> String? {
      let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).renderScaled())
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
        backing: .buffered, defer: false)
      window.appearance = NSAppearance(named: appearance)
      window.contentView = host
      host.frame = NSRect(origin: .zero, size: size)
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.5))
      host.layoutSubtreeIfNeeded()
      guard let data = RenderScale.png(of: host) else { return "Choose Bars shot \(file) is unavailable" }
      do { try data.write(to: directory.appendingPathComponent(file)) } catch { return "\(error)" }
      return nil
    }
    var failures: [String] = []
    for (appearance, label) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
      for (state, choices) in [("before", MenuBarBarChoices()), ("after", picks)] {
        for expanded in [false, true] {
          let accounts = MenuBarPopoverPreviewData.sixAccountSnapshot.accounts.prefix(1).map {
            var account = $0
            account.barChoices = choices
            return account
          }
          let store = MenuBarPopoverStore(snapshot: MenuBarSnapshot(accounts: accounts),
            actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }, openTool: { _ in }),
            visibleScreenHeight: 2_000)
          store.reduceMotion = true
          if expanded { store.toggleExpanded(store.rows[0]) }
          let size = NSSize(width: MenuBarPopover.width, height: store.contentHeight)
          if let failure = png(MenuBarPopover(store: store), size, appearance,
            "bars-popover-\(state)\(expanded ? "-expanded" : "")-\(label).png") { failures.append(failure) }
        }
      }
      let store = MenuBarPopoverStore(snapshot: MenuBarPopoverPreviewData.sixAccountSnapshot,
        actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }, openTool: { _ in }),
        visibleScreenHeight: 2_000)
      let sheet = MenuBarBarsSheet(provider: .claudeCode, store: store, choices: picks) {}
      let size = NSHostingView(rootView: sheet).fittingSize
      if let failure = png(sheet, size, appearance, "bars-dialog-\(label).png") { failures.append(failure) }
    }
    return failures
  }

  private static func renderSnapshots(to directory: URL) -> [String] {
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (appearance, label, expanded) in [(NSAppearance.Name.aqua, "light", false),
          (.darkAqua, "dark", false), (.aqua, "expanded-light", true)] {
          UILintStore.shared.items.removeAll()
          UILintStore.shared.colors.removeAll()
          UILintStore.shared.appearance = NSAppearance(named: appearance)!
          let snapshot = MenuBarPopoverPreviewData.sixAccountSnapshot
          let store = MenuBarPopoverStore(snapshot: snapshot,
            actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }, openTool: { _ in }), visibleScreenHeight: 2_000)
          if expanded { store.toggleExpanded(snapshot.accounts[3]) }
          let size = AIManagerStatusItemController.contentSize(accounts: snapshot.accounts,
            visibleScreenHeight: 2_000, expandedID: store.expandedAccountID)
          let host = NSHostingView(rootView: MenuBarPopover(store: store)
            .background(Color(nsColor: .windowBackgroundColor)).renderScaled())
          let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
            styleMask: .borderless, backing: .buffered, defer: false)
          window.appearance = NSAppearance(named: appearance)
          window.contentView = host
          host.frame = NSRect(origin: .zero, size: size)
          host.layoutSubtreeIfNeeded()
          guard let png = RenderScale.png(of: host) else {
            return ["Popover snapshot PNG is unavailable"]
          }
          let filename = "popover-\(label).png"
          try png.write(to: directory.appendingPathComponent(filename))
          if CommandLine.arguments.contains("--ui-lint") {
            try UILintStore.shared.write(to: directory.appendingPathComponent("popover-\(label).json"),
              size: size, page: "menu-bar", appearance: label)
          }
          print("POPOVER_SHOT \(filename) \(Int(size.width))x\(Int(size.height)) pt")
        }
      return []
    } catch { return ["Popover snapshots failed: \(error)"] }
  }

  /// Let the store's switch and refresh tasks run.
  private static func settle() async {
    try? await Task.sleep(for: .milliseconds(100))
  }

  private static func storeFailures() async -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    let active = MenuBarAccountSnapshot(
      id: UUID(), identity: "active@example.test", detail: "", isVerified: true, isActive: true,
      usage: MenuBarUsageSnapshot(usedPercentage: 10), providerID: .codex)
    let other = MenuBarAccountSnapshot(
      id: UUID(), identity: "other@example.test", detail: "", isVerified: true, isActive: false,
      usage: MenuBarUsageSnapshot(usedPercentage: 20), providerID: .codex)
    let signIn = MenuBarAccountSnapshot(
      id: UUID(), identity: "signin@example.test", detail: "", isVerified: false, isActive: false,
      providerID: .claudeCode)
    let hidden = MenuBarAccountSnapshot(
      id: UUID(), identity: "hidden@example.test", detail: "", isVerified: true, isActive: false,
      usage: MenuBarUsageSnapshot(usedPercentage: 30), showsUsage: false)
    let generic = MenuBarAccountSnapshot(
      id: UUID(), identity: "generic@example.test", detail: "", isVerified: true, isActive: true,
      providerID: ProviderID(rawValue: "openrouter"))

    var switched: [UUID] = [], refreshed: [UUID] = [], opened: [UUID] = [], copied: [String] = []
    var mainOpened = 0, settingsOpened = 0, allRefreshes = 0, dismissals = 0, didSwitch = 0
    var shouldFail = false
    let store = MenuBarPopoverStore(
      snapshot: MenuBarSnapshot(accounts: [active, other, signIn, hidden, generic]),
      actions: MenuBarPopoverActions(
        openMainWindow: { mainOpened += 1 },
        switchAccount: { id in
          if shouldFail { throw NSError(domain: "synthetic", code: 1) }
          switched.append(id)
        },
        refreshUsage: { allRefreshes += 1 },
        copyText: { copied.append($0) },
        openSettings: { settingsOpened += 1 },
        openTool: { opened.append($0) },
        refreshAccount: { refreshed.append($0) }))
    store.didRequestDismissal = { dismissals += 1 }
    store.didSwitch = { didSwitch += 1 }

    expect(store.rows.map(\.id) == [active.id, other.id, signIn.id, generic.id],
      "Rows are not the Show in Menu Bar accounts in saved order")
    expect(!P.canExpand(generic) && P.expansionHeight(generic) == 0
      && P.listHeight(store.rows, expandedID: generic.id) == P.listHeight(store.rows),
      "A signed-in default account without actions adds an empty expansion")
    let heightBeforeClick = store.contentHeight
    let expansionBeforeClick = store.expandedAccountID
    store.toggleExpanded(generic)
    expect(store.expandedAccountID == expansionBeforeClick && store.contentHeight == heightBeforeClick,
      "Clicking a row without anything to reveal changes expansion or height")
    var layoutChanges = 0
    store.didChangeLayout = { layoutChanges += 1 }
    store.toggleExpanded(other)
    expect(store.expandedAccountID == other.id && switched.isEmpty && layoutChanges == 1,
      "Expanding an account switches it or fails to resize")
    let expandedSize = AIManagerStatusItemController.contentSize(accounts: store.snapshot.accounts,
      visibleScreenHeight: 2_000, expandedID: other.id)
    let collapsedSize = AIManagerStatusItemController.contentSize(accounts: store.snapshot.accounts,
      visibleScreenHeight: 2_000)
    expect(expandedSize.height == collapsedSize.height + 40, "Expanded actions have the wrong height")
    store.toggleExpanded(other)
    expect(store.expandedAccountID == nil && layoutChanges == 2, "Account actions do not collapse")
    store.select(active)
    store.select(signIn)
    await settle()
    expect(switched.isEmpty && store.switchingAccountID == nil, "Selecting the default or a sign-in row switched it")
    store.select(other)
    expect(store.switchingAccountID == other.id, "A switch shows no progress state")
    await settle()
    expect(switched == [other.id] && didSwitch == 1 && store.switchingAccountID == nil,
      "Selecting another account did not switch and finish")
    shouldFail = true
    store.select(other)
    await settle()
    expect(store.rowErrors[other.id] != nil && didSwitch == 1, "A failed switch shows no row error")

    store.openMainWindow()
    store.openSettings()
    expect(mainOpened == 1 && settingsOpened == 1 && dismissals == 2, "Footer actions do not open and dismiss")
    store.openTool(other)
    store.openTool(generic)
    store.openTool(signIn)
    await settle()
    expect(opened == [other.id, signIn.id], "Open <tool> runs for the wrong providers: \(opened)")
    store.copy("Copied name")
    expect(copied == ["Copied name"], "Copy name does not copy")
    await store.refresh(other)
    expect(refreshed == [other.id] && allRefreshes == 0, "Row refresh does not refresh one account")
    return failures
  }

  /// The signed-out card, a row with no usage lines, and usage rows with credits and tokens: the
  /// computed popover height must equal the laid-out content height (no empty band above the
  /// footer), each row must be as tall as the estimate, and the expanded signed-out card keeps
  /// Switch, Open Codex, and Sign in on one row. Writes light and dark PNGs when
  /// AI_MANAGER_POPOVER_SHOTS is set.
  private static func layoutAgreementFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    let now = Date()
    let windows = MenuBarUsageSnapshot(
      usedPercentage: 24, secondaryUsedPercentage: 59, resetsAt: now.addingTimeInterval(3_600),
      secondaryResetsAt: now.addingTimeInterval(86_400), tokenPeriodLabel: "since reset", tokens: 1_000_000,
      primaryMinutes: 300, secondaryMinutes: 10_080)
    let credits = MenuBarUsageSnapshot(usedPercentage: nil, providerWindows: [
      .init(title: "Session", used: 20, resetsAt: now.addingTimeInterval(3_600), minutes: 300),
      .init(title: "Weekly", used: 40, resetsAt: now.addingTimeInterval(86_400), minutes: 10_080),
      .init(title: "Monthly credits", used: 12, resetsAt: nil, minutes: nil)])
    func account(_ name: String, verified: Bool = true, usage: MenuBarUsageSnapshot?, provider: ProviderID,
                 id: UUID = UUID()) -> MenuBarAccountSnapshot {
      MenuBarAccountSnapshot(id: id, identity: name, detail: "", isVerified: verified, isActive: false,
        usage: usage, providerID: provider, identityIsFormatted: true)
    }
    let outID = UUID()
    let signedIn = [
      account("me@mandalsuraj", usage: windows, provider: .codex, id: outID),
      account("grace@example.test", usage: windows, provider: .codex),
      account("ada@example.test", usage: credits, provider: .claudeCode),
      account("go@example.test", usage: nil, provider: ProviderID(rawValue: "opencodego")),
    ]
    // The real path: the card was signed in with usage, then the next refresh signs it out.
    let suite = "switch-popover-agreement-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = MenuBarPopoverStore(snapshot: MenuBarSnapshot(accounts: signedIn),
      actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }, openTool: { _ in }),
      visibleScreenHeight: 2_000, defaults: defaults)
    store.reduceMotion = true
    var next = signedIn
    next[0] = account("me@mandalsuraj", verified: false, usage: nil, provider: .codex, id: outID)
    store.update(snapshot: MenuBarSnapshot(accounts: next))
    store.toggleExpanded(store.rows[0])
    expect(store.rows[0].id == outID && !store.rows[0].isVerified, "Layout fixture lost the signed-out card")

    var directory: URL?
    if let path = ProcessInfo.processInfo.environment["AI_MANAGER_POPOVER_SHOTS"] {
      directory = URL(fileURLWithPath: path)
      try? FileManager.default.createDirectory(at: directory!, withIntermediateDirectories: true)
    }
    for (appearance, label) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
      let size = NSSize(width: MenuBarPopover.width, height: store.contentHeight)
      let wasRecording = uiLintRecording(true)
      defer { uiLintRecording(wasRecording) }
      UILintStore.shared.items.removeAll()
      let host = NSHostingView(rootView: MenuBarPopover(store: store)
        .background(Color(nsColor: .windowBackgroundColor)).renderScaled())
      host.sizingOptions = []
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
        backing: .buffered, defer: false)
      window.appearance = NSAppearance(named: appearance)
      window.contentView = host
      host.frame = NSRect(origin: .zero, size: size)
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.4))
      host.layoutSubtreeIfNeeded()
      if let directory, let png = RenderScale.png(of: host) {
        try? png.write(to: directory.appendingPathComponent("popover-fixture-\(label).png"))
      }
      guard label == "light" else { continue }

      // (a) Switch, Open Codex, and Sign in share one row.
      let items = Array(UILintStore.shared.items.values)
      UILintStore.shared.items.removeAll()
      func frame(_ item: [String: Any]) -> CGRect {
        let f = item["frame"] as? [String: Any] ?? [:]
        func number(_ key: String) -> CGFloat { (f[key] as? NSNumber).map { CGFloat(truncating: $0) } ?? .nan }
        return CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
      }
      func inGroup(_ item: [String: Any], _ group: String) -> Bool {
        (item["tags"] as? [[String: Any]] ?? []).contains { $0["group"] as? String == group }
      }
      let rows = items.filter { inGroup($0, "menuBarRows") }.map(frame).sorted { $0.minY < $1.minY }
      expect(rows.count == store.rows.count, "Layout fixture drew \(rows.count) rows, expected \(store.rows.count)")

      // (a) Switch, Open Codex, and Sign in share one row: the same midY and height, left to right.
      let buttons = items.filter { $0["kind"] as? String == "control" }.map(frame)
        .filter { rows.first.map($0.intersects) ?? false }.sorted { $0.minX < $1.minX }
      if buttons.count == 3 {
        expect(buttons.allSatisfy { abs($0.midY - buttons[0].midY) < 0.5 && abs($0.height - buttons[0].height) < 0.5 }
          && buttons[0].maxX <= buttons[1].minX && buttons[1].maxX <= buttons[2].minX,
          "Switch, Open Codex, and Sign in are not one row: \(buttons)")
      } else { failures.append("The signed-out card has \(buttons.count) buttons, expected 3: \(buttons)") }

      // (b) Each row is as tall as its estimate, so the computed popover height equals the
      // laid-out content (the list's padding, the rows, and the footer): no empty band.
      let estimates = store.rows.map { P.rowHeight($0) + ($0.id == outID ? P.expansionHeight($0) : 0) }
      for (row, (laidOut, estimate)) in zip(store.rows, zip(rows, estimates)) {
        expect(abs(laidOut.height - estimate) <= 1,
          "Row \(row.identity) is laid out \(laidOut.height) pt tall, estimated \(estimate)")
      }
      if let last = rows.last {
        let laidOutHeight = last.maxY + 12 + MenuBarPopover.footerHeight
        expect(abs(laidOutHeight - store.contentHeight) <= 1,
          "Popover height \(store.contentHeight) differs from the laid-out content \(laidOutHeight): empty band above the footer")
      }
      // A stable clock must still let a mounted row collapse and expand.
      store.animatesLayout = false
      for expanded in [false, true] {
        store.toggleExpanded(store.rows[0])
        window.setContentSize(NSSize(width: MenuBarPopover.width, height: store.contentHeight))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let first = UILintStore.shared.items.values.filter { inGroup($0, "menuBarRows") }
          .map(frame).min { $0.minY < $1.minY }
        let expected = P.rowHeight(store.rows[0]) + (expanded ? P.expansionHeight(store.rows[0]) : 0)
        expect(first.map { abs($0.height - expected) <= 1 } == true,
          "An already-hosted popover row did not \(expanded ? "expand" : "collapse")")
      }
      store.reduceMotion = false
      for progress: CGFloat in [0.25, 0.5, 0.75] {
        store.motion.amounts = [store.rows[0].id: progress]
        window.setContentSize(NSSize(width: MenuBarPopover.width, height: store.contentHeight))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let frames = UILintStore.shared.items.values.filter { inGroup($0, "menuBarRows") }
          .map(frame).sorted { $0.minY < $1.minY }
        let expected = P.rowHeight(store.rows[0]) + P.expansionHeight(store.rows[0])
        expect(frames.first.map { abs($0.height - expected) <= 1 } == true,
          "Popover row did not reserve its final height during animation")
        let reveal = UILintStore.shared.items.values.filter { inGroup($0, "menuBarActionReveal") }.map(frame)
        expect(reveal.contains { abs($0.height - progress * P.expandedHeight) <= 1 },
          "Popover action clipping did not follow animation progress \(progress)")
        expect(frames.last.map { abs($0.maxY + 12 + MenuBarPopover.footerHeight - store.contentHeight) <= 1 } == true,
          "Popover animation leaves an empty band above the footer")
      }
      store.reduceMotion = true
      store.motion.amounts = [store.rows[0].id: 0.5]
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      host.layoutSubtreeIfNeeded()
      let reducedReveal = UILintStore.shared.items.values.filter { inGroup($0, "menuBarActionReveal") }.map(frame)
      expect(reducedReveal.contains { abs($0.height - P.expandedHeight) <= 1 },
        "Reduce Motion changed action clipping instead of fading")
      store.motion.amounts = [:]
    }
    return failures
  }

  private static func views(in root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views(in: $0) } }

  private static func hostedLayoutFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    func views(in root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views(in: $0) } }
    let full = MenuBarPopoverPreviewData.sixAccountSnapshot
    expect(full.accounts.map(P.lineCount) == [2, 2, 1, 2, 2, 2],
      "Preview rows do not cover consistent service windows and the Weekly-only plan")

    for (accounts, screen) in [
      (Array(full.accounts.prefix(1)), CGFloat(900)), (Array(full.accounts.prefix(2)), 900),
      (full.accounts, 900), (Array(repeating: full.accounts[0], count: 20), 900),
      (Array(full.accounts.prefix(1)), 251.25), (full.accounts, 250),
    ] {
      let store = MenuBarPopoverStore(
        snapshot: MenuBarSnapshot(accounts: accounts),
        actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }),
        visibleScreenHeight: screen)
      let expected = AIManagerStatusItemController.contentSize(accounts: accounts, visibleScreenHeight: screen)
      let host = NSHostingView(rootView: MenuBarPopover(store: store))
      let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: expected), styleMask: .borderless, backing: .buffered,
        defer: false)
      window.contentView = host
      host.frame = NSRect(origin: .zero, size: expected)
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      expect(abs(host.fittingSize.height - expected.height) < 1 && host.fittingSize.width == 360,
        "Hosted popover does not fit its rows: \(host.fittingSize) vs \(expected)")
      expect(!views(in: host).contains { $0 is NSVisualEffectView },
        "The popover draws its own backdrop instead of the native popover material")
      let rowsHeight = P.listHeight(accounts)
      let cap = floor(screen * 0.8)
      for scroll in views(in: host).compactMap({ $0 as? NSScrollView }) {
        let document = scroll.documentView?.frame.height ?? 0
        let viewport = scroll.contentView.bounds.height
        if rowsHeight + MenuBarPopover.footerHeight <= cap {
          expect(viewport > 0 && document <= viewport + 0.5,
            "Popover scrolls before its rows reach the screen cap: \(document) > \(viewport)")
        } else {
          expect(expected.height == max(cap, MenuBarPopover.minimumHeight) && document > viewport,
            "Popover does not scroll at the 80% cap")
        }
      }
    }

    // Command-O inside the hosted popover opens the main window.
    var opens = 0
    let keyStore = MenuBarPopoverStore(
      snapshot: full, actions: MenuBarPopoverActions(openMainWindow: { opens += 1 }, switchAccount: { _ in }))
    let keyHost = NSHostingView(rootView: MenuBarPopover(store: keyStore))
    let keyWindow = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 360, height: 400), styleMask: .borderless, backing: .buffered,
      defer: false)
    keyWindow.contentView = keyHost
    keyHost.layoutSubtreeIfNeeded()
    if let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
      windowNumber: keyWindow.windowNumber, context: nil, characters: "o",
      charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31) {
      _ = keyHost.performKeyEquivalent(with: event)
    }
    expect(opens == 1, "Command-O does not open the main window from the popover")

    return failures
  }

  /// Rows with a value and no bar (Credits, Balance, Tokens) start their value at the left edge
  /// of the bar column of the same account, not at the right edge. Also renders the dark shot.
  private static func valueAlignmentFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    let now = Date()
    let price = CodexAPIPrice(model: "gpt-5.6-sol", inputPerMillion: 4, cachedInputPerMillion: 0.4, outputPerMillion: 20)
    let codex = MenuBarUsageSnapshot(usedPercentage: 79, secondaryUsedPercentage: 12,
      resetsAt: now.addingTimeInterval(3_600), secondaryResetsAt: now.addingTimeInterval(530_000),
      tokenPeriodLabel: "since reset", tokens: 34_000_000, apiPrice: price,
      primaryMinutes: 300, secondaryMinutes: 10_080, providerWindows: [
        .init(title: "Session", used: 12, resetsAt: now.addingTimeInterval(3_600), minutes: 300),
        .init(title: "Weekly", used: 79, resetsAt: now.addingTimeInterval(530_000), minutes: 10_080),
        .init(title: "Credits", used: nil, resetsAt: nil, minutes: nil, balance: "$2,494.68 · 62,367 credits")])
    let droid = MenuBarUsageSnapshot(providerUsage: ProviderUsage(windows: [
      .init(id: "session", title: "5-hour", usedPercent: 10, resetsAt: now.addingTimeInterval(14_000), windowMinutes: 300),
      .init(id: "weekly", title: "Weekly", usedPercent: 20, resetsAt: now.addingTimeInterval(500_000), windowMinutes: 10_080),
      .init(id: "monthly", title: "Monthly", usedPercent: 30, resetsAt: now.addingTimeInterval(1_800_000)),
      .init(id: "factory-core-5h", title: "Core 5-hour", usedPercent: 40, resetsAt: now.addingTimeInterval(9_000), windowMinutes: 300),
      .init(id: "factory-core-7d", title: "Core weekly", usedPercent: 50, resetsAt: now.addingTimeInterval(400_000), windowMinutes: 10_080),
      .init(id: "factory-core-monthly", title: "Core monthly", usedPercent: 60, resetsAt: now.addingTimeInterval(1_700_000))],
      cost: UsageCost(balance: 0, period: "Extra usage balance")))!
    let balanceOnly = MenuBarUsageSnapshot(usedPercentage: nil, balanceText: "$12.40")
    func account(_ name: String, _ usage: MenuBarUsageSnapshot, _ provider: ProviderID) -> MenuBarAccountSnapshot {
      MenuBarAccountSnapshot(id: UUID(), identity: name, detail: "", isVerified: true, isActive: false,
        usage: usage, providerID: provider, identityIsFormatted: true)
    }
    let accounts = [account("grace@example.test", codex, .codex), account("ada@example.test", droid, .droid),
      account("go@example.test", balanceOnly, ProviderID(rawValue: "opencodego"))]
    let wasRecording = uiLintRecording(true)
    defer { uiLintRecording(wasRecording) }
    // Codex expanded (Credits, Tokens), then Droid expanded (Balance, Core heading); a fresh store
    // for each, so an earlier host never records again.
    for (index, file) in [(0, "popover-values-dark.png"), (1, "popover-droid-dark.png")] {
    let store = MenuBarPopoverStore(snapshot: MenuBarSnapshot(accounts: accounts),
      actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }, openTool: { _ in }),
      visibleScreenHeight: 2_000)
    store.reduceMotion = true
    store.toggleExpanded(store.rows[index])
    let size = NSSize(width: MenuBarPopover.width, height: store.contentHeight)
    UILintStore.shared.items.removeAll()
    UILintStore.shared.appearance = NSAppearance(named: .darkAqua)!
    let host = NSHostingView(rootView: MenuBarPopover(store: store)
      .background(Color(nsColor: .windowBackgroundColor)).renderScaled())
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = host
    host.frame = NSRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    host.layoutSubtreeIfNeeded()
    if let path = ProcessInfo.processInfo.environment["AI_MANAGER_POPOVER_SHOTS"], let png = RenderScale.png(of: host) {
      let directory = URL(fileURLWithPath: path)
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? png.write(to: directory.appendingPathComponent(file))
    }
    let items = Array(UILintStore.shared.items.values)
    UILintStore.shared.items.removeAll()
    func minXs(_ group: String) -> [CGFloat] {
      items.filter { ($0["tags"] as? [[String: Any]] ?? []).contains { $0["group"] as? String == group } }
        .compactMap { ($0["frame"] as? [String: Any])?["x"] as? NSNumber }.map { CGFloat(truncating: $0) }
    }
    let account = accounts[index]
    let bars = minXs(P.barGroup(account)), values = minXs(P.valueGroup(account))
    // Codex: Credits and Tokens values; Droid: Balance. Both have bar rows in the same block.
    expect(values.count == (account.providerID == .codex ? 2 : 1) && !bars.isEmpty,
      "\(account.identity) drew \(values.count) value rows and \(bars.count) bars")
    expect(values.allSatisfy { abs($0 - bars[0]) < 0.5 } && bars.allSatisfy { abs($0 - bars[0]) < 0.5 },
      "\(account.identity) values start at \(values) but its bars start at \(bars)")
    }
    return failures
  }

  /// Shared inset, footer order, check column, Sign in alignment, hover reach, and the token line.
  private static func polishFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    // One inset from the popover edge for the group headers, rows, separators, and footer; the
    // right side gives up the scroll bar gutter that already lies inside it.
    expect(P.inset == 12 && P.rowPaddingH == P.inset && P.trailingInset == P.inset - AIMScroller.gutter,
      "Group headers, rows, and footer do not share the footer's 12 pt inset")
    // The check column is a tile wide; every name starts after it, check or not.
    expect(P.textIndent == P.tileSize + P.tileSpacing && P.textIndent == 24, "The check column indent changed")
    // Sign in is bottom-aligned: on the subtitle line collapsed, level with the 24 pt action
    // buttons (centered in their 40 pt band) expanded.
    expect(P.signInBottomInset(expansion: 0) == P.rowPaddingV
      && P.signInBottomInset(expansion: 1) == (P.expandedHeight - P.signInHeight) / 2
      && P.signInHeight == 24, "Sign in is not bottom-aligned with the row content and action buttons")
    // The hover reaches midway between the earlier 10 pt and 2 pt above the first line, which
    // is the row's own top edge: never into the group header.
    expect(P.hoverReach == (10 + 2) / 2 && P.rowPaddingV - P.hoverReach == 0, "Hover fill top reach changed")

    failures.append(contentsOf: hoverFailures())

    // Clearer text (#208): the picked greys, against the popover's own surface.
    for (name, hex, surface) in [(NSAppearance.Name.aqua, 0x66666B, NSColor.white),
      (.darkAqua, 0xB0B0B5, NSColor(MenuBarPopover.darkSurface))] {
      NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
        func luminance(_ color: NSColor) -> CGFloat {
          let rgb = color.usingColorSpace(.sRGB)!
          func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
          return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let ink = NSColor(P.quietInk).usingColorSpace(.sRGB)!
        let parts = [ink.redComponent, ink.greenComponent, ink.blueComponent].map { Int(($0 * 255).rounded()) }
        expect(parts == [hex >> 16 & 0xFF, hex >> 8 & 0xFF, hex & 0xFF], "\(name.rawValue) popover grey is \(parts)")
        let pair = [luminance(ink), luminance(surface)].sorted()
        expect((pair[1] + 0.05) / (pair[0] + 0.05) >= 4.5, "\(name.rawValue) popover grey is under 4.5:1")
      }
    }

    // Token row: compact numbers, label "Tokens", one value line "34M since reset · ≈$68 API".
    expect(P.compactTokens(24_100_000) == "24.1M" && P.compactTokens(24_000_000) == "24M"
      && P.compactTokens(950) == "950" && P.compactTokens(3_200) == "3.2K"
      && P.compactTokens(999_950) == "1M" && P.compactTokens(1_250_000_000) == "1.3B",
      "Token counts are not compact")
    let price = CodexAPIPrice(model: "gpt-5.6-sol", inputPerMillion: 4, cachedInputPerMillion: 0.4, outputPerMillion: 20)
    let long = MenuBarUsageSnapshot(usedPercentage: 10, tokenPeriodLabel: "since reset", tokens: 24_100_000, apiPrice: price)
    let short = MenuBarUsageSnapshot(usedPercentage: 10, tokenPeriodLabel: "since reset", tokens: 24_100_000)
    expect(P.tokenCaption(short) == "24.1M since reset" && P.tokenLabel == "Tokens",
      "A token line without an API price is not one plain value: \(P.tokenCaption(short) ?? "nil")")
    expect(P.tokenCaption(long)?.hasPrefix("24.1M since reset · ≈") == true
      && P.tokenCaption(long)?.hasSuffix(" API") == true && P.tokenCaption(long)?.contains("\n") == false,
      "A token line with a price is not one value: \(P.tokenCaption(long) ?? "nil")")

    // Footer order, left to right: Open Switch, Refresh, Quit, Settings (also the keyboard
    // and accessibility order, which follow the view order).
    // The footer view builds its buttons from P.footerOrder, so the data is the order.
    expect(P.footerOrder == [.openSwitch, .refresh, .quit, .settings],
      "Footer order is not Open Switch, Refresh, Quit, Settings: \(P.footerOrder)")
    return failures
  }

  /// One lit row at a time: no blink in the gap between rows, none over a header, and the right row
  /// after a jump, a scroll, or a row that opens under a still pointer.
  private static func hoverFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    let accounts = [ProviderID.codex, .codex, .codex, .claudeCode, .claudeCode].enumerated().map { index, provider in
      MenuBarAccountSnapshot(id: UUID(), identity: "hover-\(index)", detail: "", isVerified: true, isActive: false,
        usage: MenuBarUsageSnapshot(usedPercentage: 20), providerID: provider)
    }
    let ids = accounts.map(\.id)
    let layout = MenuBarRowLayout(accounts), entries = layout.entries
    let opened = MenuBarRowLayout(accounts) { $0.id == ids[0] ? P.expansionHeight($0) : 0 }
    expect(entries.map(\.id) == ids, "The hover layout lost or reordered a row")
    guard entries.count == 5 else { return failures }
    for (rows, expanded) in [(entries, UUID?.none), (opened.entries, UUID?.some(ids[0]))] {
      expect(rows[4].hoverEnd - P.hoverOverhang + MenuBarRowLayout.edgeInset
        == P.listHeight(accounts, expandedID: expanded), "The hover layout and the list height disagree")
    }

    let hover = MenuBarRowHover()
    hover.update(layout)
    // Down the first group in 1 pt steps, gaps included: always lit, and each row lights once.
    var seen: [UUID?] = []
    for y in stride(from: entries[0].minY, to: entries[2].hoverEnd, by: 1) {
      hover.point(CGPoint(x: 100, y: y))
      if seen.last != .some(hover.hoveredID) { seen.append(hover.hoveredID) }
    }
    expect(seen == [ids[0], ids[1], ids[2]], "The highlight blinks between rows: \(seen.count) changes")
    // Rapid jumps, both ways, land on the row under the pointer.
    for index in [4, 0, 3, 1, 4, 2] {
      hover.point(CGPoint(x: 100, y: entries[index].minY + 1))
      expect(hover.hoveredID == ids[index], "A fast jump to row \(index) lights another row")
    }
    hover.point(CGPoint(x: 100, y: entries[3].minY - 1))
    expect(hover.hoveredID == nil, "A service header lights a row")

    let still = CGPoint(x: 100, y: entries[1].minY + 1)
    hover.point(still)
    hover.scroll(to: entries[2].minY - entries[1].minY)
    expect(hover.hoveredID == ids[2], "A scroll keeps the old row lit under a still pointer")
    hover.scroll(to: 0)
    hover.update(opened)
    expect(hover.hoveredID == ids[0], "Opening a row keeps the row that moved away lit")
    hover.point(nil)
    hover.update(layout)
    expect(hover.hoveredID == nil, "A row lights again after the pointer left")
    expect(P.hoverDuration == 0.15, "The popover hover fade is not 150 ms")
    return failures
  }

  private static func statusItemFailures() -> [String] {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      if !condition() { failures.append(message) }
    }
    let domain = "Switch.MenuBarPercentage.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: domain) else { return ["Menu-bar test store is unavailable"] }
    defer { defaults.removePersistentDomain(forName: domain) }
    defaults.removePersistentDomain(forName: domain)

    let snapshot = MenuBarPopoverPreviewData.snapshot
    let controller = AIManagerStatusItemController(
      snapshot: snapshot, defaults: defaults,
      actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }))
    expect(controller.isPresent && controller.usesPopover, "Status item is missing or uses a static menu")
    expect(controller.popoverContentSize.width == 360, "Hosted popover changed its fixed width")
    expect(!controller.hasPopoverHost, "A closed popover keeps its SwiftUI host alive")
    expect(controller.statusTitle == "58% 82%", "Status item includes an account without a limit")
    expect(controller.statusAccessibilityLabel.contains("needs sign-in"), "Tray does not name the signed-out account")

    let hiddenAccount = MenuBarAccountSnapshot(
      id: UUID(), identity: "hidden@example.test", detail: "", isVerified: true, isActive: false,
      usage: MenuBarUsageSnapshot(usedPercentage: 42), showsUsage: false)
    controller.update(snapshot: MenuBarSnapshot(accounts: [hiddenAccount]))
    expect(controller.statusTitle.isEmpty, "A hidden account still appears in the status item")

    let enabled = (0..<8).map { index in
      MenuBarAccountSnapshot(
        id: UUID(), identity: "account-\(index)@example.test", detail: "",
        isVerified: true, isActive: index == 5,
        usage: MenuBarUsageSnapshot(usedPercentage: index * 10),
        showsUsage: index != 1, providerID: index == 2 || index == 5 ? .claudeCode : .codex)
    }
    let capped = MenuBarSnapshot(accounts: enabled)
    expect(capped.statusAccounts.map(\.id) == [0, 3, 4, 6, 7, 2].map { enabled[$0].id },
      "Tray quotas do not take the first six enabled accounts after service grouping")
    controller.update(snapshot: capped)
    expect(controller.statusTitle == "100% 70% 60% 40% 30% 80%", "Tray quota order or meaning changed")
    expect(controller.statusAccessibilityLabel.contains("Claude Code, \(enabled[2].identity), 80% left")
      && !controller.statusAccessibilityLabel.contains(enabled[1].identity),
      "Status button does not describe only the displayed accounts")
    defaults.set(true, forKey: UsagePercentagePreferences.showsUsedKey)
    controller.update(snapshot: capped)
    expect(controller.statusTitle == "0% 30% 40% 60% 70% 20%", "Tray percentages do not switch from left to used")
    defaults.set(false, forKey: UsagePercentagePreferences.showsUsedKey)

    let ordered = MenuBarSnapshot(accounts: enabled, serviceOrder: [.claudeCode])
    expect(ordered.statusAccountGroups.map { $0[0].providerID } == [.claudeCode, .codex]
      && ordered.statusAccounts.map(\.id) == [2, 5, 0, 3, 4, 6].map { enabled[$0].id },
      "Service order does not apply before the tray cap, or changes account order")
    expect(P.groups(ordered.orderedAccounts).map { $0[0].providerID } == [.claudeCode, .codex],
      "Popover groups do not follow the tray service order")
    let hiddenService = MenuBarSnapshot(accounts: enabled, serviceOrder: [.claudeCode], hiddenServices: [.claudeCode])
    expect(hiddenService.statusAccounts.map(\.id) == [0, 3, 4, 6, 7].map { enabled[$0].id },
      "A hidden service consumes tray slots or leaves one account visible")
    let hiddenStore = MenuBarPopoverStore(snapshot: hiddenService, actions:
      MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), defaults: defaults)
    expect(hiddenStore.rows.map(\.id) == [2, 5, 0, 3, 4, 6, 7].map { enabled[$0].id },
      "Hiding a service removes its enabled accounts from the popover or changes their order")
    let hiddenMissingUsage = MenuBarAccountSnapshot(id: UUID(), identity: "hidden-service", detail: "",
      isVerified: false, isActive: false, providerID: .claudeCode)
    controller.update(snapshot: MenuBarSnapshot(accounts: enabled + [hiddenMissingUsage], hiddenServices: [.claudeCode]))
    expect(!controller.statusAccessibilityLabel.contains(hiddenMissingUsage.identity)
      && !controller.statusAccessibilityLabel.contains("Claude Code"),
      "A hidden service remains in the tray tooltip")
    controller.update(snapshot: ordered)
    expect(controller.statusTitle == "80% 50% 100% 70% 60% 40%",
      "The tray image groups do not follow service order")

    let hiddenRows = MenuBarSnapshot(accounts: enabled, hiddenAccounts: [enabled[0].id, enabled[2].id])
    expect(hiddenRows.statusAccounts.map(\.id) == [3, 4, 6, 7, 5].map { enabled[$0].id },
      "A hidden account consumes a tray slot, or hiding changes the other accounts")
    let hiddenRowsStore = MenuBarPopoverStore(snapshot: hiddenRows, actions:
      MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), defaults: defaults)
    expect(hiddenRowsStore.rows.map(\.id) == [0, 3, 4, 6, 7, 2, 5].map { enabled[$0].id },
      "Hiding an account from the tray removes or moves its popover row")
    let single = MenuBarSnapshot(accounts: enabled, onePerService: true)
    expect(single.statusAccounts.map(\.id) == [0, 5].map { enabled[$0].id },
      "One account per service does not take the default account, else the first one")
    expect(MenuBarSnapshot(accounts: enabled, hiddenAccounts: [enabled[5].id], onePerService: true)
      .statusAccounts.map(\.id) == [0, 2].map { enabled[$0].id },
      "One account per service picks a hidden account instead of the next one")
    controller.update(snapshot: single)
    expect(controller.statusTitle == "100% 50%" && !controller.statusAccessibilityLabel.contains(enabled[3].identity),
      "The tray shows more than one account of a service with One account per service on")
    let toggled = UUID()
    MenuBarServicePreferences.toggleAccountVisibility(toggled, defaults: defaults)
    expect(MenuBarServicePreferences.hiddenAccounts(defaults: defaults) == [toggled],
      "The account eye does not save the hidden account")
    MenuBarServicePreferences.toggleAccountVisibility(toggled, defaults: defaults)
    expect(MenuBarServicePreferences.hiddenAccounts(defaults: defaults).isEmpty,
      "The account eye does not show the account again")

    for provider in [ProviderID(rawValue: "devin"), .droid] {
      let pair = (0..<2).map { index in
        MenuBarAccountSnapshot(id: UUID(), identity: "saved-\(index)", detail: "", isVerified: true,
          isActive: index == 0, usage: MenuBarUsageSnapshot(usedPercentage: 20 + index), providerID: provider)
      }
      let saved = MenuBarSnapshot(accounts: pair)
      let savedStore = MenuBarPopoverStore(snapshot: saved, actions:
        MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), defaults: defaults)
      expect(saved.statusAccountGroups.count == 1 && saved.statusAccountGroups[0].map(\.id) == pair.map(\.id)
        && savedStore.rows.map(\.id) == pair.map(\.id),
        "Two saved \(provider.rawValue) accounts do not both appear in the tray and popover")
    }
    let mixed = (0..<7).map { index in
      MenuBarAccountSnapshot(id: UUID(), identity: "mixed-\(index)", detail: "", isVerified: true,
        isActive: index == 0, usage: MenuBarUsageSnapshot(usedPercentage: index * 10),
        providerID: index == 0 || index == 6 ? .droid : .codex)
    }
    let mixedSnapshot = MenuBarSnapshot(accounts: mixed)
    let mixedStore = MenuBarPopoverStore(snapshot: mixedSnapshot, actions:
      MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), defaults: defaults)
    expect(mixedSnapshot.statusAccounts.map(\.id) == [0, 6, 1, 2, 3, 4].map { mixed[$0].id }
      && mixedSnapshot.statusAccountGroups.first?.count == 2,
      "The tray cap removes the second Droid account before service grouping")
    expect(mixedStore.rows.map(\.id) == [0, 6, 1, 2, 3, 4, 5].map { mixed[$0].id },
      "The popover omits a saved account beyond the six-account tray limit")

    let providers: [ProviderID] = [.codex, .claudeCode, .droid]
    defaults.set([ProviderID.claudeCode.rawValue, ProviderID.claudeCode.rawValue, "unknown-service"],
      forKey: MenuBarServicePreferences.orderKey)
    expect(MenuBarServicePreferences.orderedProviders(providers, defaults: defaults) == [.claudeCode, .codex, .droid],
      "New services do not append in saved order, or a stored service repeats")
    MenuBarServicePreferences.move(.droid, to: .claudeCode, in: providers, defaults: defaults)
    expect(MenuBarServicePreferences.orderedProviders(providers, defaults: UserDefaults(suiteName: domain)!)
      == [.droid, .claudeCode, .codex], "Service order does not persist after a move")
    MenuBarServicePreferences.move(.droid, to: .codex, in: providers, defaults: defaults)
    expect(MenuBarServicePreferences.orderedProviders(providers, defaults: defaults) == [.claudeCode, .codex, .droid],
      "Moving a service down does not take the target's position")
    let beforeNoOp = defaults.stringArray(forKey: MenuBarServicePreferences.orderKey)
    MenuBarServicePreferences.move(.codex, to: .codex, in: providers, defaults: defaults)
    MenuBarServicePreferences.move(ProviderID(rawValue: "foreign"), to: .codex, in: providers, defaults: defaults)
    MenuBarServicePreferences.move(.codex, to: ProviderID(rawValue: "foreign"), in: providers, defaults: defaults)
    expect(defaults.stringArray(forKey: MenuBarServicePreferences.orderKey) == beforeNoOp,
      "An unchanged or foreign service drop writes a new order")

    mixedStore.updateServiceOrder([.codex, .droid])
    expect(mixedStore.rows.first?.providerID == .codex, "The live reorder fixture does not start with Codex")
    let drag = ServiceReorderState()
    drag.frames = [.claudeCode: CGRect(x: 0, y: 0, width: 100, height: 20),
      .codex: CGRect(x: 0, y: 30, width: 100, height: 20), .droid: CGRect(x: 0, y: 60, width: 100, height: 20)]
    let beforeDrag = MenuBarServicePreferences.order(defaults: defaults)
    drag.update(.droid, translation: -70, providers: providers, reduceMotion: true, defaults: defaults)
    mixedStore.updateServiceOrder(drag.order)
    expect(MenuBarServicePreferences.order(defaults: defaults) == beforeDrag,
      "A service gesture saves before release")
    expect(mixedStore.snapshot.serviceOrder.prefix(3) == [.droid, .claudeCode, .codex]
      && mixedStore.rows.first?.providerID == .droid, "The popover does not render a live move in the same call")
    drag.end(reduceMotion: true, defaults: defaults)
    expect(drag.source == nil && MenuBarServicePreferences.orderedProviders(providers, defaults: defaults) == [.droid, .claudeCode, .codex]
      && MenuBarServicePreferences.order(defaults: defaults).contains(ProviderID(rawValue: "unknown-service")),
      "A service release does not end and save its gesture")
    drag.update(.codex, translation: -70, providers: providers, reduceMotion: true, defaults: defaults)
    drag.cancel()
    expect(drag.source == nil && drag.order == [.droid, .claudeCode, .codex]
      && MenuBarServicePreferences.orderedProviders(providers, defaults: defaults) == drag.order,
      "A cancelled service gesture saves or retains its identity")

    MenuBarServicePreferences.toggleVisibility(.droid, defaults: defaults)
    expect(!MenuBarServicePreferences.showsInTray(.droid, defaults: UserDefaults(suiteName: domain)!)
      && MenuBarServicePreferences.showsInTray(.codex, defaults: defaults),
      "Service visibility does not persist independently")
    MenuBarServicePreferences.toggleVisibility(.droid, defaults: defaults)
    expect(MenuBarServicePreferences.showsInTray(.droid, defaults: defaults), "A hidden service cannot return to the tray")

    controller.update(snapshot: snapshot)
    let size = controller.popoverContentSize
    controller.updateAppearance(NSAppearance(named: .darkAqua))
    expect(controller.popoverContentSize == size, "Dark appearance changed the popover geometry")
    controller.updateAppearance(NSAppearance(named: .aqua))
    expect(controller.popoverContentSize == size, "Light appearance changed the popover geometry")
    controller.updateAppearance(nil)

    controller.update(snapshot: .empty)
    expect(controller.statusTitle.isEmpty, "Status item is not icon-only without accounts")
    return failures
  }
}

/// Expands and collapses a row in an offscreen window that follows the popover's resize hook, and
/// records one sample per layout step: interval between steps, main-thread time, window resizes.
@MainActor
enum PopoverMotionCheck {
  struct Report {
    var frames = 0, hitches = 0, resizes = 0
    var maxInterval = 0.0, maxWork = 0.0, totalWork = 0.0, refresh = 0.0, duration = 0.0
    var summary: String {
      String(format: "frames=%d expected=%d maxInterval=%.1fms hitches=%d(>1.5x %.1fms) resizes=%d maxWork=%.2fms avgWork=%.2fms lowPower=%@",
        frames, Int((duration * refresh).rounded()), maxInterval * 1000, hitches, 1500 / refresh, resizes,
        maxWork * 1000, totalWork / Double(max(frames, 1)) * 1000, ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")
    }
  }

  /// One expansion then one collapse of the first row.
  static func measure() async -> [String: Report] {
    let suite = "switch-popover-motion-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let snapshot = MenuBarPopoverPreviewData.sixAccountSnapshot
    let store = MenuBarPopoverStore(snapshot: snapshot,
      actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), visibleScreenHeight: 2_000, defaults: defaults)
    let size = NSSize(width: MenuBarPopover.width, height: store.contentHeight)
    let hostingController = NSHostingController(rootView: MenuBarPopover(store: store))
    hostingController.sizingOptions = []
    let host = hostingController.view
    // A clear, click-through window made on the main display, so its display link follows that
    // display's refresh; HiddenHarness then parks it off screen. It never becomes key.
    let window = NSWindow(contentRect: NSRect(origin: NSScreen.main?.frame.origin ?? .zero, size: size),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentViewController = hostingController
    window.setContentSize(size)
    if AppearanceOverride.mode == "dark" { window.appearance = NSAppearance(named: .darkAqua) }
    else if AppearanceOverride.mode == "light" { window.appearance = NSAppearance(named: .aqua) }
    print("POPOVER_PROBE appearance=\(window.effectiveAppearance.name.rawValue)")
    HiddenHarness.orderIn(window)
    store.clockView = host
    store.animatesLayout = true
    let refresh = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
    var report = Report(refresh: refresh, duration: 0.25)
    var last: CFTimeInterval?
    store.didChangeLayout = {
      let start = CACurrentMediaTime()
      let height = store.contentHeight
      if window.contentLayoutRect.height != height { report.resizes += 1; window.setContentSize(NSSize(width: size.width, height: height)) }
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
      let end = CACurrentMediaTime()
      if let last { report.maxInterval = max(report.maxInterval, start - last); if start - last > 1.5 / refresh { report.hitches += 1 } }
      last = start
      report.frames += 1
      report.maxWork = max(report.maxWork, end - start)
      report.totalWork += end - start
    }
    func run() async -> Report {
      report = Report(refresh: refresh, duration: 0.25)
      last = nil
      store.toggleExpanded(snapshot.accounts[0])
      try? await Task.sleep(for: .milliseconds(600))
      return report
    }
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    try? await Task.sleep(for: .milliseconds(300))
    precondition(window.contentLayoutRect.size == size && host.bounds.size == size,
      "Popover probe must finish initial layout before timing expansion")
    let expand = await run()
    let collapse = await run()
    window.close()
    return ["expand": expand, "collapse": collapse]
  }

  /// Regression check: the 250 ms motion follows the display (at least 80% of its frames, which a
  /// 16 ms timer fails with about 45%), and no more than a third of the gaps pass 1.5 refresh
  /// intervals. The window never resizes more than once per frame.
  static func failures() async -> [String] {
    guard NSScreen.main != nil else { return [] }
    var failures: [String] = []
    for (name, report) in await measure() {
      print("POPOVER_MOTION \(name) \(report.summary)")
      let expected = Int((report.duration * report.refresh).rounded())
      if report.frames * 5 < expected * 4 || report.hitches * 3 > report.frames || report.resizes > report.frames {
        failures.append("Popover \(name) drops frames: \(report.summary)")
      }
    }
    return failures
  }
}

/// Drives the production views through window-local AppKit events, without a desktop input driver.
@MainActor
enum ServiceInteractionCheck {
  private final class TestWindow: NSWindow {
    private var eventLocation = NSPoint(x: -1, y: -1)
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // AppKit's window-local pointer queries follow the last in-process event.
    override var mouseLocationOutsideOfEventStream: NSPoint { eventLocation }
    override func sendEvent(_ event: NSEvent) {
      eventLocation = event.locationInWindow
      super.sendEvent(event)
    }
  }

  private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
  }

  private enum Surface: String, CaseIterable { case popover, accounts, detail }

  static func failures() async -> [String] {
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    print("SERVICE_INTERACTION_FRONT before=\(front ?? -1)")
    let defaults = UserDefaults.standard
    let savedOrder = defaults.object(forKey: MenuBarServicePreferences.orderKey)
    let savedHidden = defaults.object(forKey: MenuBarServicePreferences.hiddenKey)
    defer {
      defaults.set(savedOrder, forKey: MenuBarServicePreferences.orderKey)
      defaults.set(savedHidden, forKey: MenuBarServicePreferences.hiddenKey)
      print("SERVICE_INTERACTION_FRONT after=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")
    }
    var failures: [String] = []
    for surface in Surface.allCases {
      do {
        try await run(surface)
      } catch {
        failures.append("\(surface.rawValue): \(error)")
        if NSApp.isActive { break }
      }
    }
    failures += await hitAreaFailures()
    return failures
  }

  /// `AIMSmallButton` makes a 16 pt icon clickable a few points outside its drawing, and no further.
  private static func hitAreaFailures() async -> [String] {
    var clicks = 0, failures: [String] = []
    // The icon spans 42 to 58 of a 100 pt wide window; with 4 pt more it takes clicks from 38 to 62.
    for (grow, x, wanted) in [(CGFloat(0), CGFloat(50), 1), (0, 60, 0), (4, 60, 1), (4, 40, 1), (4, 65, 0)] {
      clicks = 0
      let button = AIMSmallButton(grow: grow) { clicks += 1 } label: { Color.red.frame(width: 16, height: 16) }
        .buttonStyle(.plain)
      let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
        styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      window.contentViewController = NSHostingController(rootView: button.frame(width: 100, height: 100))
      window.setContentSize(NSSize(width: 100, height: 100))
      HiddenHarness.orderIn(window)
      defer { window.close() }
      try? await Task.sleep(for: .milliseconds(200))
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 50), modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
          eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { continue }
        window.sendEvent(event)
      }
      try? await Task.sleep(for: .milliseconds(100))
      if clicks != wanted { failures.append("hit area \(grow) pt, click at \(x): \(clicks) clicks, wanted \(wanted)") }
    }
    return failures
  }

  private static func run(_ surface: Surface) async throws {
    func require(_ condition: Bool, _ message: String) throws {
      if !condition { throw CheckFailure(description: message) }
    }
    let defaults = UserDefaults.standard
    defaults.removeObject(forKey: MenuBarServicePreferences.orderKey)
    defaults.removeObject(forKey: MenuBarServicePreferences.hiddenKey)
    let model = AccountViewModel(scenario: .demo)
    let snapshot = MenuBarPopoverPreviewData.sixAccountSnapshot
    let store = MenuBarPopoverStore(snapshot: snapshot,
      actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }))
    let accounts = surface == .accounts
    let size = surface == .popover ? NSSize(width: MenuBarPopover.width, height: store.contentHeight)
      : NSSize(width: 880, height: 850)
    let provider = ProviderID(rawValue: "cursor")
    let barKey = MenuBarBarPreferences.key(provider)
    let savedBars = defaults.object(forKey: barKey)
    defer { if surface == .detail { defaults.set(savedBars, forKey: barKey) } }
    let root: AnyView
    switch surface {
    case .accounts:
      var seen: Set<ProviderID> = []
      let fixtures = (model.status?.accounts ?? []).filter {
        seen.count < 3 && seen.insert($0.identity.providerID).inserted
      }
      model.status = ManagerStatus(accounts: fixtures, defaultAccountID: nil,
        sharedRoot: model.paths.sharedRoot, pendingRecovery: [])
      root = AnyView(AccountsPage(model: model, query: ""))
    case .popover:
      root = AnyView(MenuBarPopover(store: store))
    case .detail:
      guard let fixture = model.status?.accounts.first(where: { $0.identity.providerID == provider }) else {
        throw CheckFailure(description: "Missing synthetic Cursor account")
      }
      MenuBarBarPreferences.set(.init(order: ["This cycle credits", "Balance"], pickList: true), for: provider)
      root = AnyView(ProviderAccountDetail(account: fixture, model: model, delete: {}))
    }
    let controller = NSHostingController(rootView: root)
    controller.sizingOptions = []
    let host = controller.view
    guard let screen = NSScreen.main else { throw CheckFailure(description: "No main display") }
    let window = TestWindow(contentRect: NSRect(origin: screen.frame.origin, size: size),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.acceptsMouseMovedEvents = true
    window.contentViewController = controller
    window.setContentSize(size)
    HiddenHarness.orderIn(window)
    defer { window.close() }

    func safety() throws {
      // The owner may switch apps during a run; only this test host taking the front is a failure.
      try require(NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier,
        "The acceptance app became the front app")
      try require(!NSApp.isActive && !window.isKeyWindow && !window.isMainWindow
        && !window.canBecomeKey && !window.canBecomeMain && window.ignoresMouseEvents && window.alphaValue == 0,
        "The acceptance window took focus or desktop input")
    }
    func views(_ view: NSView) -> [NSView] {
      [view] + view.subviews.flatMap(views)
    }
    func rows(_ prefix: String) -> [(id: String, frame: NSRect)] {
      views(host).compactMap { view in
        guard let id = view.identifier?.rawValue, id.hasPrefix(prefix) else { return nil }
        return (String(id.dropFirst(prefix.count)), view.convert(view.bounds, to: nil))
      }.sorted { $0.frame.midY > $1.frame.midY }
    }
    func headers() -> [(id: String, frame: NSRect)] { rows("service-header-") }
    func eyes() throws -> [String: NSBitmapImageRep] {
      var result: [String: NSBitmapImageRep] = [:]
      for view in views(host) {
        guard let id = view.identifier?.rawValue, id.hasPrefix("service-eye-") else { continue }
        let rect = view.convert(view.bounds, to: host)
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: rect) else {
          throw CheckFailure(description: "Cannot capture eye: \(id)")
        }
        host.cacheDisplay(in: rect, to: bitmap)
        result[String(id.dropFirst("service-eye-".count))] = bitmap
      }
      return result
    }
    func changedPixels(_ before: NSBitmapImageRep, _ after: NSBitmapImageRep) -> Int {
      guard before.pixelsWide == after.pixelsWide, before.pixelsHigh == after.pixelsHigh else { return Int.max }
      var count = 0
      for y in 0..<before.pixelsHigh { for x in 0..<before.pixelsWide {
        guard let a = before.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
          let b = after.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        if abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
          + abs(a.blueComponent - b.blueComponent) > 0.12 { count += 1 }
      } }
      return count
    }
    func settle(_ milliseconds: Int = 300) async throws {
      try await Task.sleep(for: .milliseconds(milliseconds))
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
      try safety()
    }
    var tracking: [(NSView, NSView.TrackingRectTag)] = []
    defer { for (view, tag) in tracking { view.removeTrackingRect(tag) } }
    func hover(_ point: NSPoint, entered: Bool) throws {
      try safety()
      if entered {
        for view in views(host) where view.identifier?.rawValue.hasPrefix("service-header-") == true {
          guard view.bounds.contains(view.convert(point, from: nil)) else { continue }
          tracking.append((view, view.addTrackingRect(view.bounds, owner: view, userData: nil, assumeInside: false)))
        }
        try require(tracking.count == 1, "Hover must enter exactly one real header")
      }
      for (_, tag) in tracking {
        guard let event = NSEvent.enterExitEvent(with: entered ? .mouseEntered : .mouseExited,
          location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: tag,
          userData: nil) else { throw CheckFailure(description: "Cannot create tracking event") }
        window.sendEvent(event)
      }
      if !entered {
        for (view, tag) in tracking { view.removeTrackingRect(tag) }
        tracking.removeAll()
      }
    }
    func send(_ type: NSEvent.EventType, _ point: NSPoint) throws {
      try safety()
      guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: type == .mouseMoved ? 0 : 1,
        pressure: type == .leftMouseUp ? 0 : 1) else { throw CheckFailure(description: "Cannot create \(type)") }
      window.sendEvent(event)
      host.layoutSubtreeIfNeeded()
      _ = headers() // Read the rendered hierarchy after each event.
      try safety()
    }

    try await settle()
    if surface == .detail {
      let cardPrefix = "glance-row-", usagePrefix = "usage-row-"
      func keys(_ prefix: String) -> [String] { rows(prefix).map(\.id) }
      func frame(_ prefix: String, _ key: String) throws -> NSRect {
        guard let frame = rows(prefix).first(where: { $0.id == key })?.frame, !frame.isEmpty else {
          throw CheckFailure(description: "Missing rendered row \(prefix)\(key)")
        }
        return frame
      }
      func drag(_ start: NSPoint, _ end: NSPoint) async throws {
        try send(.leftMouseDown, start)
        for step in 1...10 {
          let t = CGFloat(step) / 10
          try send(.leftMouseDragged, NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
          try await settle(25)
        }
        try await settle()
      }
      func point(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }
      func saved() -> [String] { MenuBarBarPreferences.choices(for: provider).order }
      let usage = ["Included requests", "This cycle credits", "Balance"]
      let before = ["This cycle credits", "Balance"], reordered = Array(before.reversed())
      let sourceUsage = model.providerUsage
      try require(keys(cardPrefix) == before && keys(usagePrefix) == usage,
        "Unexpected initial rows: card \(keys(cardPrefix)), Usage \(keys(usagePrefix))")
      let second = try frame(cardPrefix, before[1])
      let below = NSPoint(x: second.midX, y: second.minY + 2)
      try await drag(point(try frame(cardPrefix, before[0])), below)
      try require(keys(cardPrefix) == reordered && (try frame(cardPrefix, before[1])).midY > second.midY + 3,
        "The neighboring card row did not move before release")
      try require(saved() == before, "The card saved the reorder before release")
      try send(.leftMouseUp, below)
      try await settle()
      try require(saved() == reordered && keys(cardPrefix) == reordered, "The card did not save its visible order")

      let key = usage[0]
      let firstAfterReorder = try frame(cardPrefix, reordered[0])
      let copyTarget = NSPoint(x: firstAfterReorder.midX, y: firstAfterReorder.maxY - 2)
      try await drag(point(try frame(usagePrefix, key)), copyTarget)
      try require(saved() == reordered, "Usage copied a bar before release")
      try send(.leftMouseUp, copyTarget)
      try await settle()
      let copied = [key] + reordered
      try require(keys(cardPrefix) == copied && saved() == copied,
        "Usage copy expected \(copied), rendered \(keys(cardPrefix)), saved \(saved())")
      try require(keys(usagePrefix) == usage && model.providerUsage == sourceUsage,
        "Copying a Usage bar changed the source rows or their values")

      let outside = point(try frame(usagePrefix, key))
      try await drag(point(try frame(cardPrefix, key)), outside)
      try require(saved() == copied, "Dragging out removed the bar before release")
      try send(.leftMouseUp, outside)
      try await settle()
      try require(keys(cardPrefix) == reordered && saved() == reordered && keys(usagePrefix) == usage,
        "Dropping outside did not remove only the card copy")
      print("SERVICE_INTERACTION_GLANCE reorder=live copy=preserved-source drag-out=removed")
      return
    }
    let initial = headers()
    try require(initial.count >= 3, "Expected at least three rendered services, got \(initial.map(\.id))")
    let baseline = try eyes()
    try require(baseline.count == initial.count, "Missing eye buttons in the rendered hierarchy")
    let first = initial[0], second = initial[1]
    let start = NSPoint(x: first.frame.minX + 45, y: first.frame.midY)
    try hover(start, entered: true)
    try send(.mouseMoved, start)
    try await settle()
    let hovered = try eyes()
    var hoverFailure: String?
    for item in initial {
      let changed = changedPixels(baseline[item.id]!, hovered[item.id]!)
      if !(item.id == first.id ? changed > 10 : changed == 0) {
        hoverFailure = "Hover eye pixels for \(item.id): \(changed)"
      }
    }
    try hover(NSPoint(x: 1, y: 1), entered: false)
    try send(.mouseMoved, NSPoint(x: 1, y: 1))
    try await settle()
    let exited = try eyes()
    try require(initial.allSatisfy { changedPixels(baseline[$0.id]!, exited[$0.id]!) == 0 },
      "An eye remains visible after exit")
    if hoverFailure == nil {
      print("SERVICE_INTERACTION_HOVER \(accounts ? "accounts" : "popover") exclusive=\(first.id) exit=hidden")
    }

    try send(.leftMouseDown, start)
    let distance = first.frame.midY - second.frame.midY + second.frame.height / 2
    for step in 1...12 {
      let point = NSPoint(x: start.x, y: start.y - distance * Double(step) / 12)
      try send(.leftMouseDragged, point)
      try await settle(25)
      let carried = headers().first { $0.id == first.id }
      try require(carried.map { abs($0.frame.midY - point.y) < 3 } == true,
        "The carried header did not follow the event: \(String(describing: carried?.frame)) at \(point)")
      if step == 12 {
        let preview = headers().map(\.id)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        if !accounts { store.update(snapshot: snapshot) }
        try await settle(50)
        try require(headers().map(\.id) == preview, "A background refresh erased the live service order")
      }
    }
    try require(defaults.object(forKey: MenuBarServicePreferences.orderKey) == nil,
      "The service order was saved before release")
    try send(.leftMouseUp, NSPoint(x: start.x, y: start.y - distance))
    try await settle()
    var expected = initial.map(\.id)
    expected.swapAt(0, 1)
    try require(headers().map(\.id) == expected, "Visible order did not change: \(headers().map(\.id))")
    try require(defaults.stringArray(forKey: MenuBarServicePreferences.orderKey) == expected,
      "The temporary defaults did not save the visible order")
    try await settle(2_000)
    try require(headers().map(\.id) == expected
      && defaults.stringArray(forKey: MenuBarServicePreferences.orderKey) == expected,
      "The order reverted after two seconds")
    print("SERVICE_INTERACTION_DRAG \(accounts ? "accounts" : "popover") order=\(expected.joined(separator: ",")) saved=true stable=2s")
    if let hoverFailure { throw CheckFailure(description: hoverFailure) }
  }
}

#if MENU_BAR_CONTRACT
@main
private enum MenuBarContractRunner {
  @MainActor static func main() async {
    NSApplication.shared.setActivationPolicy(.prohibited)
    HiddenHarness.install()
    let failures = await AIManagerMenuBarContract.failures()
    for failure in failures { print("MENU_BAR_CONTRACT_FAIL: \(failure)") }
    if failures.isEmpty { print("MENU_BAR_CONTRACT_PASS") }
    exit(failures.isEmpty ? 0 : 1)
  }
}
#endif
