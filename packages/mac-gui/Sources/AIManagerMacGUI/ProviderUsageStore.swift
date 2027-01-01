import AIManagerCore
import Foundation
import SwitchAppModel

// Foundation-only pieces of the generic provider usage pipeline. The production and demo model
// checks compile this file next to AccountViewModel.swift, so it must not import UI frameworks.

extension ProviderID {
  /// Display name that knows the generic provider catalog ("OpenRouter", not "Openrouter").
  var guiName: String {
    [ProviderID.codex, .grokBuild, .droid, .claudeCode].contains(self)
      ? displayName : (ProviderCatalog.spec(self)?.name ?? displayName)
  }
}

/// The "Hide email addresses" privacy setting. Every place that shows an account email passes the
/// text through `display`, so the main window, menu popover, status-item tooltip, and
/// notifications agree.
enum EmailPrivacy {
  static let key = "hideEmailAddresses"
  static let domainsKey = "showEmailDomains"
  static let privacyModeKey = "privacyMode"

  static func isEnabled(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key) }
  static func showsDomains(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: domainsKey) }
  static func isPrivacyMode(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: privacyModeKey) }

  static func settings(
    privacy: Bool = isPrivacyMode(), hide: Bool = isEnabled(), showDomains: Bool = showsDomains()
  ) -> PrivacySettings {
    PrivacySettings(privacyMode: privacy, hideEmails: hide, showDomains: showDomains)
  }

  // One copy of the rules lives in SwitchAppModel's PrivacyText; these read the Mac defaults.
  static func fakeName(seed: String) -> String { PrivacyText.fakeName(seed: seed) }
  static func fakeEmail(seed: String) -> String { PrivacyText.fakeEmail(seed: seed) }
  static func mask(_ email: String) -> String { PrivacyText.mask(email) }
  static func abbreviated(_ email: String) -> String { PrivacyText.abbreviated(email) }

  /// Privacy takes priority over the domain display choice.
  static func display(
    _ text: String, hide: Bool = EmailPrivacy.isEnabled(),
    showDomains: Bool = EmailPrivacy.showsDomains(), privacy: Bool = EmailPrivacy.isPrivacyMode()
  ) -> String {
    PrivacyText.display(text, settings(privacy: privacy, hide: hide, showDomains: showDomains))
  }
}

extension AccountIdentity {
  /// Primary account label. Secret accounts have no email, so a short key tail tells them apart.
  /// Emails follow the domain display and privacy settings.
  var accountLabel: String {
    displayLabel(privacy: EmailPrivacy.isPrivacyMode())
  }

  var renameDraft: String { PrivacyText.renameDraft(self, EmailPrivacy.settings()) }

  var realAccountLabel: String { displayLabel(privacy: false, hide: false, showDomains: true) }

  func displayLabel(
    privacy: Bool, hide: Bool = EmailPrivacy.isEnabled(), showDomains: Bool = EmailPrivacy.showsDomains()
  ) -> String {
    PrivacyText.label(self, EmailPrivacy.settings(privacy: privacy, hide: hide, showDomains: showDomains))
  }
}

extension DroidAccountError {
  var privacyDescription: String { PrivacyText.describe(self, EmailPrivacy.settings()) }
}

extension AIManagerError {
  var privacyDescription: String {
    guard EmailPrivacy.isPrivacyMode(), case .signInIdentityMismatch(let signedIn, let target) = self else {
      return localizedDescription
    }
    func label(_ value: String) -> String {
      value.contains("@") ? EmailPrivacy.display(value) : EmailPrivacy.fakeName(seed: value)
    }
    return Self.signInIdentityMismatch(signedIn: label(signedIn), target: label(target)).localizedDescription
  }
}

// MARK: - Provider status

/// Last good incident of one provider and when it was read.
struct ProviderStatusEntry: Equatable, Sendable {
  var incident: ProviderIncident
  var checkedAt: Date
}

extension ProviderIncident {
  enum Severity: Equatable, Sendable { case warning, critical }

  /// Yellow for minor and maintenance, red for major and critical, nothing for none and unknown.
  var severity: Severity? {
    switch indicator {
    case .minor, .maintenance: .warning
    case .major, .critical: .critical
    case .none, .unknown: nil
    }
  }

  /// Tooltip and accessibility value: the description and "updated <relative time>".
  func summary(checkedAt: Date, now: Date = Date()) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .full
    let age = formatter.localizedString(for: updatedAt ?? checkedAt, relativeTo: now)
    let text = description?.trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(text.flatMap { $0.isEmpty ? nil : $0 } ?? "Service issue") · updated \(age)"
  }
}

