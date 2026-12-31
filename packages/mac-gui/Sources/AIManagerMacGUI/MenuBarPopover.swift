import AppKit
import AIManagerCore
import SwiftUI
import SwitchAppModel

struct MenuBarUsageSnapshot: Equatable, Sendable {
  struct Window: Equatable, Sendable {
    let title: String
    let used: Int?
    let resetsAt: Date?
    let minutes: Int?
    var balance: String? = nil
    /// The provider's own window id, when it has one; two windows can share a title (MiniMax model quotas).
    var id: String? = nil
    var sourceWindow: UsageWindow? = nil
  }
  let usedPercentage: Int?
  let secondaryUsedPercentage: Int?
  let resetsAt: Date?
  let secondaryResetsAt: Date?
  let fetchedAt: Date?
  let tokenPeriodLabel: String?
  let tokens: Int64?
  let apiPrice: CodexAPIPrice?
  /// Names of the first and second quota. Codex uses Session and Weekly; other providers use
  /// the titles of their first two windows.
  let primaryLabel: String
  let secondaryLabel: String
  /// Length of each window in minutes, when the service reports it. Short labels and the pace
  /// color depend on it.
  let primaryMinutes: Int?
  let secondaryMinutes: Int?
  /// Short amount text of a window, such as "620 / 1,000 requests".
  let primaryDetail: String?
  let secondaryDetail: String?
  /// One compact line for accounts that report only a balance, such as "$12.40".
  let balanceText: String?
  let providerWindows: [Window]?

  init(
    usedPercentage: Int?,
    secondaryUsedPercentage: Int? = nil,
    resetsAt: Date? = nil,
    secondaryResetsAt: Date? = nil,
    fetchedAt: Date? = nil,
    tokenPeriodLabel: String? = nil,
    tokens: Int64? = nil,
    apiPrice: CodexAPIPrice? = nil,
    primaryLabel: String = "Session",
    secondaryLabel: String = "Weekly",
    primaryMinutes: Int? = nil,
    secondaryMinutes: Int? = nil,
    primaryDetail: String? = nil,
    secondaryDetail: String? = nil,
    balanceText: String? = nil,
    providerWindows: [Window]? = nil
  ) {
    self.usedPercentage = usedPercentage.map { max($0, 0) }
    self.secondaryUsedPercentage = secondaryUsedPercentage.map { max($0, 0) }
    self.resetsAt = resetsAt
    self.secondaryResetsAt = secondaryResetsAt
    self.fetchedAt = fetchedAt
    self.tokenPeriodLabel = tokenPeriodLabel
    self.tokens = tokens
    self.apiPrice = apiPrice
    self.primaryLabel = primaryLabel
    self.secondaryLabel = secondaryLabel
    self.primaryMinutes = primaryMinutes
    self.secondaryMinutes = secondaryMinutes
    self.primaryDetail = primaryDetail
    self.secondaryDetail = secondaryDetail
    self.balanceText = balanceText
    self.providerWindows = providerWindows
  }

  /// First two windows of a non-Codex provider, session-like windows first. Nil when the usage
  /// has neither a percentage window nor a balance, so the card stays a plain header.
  init?(providerUsage usage: ProviderUsage) {
    func isSessionLike(_ window: UsageWindow) -> Bool {
      window.title.localizedCaseInsensitiveContains("session") || (window.windowMinutes ?? .max) <= 300
    }
    let windows = usage.windows
    let ordered = windows.filter(isSessionLike) + windows.filter { !isSessionLike($0) }
    var reported = ordered.map {
      Window(title: $0.title, used: $0.usedPercent.map { Int($0.rounded()) },
        resetsAt: $0.resetsAt, minutes: $0.windowMinutes, balance: $0.usedPercent == nil ? $0.detail : nil,
        id: $0.id, sourceWindow: $0)
    }
    if let cost = usage.cost, let used = cost.used, let limit = cost.limit, limit > 0 {
      reported.append(Window(title: "\(cost.period ?? "Monthly") credits",
        used: Int((used / limit * 100).rounded()), resetsAt: cost.resetsAt, minutes: nil))
    }
    let balance = usage.cost?.balance.map { Fmt.money($0, currency: usage.cost?.currency ?? "USD") }
    guard !reported.isEmpty || balance != nil else { return nil }
    if let balance, !ordered.isEmpty {
      reported.append(Window(title: "Balance", used: nil, resetsAt: nil, minutes: nil, balance: balance))
    }
    let first = ordered.first, second = ordered.dropFirst().first
    self.init(
      usedPercentage: first?.usedPercent.map { Int($0.rounded()) },
      secondaryUsedPercentage: second?.usedPercent.map { Int($0.rounded()) },
      resetsAt: first?.resetsAt,
      secondaryResetsAt: second?.resetsAt,
      fetchedAt: usage.fetchedAt,
      primaryLabel: first?.title ?? "Session",
      secondaryLabel: second?.title ?? "Weekly",
      primaryMinutes: first?.windowMinutes,
      secondaryMinutes: second?.windowMinutes,
      primaryDetail: first?.detail,
      secondaryDetail: second?.detail,
      balanceText: ordered.isEmpty ? balance : nil,
      providerWindows: reported)
  }

