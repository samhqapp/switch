import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

struct DroidUsageKeyPanel: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  @State private var key = ""
  var body: some View {
    AIMSection("Factory usage key") {
      SecureField("Factory API key", text: $key)
        .textFieldStyle(AIMSheetTextFieldStyle())
        .accessibilityLabel("Factory API key for this Droid account")
      Text("An API key shows usage without opening or decrypting the Droid login.").aimText(.secondary)
      HStack(spacing: AIMTheme.rowSpacing) {
        AIMButton(title: "Save key", disabled: model.isBusy || key.isEmpty) {
          let value = key
          key = ""
          Task { await model.saveDroidUsageKey(accountID: account.id, key: value) }
        }
        AIMButton(title: "Remove key", disabled: model.isBusy || !model.droidUsageKeySaved.contains(account.id)) {
          Task { await model.saveDroidUsageKey(accountID: account.id, key: "") }
        }
      }
    }
    .task(id: account.id) { await model.loadDroidUsageKeyState(accountID: account.id) }
  }
}

/// Provider icon tile used in lists: the brand's full app icon edge to edge on its own background,
/// or its transparent mark with optical padding on the brand's tile color, or the template glyph on
/// a neutral tile for a provider with no official icon. All tiles share one corner radius.
struct ProviderMark: View {
  @Environment(\.colorScheme) private var colorScheme
  let providerID: ProviderID
  var size: CGFloat = 24

  var body: some View {
    Group {
      if let brand = AIManagerBrand.providerBrand(for: providerID),
        let image = AIManagerBrand.providerImage(for: providerID)
      {
        let dark = colorScheme == .dark
        Image(nsImage: image).resizable().scaledToFit()
          .foregroundStyle(Color(hex: (dark ? brand.tint?.dark : brand.tint?.light) ?? 0))
          .padding(brand.fillsTile ? 0 : size * 0.2)
          .frame(width: size, height: size)
          .background(Color(hex: dark ? brand.tile.dark : brand.tile.light))
      } else {
        Image(nsImage: AIManagerBrand.providerIcon(for: providerID))
          .resizable().scaledToFit().padding(size * 0.22)
          .frame(width: size, height: size)
          .foregroundStyle(.primary)
          .background(AIMTheme.chatOtherSurface)
      }
    }
    .frame(width: size, height: size)
    .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
    .aimBorder(AIMTheme.line, in: RoundedRectangle(cornerRadius: size * 0.22))
    .uiLint(.item)
    .accessibilityHidden(true)
  }
}

/// Small monochrome glyph for dense rows.
struct ProviderGlyph: View {
  let providerID: ProviderID
  var size: CGFloat = 14

  var body: some View {
    Image(nsImage: AIManagerBrand.providerIcon(for: providerID))
      .resizable().scaledToFit()
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}

// MARK: - Provider status

/// A small yellow (minor or maintenance) or red (major or critical) dot beside a provider name.
/// Nothing when the provider has no incident or its status is unknown. The tooltip and the
/// accessibility value hold the incident description and how recently it was updated.
struct ProviderStatusDot: View {
  let entry: ProviderStatusEntry?
  var size: CGFloat = 7

  /// Description plus "updated <relative time>", or nil when no dot shows.
  static func text(_ entry: ProviderStatusEntry?, now: Date = Date()) -> String? {
    guard let entry, entry.incident.severity != nil else { return nil }
    return entry.incident.summary(checkedAt: entry.checkedAt, now: now)
  }

  var body: some View {
    if let entry, let severity = entry.incident.severity, let text = Self.text(entry) {
      Circle()
        .fill(severity == .critical ? AIMTheme.red : AIMTheme.amber)
        .frame(width: size, height: size)
        .help(text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Provider status")
        .accessibilityValue(text)
    }
  }
}

// MARK: - Reset time, headline, and row menu

/// A reset line. Click it to flip between the countdown and the exact time, everywhere at once.
/// Hovering shows the other format.
struct ResetTimeText: View {
  let reset: Date
  let now: Date
  let usedPercent: Double?
  @AppStorage(ResetDisplay.exactKey) private var exact = false
  @AppStorage(ResetDisplay.hourFormatKey) private var hourFormat = HourFormat.auto.rawValue

  private func text(exact: Bool) -> String {
    UsageResetLabel.text(
      until: reset, now: now, exact: exact, hourFormat: HourFormat(rawValue: hourFormat) ?? .auto,
      usedPercent: usedPercent)
  }