/// Polls provider incident feeds: each feed at most once every five minutes, four at a time,
/// and a failed fetch keeps the last good value. Pass `enabled: false` to stop all requests.
actor ProviderStatusPoller {
  static let interval: TimeInterval = 5 * 60
  static let maxConcurrent = 4
  static let enabledKey = "checkProviderStatus"

  /// "Check provider status" is on unless the user turned it off.
  static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
  }

  typealias Fetch = @Sendable (ProviderID, URL?) async -> ProviderIncident?

  private let fetch: Fetch
  private typealias Feed = ProviderStatusFetcher.Feed
  private var attempts: [Feed: Date] = [:]
  private var entries: [Feed: ProviderStatusEntry] = [:]

  init(fetch: @escaping Fetch = { id, page in await ProviderStatusFetcher.fetch(id, statusPage: page) }) {
    self.fetch = fetch
  }

  /// Returns the last good entry of each provider in `ids`.
  func poll(_ ids: [ProviderID], enabled: Bool, now: Date = Date()) async -> [ProviderID: ProviderStatusEntry] {
    guard enabled else {
      attempts = [:]
      entries = [:]
      return [:]
    }
    let feeds = Dictionary(grouping: Set(ids)) { id in
      ProviderStatusFetcher.feed(id, statusPage: ProviderCatalog.spec(id)?.statusPage)
    }
    let due = feeds.keys.filter { feed in
      guard let last = attempts[feed] else { return true }
      return now.timeIntervalSince(last) >= Self.interval
    }
    for feed in due { attempts[feed] = now }
    let fetch = fetch
    await withTaskGroup(of: (Feed, ProviderIncident?).self) { group in
      var pending = due[...]
      func launch(_ feed: Feed) {
        guard let id = feeds[feed]?.first else { return }
        group.addTask { (feed, await fetch(id, ProviderCatalog.spec(id)?.statusPage)) }
      }
      for _ in 0..<min(Self.maxConcurrent, due.count) {
        if let feed = pending.popFirst() { launch(feed) }
      }
      while let (feed, incident) = await group.next() {
        if let incident, attempts[feed] == now {
          entries[feed] = ProviderStatusEntry(incident: incident, checkedAt: now)
        }
        // Disabling checks clears attempts while the first batch is in flight.
        if let next = pending.popFirst(), attempts[next] == now { launch(next) }
      }
    }
    var result = [ProviderID: ProviderStatusEntry]()
    for (feed, providers) in feeds {
      for id in providers { result[id] = entries[feed] }
    }
    return result
  }
}

enum UsageRefreshSource: Hashable, Sendable {
  case codex, provider

  init(_ id: ProviderID) {
    self = id == .codex ? .codex : .provider
  }
}

enum MenuBarTokenPeriod: String, CaseIterable, Identifiable, Sendable {
  case sinceReset, today, yesterday, weekly, monthly, yearly
  var id: Self { self }

  func tokens(in rows: [CodexDailyUsageSnapshot], usage: CodexAccountUsageSnapshot?, now: Date = Date()) -> Int64 {
    guard self == .sinceReset else {
      let period = CodexTokenPeriod(rawValue: rawValue) ?? .weekly
      return period.tokens(in: rows, endingAt: now)
    }
    let bucket = usage?.rateLimits?.defaultBucket
    let windows = [bucket?.primary, bucket?.secondary].compactMap { $0 }
    guard let weekly = windows.filter({ ($0.windowDurationMinutes ?? 0) >= 10_080 })
      .max(by: { ($0.windowDurationMinutes ?? 0) < ($1.windowDurationMinutes ?? 0) }),
      let reset = weekly.resetsAt,
      let minutes = weekly.windowDurationMinutes,
      minutes > 0
    else { return CodexTokenPeriod.weekly.tokens(in: rows, endingAt: now) }
    let start = reset.addingTimeInterval(-TimeInterval(minutes) * 60)
    return CodexTokenPeriod.tokens(in: rows, from: start, through: now)
  }
}

/// Last known usage and refresh state for one saved account.
struct ProviderUsageState: Equatable, Sendable {
  var usage: ProviderUsage?
  var codexSnapshot: CodexAccountUsageSnapshot?
  var codexCache: CachedCodexAccountUsage?
  var retainedDaily: [CodexDailyUsageSnapshot]?
  var menuTotals: [MenuBarTokenPeriod: Int64] = [:]

