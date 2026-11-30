import AppKit
import Combine
import Foundation
import AIManagerCore

/// What one day needs, read off the main actor (AccountViewModel.loadUsageDay).
struct OverviewDayInput: Sendable {
    var points: [UsageHistoryPoint]
    /// Nil when no engine could list sessions.
    var sessions: [UsageDaySession]?
    /// Transcripts Conversations still holds, by Codex thread id.
    var threads: [String: ChatThreadSummary]
}

protocol ChatHistoryProviding: Sendable {
    func attachActivityCache(_ cache: CodexUsageStatisticsCache) async
    func refresh(query: String) async throws -> ChatHistorySnapshot
    func search(query: String) async -> ChatHistorySnapshot
    /// Only the apps in `sources` (empty means all), filtered before the list limit.
    func refresh(query: String, sources: Set<ChatThreadSource>) async throws -> ChatHistorySnapshot
    func search(query: String, sources: Set<ChatThreadSource>) async -> ChatHistorySnapshot
    func detail(for id: String) async throws -> ChatThreadDetail?
    func page(for id: String, offset: Int, query: String, filter: ChatMessageFilter) async throws -> ChatThreadDetail?
    func clearCache() async throws
    func cleanupSummaries() async -> [ChatThreadSummary]
    func preserveActivity(for sources: [URL]) async throws
    func addClaudeRoots(_ homes: [URL]) async
}

extension AccountRecord {
    /// Accounts shown with the generic detail view. Codex, Grok Build, Droid, and Claude Code keep their own.
    var usesGenericDetail: Bool {
        ![ProviderID.codex, .grokBuild, .droid, .claudeCode].contains(identity.providerID)
    }
}

extension ChatHistoryProviding {
    func attachActivityCache(_ cache: CodexUsageStatisticsCache) async {}
    func addClaudeRoots(_ homes: [URL]) async {}
    func refresh(query: String, sources: Set<ChatThreadSource>) async throws -> ChatHistorySnapshot {
        try await refresh(query: query)
    }
    func search(query: String, sources: Set<ChatThreadSource>) async -> ChatHistorySnapshot {
        await search(query: query)
    }
    func cleanupSummaries() async -> [ChatThreadSummary] { [] }
    func preserveActivity(for sources: [URL]) async throws {
        throw AIManagerError.operationFailed("The activity ledger is unavailable. Conversations were kept.")
    }
    func page(for id: String, offset: Int, query: String, filter: ChatMessageFilter) async throws -> ChatThreadDetail? {
        guard let detail = try await detail(for: id) else { return nil }
        let result = try await ChatMessageSearch.search(detail.messages, query: query, filter: filter)
        let messages = Array(result.messages.dropFirst(offset).prefix(100))
        let next = offset + messages.count
        return ChatThreadDetail(thread: detail.thread, messages: messages, omittedMessageCount: 0,
            matchingMessageCount: result.matchingMessageCount,
            nextOffset: next < result.matchingMessageCount ? next : nil)
    }
}

/// Codex chats from `index`, plus Claude Code sessions from `claude` merged into one list.
/// Cleanup and activity stay Codex only.
private struct IndexedChatHistoryProvider: ChatHistoryProviding {
    let index: ChatHistoryIndex
    let claude: ClaudeChatIndex?

    func attachActivityCache(_ cache: CodexUsageStatisticsCache) async {
        await index.attachActivityCache(cache)
    }

    func addClaudeRoots(_ homes: [URL]) async { await claude?.addRoots(homes) }

    func refresh(query: String) async throws -> ChatHistorySnapshot { try await refresh(query: query, sources: []) }

    func search(query: String) async -> ChatHistorySnapshot { await search(query: query, sources: []) }

    func refresh(query: String, sources: Set<ChatThreadSource>) async throws -> ChatHistorySnapshot {
        async let codex = index.refresh(query: query, sources: sources)
        guard let claude else { return try await codex }
        let sessions = try await claude.refresh(query: query, sources: sources)
        return .merging(try await codex, sessions)
    }

    func search(query: String, sources: Set<ChatThreadSource>) async -> ChatHistorySnapshot {
        let codex = await index.search(query: query, sources: sources)
        guard let claude else { return codex }
        return .merging(codex, await claude.search(query: query, sources: sources))
    }