  var body: some View {
    Text(text(exact: exact))
      .aimText(.secondary)
      .contentShape(Rectangle())
      .onTapGesture { exact.toggle() }
      .help("\(text(exact: exact))\n\(text(exact: !exact))")
      .accessibilityAddTraits(.isButton)
      .accessibilityHint(exact ? "Shows the countdown" : "Shows the exact time")
  }
}

extension View {
  /// Click a usage headline such as "52% left" to flip between left and used everywhere.
  func flipsUsedAndLeft(_ showsUsed: Bool) -> some View {
    self
      .contentShape(Rectangle())
      .onTapGesture {
        UserDefaults.standard.set(!showsUsed, forKey: UsagePercentagePreferences.showsUsedKey)
      }
      .help(showsUsed ? "Click to show the percentage left" : "Click to show the percentage used")
      .accessibilityAddTraits(.isButton)
  }
}

/// Right-click menu of a usage row: hide it, show every hidden row, refresh.
private struct UsageRowMenu: ViewModifier {
  let rowID: String
  let refresh: () -> Void
  @AppStorage private var hiddenRaw: String

  init(accountID: UUID, rowID: String, refresh: @escaping () -> Void) {
    self.rowID = rowID
    self.refresh = refresh
    _hiddenRaw = AppStorage(wrappedValue: "", HiddenUsageRows.key(for: accountID))
  }

  func body(content: Content) -> some View {
    content.contextMenu {
      Button("Hide this row") {
        hiddenRaw = HiddenUsageRows.encode(HiddenUsageRows.parse(hiddenRaw).union([rowID]))
      }
      Button("Show all hidden rows") { hiddenRaw = "" }.disabled(hiddenRaw.isEmpty)
      Divider()
      Button("Refresh usage", action: refresh)
    }
  }
}

extension View {
  func usageRowMenu(accountID: UUID, rowID: String, refresh: @escaping () -> Void) -> some View {
    modifier(UsageRowMenu(accountID: accountID, rowID: rowID, refresh: refresh))
  }
}

/// "2 hidden rows · Show all" under a Usage panel. Nothing when no row is hidden.
struct HiddenUsageRowsNote: View {
  /// Every row id the panel can show, so ids of rows that no longer exist are not counted.
  let rowIDs: [String]
  @AppStorage private var hiddenRaw: String

  init(accountID: UUID, rowIDs: [String]) {
    self.rowIDs = rowIDs
    _hiddenRaw = AppStorage(wrappedValue: "", HiddenUsageRows.key(for: accountID))
  }

  static func text(count: Int) -> String { "\(count) hidden \(count == 1 ? "row" : "rows")" }

  var body: some View {
    let count = HiddenUsageRows.parse(hiddenRaw).intersection(rowIDs).count
    if count > 0 {
      HStack(spacing: AIMTheme.rowSpacing) {
        Text(Self.text(count: count)).aimText(.secondary)
        Spacer(minLength: AIMTheme.rowSpacing)
        AIMButton(title: "Show all") { hiddenRaw = "" }
      }
    }
  }
}

// MARK: - Claude Code activity

/// Today, Yesterday, and the last 30 days of local Claude Code usage across every profile, of
/// Droid's local sessions (`providerID == .droid`), or of any other provider from the token_usage
/// ledger (`accountID` set). Shows nothing for a ledger provider with no usage.
struct ClaudeActivityPanel: View {
  static let title = "Claude Code activity (all profiles)"
  static let droidTitle = "Droid activity (all accounts)"
  static let estimateLabel = "API-equivalent estimate"
  @ObservedObject var model: AccountViewModel
  var providerID: ProviderID = .claudeCode
  /// A ledger provider's account on the detail page.
  var accountID: UUID? = nil

  private var isDroid: Bool { providerID == .droid }
  private var name: String { isDroid ? "Droid" : "Claude Code" }

  /// The provider-wide group when the provider keeps local logs, else this account's own reports.
  static func ledger(
    _ activity: [String: ClaudeActivitySummary], provider: ProviderID, accountID: UUID?
  ) -> (summary: ClaudeActivitySummary, shared: Bool)? {
    if let summary = activity[UsageHistory.sharedAccount(provider.rawValue)], summary.usedThisMonth { return (summary, true) }
    return accountID.flatMap { activity[$0.uuidString.lowercased()] }.flatMap { $0.usedThisMonth ? ($0, false) : nil }
  }