  mutating func releaseHistory(now: Date = Date()) {
    guard let rows = retainedDaily else { return }
    menuTotals = rows.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: MenuBarTokenPeriod.allCases.map {
      ($0, $0.tokens(in: rows, usage: codexSnapshot, now: now))
    })
    retainedDaily = nil
    let current = codexSnapshot == codexCache?.snapshot
    codexCache = codexCache?.withoutHistory()
    if current { codexSnapshot = codexCache?.snapshot }
  }
  var error: String?
  /// The provider error behind `error`, so the cadence can honor a rate limit's retry time.
  var providerError: ProviderError?
  var needsSignIn = false
  var needsKeychainAccess = false
  /// End of the latest attempt, successful or not.
  var checkedAt: Date?
  var isRefreshing = false
  /// How soon the timer reads this account again.
  var pace = UsageRefreshPace()

  /// Last good values kept after a failed check.
  var isOutdated: Bool { usage != nil && error != nil }

  func windows(for account: AccountRecord, hidden: Set<String>) -> [UsageWindow] {
    var provider = SwitchAppModel.ProviderUsageState()
    provider.usage = usage
    provider.needsSignIn = needsSignIn
    return AccountPresentation.windows(account, codex: codexSnapshot, provider: provider, hidden: hidden)
  }
}

enum ProviderUsagePolicy {
  /// A provider stays busy until its last active account finishes. Queued reads have no start time yet.
  static func refreshingProviderIDs(
    accounts: [AccountRecord], usage: [UUID: ProviderUsageState], movingDroidChats: Bool
  ) -> Set<ProviderID> {
    var ids = Set(accounts.compactMap { usage[$0.id]?.isRefreshing == true ? $0.identity.providerID : nil })
    if movingDroidChats { ids.insert(.droid) }
    return ids
  }

  /// Keep the regular tick for new or resumed accounts. A read that started between ticks gets
  /// its own deadline, so enforcing the exact provider minimum doesn't cost another 30 seconds.
  static func nextTick(
    accounts: [AccountRecord], usage: [UUID: ProviderUsageState], now: Date = Date()
  ) -> Date {
    // Leave a small margin for dispatch from the previous tick to the first read.
    var next = now.addingTimeInterval(UsageRefreshPace.fast + 0.25)
    for account in accounts {
      guard let due = usage[account.id]?.pace.nextRead(account.identity.providerID, at: now),
            due > now, due < next, !UsageRefreshPause.isPaused(account.id) else { continue }
      next = due
    }
    return next
  }

  static let interval: TimeInterval = 5 * 60
  static let failureCooldown: TimeInterval = 5 * 60
  static let fetchTimeout: TimeInterval = 60
  static let maxConcurrent = 4

  /// `onCadence` is the fixed timer tick: it ignores the age of the cache but not a failure.
  static func isDue(_ state: ProviderUsageState?, onCadence: Bool, now: Date = Date()) -> Bool {
    guard let state else { return true }
    if state.isRefreshing { return false }
    if state.error != nil, let checkedAt = state.checkedAt,
       !ProviderRefreshPolicy.isDue(lastError: state.providerError, failedAt: checkedAt, now: now,
                                    cooldown: failureCooldown) { return false }
    if onCadence { return true }
    guard let fetchedAt = state.usage?.fetchedAt else { return true }
    return now.timeIntervalSince(fetchedAt) >= interval
  }

  static func failure(_ error: Error) -> (message: String, needsSignIn: Bool) {
    let providerError = error as? ProviderError
    return (error.localizedDescription, providerError?.needsSignIn ?? false)
  }
}

/// `<applicationSupport>/provider-usage-cache.json`: the last good usage of each account, so the
/// window and menu show values before the first network check finishes.
enum ProviderUsageCache {
  private struct File: Codable {
    var version = 1
    var usage: [String: ProviderUsage]
  }

  static func url(in applicationSupport: URL) -> URL {
    applicationSupport.appending(path: "provider-usage-cache.json")
  }

  static func load(from url: URL) -> [UUID: ProviderUsage] {
    guard let data = try? Data(contentsOf: url),
          let file = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
    return Dictionary(uniqueKeysWithValues: file.usage.compactMap { key, value in
      UUID(uuidString: key).map { ($0, value) }
    })
  }

  @discardableResult
  static func saveLatest(_ usage: [UUID: ProviderUsage], to url: URL) -> DispatchGroup {
    SnapshotFileWriter.shared.submit(to: url) { try save(usage, to: url) }
  }

  /// Owner-private (0600) and atomic: the bytes go to a private temporary file, then replace.
  static func save(_ usage: [UUID: ProviderUsage], to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(File(usage: Dictionary(
      uniqueKeysWithValues: usage.map { ($0.key.uuidString, $0.value) })))
    try PrivateFiles.write(data, to: url)
  }

  /// Runs `operation` and fails with a timeout error when it takes longer than `seconds`.
  static func withTimeout<T: Sendable>(
    _ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask { try await operation() }
      group.addTask {
        try await Task.sleep(for: .seconds(seconds))
        throw ProviderError.network("The usage check timed out. Switch will retry later.")
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else { throw CancellationError() }
      return first
    }
  }
}