  /// The bucket the popover's Codex bars come from: the default one, else the first by key.
  static func mainBucket(_ limits: CodexRateLimitsSnapshot) -> CodexRateLimitBucketSnapshot? {
    limits.defaultBucket ?? limits.buckets.sorted(by: { $0.key < $1.key }).first?.value
  }

  /// A Codex account's bars, as the popover and the At a glance card both show them. `hidden` holds the
  /// Usage row ids the owner hid ("default/primary", "monthly-credits").
  init?(codex snapshot: CodexAccountUsageSnapshot, hidden: Set<String> = [], tokenPeriodLabel: String? = nil,
        tokens: Int64? = nil, apiPrice: CodexAPIPrice? = nil) {
    guard let limits = snapshot.rateLimits, let bucket = Self.mainBucket(limits) else { return nil }
    let mainID = limits.defaultBucket.map { $0.id ?? "default" }
      ?? limits.buckets.sorted(by: { $0.key < $1.key }).first?.key ?? "default"
    self.init(bucket: bucket, mainID: mainID, additionalBuckets: limits.buckets, extras: snapshot.extras,
      hidden: hidden, fetchedAt: snapshot.fetchedAt, tokenPeriodLabel: tokenPeriodLabel, tokens: tokens,
      apiPrice: apiPrice)
  }

  /// The main bucket's windows as the popover orders them: shorter first, unknown length last.
  static func codexWindows(_ bucket: CodexRateLimitBucketSnapshot) -> [CodexRateLimitWindowSnapshot] {
    [bucket.primary, bucket.secondary].compactMap { $0 }
      .sorted { ($0.windowDurationMinutes ?? .max) < ($1.windowDurationMinutes ?? .max) }
  }

  /// A Codex model bucket's name in bar keys ("Spark").
  static func codexBucketName(_ bucket: CodexRateLimitBucketSnapshot, id: String) -> String {
    CodexBucketNaming.title(id: bucket.id ?? id, name: bucket.name, model: bucket.model, fallback: id)
  }

  /// The one key of a Codex bar, used by the popover rows and by every drag on the Accounts page:
  /// the period alone in the main bucket ("Weekly"), "<bucket> <period>" in a model bucket.
  /// `id` is the model bucket's id, nil for the main bucket.
  static func codexKey(_ window: CodexRateLimitWindowSnapshot, in bucket: CodexRateLimitBucketSnapshot,
                       id: String?) -> String {
    guard let id else {
      let index = codexWindows(bucket).firstIndex(of: window) ?? 0
      return CodexBucketNaming.windowTitle(minutes: window.windowDurationMinutes,
        fallback: index == 0 ? "Session" : "Weekly")
    }
    return "\(codexBucketName(bucket, id: id)) \(CodexBucketNaming.windowTitle(minutes: window.windowDurationMinutes, fallback: "Usage"))"
  }

  /// The key of a Codex bucket's credits line.
  static func codexCreditsKey(_ bucket: CodexRateLimitBucketSnapshot, id: String?) -> String {
    id.map { "\(codexBucketName(bucket, id: $0)) credits" } ?? "Credits"
  }

  /// The Accounts page's id for an extra model bucket; Usage hides its rows under it.
  static func codexExtraID(_ bucket: CodexRateLimitBucketSnapshot) -> String {
    bucket.id ?? bucket.name ?? "extra"
  }