  var body: some View {
    if providerID == .claudeCode || providerID == .droid {
      AIMSection(isDroid ? Self.droidTitle : Self.title) {
        if let summary = isDroid ? model.droidActivity : model.claudeActivity {
          ActivityRows(
            summary: summary,
            note: isDroid
              ? "\(Self.estimateLabel). Covers every Droid session on this Mac, not only this account. A session counts on the day it was last active."
              : "\(Self.estimateLabel). Covers every Claude Code profile on this Mac, not only this account.")
        } else {
          UsageUnavailableRow(
            text: (isDroid ? model.isDroidActivityLoading : model.isClaudeActivityLoading)
              ? "Scanning local \(name) \(isDroid ? "sessions" : "logs")…" : "\(name) activity is not available yet.")
        }
      }
    } else if let (summary, shared) = Self.ledger(model.tokenActivity, provider: providerID, accountID: accountID) {
      AIMSection("\(providerID.guiName) activity\(shared ? " (all accounts)" : "")") {
        ActivityRows(
          summary: summary,
          note: shared
            ? "Covers every \(providerID.guiName) account on this Mac, not only this account. Days are UTC days."
            : "Days are UTC days.")
      }
    }
  }
}

/// The period rows, the 30-day chart, and the footnote of one activity card.
private struct ActivityRows: View {
  let summary: ClaudeActivitySummary
  let note: String

  var body: some View {
        ForEach(Array(summary.rows.enumerated()), id: \.offset) { _, row in
          LabeledContent(row.label) {
            HStack(spacing: AIMTheme.sectionSpacing) {
              Text("\(UsagePresentation.formatTokens(Int64(row.tokens))) tokens").monospacedDigit()
              Text(row.costUSD.map { "≈ \(Fmt.money($0))" } ?? "No price").monospacedDigit()
            }
          }
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(row.label)
          .accessibilityValue("\(UsagePresentation.exactTokens(Int64(row.tokens))) tokens, "
            + (row.costUSD.map { "\(Fmt.money($0)) \(ClaudeActivityPanel.estimateLabel.lowercased())" } ?? "no price"))
          .help(row.detail)
        }
        if let tokens = summary.tokenChart, let month = summary.rows.last {
          UsageChartView(chart: tokens, split: { summary.day($0)?.counts },
                         cost: summary.chart?.unit == "USD" ? summary.chart : nil)
          TokenSplitBar(title: "\(month.label) by type", counts: month.counts)
        } else if let chart = summary.chart {
          UsageChartView(chart: chart)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text(note)
          if !summary.unpricedModels.isEmpty {
            Text("No price for \(summary.unpricedModels.joined(separator: ", ")). Their cost is not included.")
          }
        }
        .aimText(.secondary)
  }
}

// MARK: - Usage panel

struct ProviderUsagePanel: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  /// Newline-joined ids of the rows this account hides (see `HiddenUsageRows`).
  @AppStorage private var hiddenRaw: String

  /// Which Accounts tab shows the panel: Usage gets the bars card, Activity the facts and the daily
  /// grid. Nil shows both.
  let tab: AccountTab?

  init(account: AccountRecord, model: AccountViewModel, tab: AccountTab? = nil) {
    self.account = account
    self.model = model
    self.tab = tab
    _hiddenRaw = AppStorage(wrappedValue: "", HiddenUsageRows.key(for: account.id))
  }

  private var state: ProviderUsageState? { model.providerUsage[account.id] }
  private var providerID: ProviderID { account.identity.providerID }
  private var isRefreshing: Bool { state?.isRefreshing == true }

  private func refresh() {
    Task { await model.refreshAnyUsage(accountID: account.id) }
  }

  var body: some View {
    let content = UsagePanelContent(state: state, needsSignIn: model.needsSignIn(account))
    if tab != .activity { usageCard(content) }
    if tab != .usage { activityCards(content) }
  }