    func detail(for id: String) async throws -> ChatThreadDetail? {
        try await page(for: id, offset: 0, query: "", filter: .all)
    }

    func page(for id: String, offset: Int, query: String, filter: ChatMessageFilter) async throws -> ChatThreadDetail? {
        if let detail = try await claude?.detail(for: id, offset: offset, query: query, filter: filter) {
            return detail
        }
        return try await index.detail(for: id, offset: offset, query: query, filter: filter)
    }

    func clearCache() async throws {
        await claude?.clearCache()
        try await index.clearCache()
    }
    func cleanupSummaries() async -> [ChatThreadSummary] { await index.cleanupSummaries() }
    func preserveActivity(for sources: [URL]) async throws { try await index.preserveActivity(for: sources) }
}

struct RebuildableCacheSizes: Equatable, Sendable {
    let usageBytes: Int64
    let conversationBytes: Int64
}

enum AccountModalMode {
    case add
    case advancedImport
}

@MainActor
final class AccountViewModel: ObservableObject {
    static let usageRefreshInterval = AccountManager.usageRefreshInterval

    static func automaticUsageRefreshIsDue(
        fetchedAt: Date?,
        failedAt: Date?,
        onCadence: Bool = false,
        now: Date = Date()
    ) -> Bool {
        if let failedAt, now.timeIntervalSince(failedAt) < 5 * 60 { return false }
        if onCadence { return true }
        guard let fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) >= usageRefreshInterval
    }

    #if AI_MANAGER_PREVIEW
    enum Scenario { case demo, empty, allStates, historyStress }
    #endif

    @Published var status: ManagerStatus? {
        didSet { rebuildAccountPresentations() }
    }
    @Published var selectedAccountID: UUID? {
        didSet {
            if let oldValue, oldValue != selectedAccountID { previousSelectedAccountID = oldValue }
        }
    }
    private(set) var previousSelectedAccountID: UUID?
    @Published var discoveries: [DiscoveredSource] = []
    @Published var isBusy = false
    @Published var refreshedAt: Date?
    @Published var errorMessage: String?
    var signInIdentityError: AIManagerError?
    var displayedErrorMessage: String? {
        guard let errorMessage else { return nil }
        return displaySignInError(errorMessage)
    }

    private func displaySignInError(_ text: String) -> String {
        guard let signInIdentityError else { return text }
        return text.replacingOccurrences(of: signInIdentityError.localizedDescription,
            with: signInIdentityError.privacyDescription)
    }
    /// The result of the last action. No page renders it: the app posts it as a macOS notification.
    @Published var notice: String? {
        didSet { if let notice { postMessage(notice) } }
    }
    /// Delivers a message to the user. Only the app installs one; checks and Preview leave it nil.
    var messagePoster: ((String) -> Void)?
    @Published var showImport = false
    @Published var accountModalMode: AccountModalMode = .add
    @Published var providers: [ProviderDescriptor] = AccountManager.providerCatalog
    @Published var pendingLoginSessions: [AccountLoginSession] = []
    @Published var accountLoginSession: AccountLoginSession?
    @Published var accountLoginState: AccountLoginState?
    @Published var accountLoginMessage: String?
    var displayedAccountLoginMessage: String? {
        guard let accountLoginMessage else { return nil }
        let text = displaySignInError(accountLoginMessage)
        return text != accountLoginMessage ? text : EmailPrivacy.display(accountLoginMessage)
    }
    @Published var signInAccountID: UUID?
    @Published var selectedProviderID: ProviderID = .codex
    /// Providers whose login is already present on this Mac, found when Add Account opens.
    @Published var signedInProviderIDs: Set<ProviderID> = []
    @Published var importMode: ImportMode = .authOnly
    @Published var selectedSourceID: String?
    @Published var importPlan: ImportPlan?
    @Published var conflictChoices: [String: ConflictChoice] = [:]
    @Published var importResult: ImportResult?
    @Published var accountHistory: [UUID: HistorySummary] = [:]
    @Published var accountUsage: [UUID: CachedCodexAccountUsage] = [:]
    @Published var usageSnapshots: [UUID: CodexAccountUsageSnapshot] = [:] {
        didSet { rebuildAccountPresentations() }
    }
    @Published var retainedDailyUsage: [UUID: [CodexDailyUsageSnapshot]] = [:]
    @Published var apiPrice: CodexAPIPrice?
    @Published var usageRefreshAccountID: UUID?
    @Published var usageError: String?
    /// Usage of every account whose provider is not Codex. Codex keeps its own pipeline above.
    @Published var providerUsage: [UUID: ProviderUsageState] = [:] {
        didSet { rebuildAccountPresentations() }
    }
    @Published private(set) var accountWindows: [UUID: [UsageWindow]] = [:]
    private var presentationPreferences = Set<AnyCancellable>()
    private var presentationHiddenRows: [UUID: String] = [:]
    /// Last good incident of each provider that has a saved account. Empty when status checks are off.
    @Published var providerStatus: [ProviderID: ProviderStatusEntry] = [:]
    /// Local Claude Code usage across all profiles, from the log scan.
    @Published var claudeActivity: ClaudeActivitySummary?
    @Published var isClaudeActivityLoading = false
    @Published var droidActivity: ClaudeActivitySummary?
    @Published var isDroidActivityLoading = false
    /// Droid missions on this Mac, newest first, each with its owner when Switch knows it.
    @Published var droidMissions: [DroidMission] = []
    /// A year of daily usage for the Overview charts. Nil until the first load ends.
    @Published var usageHistory: UsageHistorySnapshot?
    @Published var isUsageHistoryLoading = false
    /// Counts loads, so a page can tell a new snapshot from the one it drew.
    @Published var usageHistoryVersion = 0
    @Published var claudeShellIntegrationOn = false
    @Published var claudeShellIntegrationError: String?
    @Published var chatHistory = ChatHistorySnapshot()
    @Published var selectedChatID: String? {
        didSet { if selectedChatID != oldValue { ChatPlace.saveSelected(selectedChatID) } }
    }
    @Published var selectedChat: ChatThreadDetail?
    /// The Markdown blocks of every loaded message, parsed off the main actor together with the page,
    /// so a row never shows plain text first and then changes height.
    @Published var chatPresentations: [String: ChatMessagePresentation] = [:]
    @Published var isChatHistoryLoading = true
    @Published var isChatPageLoading = false
    var selectedChatQuery = ""
    var selectedChatFilter: ChatMessageFilter = .all
    @Published var isChatLoading = false
    @Published var chatHistoryError: String?
    @Published private(set) var isUnavailable = false
    @Published private(set) var hasLoaded = false

    let paths: ManagerPaths
    /// Maintenance: the chosen source, backup sets, schedule, and recent snapshots.
    lazy var maintenance = MaintenanceStore(model: self)
    let manager: AccountManager?
    var usageCache: CodexUsageStatisticsCache?
    let usageDatabaseURL: URL?
    let pricingResolver: CodexAPIPricingResolver?
    let providerUsageCacheURL: URL?
    var providerUsageCacheLoaded = false
    let statusPoller = ProviderStatusPoller()
    let claudeScanner: ClaudeCostScanner?
    let droidScanner = DroidSessionScanner()
    let claudePricing: ClaudePricingSource?
    var usageErrorAccountID: UUID?
    var usageHistoryLoadedAt: Date?
    var needsUsageHistoryReload = false
    /// The engine behind `usageHistory`; the day sheet asks it for the sessions of one day.
    var usageEngine: UsageHistory?
    let chatHistoryProvider: (any ChatHistoryProviding)?
    let chatHistoryMonitor: (any ChatHistoryMonitoring)?
    #if AI_MANAGER_PREVIEW
    private(set) var scenario: Scenario?
    #endif
    private(set) var unavailableReason: String? = nil
    var actionGeneration = 0
    private var isActivationReloading = false
    var isRefreshingDroidConversations = false
    var lastDroidBindingReport: DroidSessionBindingReport?
    var chatSelectionGeneration = 0
    var hasScannedChatHistory = false
    var requestedChatHistoryQuery = ""
    var appliedChatHistoryQuery: String?
    var requestedChatHistorySources: Set<ChatThreadSource> = []
    var appliedChatHistorySources: Set<ChatThreadSource> = []
    var chatDetailTask: Task<ChatThreadDetail?, Error>?

    // MARK: Generic provider accounts

    @Published var droidAccountName = "Droid 1"
    /// The account the add or sign-in sheet saved; its Done step names this one.
    @Published var addedAccountID: UUID?
    var addedAccount: AccountRecord? { status?.accounts.first { $0.id == addedAccountID } }
    @Published var droidAPIKey = ""
    @Published var droidUsageKeySaved: Set<UUID> = []
    var droidConfirmation: ((String, String) -> Bool)?

    /// Shows a Droid confirm as the app's sheet on the main window; nil when no main window is open.
    /// The app supplies the presenter at launch, so this model also builds without the views.
    var presentDroidConfirm: (@MainActor (String, String) async -> Bool?)?

    /// The account whose Rename dialog is open.
    @Published var renamingAccountID: UUID?

    init(
        paths: ManagerPaths,
        manager injectedManager: AccountManager? = nil,
        chatHistoryProvider injectedChatHistoryProvider: (any ChatHistoryProviding)? = nil,
        chatHistoryMonitor injectedChatHistoryMonitor: (any ChatHistoryMonitoring)? = nil
    ) {
        self.paths = paths
        usageCache = nil
        providerUsageCacheURL = ProviderUsageCache.url(in: paths.applicationSupport)
        usageDatabaseURL = paths.applicationSupport.appending(path: "cache/account-usage.sqlite")
        let pricingCacheURL = paths.applicationSupport.appending(path: "cache/model-pricing.json")
        pricingResolver = CodexAPIPricingResolver(cacheURL: pricingCacheURL)
        let pricing = ClaudePricingSource(cacheURL: pricingCacheURL)
        claudePricing = pricing
        let support = paths.applicationSupport
        claudeScanner = paths.isolationRoot == nil ? ClaudeCostScanner(
            rootProvider: { ClaudeCostScanner.defaultRoots(home: paths.userHome) },
            cacheURL: ClaudeCostScanner.cacheURL(in: support),
            legacyCacheURLs: [support.appending(path: "claude-cost-cache.json"),
                              support.appending(path: "cache/claude-history.json")],
            pricing: pricing.loader()) : nil
        do {
            manager = try injectedManager ?? AccountManager(paths: paths)
            Self.removeObsoleteConversationIndex(in: support)
            chatHistoryProvider = injectedChatHistoryProvider
                ?? IndexedChatHistoryProvider(index: ChatHistoryIndex(
                    home: paths.sharedRoot,
                    cacheFile: paths.applicationSupport.appending(
                        path: "cache/chat-history-v1.json")),
                    // A test home never reads the real Claude folders.
                    claude: paths.isolationRoot != nil ? nil : ClaudeChatIndex(
                        cacheFile: paths.applicationSupport.appending(path: "cache/claude-chat-history-v1.json")))
            chatHistoryMonitor = injectedChatHistoryMonitor
                ?? FSEventChatHistoryMonitor(home: paths.sharedRoot, claudeFolders: paths.isolationRoot != nil
                    ? [] : ClaudeChatIndex.projectsFolders(ClaudeCostScanner.defaultRoots()))
        } catch {
            manager = nil
            chatHistoryProvider = nil
            chatHistoryMonitor = nil
            isUnavailable = true
            hasLoaded = true
            unavailableReason = "Switch could not open its private data folder. \(error.localizedDescription)"
            errorMessage = unavailableReason
        }
        // Conversations reopens on the conversation that was selected at quit.
        selectedChatID = ChatPlace.selectedID()
        watchPresentationPreferences()
    }

    #if AI_MANAGER_PREVIEW
    init(scenario: Scenario = .demo, demoPaths: ManagerPaths? = nil) {
        paths = demoPaths ?? DemoData.paths
        manager = nil
        providerUsageCacheURL = nil
        claudeScanner = nil
        claudePricing = nil
        usageCache = nil
        usageDatabaseURL = nil
        pricingResolver = nil
        chatHistoryProvider = nil
        chatHistoryMonitor = nil
        self.scenario = scenario
        reset(to: scenario)
        watchPresentationPreferences()
    }

    var isDemo: Bool { scenario != nil }
    #endif

    var selectedAccount: AccountRecord? {
        status?.accounts.first { $0.id == selectedAccountID }
    }

    private func watchPresentationPreferences() {
        DefaultsChanges.publisher(for: [EmailPrivacy.privacyModeKey, EmailPrivacy.key, EmailPrivacy.domainsKey])
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &presentationPreferences)
        $status
            .map { Set(($0?.accounts ?? []).map { Self.hiddenRowsKey($0.id) }) }
            .removeDuplicates()
            .map { DefaultsChanges.publisher(for: $0) }
            .switchToLatest()
            .sink { [weak self] in self?.rebuildAccountPresentations() }
            .store(in: &presentationPreferences)
    }

    private static func hiddenRowsKey(_ id: UUID) -> String {
        "hiddenUsageRows.\(id.uuidString)"
    }

    private func hiddenPresentationRows() -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: (status?.accounts ?? []).map {
            ($0.id, UserDefaults.standard.string(forKey: Self.hiddenRowsKey($0.id)) ?? "")
        })
    }

    private func rebuildAccountPresentations() {
        presentationHiddenRows = hiddenPresentationRows()
        let next = Dictionary(uniqueKeysWithValues: (status?.accounts ?? []).map {
            ($0.id, makeAccountWindows(for: $0))
        })
        if next != accountWindows { accountWindows = next }
    }

    private func makeAccountWindows(for account: AccountRecord) -> [UsageWindow] {
        if account.verification.state == .needsSignIn { return [] }
        let hidden = Set((presentationHiddenRows[account.id] ?? "").split(separator: "\n").map(String.init))
        if account.identity.providerID == .codex {
            guard let limits = usageSnapshots[account.id]?.rateLimits else { return [] }
            var seen = Set<String>()
            var result: [(window: UsageWindow, bucket: String)] = []
            func append(_ bucket: CodexRateLimitBucketSnapshot, key: String) {
                guard seen.insert(bucket.id ?? key).inserted else { return }
                let name = CodexBucketNaming.title(id: bucket.id, name: bucket.name, model: bucket.model, fallback: key)
                for row in bucket.windowRows(idPrefix: "\(key)/") where !hidden.contains(row.usage.id) {
                    result.append((row.usage, name))
                }
            }
            if let bucket = limits.defaultBucket { append(bucket, key: bucket.id ?? "default") }
            for (key, bucket) in limits.buckets.sorted(by: {
                $0.key.localizedStandardCompare($1.key) == .orderedAscending
            }) { append(bucket, key: key) }
            let titles = result.map(\.window.title)
            return result.map { item in
                var window = item.window
                if titles.filter({ $0 == window.title }).count > 1 { window.title = "\(item.bucket) · \(window.title)" }
                return window
            }
        }
        guard let state = providerUsage[account.id], !state.needsSignIn, let usage = state.usage else { return [] }
        return usage.windows.filter { !hidden.contains($0.id) }
    }

    func load() async {
        defer { hasLoaded = true; maintenance.start() }
        guard let manager else {
            #if AI_MANAGER_PREVIEW
            if status == nil, let scenario { reset(to: scenario) }
            if scenario == nil { reportUnavailable() }
            #else
            reportUnavailable()
            #endif
            return
        }
        await perform(
            failure: "Couldn’t load accounts.",
            recovery: "Refresh after resolving any item shown in Backup."
        ) {
            if hasLoaded {
                try await reloadStatus(using: manager)
            } else {
                apply(try await manager.refreshAccounts(includeDiscoveries: false))
            }
            let newStatus = status!
            if selectedAccountID == nil {
                selectedAccountID = newStatus.firstDefaultAccountID ?? newStatus.accounts.first?.id
            }
        }
        await loadCachedUsage()
        await loadProviderUsageCache()
        await loadClaudeShellIntegration()
        Task { await self.loadAPIPricing() }
        Task { await self.refreshAutomaticUsage() }
        Task { await self.refreshProviderUsage() }
    }

    func reloadAfterActivation() async {
        guard hasLoaded, !showImport, !isBusy, !isActivationReloading, let manager else { return }
        isActivationReloading = true
        defer { isActivationReloading = false }
        do {
            await refreshDroidConversations()
            try await reloadStatus(using: manager)
            await loadCachedUsage()
            Task { await self.loadAPIPricing() }
            Task { await self.refreshAutomaticUsage() }
            Task { await self.refreshProviderUsage() }
        } catch {
            errorMessage = "Couldn’t refresh accounts. \(error.localizedDescription)"
        }
    }

    func refresh() async {
        if let manager {
            await perform(failure: "Couldn’t refresh accounts.", recovery: "Try Refresh again.") {
                apply(try await manager.refreshAccounts(includeDiscoveries: false))
                refreshedAt = Date()
                notice = "Accounts refreshed."
            }
            await loadCachedUsage()
            Task { await self.loadAPIPricing() }
            await refreshDefaultUsage()
            await refreshProviderUsage(accountIDs: providerUsageAccountIDs)
            Task { await self.refreshSideChecks(forceClaudeActivity: true) }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            refreshedAt = Date()
            notice = "Demo data refreshed. Accounts and selections are unchanged."
        }
        #else
        reportUnavailable()
        #endif
    }

    #if AI_MANAGER_PREVIEW
    func reset(to scenario: Scenario = .demo) {
        guard isDemo else { return }
        actionGeneration += 1
        self.scenario = scenario
        let accounts = scenario == .empty
            ? [] : DemoData.accounts + DemoData.serviceAccounts + DemoData.genericAccounts
        var defaultAccountIDs: [String: UUID] = [:]
        for account in accounts where defaultAccountIDs[account.identity.providerID.rawValue] == nil {
            defaultAccountIDs[account.identity.providerID.rawValue] = account.id
        }
        status = ManagerStatus(
            accounts: accounts,
            defaultAccountID: nil,
            defaultAccountIDs: defaultAccountIDs,
            sharedRoot: paths.sharedRoot,
            pendingRecovery: scenario == .allStates
                ? [DemoData.recovery(paths: paths), DemoData.recoveryConflict(paths: paths)] : [],
            linkedSettingsDivergences: scenario == .allStates ? [DemoData.divergence(paths: paths)] : []
        )
        selectedAccountID = accounts.first?.id
        discoveries = scenario == .empty ? [] : DemoData.discoveries
        selectedSourceID = discoveries.first(where: { $0.support == .supportedChatGPT })?.id
        isBusy = false
        refreshedAt = nil
        errorMessage = scenario == .allStates ? "One account needs sign-in before it can be opened." : nil
        notice = scenario == .allStates ? "Demo backup and settings issues are ready to review." : nil
        showImport = false
        accountModalMode = .add
        providers = AccountManager.providerCatalog
        pendingLoginSessions = []
        accountLoginSession = nil
        accountLoginState = nil
        accountLoginMessage = nil
        selectedProviderID = .codex
        importMode = .authOnly
        importPlan = nil
        conflictChoices = [:]
        importResult = nil
        accountHistory = Dictionary(uniqueKeysWithValues: accounts.map {
            ($0.id, HistorySummary(activeTranscripts: 475, archivedTranscripts: 92, hasIndexes: true))
        })
        usageSnapshots = Dictionary(uniqueKeysWithValues: accounts.enumerated().compactMap { index, account in
            account.identity.providerID == .codex
                ? (account.id, DemoData.usage(account: account, offset: index)) : nil
        })
        providerUsage = scenario == .empty ? [:] : DemoData.providerUsageStates
        providerStatus = scenario == .empty || !ProviderStatusPoller.isEnabled() ? [:] : DemoData.providerStatus
        claudeActivity = scenario == .empty ? nil : DemoData.claudeActivity
        droidActivity = scenario == .empty ? nil : DemoData.droidActivity
        droidMissions = scenario == .empty ? [] : DemoData.droidMissions(accounts: accounts)
        // `--overview-loading` and `--overview-empty` render the two states a screenshot cannot reach otherwise.
        let arguments = CommandLine.arguments
        usageHistory = arguments.contains("--overview-loading") ? nil
            : scenario == .empty || arguments.contains("--overview-empty")
            ? UsageHistorySnapshot(points: [], today: DemoData.usageHistory(accounts: []).today)
            : DemoData.usageHistory(accounts: accounts)
        claudeShellIntegrationOn = false
        claudeShellIntegrationError = nil
        accountUsage = [:]
        usageRefreshAccountID = nil
        usageError = nil
        usageErrorAccountID = nil
        apiPrice = CodexAPIPrice(
            model: "gpt-5.6-sol", inputPerMillion: 4,
            cachedInputPerMillion: 0.4, outputPerMillion: 20)
        let demoThreads = scenario == .empty
            ? [] : (scenario == .historyStress ? DemoData.stressChatThreads : DemoData.chatThreads)
        chatHistory = ChatHistorySnapshot(
            threads: demoThreads,
            totalThreadCount: demoThreads.count,
            matchingThreadCount: demoThreads.count)
        selectedChatID = demoThreads.first?.id
        selectedChat = selectedChatID.flatMap(DemoData.chatDetail)
        chatPresentations = Dictionary(uniqueKeysWithValues: (selectedChat?.messages ?? []).compactMap { message in
            (try? ChatMessagePresenter.parse(message)).map { (message.id, $0) }
        })
        isChatHistoryLoading = false
        isChatLoading = false
        chatHistoryError = nil
        hasScannedChatHistory = true
        hasLoaded = true
    }

    /// Preview only: many accounts and a long daily activity history, so the page-switch check
    /// runs against a large dataset.
    func installScaleFixture(accountCount: Int, activityDays: Int) {
        guard isDemo, var next = status else { return }
        let codex = next.accounts.filter { $0.identity.providerID == .codex }
        guard !codex.isEmpty else { return }
        for index in 0..<accountCount {
            var copy = codex[index % codex.count]
            copy.id = UUID()
            copy.identity.email = "scale\(index)@example.test"
            next.accounts.append(copy)
        }
        status = next
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        day.timeZone = TimeZone(secondsFromGMT: 0)
        let days = (0..<activityDays).map { offset in
            CodexDailyUsageSnapshot(
                startDate: day.string(from: Date().addingTimeInterval(-Double(offset) * 86_400)),
                tokens: Int64(40_000 + (offset * 7_919) % 3_000_000))
        }
        for (offset, account) in next.accounts.enumerated() where account.identity.providerID == .codex {
            let base = DemoData.usage(account: account, offset: offset)
            usageSnapshots[account.id] = CodexAccountUsageSnapshot(
                account: base.account, requiresOpenAIAuthentication: base.requiresOpenAIAuthentication,
                rateLimits: base.rateLimits, usage: base.usage, dailyUsage: days, fetchedAt: base.fetchedAt)
            retainedDailyUsage[account.id] = days
            accountHistory[account.id] = HistorySummary(activeTranscripts: 475, archivedTranscripts: 92, hasIndexes: true)
        }
    }

    /// Preview only: lets the page-freeze check toggle the loading state the Add button follows.
    func setLoadedForCheck(_ loaded: Bool) {
        guard isDemo else { return }
        hasLoaded = loaded
    }
    #endif

    func perform(
        failure: String? = nil,
        recovery: String? = nil,
        _ operation: () async throws -> Void
    ) async {
        guard !isUnavailable else { reportUnavailable(); return }
        guard !isBusy else { return }
        let generation = actionGeneration
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        #if AI_MANAGER_PREVIEW
        if isDemo { try? await Task.sleep(for: .milliseconds(250)) }
        #endif
        guard !Task.isCancelled, generation == actionGeneration else { return }
        do { try await operation() }
        catch {
            if let identityError = error as? AIManagerError, case .signInIdentityMismatch = identityError {
                signInIdentityError = identityError
            }
            let detail = (error as? DroidAccountError)?.privacyDescription ?? error.localizedDescription
            errorMessage = [failure, detail, recovery]
                .compactMap { $0 }
                .joined(separator: " ")
        }
    }

    func postMessage(_ text: String) {
        guard paths.isolationRoot == nil, let messagePoster else { return }
        #if AI_MANAGER_PREVIEW
        guard !isDemo else { return }
        #endif
        messagePoster(text)
    }

    func reportUnavailable() {
        guard isUnavailable else { return }
        errorMessage = unavailableReason ?? "Switch is unavailable until its private data folder can be opened."
    }

    func reloadStatus(
        using manager: AccountManager,
        refreshHistory: Bool = true
    ) async throws {
        let newStatus = try await manager.status()
        if status != newStatus { status = newStatus }
        if refreshHistory {
            let sharedHistory = await manager.historySummary(for: paths.sharedRoot)
            let summaries = Dictionary(uniqueKeysWithValues: newStatus.accounts.map {
                ($0.id, sharedHistory)
            })
            if accountHistory != summaries { accountHistory = summaries }
        }
    }

    private func apply(_ snapshot: AccountSnapshot) {
        status = snapshot.status
        providers = snapshot.providers
        discoveries = snapshot.discoveries
        pendingLoginSessions = snapshot.pendingLoginSessions
        if let current = accountLoginSession,
           !snapshot.pendingLoginSessions.contains(where: { $0.id == current.id }),
           accountLoginState != .completed {
            resetAccountLogin()
        }
    }
}