  init?(
    bucket: CodexRateLimitBucketSnapshot,
    mainID: String = "default",
    additionalBuckets: [String: CodexRateLimitBucketSnapshot] = [:],
    extras: CodexWhamExtras? = nil,
    hidden: Set<String> = [],
    fetchedAt: Date,
    tokenPeriodLabel: String? = nil,
    tokens: Int64? = nil,
    apiPrice: CodexAPIPrice? = nil
  ) {
    // A window the owner hid in Usage, matched by the Usage row id ("spark/primary").
    func isHidden(_ window: CodexRateLimitWindowSnapshot, _ bucket: CodexRateLimitBucketSnapshot, _ id: String) -> Bool {
      !hidden.isEmpty && bucket.windowRows(idPrefix: "\(id)/").contains { $0.window == window && hidden.contains($0.id) }
    }
    // Shorter window first; a lone weekly window takes the primary slot.
    let windows = Self.codexWindows(bucket)
    let first = windows.first
    let second = windows.dropFirst().first
    var reported = windows.filter { !isHidden($0, bucket, mainID) }.map { window in
      Window(title: Self.codexKey(window, in: bucket, id: nil), used: window.usedPercent,
        resetsAt: window.resetsAt, minutes: window.windowDurationMinutes.map(Int.init))
    }
    if let credits = UsagePresentation.credits(bucket.credits) {
      reported.append(Window(title: "Credits", used: nil, resetsAt: nil, minutes: nil, balance: credits))
    }
    var allBuckets = additionalBuckets
    var names = Set(additionalBuckets.map { Self.codexBucketName($0.value, id: $0.key) })
    for extra in extras?.additionalBuckets ?? [] {
      let id = Self.codexExtraID(extra)
      if allBuckets[id] == nil, names.insert(Self.codexBucketName(extra, id: id)).inserted { allBuckets[id] = extra }
    }
    for (id, scoped) in allBuckets.sorted(by: { $0.key < $1.key })
      where scoped != bucket && (bucket.id == nil || (scoped.id ?? id) != bucket.id) {
      for window in [scoped.primary, scoped.secondary].compactMap({ $0 }) where !isHidden(window, scoped, id) {
        reported.append(Window(title: Self.codexKey(window, in: scoped, id: id), used: window.usedPercent,
          resetsAt: window.resetsAt, minutes: window.windowDurationMinutes.map(Int.init)))
      }
      if let credits = UsagePresentation.credits(scoped.credits) {
        reported.append(Window(title: Self.codexCreditsKey(scoped, id: id), used: nil, resetsAt: nil, minutes: nil,
          balance: credits))
      }
    }
    if let window = extras?.monthlyCredits?.window, !hidden.contains(window.id) {
      reported.append(Window(title: window.title, used: window.usedPercent.map { Int($0.rounded()) },
        resetsAt: window.resetsAt, minutes: nil, sourceWindow: window))
    }
    guard !reported.isEmpty else { return nil }
    self.init(
      usedPercentage: first?.usedPercent,
      secondaryUsedPercentage: second?.usedPercent,
      resetsAt: first?.resetsAt,
      secondaryResetsAt: second?.resetsAt,
      fetchedAt: fetchedAt,
      tokenPeriodLabel: tokenPeriodLabel,
      tokens: tokens,
      apiPrice: apiPrice,
      primaryLabel: second == nil && first?.windowDurationMinutes == 10_080 ? "Weekly" : "Session",
      primaryMinutes: first?.windowDurationMinutes.map(Int.init),
      secondaryMinutes: second?.windowDurationMinutes.map(Int.init), providerWindows: reported)
  }

}

extension ProviderID {
  var supportsMenuUsageRefresh: Bool { UsageRefreshSource(self) == .codex || ProviderCatalog.spec(self) != nil }

  // Droid also displays the controls while its usage comes from its separate login flow.
  var showsMenuUsageControls: Bool { self == .droid || supportsMenuUsageRefresh }
}

struct MenuBarAccountSnapshot: Identifiable, Equatable, Sendable {
  let id: UUID
  let providerID: ProviderID
  let identity: String
  /// What Copy name puts on the pasteboard: the real label, never the made-up one.
  let realName: String
  let detail: String
  let isVerified: Bool
  let isActive: Bool
  let usage: MenuBarUsageSnapshot?
  let showsUsage: Bool
  /// A Droid account whose usage waits for the owner to allow access to Droid's login.
  let needsDroidAccess: Bool
  /// The service's Choose Bars picks; empty keeps the default rule.
  var barChoices = MenuBarBarChoices()
  var limitsHelp: String?
  /// The unused-limit reminder: a weekly or monthly window that resets soon, unless hidden until that reset.
  var reminder: UsageReminder.Hit?

  init(
    id: UUID,
    identity: String,
    detail: String,
    isVerified: Bool,
    isActive: Bool,
    usage: MenuBarUsageSnapshot? = nil,
    showsUsage: Bool = true,
    providerID: ProviderID = .codex,
    identityIsFormatted: Bool = false,
    needsDroidAccess: Bool = false,
    realName: String? = nil
  ) {
    self.needsDroidAccess = needsDroidAccess
    self.realName = realName ?? identity
    self.id = id
    self.providerID = providerID
    self.identity = identityIsFormatted ? identity : EmailPrivacy.display(identity)
    self.detail = detail
    self.isVerified = isVerified
    self.isActive = isActive
    self.usage = showsUsage ? usage : nil
    self.showsUsage = showsUsage
  }