  @ViewBuilder private func usageCard(_ content: UsagePanelContent) -> some View {
    AIMSection("Usage", accessory: {
      if let fetchedAt = content.fetchedAt {
        status(fetchedAt)
      } else {
        let reason = AccountUsageSummary.reason(for: account, model: model)
        EmptyUsageHeader(reason: reason.help == nil ? reason.full : reason.short, help: reason.help,
          isRefreshing: isRefreshing, disabled: model.isBusy,
          refresh: refresh, copy: { model.copyWarnings([reason.full]) })
      }
    }) {
      if let note = model.droidChatsNote(for: account) {
        Text(note).aimText(.secondary, tint: AIMTheme.amber).fixedSize(horizontal: false, vertical: true)
      }
      if content.hasUsage {
        let hidden = HiddenUsageRows.parse(hiddenRaw)
        ForEach(content.groups) { group in
          if let title = group.title {
            VStack(alignment: .leading, spacing: AIMTheme.sectionSpacing) {
              HStack(alignment: .firstTextBaseline, spacing: AIMTheme.sectionSpacing) {
                Text(title).aimText(.section).lineLimit(1).help(title)
                if let name = group.model, !name.isEmpty {
                  Text(name).aimText(.secondary, monospaced: true).lineLimit(1).help(name)
                }
                Spacer()
                if let plan = group.plan { Text(plan).aimText(.secondary) }
              }
              windowRows(group, hidden: hidden)
              if group.credits != nil || group.spendControl != nil {
                VStack(spacing: AIMTheme.rowSpacing) {
                  if let credits = group.credits {
                    UsageFact(label: "Credits", value: credits)
                      .usageBarDrag(group.creditsKey, provider: providerID)
                  }
                  if let value = group.spendControl { UsageFact(label: "Spend control", value: value) }
                }
              }
            }
          } else {
            windowRows(group, hidden: hidden)
          }
        }
        if let cost = content.cost {
          ProviderCostRow(cost: cost, providerID: providerID, hasWindows: !content.groups.isEmpty)
        }
        ForEach(content.charts, id: \.id) { chart in UsageChartView(chart: chart) }
        ForEach(Array(content.sections.enumerated()), id: \.offset) { _, section in
          ProviderSectionRows(section: section, providerID: providerID)
        }
        HiddenUsageRowsNote(accountID: account.id, rowIDs: content.hiddenRowIDs)
        if content.showsUnavailableLimits { UsageUnavailableRow(text: "Rate limits unavailable") }
      } else if let heading = AccountUsageSummary.placeholder(for: providerID).heading {
        VStack(alignment: .leading, spacing: AIMTheme.sectionSpacing) {
          HStack {
            Text(heading).aimText(.section)
            Spacer()
          }
          emptyWindows
        }
      } else {
        emptyWindows
      }
    }
  }

  @ViewBuilder private func activityCards(_ content: UsagePanelContent) -> some View {
    if !content.facts.isEmpty {
      AIMSection("Usage facts") {
        ForEach(content.facts) { fact in
          UsageFact(label: fact.label, value: fact.value, help: fact.help)
        }
      }
    }
    let daily = model.dailyUsage(for: account.id)
    if !daily.isEmpty {
      AIMSection("Daily activity", bottomInset: AIMTheme.headerControlRowsEndInset, accessory: { TokenPeriodPicker() }) {
        UsageActivityCalendar(rows: daily, model: model,
          split: UsageActivityCalendar.accountSplit(model.tokenActivity, accountID: account.id))
      }
    }
  }

  private func windowRows(_ group: UsagePanelContent.WindowGroup, hidden: Set<String>) -> some View {
    ForEach(group.rows.filter { !hidden.contains($0.id) }) { row in
      TimelineView(.periodic(from: .now, by: 60)) { context in
        ProviderWindowMeter(window: row.window, providerID: providerID, now: context.date)
          .usageRowMenu(accountID: account.id, rowID: row.id, refresh: refresh)
      }
      .usageBarDrag(row.dragKey, provider: providerID, window: state?.usage == nil ? nil : row.window)
    }
  }

  private var emptyWindows: some View {
    ForEach(AccountUsageSummary.emptyWindows(for: account, model: model)) { window in
      ProviderWindowMeter(window: window, providerID: providerID, now: Date())
    }
  }

  private func status(_ fetchedAt: Date) -> some View {
    let usesAppServer = state?.codexSnapshot != nil
    let failure = model.usageError(for: account)
    return HStack(spacing: AIMTheme.rowSpacing) {
      if let failure {
        Text(usesAppServer ? failure : "Outdated").aimText(.secondary, tint: AIMTheme.amber)
          .lineLimit(1).help(failure)
      } else {
        Text(state?.codexCache?.isStale == true ? "Cached" : "Updated").aimText(.secondary)
      }
      if failure == nil || !usesAppServer {
        Text(fetchedAt.formatted(date: .omitted, time: .shortened))
          .aimText(.secondary).monospacedDigit()
      }
      if let failure {
        WarningCopyButton(label: "Copy usage error") { model.copyWarnings([failure]) }
      }
      if isRefreshing && !usesAppServer {
        ProgressView().controlSize(.small).frame(width: 30, height: 30)
          .accessibilityLabel("Refreshing usage")
      } else {
        AIMIconButton(icon: .refresh, label: isRefreshing ? "Refreshing usage" : "Refresh usage",
          disabled: model.isBusy || (usesAppServer && model.usageRefreshAccountID != nil), action: refresh)
      }
    }
  }
}

// MARK: - Window meter with pace

struct ProviderWindowMeter: View {
  let window: UsageWindow
  let providerID: ProviderID
  let now: Date
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false
  /// Read so the accessibility value redraws when the reset format changes.
  @AppStorage(ResetDisplay.exactKey) private var resetIsExact = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var meter: UsagePace.MeterState { UsagePace.meterState(window, now: now) }
  private var used: Int? { window.usedPercent.map { Int($0.rounded()) } }
  private var displayed: Int? {
    used.map { UsagePercentagePreferences.displayedPercentage(forUsed: $0, showsUsed: showsUsed) }
  }

  /// The pace verdict colors: green ahead of the limit, yellow close, red running out.
  static func fill(for state: UsagePace.MeterState) -> Color {
    switch state {
    case .noData: AIMTheme.track
    case .level(.normal, _), .healthy: AIMTheme.green
    case .level(.warning, _), .closeToLimit: AIMTheme.yellow
    case .level(.critical, _), .runningOut, .spent: AIMTheme.red
    }
  }

  var body: some View {
    let state = meter
    let color = Self.fill(for: state)
    let tick = UsagePace.paceTick(window, now: now, showingLeft: !showsUsed)
    VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
      HStack(alignment: .firstTextBaseline, spacing: AIMTheme.rowSpacing) {
        Text(TrayPresentation.displayTitle(window.title)).aimText(.body).lineLimit(1)
          .help(TrayPresentation.displayTitle(window.title))
        if let label = UsagePace.label(state) {
          Badge(text: label, tint: color)
        } else {
          // The title row keeps the badge's height, so a row without a verdict (empty usage) is as tall as one with it.
          Badge(text: " ", tint: color).hidden().accessibilityHidden(true)
        }
        Spacer(minLength: 4)
        Text(used.map { UsagePercentagePreferences.label(forUsed: $0, showsUsed: showsUsed) } ?? "–")
          .aimText(.body).monospacedDigit().aimRolling(displayed)
          .flipsUsedAndLeft(showsUsed)
      }
      if window.usedPercent == nil {
        DottedUsageTrack()
      } else {
        UsageBar(usedPercent: window.usedPercent, showsUsed: showsUsed, providerID: providerID, tick: tick)
          .help(UsagePace.tooltip(state) ?? "")
      }
      HStack(alignment: .firstTextBaseline, spacing: AIMTheme.rowSpacing) {
        if let reset = window.resetsAt {
          ResetTimeText(reset: reset, now: now, usedPercent: window.usedPercent)
        } else {
          Text(" ").aimText(.secondary)
        }
        Spacer(minLength: 4)
        if let detail = window.detail {
          Text(detail).aimText(.secondary).monospacedDigit()
            .lineLimit(1).truncationMode(.tail)
            .help(detail)
        }
      }
    }
    .frame(maxWidth: .infinity)
    .animation(reduceMotion ? nil : .easeOut(duration: AIMMotion.state), value: displayed)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(TrayPresentation.displayTitle(window.title))
    .accessibilityValue(accessibilityValue(state))
    .accessibilityAction(named: "Switch between used and left") {
      UserDefaults.standard.set(!showsUsed, forKey: UsagePercentagePreferences.showsUsedKey)
    }
    .accessibilityAction(named: "Switch between countdown and exact reset time") {
      UserDefaults.standard.set(!ResetDisplay.isExact(), forKey: ResetDisplay.exactKey)
    }
  }

  private func accessibilityValue(_ state: UsagePace.MeterState) -> String {
    var parts: [String] = []
    if let used { parts.append(UsagePercentagePreferences.label(forUsed: used, showsUsed: showsUsed)) }
    if let reset = window.resetsAt {
      parts.append(UsageResetLabel.text(
        until: reset, now: now, exact: resetIsExact, usedPercent: window.usedPercent))
    }
    if let detail = window.detail { parts.append(detail) }
    if let tip = UsagePace.tooltip(state) { parts.append(tip) }
    return parts.joined(separator: ", ")
  }
}

// MARK: - Cost and detail rows