  /// True when the account has an interactive sign-in flow in Switch.
  var canSignInAgain: Bool { ProviderChoices.canSignInAgain(providerID) }

  /// The row shows one prompt line instead of usage: Sign in, Allow access, or key/app guidance.
  var showsPrompt: Bool { !isVerified || needsDroidAccess }

  /// The row shows an action button on the prompt line ("Allow access" or "Sign in").
  var showsPromptButton: Bool { needsDroidAccess || (!isVerified && canSignInAgain) }

  var supportsUsageRefresh: Bool { providerID.showsMenuUsageControls }

  /// Only the agent CLIs launch from Switch; generic providers have no tool to open.
  var supportsLaunch: Bool {
    [ProviderID.codex, .grokBuild, .droid, .claudeCode].contains(providerID)
  }

  var remainingPercentage: Int? {
    quotaUsedPercentage.map { max(0, 100 - $0) }
  }

  var quotaUsedPercentage: Int? {
    usage?.usedPercentage ?? usage?.secondaryUsedPercentage ?? usage?.providerWindows?.compactMap(\.used).first
  }

  func displayedPercentage(showsUsed: Bool) -> Int? {
    quotaUsedPercentage.map {
      UsagePercentagePreferences.displayedPercentage(forUsed: $0, showsUsed: showsUsed)
    }
  }
}

struct MenuBarSnapshot: Equatable, Sendable {
  static let maximumStatusAccounts = 6
  let accounts: [MenuBarAccountSnapshot]
  let lastRefreshedAt: Date?
  let serviceOrder: [ProviderID]
  let hiddenServices: Set<ProviderID>
  let hiddenAccounts: Set<UUID>
  /// Only one account of each service in the menu bar: the default one, else the first shown.
  let onePerService: Bool

  var orderedAccounts: [MenuBarAccountSnapshot] {
    let providers = MenuBarServicePreferences.orderedProviders(accounts.map(\.providerID), order: serviceOrder)
    return providers.flatMap { provider in accounts.filter { $0.providerID == provider } }
  }

  var statusAccounts: [MenuBarAccountSnapshot] {
    statusAccountGroups.flatMap { $0 }
  }

  var statusAccountGroups: [[MenuBarAccountSnapshot]] {
    var groups: [[MenuBarAccountSnapshot]] = []
    var eligible = orderedAccounts.filter {
      // An account with a reminder but no percent (IBM Bob's monthly budget) still shows its "· 52h".
      $0.showsUsage && $0.isVerified && ($0.remainingPercentage != nil || $0.reminder != nil) && showsInTray($0)
    }
    if onePerService {
      let chosen = Set(Dictionary(grouping: eligible, by: \.providerID).values.compactMap {
        ($0.first(where: \.isActive) ?? $0.first)?.id
      })
      eligible = eligible.filter { chosen.contains($0.id) }
    }
    for account in eligible.prefix(Self.maximumStatusAccounts) {
      if let index = groups.firstIndex(where: { $0.first?.providerID == account.providerID }) {
        groups[index].append(account)
      } else {
        groups.append([account])
      }
    }
    return groups
  }

  /// The service eye and the account eye both allow it.
  func showsInTray(_ account: MenuBarAccountSnapshot) -> Bool {
    !hiddenServices.contains(account.providerID) && !hiddenAccounts.contains(account.id)
  }

  static let empty = MenuBarSnapshot(
    accounts: [], lastRefreshedAt: nil)

  init(
    accounts: [MenuBarAccountSnapshot],
    lastRefreshedAt: Date? = nil,
    serviceOrder: [ProviderID] = [],
    hiddenServices: Set<ProviderID> = [],
    hiddenAccounts: Set<UUID> = [],
    onePerService: Bool = false
  ) {
    self.accounts = accounts
    self.serviceOrder = serviceOrder
    self.hiddenServices = hiddenServices
    self.hiddenAccounts = hiddenAccounts
    self.onePerService = onePerService
    self.lastRefreshedAt = lastRefreshedAt ?? accounts.compactMap(\.usage?.fetchedAt).max()
  }
}

@MainActor
struct MenuBarPopoverActions {
  let openMainWindow: () -> Void
  let switchAccount: (UUID) async throws -> Void
  let refreshUsage: () async -> Void
  let refreshUsageOnOpen: () async -> Void
  let copyText: ((String) -> Void)?
  let openSettings: () -> Void
  let quit: () -> Void
  /// Launches the account's tool (Open Codex). Nil hides the row menu item.
  let openTool: ((UUID) async -> Void)?
  /// Refreshes one account. Nil falls back to the all-accounts refresh.
  let refreshAccount: ((UUID) async -> Void)?
  let signInAccount: ((UUID) async -> Void)?
  let allowAccessAccount: ((UUID) async -> Void)?