struct ProviderCostRow: View {
  let cost: UsageCost
  let providerID: ProviderID
  /// The popover shows "Balance" as its own bar only beside usage windows.
  var hasWindows = false
  @AppStorage(ResetDisplay.exactKey) private var resetIsExact = false

  /// The popover's bar names for these rows, as `MenuBarUsageSnapshot(providerUsage:)` makes them.
  private var creditsKey: String? {
    guard cost.used != nil, (cost.limit ?? 0) > 0 else { return nil }
    return "\(cost.period ?? "Monthly") credits"
  }

  static func hasContent(_ cost: UsageCost) -> Bool {
    cost.used != nil || cost.balance != nil || cost.limit != nil
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 60)) { context in
      VStack(spacing: AIMTheme.rowSpacing) {
        if let used = cost.used {
          UsageFact(label: cost.period.map { "Spent · \($0)" } ?? "Spent", value: spent(used))
            .usageBarDrag(creditsKey, provider: providerID)
        } else if let limit = cost.limit {
          UsageFact(label: cost.period.map { "Limit · \($0)" } ?? "Limit",
                    value: Fmt.money(limit, currency: cost.currency))
        }
        if let balance = cost.balance {
          UsageFact(label: "Balance", value: Fmt.money(balance, currency: cost.currency))
            .usageBarDrag(hasWindows ? "Balance" : nil, provider: providerID)
        }
        if let reset = cost.resetsAt {
          UsageFact(label: "Resets", value: UsageResetLabel.text(
            until: reset, now: context.date, exact: resetIsExact, usedPercent: cost.used)
            .replacingOccurrences(of: "Resets ", with: ""))
            .contentShape(Rectangle())
            .onTapGesture { resetIsExact.toggle() }
            .help("Click to switch between countdown and exact time")
            .accessibilityAddTraits(.isButton)
        }
      }
    }
  }

  private func spent(_ used: Double) -> String {
    let amount = Fmt.money(used, currency: cost.currency)
    guard let limit = cost.limit else { return amount }
    return "\(amount) of \(Fmt.money(limit, currency: cost.currency))"
  }
}

struct ProviderSectionRows: View {
  let section: UsageSection
  let providerID: ProviderID

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let title = section.title {
        Text(title).aimText(.secondary)
          .padding(.bottom, 4)
      }
      ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
        HStack(alignment: .firstTextBaseline, spacing: AIMTheme.sectionSpacing) {
          Text(row.label).aimText(.body).lineLimit(1)
            .help(row.label)
          Spacer(minLength: AIMTheme.rowSpacing)
          if let progress = row.progress {
            UsageBar(usedPercent: (1 - progress) * 100, providerID: providerID)
              .frame(width: 56)
          }
          Text(EmailPrivacy.display(row.value)).aimText(.secondary).monospacedDigit()
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            .help(EmailPrivacy.display(row.value))
        }
      }
    }
  }
}

// MARK: - Generic account detail

struct ProviderAccountDetail: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  /// The Accounts tab to show; nil shows every card.
  var tab: AccountTab? = nil
  let delete: () -> Void
  @AppStorage(EmailPrivacy.key) private var hideEmails = false

  var body: some View {
    AIMDetailPage {
      if tab != .activity && tab != .files {
        ProviderGlancePanel(accountID: account.id)
      }
      if tab != .files { ProviderUsagePanel(account: account, model: model, tab: tab) }
      if tab != .usage && tab != .files {
        ClaudeActivityPanel(model: model, providerID: account.identity.providerID, accountID: account.id)
      }
      if tab == nil || tab == .files { details }
    }
    .modifier(GlanceDragScope(account: account, model: model))
  }

  private var details: some View {
    AIMSection("Account details") {
      DetailRow(label: "Saved sign-in", value: account.credentialFile.path)
      DetailRow(
        label: "Imported",
        value: account.importedAt.formatted(date: .abbreviated, time: .shortened))
      DetailRow(
        label: "Last switched",
        value: account.lastUsedAt?.formatted(date: .abbreviated, time: .shortened)
          ?? "Not switched yet")
    }
  }
}

#if AI_MANAGER_PREVIEW
/// Launch arguments that open a Preview build on a given screen, such as `--add-query=gem`.
enum PreviewArguments {
  static func value(_ name: String) -> String? {
    CommandLine.arguments.first { $0.hasPrefix("--\(name)=") }.map { String($0.dropFirst(name.count + 3)) }
  }
}
#endif