  init(
    openMainWindow: @escaping () -> Void,
    switchAccount: @escaping (UUID) async throws -> Void,
    refreshUsage: @escaping () async -> Void = {},
    refreshUsageOnOpen: (() async -> Void)? = nil,
    copyText: ((String) -> Void)? = nil,
    openSettings: @escaping () -> Void = {},
    quit: @escaping () -> Void = {},
    openTool: ((UUID) async -> Void)? = nil,
    refreshAccount: ((UUID) async -> Void)? = nil,
    signInAccount: ((UUID) async -> Void)? = nil,
    allowAccessAccount: ((UUID) async -> Void)? = nil
  ) {
    self.allowAccessAccount = allowAccessAccount
    self.openSettings = openSettings
    self.quit = quit
    self.openMainWindow = openMainWindow
    self.switchAccount = switchAccount
    self.refreshUsage = refreshUsage
    self.refreshUsageOnOpen = refreshUsageOnOpen ?? refreshUsage
    self.copyText = copyText
    self.openTool = openTool
    self.refreshAccount = refreshAccount
    self.signInAccount = signInAccount
  }
}

/// Calls `tick` once per frame of the display the view is on (else the main display) until it is
/// released. Nil when no display is available.
@MainActor
private final class DisplayFrameClock: NSObject {
  private var link: CADisplayLink?
  private let tick: (CADisplayLink) -> Void

  init?(view: NSView?, tick: @escaping (CADisplayLink) -> Void) {
    self.tick = tick
    super.init()
    let selector = #selector(step(_:))
    // Finish on the display's cadence even when the hosting view is temporarily occluded.
    link = (view?.window?.screen ?? NSScreen.main)?.displayLink(target: self, selector: selector)
    guard let link else { return nil }
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
  }

  @objc private func step(_ link: CADisplayLink) { tick(link) }
  /// The link retains this object, so the owner stops it explicitly.
  func stop() { link?.invalidate() }
}

@MainActor
final class MenuBarPopoverMotion: ObservableObject {
  @Published var amounts: [UUID: CGFloat] = [:]
}

@MainActor
final class MenuBarPopoverStore: ObservableObject {
  @Published private(set) var snapshot: MenuBarSnapshot { didSet { updatePresentation() } }
  @Published private(set) var switchingAccountID: UUID?
  @Published private(set) var isRefreshingUsage = false
  @Published private(set) var visibleScreenHeight: CGFloat
  @Published private(set) var rowErrors: [UUID: String] = [:]
  @Published private(set) var expandedAccountID: UUID?
  @Published private var layoutExpandedAccountID: UUID?
  let motion = MenuBarPopoverMotion()
  private var expansionAmounts: [UUID: CGFloat] {
    get { motion.amounts }
    set { motion.amounts = newValue }
  }

  let actions: MenuBarPopoverActions
  var didSwitch: (() -> Void)?
  var didRequestDismissal: (() -> Void)?
  var didChangeLayout: (() -> Void)?
  private let defaults: UserDefaults
  private(set) var rows: [MenuBarAccountSnapshot] = []
  private var collapsedHeight: CGFloat = 0
  private var expansionHeights: [UUID: CGFloat] = [:]
  var animatesLayout = false
  var reduceMotion = false
  /// The popover's hosting view; its display link paces the expansion.
  weak var clockView: NSView?
  private var frameClock: DisplayFrameClock? { didSet { oldValue?.stop() } }

  func expansionAmount(_ id: UUID) -> CGFloat {
    layoutExpandedAccountID == id ? 1 : 0
  }

  func revealAmount(_ id: UUID) -> CGFloat {
    expansionAmounts[id] ?? (expandedAccountID == id ? 1 : 0)
  }

  var contentHeight: CGFloat {
    let expanded = expansionHeights.reduce(CGFloat.zero) {
      $0 + $1.value * expansionAmount($1.key)
    }
    let ideal = rows.isEmpty ? MenuBarPopover.minimumHeight : collapsedHeight + expanded + MenuBarPopover.footerHeight
    return min(max(ideal.rounded(), MenuBarPopover.minimumHeight), max(MenuBarPopover.minimumHeight, floor(visibleScreenHeight * 0.8)))
  }

  init(snapshot: MenuBarSnapshot, actions: MenuBarPopoverActions, visibleScreenHeight: CGFloat = 900,
       defaults: UserDefaults = .standard) {
    self.snapshot = snapshot
    self.actions = actions
    self.visibleScreenHeight = visibleScreenHeight
    self.defaults = defaults
    expandedAccountID = defaults.string(forKey: MenuBarUsagePreferences.expandedAccountKey).flatMap(UUID.init(uuidString:))
      .flatMap { id in snapshot.accounts.contains(where: {
        $0.id == id && MenuBarPresentation.canExpand($0, hasOpenTool: actions.openTool != nil)
      }) ? id : nil }
    updatePresentation()
    layoutExpandedAccountID = expandedAccountID
  }

  func update(visibleScreenHeight: CGFloat) {
    if self.visibleScreenHeight != visibleScreenHeight { self.visibleScreenHeight = visibleScreenHeight }
  }

  func update(snapshot: MenuBarSnapshot) {
    self.snapshot = snapshot
    rowErrors = rowErrors.filter { error in
      snapshot.accounts.contains { $0.id == error.key }
    }
    if !snapshot.accounts.contains(where: {
      $0.id == expandedAccountID && MenuBarPresentation.canExpand($0, hasOpenTool: actions.openTool != nil)
    }) {
      expandedAccountID = defaults.string(forKey: MenuBarUsagePreferences.expandedAccountKey)
        .flatMap(UUID.init(uuidString:)).flatMap { id in
          snapshot.accounts.contains(where: {
            $0.id == id && MenuBarPresentation.canExpand($0, hasOpenTool: actions.openTool != nil)
          }) ? id : nil
        }
    }
    if !snapshot.accounts.contains(where: { $0.id == layoutExpandedAccountID }) {
      layoutExpandedAccountID = expandedAccountID
    }
  }

  private func updatePresentation() {
    // Parse usage labels and service order once per snapshot, outside the frame callback.
    rows = MenuBarPresentation.groups(snapshot.orderedAccounts).flatMap { $0 }
    collapsedHeight = MenuBarPresentation.listHeight(rows)
    expansionHeights = rows.reduce(into: [:]) {
      $0[$1.id, default: 0] += MenuBarPresentation.expansionHeight($1, hasOpenTool: actions.openTool != nil)
    }
  }

  func updateServiceOrder(_ order: [ProviderID]) {
    snapshot = MenuBarSnapshot(accounts: snapshot.accounts, lastRefreshedAt: snapshot.lastRefreshedAt,
      serviceOrder: order, hiddenServices: snapshot.hiddenServices, hiddenAccounts: snapshot.hiddenAccounts,
      onePerService: snapshot.onePerService)
  }

  func toggleExpanded(_ account: MenuBarAccountSnapshot) {
    guard MenuBarPresentation.canExpand(account, hasOpenTool: actions.openTool != nil) else { return }
    frameClock = nil
    let start = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, revealAmount($0.id)) })
    expandedAccountID = expandedAccountID == account.id ? nil : account.id
    // Reserve the final space before expanding; release it only after collapsing content.
    if let expandedAccountID, layoutExpandedAccountID != expandedAccountID {
      layoutExpandedAccountID = expandedAccountID
    }
    defaults.set(expandedAccountID?.uuidString, forKey: MenuBarUsagePreferences.expandedAccountKey)
    guard animatesLayout else {
      layoutExpandedAccountID = expandedAccountID
      expansionAmounts = [:]
      didChangeLayout?()
      return
    }
    expansionAmounts = start
    didChangeLayout?()
    let target = expandedAccountID
    let began = CACurrentMediaTime()
    // One step per display frame, timed by the frame's presentation time, so the motion keeps
    // its 250 ms at 120 Hz, at 60 Hz, and at the lower rate of Low Power Mode.
    frameClock = DisplayFrameClock(view: clockView) { [weak self] link in
      guard let self else { link.invalidate(); return }
      let time = min((link.targetTimestamp - began) / 0.25, 1)
      // A critically damped spring, normalized to settle on the final frame.
      let progress = CGFloat((1 - (1 + 8 * time) * exp(-8 * time)) / (1 - 9 * exp(-8.0)))
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        var amounts = start
        for (id, amount) in start {
          amounts[id] = amount + ((id == target ? 1 : 0) - amount) * progress
        }
        self.expansionAmounts = time == 1 ? [:] : amounts
        if time == 1, self.layoutExpandedAccountID != target { self.layoutExpandedAccountID = target }
        self.didChangeLayout?()
      }
      if time == 1 { self.frameClock = nil }
    }
    if frameClock == nil {
      layoutExpandedAccountID = target
      expansionAmounts = [:]
      didChangeLayout?()
    }
  }

  func openMainWindow() {
    actions.openMainWindow()
    didRequestDismissal?()
  }

  func signIn(accountID: UUID) async {
    openMainWindow()
    await actions.signInAccount?(accountID)
  }

  func allowAccess(accountID: UUID) async {
    openMainWindow()
    await actions.allowAccessAccount?(accountID)
  }

  func openSettings() {
    actions.openSettings()
    didRequestDismissal?()
  }

  var canRefreshUsage: Bool {
    !isRefreshingUsage && snapshot.accounts.contains { $0.showsUsage && $0.supportsUsageRefresh }
  }

  func refreshUsage(automatic: Bool = false) async {
    guard canRefreshUsage else { return }
    isRefreshingUsage = true
    defer { isRefreshingUsage = false }
    if automatic { await actions.refreshUsageOnOpen() } else { await actions.refreshUsage() }
  }

  func refresh(_ account: MenuBarAccountSnapshot) async {
    guard account.supportsUsageRefresh, !isRefreshingUsage else { return }
    isRefreshingUsage = true
    defer { isRefreshingUsage = false }
    if let refreshAccount = actions.refreshAccount {
      await refreshAccount(account.id)
    } else {
      await actions.refreshUsage()
    }
  }

  func openTool(_ account: MenuBarAccountSnapshot) {
    guard account.supportsLaunch, let openTool = actions.openTool else { return }
    didRequestDismissal?()
    Task { await openTool(account.id) }
  }

  func copy(_ text: String) {
    if let copyText = actions.copyText {
      copyText(text)
      return
    }
    #if !AI_MANAGER_PREVIEW
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #endif
  }

  func canSwitch(_ account: MenuBarAccountSnapshot) -> Bool {
    switchingAccountID == nil && account.isVerified && !account.isActive
  }

  func select(_ account: MenuBarAccountSnapshot) {
    guard canSwitch(account) else { return }

    switchingAccountID = account.id
    rowErrors[account.id] = nil
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await actions.switchAccount(account.id)
        switchingAccountID = nil
        didSwitch?()
      } catch {
        switchingAccountID = nil
        rowErrors[account.id] = error.localizedDescription
      }
    }
  }

}

/// The popover: native material from the hosting NSPopover, about 360 pt wide, one row per
/// account, and a fixed footer. The material, fonts, and colors all come from the system.
struct MenuBarPopover: View {
  static let width: CGFloat = 360
  static let minimumHeight: CGFloat = 94
  static let footerHeight: CGFloat = 44
  static let darkSurface = Color(red: 0.15, green: 0.15, blue: 0.157)
  @ObservedObject var store: MenuBarPopoverStore
  @AppStorage(UsagePercentagePreferences.showsUsedKey) private var showsUsed = false
  @FocusState private var focusedID: UUID?
  @State private var keyboardActive = false
  @State private var hover = MenuBarRowHover()
  @State private var serviceReorder = ServiceReorderState()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorScheme) private var colorScheme
  var previewHoveredID: UUID? = nil
  // Resizing must not restart the minute clock and invalidate every row.
  private let countdownStart = Date()

  var body: some View {
    VStack(spacing: 0) {
      accountList
        .modifier(MenuBarContentHeight(store: store, subtracting: Self.footerHeight))
      MenuBarFooter(store: store)
    }
    .frame(width: Self.width)
    .environment(serviceReorder)
    .onChange(of: serviceReorder.order) { _, order in store.updateServiceOrder(order) }
    .onChange(of: store.snapshot.serviceOrder) { _, order in
      if serviceReorder.source != nil && order != serviceReorder.order {
        store.updateServiceOrder(serviceReorder.order)
      }
    }
    .modifier(MenuBarContentHeight(store: store))
    .background {
      if colorScheme == .dark { Self.darkSurface.opacity(reduceTransparency ? 1 : 0.96) }
      else { Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.82) }
    }
    .onAppear {
      store.animatesLayout = true
      store.reduceMotion = reduceMotion
    }
    .onChange(of: reduceMotion) { _, value in store.reduceMotion = value }
    .onDisappear { store.animatesLayout = false }
    .onKeyPress(phases: .down) { press in handle(press) }
    .simultaneousGesture(TapGesture().onEnded { keyboardActive = false })
  }

  @ViewBuilder
  private var accountList: some View {
    let rows = store.rows
    if rows.isEmpty {
      VStack(spacing: 4) {
        let allHidden = !store.snapshot.accounts.isEmpty
        Text(allHidden ? "All accounts are hidden" : "No accounts yet").aimText(.section)
        Text(allHidden ? "Show one from its More menu on Accounts." : "Open Switch to add an account.")
          .aimText(.secondary, tint: MenuBarPresentation.quietInk)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityElement(children: .combine)
    } else {
      let hasOpenTool = store.actions.openTool != nil
      let layout = MenuBarRowLayout(rows) {
        MenuBarPresentation.expansionHeight($0, hasOpenTool: hasOpenTool) * store.expansionAmount($0.id)
      }
      ScrollViewReader { proxy in
        AIMScrollView(name: "menu-bar") {
          TimelineView(.periodic(from: countdownStart, by: 60)) { context in
            VStack(spacing: 0) {
              ForEach(Array(MenuBarPresentation.groups(rows).enumerated()), id: \.element.first!.providerID) { index, group in
                VStack(spacing: 0) {
                if index > 0 {
                  MenuBarSeparator()
                    .padding(.leading, MenuBarPresentation.inset)
                    .padding(.trailing, MenuBarPresentation.trailingInset)
                    .frame(height: MenuBarPresentation.groupGap)
                }
                ServiceGroupHeader(provider: group[0].providerID,
                  providers: store.snapshot.accounts.map(\.providerID),
                  showsInTray: !store.snapshot.hiddenServices.contains(group[0].providerID))
                .equatable()
                .padding(.leading, MenuBarPresentation.inset)
                .padding(.trailing, MenuBarPresentation.trailingInset)
                .frame(height: MenuBarPresentation.groupHeaderHeight)
                VStack(spacing: MenuBarPresentation.accountGap) {
                ForEach(group) { account in
                MenuBarRow(
                  account: account,
                  now: context.date,
                  showsUsed: showsUsed,
                  isSwitching: store.switchingAccountID == account.id,
                  isFocused: keyboardActive && focusedID == account.id,
                  error: store.rowErrors[account.id],
                  expanded: store.expandedAccountID == account.id,
                  canSwitch: store.canSwitch(account),
                  isRefreshingUsage: store.isRefreshingUsage,
                  store: store, hover: hover, previewHovered: previewHoveredID == account.id,
                  showsInTray: !store.snapshot.hiddenAccounts.contains(account.id))
                .equatable()
                .id(account.id)
                .focusable(MenuBarPresentation.canExpand(account, hasOpenTool: store.actions.openTool != nil))
                .focused($focusedID, equals: account.id)
                .focusEffectDisabled()
                }
                }
                }
                .modifier(ServiceGroupReorder(provider: group[0].providerID,
                  leadingInset: index > 0 ? MenuBarPresentation.groupGap : 0))
              }
            }
            .padding(.vertical, MenuBarRowLayout.edgeInset)
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .named("menuBarList")) { phase in
              switch phase {
              case .active(let point): hover.point(serviceReorder.source == nil ? point : nil)
              case .ended: hover.point(nil)
              }
            }
            .background(GeometryReader { geometry in
              Color.clear.preference(key: MenuBarScrollOffset.self,
                value: -geometry.frame(in: .named("menuBarList")).minY)
            })
          }
          .padding(.trailing, AIMScroller.gutter)
        }
        .coordinateSpace(name: "menuBarList")
        .onPreferenceChange(MenuBarScrollOffset.self) { hover.scroll(to: $0) }
        .scrollBounceBehavior(.basedOnSize)
        .onChange(of: focusedID) { _, id in
          if let id { proxy.scrollTo(id) }
        }
      }
      .onChange(of: layout, initial: true) { _, layout in
        // A dragged service moves the rows under the pointer; none of them lights until the next move.
        if serviceReorder.source != nil { hover.point(nil) }
        hover.update(layout)
      }
      // A closed popover sends no hover exit, so the row under the pointer would stay lit next time.
      .onDisappear { hover.point(nil) }
      .onAppear {
        // Start on the default account so Return never switches by surprise.
        focusedID = rows.first(where: {
          $0.isActive && MenuBarPresentation.canExpand($0, hasOpenTool: store.actions.openTool != nil)
        })?.id
      }
    }
  }

  private func handle(_ press: KeyPress) -> KeyPress.Result {
    let rows = store.rows.filter { MenuBarPresentation.canExpand($0, hasOpenTool: store.actions.openTool != nil) }
    switch press.key {
    case .tab:
      keyboardActive = true
      return .ignored
    case .downArrow, .upArrow:
      keyboardActive = true
      guard let next = MenuBarPresentation.neighbor(
        of: focusedID, in: rows.map(\.id), step: press.key == .downArrow ? 1 : -1)
      else { return .ignored }
      focusedID = next
      return .handled
    case .return, .space:
      guard let id = focusedID, let account = rows.first(where: { $0.id == id }) else { return .ignored }
      store.toggleExpanded(account)
      return .handled
    default:
      return .ignored
    }
  }
}

private struct MenuBarContentHeight: ViewModifier {
  @ObservedObject var store: MenuBarPopoverStore
  let subtracting: CGFloat

  init(store: MenuBarPopoverStore, subtracting: CGFloat = 0) {
    self.store = store
    self.subtracting = subtracting
  }

  func body(content: Content) -> some View {
    content.frame(height: store.contentHeight - subtracting, alignment: .top)
  }
}

private struct MenuBarScrollOffset: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
