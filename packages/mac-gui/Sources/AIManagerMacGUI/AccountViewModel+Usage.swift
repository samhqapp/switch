import Foundation
import AIManagerCore

extension AccountViewModel {
    func history(for account: AccountRecord) -> HistorySummary {
        accountHistory[account.id] ?? HistorySummary()
    }

    func usage(for accountID: UUID) -> CodexAccountUsageSnapshot? {
        if status?.accounts.first(where: { $0.id == accountID })?.verification.state == .needsSignIn {
            return nil
        }
        return usageSnapshots[accountID]
    }

    func cachedUsage(for accountID: UUID) -> CachedCodexAccountUsage? {
        accountUsage[accountID]
    }

    func dailyUsage(for accountID: UUID) -> [CodexDailyUsageSnapshot] {
        retainedDailyUsage[accountID] ?? usage(for: accountID)?.dailyUsage ?? []
    }

    func projectActivity(on date: Date) async -> [CodexProjectDailyActivity] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return (try? await usageCache?.projectActivity(on: formatter.string(from: date))) ?? []
    }

    func usageError(for accountID: UUID) -> String? {
        if usageErrorAccountID == nil || usageErrorAccountID == accountID {
            if let usageError { return usageError }
        }
        guard let cached = accountUsage[accountID], let failure = cached.failure else { return nil }
        return cached.failureMessage ?? failure.message
    }

    var shouldRefreshDefaultUsage: Bool {
        guard let id = status?.defaultAccountID else { return false }
        return shouldRefreshUsage(accountID: id, onCadence: false)
    }

    private func shouldRefreshUsage(accountID: UUID, onCadence: Bool) -> Bool {
        guard paths.isolationRoot == nil,
              status?.accounts.contains(where: {
                  $0.id == accountID && $0.identity.providerID == .codex
              }) == true else { return false }
        guard let cached = accountUsage[accountID] else { return true }
        return Self.automaticUsageRefreshIsDue(
            fetchedAt: cached.snapshot == nil ? nil : cached.fetchedAt,
            failedAt: cached.failure == nil ? nil : cached.lastAttemptAt,
            onCadence: onCadence)
    }

    func refreshAutomaticUsage(onCadence: Bool = false) async {
        guard usageRefreshAccountID == nil else { return }
        let accountIDs = status?.accounts.compactMap { account in
            shouldRefreshUsage(accountID: account.id, onCadence: onCadence) ? account.id : nil
        } ?? []
        for accountID in accountIDs {
            await refreshUsage(accountID: accountID)
        }
    }

    func refreshDefaultUsage() async {
        guard let accountID = status?.defaultAccountID else { return }
        await refreshUsage(accountID: accountID)
    }

    func refreshUsage(accountID: UUID) async {
        guard paths.isolationRoot == nil,
              usageRefreshAccountID == nil,
              let manager,
              status?.accounts.contains(where: {
                  $0.id == accountID && $0.identity.providerID == .codex
              }) == true else { return }
        usageRefreshAccountID = accountID
        usageError = nil
        usageErrorAccountID = nil
        defer { usageRefreshAccountID = nil }
        let result = await manager.checkAccount(accountID: accountID)
        try? await reloadStatus(using: manager, refreshHistory: false)
        if result.verification.state == .needsSignIn {
            usageSnapshots.removeValue(forKey: accountID)
            try? await recordUsageFailure(.authenticationRequired, accountID: accountID)
            usageError = CodexUsageStatisticsFailure.authenticationRequired.message
            usageErrorAccountID = accountID
            return
        }
        guard let snapshot = result.usage else {
            try? await recordUsageFailure(.unavailable, accountID: accountID)
            usageError = CodexUsageStatisticsFailure.unavailable.message
            usageErrorAccountID = accountID
            return
        }
        usageSnapshots[accountID] = snapshot
        guard let usageCache else { return }
        do {
            try await usageCache.upsertSuccess(accountID: accountID, snapshot: snapshot)
            await loadCachedUsage()
        } catch {
            usageError = CodexUsageStatisticsFailure.storageUnavailable.message
            usageErrorAccountID = nil
        }
    }

    // MARK: Generic provider usage

    var providerUsageAccountIDs: [UUID] {
        status?.accounts.filter { $0.identity.providerID != .codex }.map(\.id) ?? []
    }

    private func setProviderUsage(_ id: UUID, _ state: ProviderUsageState?) {
        if providerUsage[id] != state { providerUsage[id] = state }
    }

    /// Shows the last good values before the first network check finishes.
    func loadProviderUsageCache() async {
        guard let url = providerUsageCacheURL, !providerUsageCacheLoaded, let manager else { return }
        let cached = await Task.detached(priority: .utility) { ProviderUsageCache.load(from: url) }.value
        do {
            for account in status?.accounts ?? [] {
                if let usage = cached[account.id] {
                    try await manager.retainProviderUsage(accountID: account.id, usage: usage)
                }
            }
        } catch {
            usageError = "Usage history could not be saved. \(error.localizedDescription)"
            return
        }
        providerUsageCacheLoaded = true
        let known = Set(providerUsageAccountIDs)
        var merged = providerUsage
        for (id, usage) in cached where known.contains(id) && merged[id] == nil {
            merged[id] = ProviderUsageState(usage: usage, checkedAt: usage.fetchedAt)
        }
        if merged != providerUsage { providerUsage = merged }
    }

    /// Automatic pass: only accounts that are due. `onCadence` is the fixed timer tick.
    func refreshProviderUsage(onCadence: Bool = false) async {
        await refreshDroidConversations()
        let due = providerUsageAccountIDs.filter {
            ProviderUsagePolicy.isDue(providerUsage[$0], onCadence: onCadence)
        }
        Task { await self.refreshSideChecks() }
        await runProviderUsage(due)
    }

    func refreshDroidConversations() async {
        guard !isBusy, !isRefreshingDroidConversations, let manager else { return }
        isRefreshingDroidConversations = true
        defer { isRefreshingDroidConversations = false }
        do {
            guard let report = try await manager.refreshDroidConversationBinding() else { return }
            try await reloadStatus(using: manager)
            guard report != lastDroidBindingReport else { return }
            lastDroidBindingReport = report
            let count = report.updatedCount + report.unchangedCount
            if report.pending {
                notice = "Droid conversation updates are pending and will retry automatically. \(report.warnings.joined(separator: " "))"
            } else if count > 0 {
                notice = "\(count) Droid \(count == 1 ? "conversation" : "conversations") ready to resume. \(report.warnings.joined(separator: " "))"
            }
        } catch {
            errorMessage = "Couldn’t update Droid conversations. \(error.localizedDescription)"
        }
    }

    /// Provider incident status and the Claude log scan ride along with every refresh pass. Both
    /// throttle themselves, so extra calls are cheap.
    func refreshSideChecks(forceClaudeActivity: Bool = false) async {
        async let status: Void = refreshProviderStatus()
        async let activity: Void = refreshClaudeActivity(force: forceClaudeActivity)
        async let droid: Void = refreshDroidActivity(force: forceClaudeActivity)
        async let missions: Void = refreshDroidMissions()
        _ = await (status, activity, droid, missions)
    }

    // MARK: Provider status

    /// Providers with at least one saved account.
    var providerStatusIDs: [ProviderID] {
        Array(Set(status?.accounts.map(\.identity.providerID) ?? []))
    }

    /// Fetches due incident feeds; keeps the last good value on failure. With "Check provider
    /// status" off it makes no request and clears the indicators.
    func refreshProviderStatus() async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard paths.isolationRoot == nil, manager != nil else { return }
        let entries = await statusPoller.poll(providerStatusIDs, enabled: ProviderStatusPoller.isEnabled())
        if entries != providerStatus { providerStatus = entries }
    }

    /// Called when the Settings toggle changes.
    func providerStatusSettingChanged() {
        #if AI_MANAGER_PREVIEW
        if isDemo {
            providerStatus = ProviderStatusPoller.isEnabled() ? DemoData.providerStatus : [:]
            return
        }
        #endif
        Task { await refreshProviderStatus() }
    }

    // MARK: Claude Code activity and shell integration

    /// Scans local Claude Code logs off the main actor, at most every 15 minutes unless `force`.
    func refreshClaudeActivity(force: Bool = false) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard paths.isolationRoot == nil, manager != nil, !isClaudeActivityLoading,
              let scanner = claudeScanner,
              status?.accounts.contains(where: { $0.identity.providerID == .claudeCode }) == true,
              ClaudeActivity.isDue(computedAt: claudeActivity?.computedAt, force: force)
        else { return }
        isClaudeActivityLoading = true
        defer { isClaudeActivityLoading = false }
        await scanner.setProfileHomes(Array(UsageHistory.claudeProfileHomes(accounts: status?.accounts ?? []).values))
        let summary = try? await Task.detached(priority: .utility) {
            try await ClaudeActivity.compute(scanner: scanner)
        }.value
        if let summary { claudeActivity = summary }  // a failed scan keeps the last good numbers
    }

    /// Reads Droid's local session files off the main actor, at most every 15 minutes unless `force`.
    func refreshDroidActivity(force: Bool = false) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard paths.isolationRoot == nil, manager != nil, !isDroidActivityLoading, let pricing = claudePricing,
              status?.accounts.contains(where: { $0.identity.providerID == .droid }) == true,
              ClaudeActivity.isDue(computedAt: droidActivity?.computedAt, force: force)
        else { return }
        isDroidActivityLoading = true
        defer { isDroidActivityLoading = false }
        let sessions = DroidUsage.sessionsFolder(droidHome: paths.droidHome)
        let scanner = droidScanner
        droidActivity = await Task.detached(priority: .utility) {
            await ClaudeActivity.computeDroid(scanner: scanner, sessions: sessions, pricing: pricing)
        }.value
    }

    /// Reads the Overview history off the main actor. A snapshot younger than `maxAge` stays, so a
    /// page switch shows the last charts at once. The scanners keep their own disk caches.
    func loadUsageHistory(maxAge: TimeInterval = 60) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard let manager, hasLoaded else { return }
        if isUsageHistoryLoading {
            if maxAge == 0 { needsUsageHistoryReload = true }
            return
        }
        if let loadedAt = usageHistoryLoadedAt, Date().timeIntervalSince(loadedAt) < maxAge { return }
        isUsageHistoryLoading = true
        defer {
            isUsageHistoryLoading = false
            if needsUsageHistoryReload {
                needsUsageHistoryReload = false
                Task { await self.loadUsageHistory(maxAge: 0) }
            }
        }
        await prepareUsageCache()
        let accounts = status?.accounts ?? []
        let historyAccounts: [HistoricalUsageAccount]
        do {
            historyAccounts = try await manager.usageHistoryAccounts()
        } catch {
            usageError = "Usage history could not be loaded. \(error.localizedDescription)"
            return
        }
        var sources = UsageHistorySources(ledger: usageCache)
        sources.accounts = Dictionary(grouping: historyAccounts, by: { $0.providerID.rawValue })
            .mapValues { $0.map { $0.id.uuidString.lowercased() } }
        // A test home never reads the real Claude, Grok, or Droid folders.
        if paths.isolationRoot == nil, let scanner = claudeScanner {
            sources.pricing = claudePricing?.loader()
            sources.claude = scanner
            sources.claudeHomes = UsageHistory.claudeProfileHomes(accounts: accounts)
            await scanner.setProfileHomes(Array(sources.claudeHomes.values))
            sources.grokSessions = paths.grokHome.appending(path: "sessions", directoryHint: .isDirectory)
            sources.droidSessions = DroidUsage.sessionsFolder(droidHome: paths.droidHome)
        }
        // Providers with a transcript scanner above must not be counted twice from their charts.
        let scanned: Set<ProviderID> = [.codex, .claudeCode, .grokBuild, .droid]
        sources.charts = accounts.filter { !scanned.contains($0.identity.providerID) }.flatMap { account in
            (providerUsage[account.id]?.usage?.charts ?? []).map {
                ProviderChartSource(
                    service: account.identity.providerID.rawValue,
                    accountID: account.id.uuidString.lowercased(), chart: $0)
            }
        }
        let engine: UsageHistory
        if let usageEngine {
            engine = usageEngine
            await engine.updateSources(sources)
        } else {
            engine = UsageHistory(sources: sources, droidScanner: droidScanner)
        }
        usageHistory = await Task.detached(priority: .utility) { await engine.snapshot() }.value
        usageEngine = engine
        usageHistoryVersion += 1
        usageHistoryLoadedAt = Date()
    }

    /// What the Overview day sheet needs for one UTC day, read off the main actor: the day's history
    /// points, its sessions (nil when no engine ran), and the transcripts Conversations still holds
    /// for the Codex sessions, by thread id.
    func loadUsageDay(_ day: String) async -> OverviewDayInput {
        #if AI_MANAGER_PREVIEW
        if isDemo { return DemoData.usageDay(day, points: usageHistory?.points ?? []) }
        #endif
        let points = usageHistory?.points
        let engine = usageEngine
        let provider = chatHistoryProvider
        return await Task.detached(priority: .userInitiated) {
            let dayPoints = (points ?? []).filter { $0.day == day }
            guard let engine else { return OverviewDayInput(points: dayPoints, sessions: nil, threads: [:]) }
            let sessions = await engine.daySessions(day: day)
            var threads: [String: ChatThreadSummary] = [:]
            let wanted = sessions.compactMap(\.threadID)
            if !wanted.isEmpty, let provider {
                for thread in (try? await provider.refresh(query: ""))?.threads ?? [] { threads[thread.threadID] = thread }
                // Older than the newest threads the list holds: ask for the id itself.
                for id in wanted where threads[id] == nil {
                    if let thread = await provider.search(query: id).threads.first(where: { $0.threadID == id }) {
                        threads[id] = thread
                    }
                }
            }
            return OverviewDayInput(points: dayPoints, sessions: sessions, threads: threads)
        }.value
    }

    func loadClaudeShellIntegration() async {
        guard let manager else { return }
        claudeShellIntegrationOn = await manager.claudeShellIntegrationInstalled()
    }

    /// Adds or removes the one `~/.zshrc` line that makes a plain `claude` use the default account.
    func setClaudeShellIntegration(_ enabled: Bool) async {
        claudeShellIntegrationError = nil
        #if AI_MANAGER_PREVIEW
        if isDemo {
            claudeShellIntegrationOn = enabled
            return
        }
        #endif
        guard let manager else { return }
        do {
            try await manager.setClaudeShellIntegration(enabled)
        } catch {
            claudeShellIntegrationError = "Couldn’t update the shell setup. \(error.localizedDescription)"
        }
        claudeShellIntegrationOn = await manager.claudeShellIntegrationInstalled()
    }

    /// Manual refresh: immediate, ignoring age and the failure cooldown.
    func refreshProviderUsage(accountIDs: [UUID]) async {
        await runProviderUsage(accountIDs.filter { providerUsage[$0]?.isRefreshing != true })
    }

    func refreshProviderUsage(accountID: UUID) async {
        #if AI_MANAGER_PREVIEW
        if isDemo {
            notice = "Demo usage is illustrative. No provider was contacted."
            return
        }
        #endif
        await refreshProviderUsage(accountIDs: [accountID])
    }

    /// The toolbar's Refresh All Usage: every saved account, each with its provider's pipeline.
    func refreshAllUsage() async {
        let accounts = status?.accounts ?? []
        for account in accounts where account.identity.providerID == .codex {
            await refreshUsage(accountID: account.id)
        }
        await refreshProviderUsage(accountIDs: accounts
            .filter { $0.identity.providerID != .codex }.map(\.id))
    }

    /// Refreshes one saved account with the pipeline of its provider.
    func refreshAnyUsage(accountID: UUID) async {
        if status?.accounts.first(where: { $0.id == accountID })?.identity.providerID == .codex {
            await refreshUsage(accountID: accountID)
        } else {
            await refreshProviderUsage(accountID: accountID)
        }
    }

    /// Used by the Allow access buttons: the focused Droid card, the Accounts table row, and the menu bar row.
    func allowDroidUsageAccess(accountID: UUID) async {
        guard status?.accounts.contains(where: { $0.id == accountID && $0.identity.providerID == .droid }) == true,
              providerUsage[accountID]?.needsKeychainAccess == true,
              providerUsage[accountID]?.isRefreshing != true else { return }
        await runProviderUsage([accountID], interactive: true)
    }

    private func runProviderUsage(_ requested: [UUID], interactive: Bool = false) async {
        let known = Set(providerUsageAccountIDs)
        let ids = requested.filter(known.contains)
        guard !ids.isEmpty, paths.isolationRoot == nil, let manager else { return }
        for id in ids {
            var state = providerUsage[id] ?? ProviderUsageState()
            state.isRefreshing = true
            setProviderUsage(id, state)
        }
        await withTaskGroup(of: (UUID, Result<ProviderUsage, Error>).self) { group in
            var pending = ids[...]
            func launch(_ id: UUID) {
                group.addTask { await Self.fetchProviderUsage(manager, id, interactive: interactive) }
            }
            for _ in 0..<min(ProviderUsagePolicy.maxConcurrent, ids.count) {
                if let id = pending.popFirst() { launch(id) }
            }
            while let (id, result) = await group.next() {
                applyProviderUsage(id, result)
                if let next = pending.popFirst() { launch(next) }
            }
        }
        persistProviderUsage()
    }

    nonisolated private static func fetchProviderUsage(
        _ manager: AccountManager, _ id: UUID, interactive: Bool = false
    ) async -> (UUID, Result<ProviderUsage, Error>) {
        do {
            let usage = try await ProviderUsageCache.withTimeout(ProviderUsagePolicy.fetchTimeout) {
                try await manager.readProviderUsage(accountID: id, interactive: interactive)
            }
            return (id, .success(usage))
        } catch {
            return (id, .failure(error))
        }
    }

    private func applyProviderUsage(_ id: UUID, _ result: Result<ProviderUsage, Error>) {
        guard providerUsageAccountIDs.contains(id) else {
            providerUsage[id] = nil
            return
        }
        var state = providerUsage[id] ?? ProviderUsageState()
        state.isRefreshing = false
        state.checkedAt = Date()
        switch result {
        case .success(let usage):
            state.usage = usage
            state.error = nil
            state.providerError = nil
            state.needsSignIn = false
            state.needsKeychainAccess = false
        case .failure(let error):
            let failure = ProviderUsagePolicy.failure(error)
            state.error = failure.message
            state.providerError = error as? ProviderError
            state.needsSignIn = failure.needsSignIn
            state.needsKeychainAccess = error as? DroidLoginError == .needsKeychainAccess
            // Stale numbers never sit beside a sign-in request.
            if failure.needsSignIn { state.usage = nil }
        }
        setProviderUsage(id, state)
    }

    func persistProviderUsage() {
        guard let url = providerUsageCacheURL, providerUsageCacheLoaded else { return }
        let snapshot = providerUsage.compactMapValues(\.usage)
        ProviderUsageCache.saveLatest(snapshot, to: url)
    }

    func loadCachedUsage() async {
        await prepareUsageCache()
        guard let usageCache else { return }
        do {
            let accountIDs = status?.accounts.map(\.id) ?? []
            let cached = try await usageCache.latest(for: accountIDs)
            let newUsage = Dictionary(uniqueKeysWithValues: cached.map { ($0.accountID, $0) })
            let newSnapshots = Dictionary(uniqueKeysWithValues: cached.compactMap { entry in
                entry.snapshot.map { (entry.accountID, $0) }
            })
            var daily: [UUID: [CodexDailyUsageSnapshot]] = [:]
            for id in accountIDs { daily[id] = try await usageCache.dailyUsage(for: id) }
            if accountUsage != newUsage { accountUsage = newUsage }
            if usageSnapshots != newSnapshots { usageSnapshots = newSnapshots }
            if retainedDailyUsage != daily { retainedDailyUsage = daily }
        } catch {
            usageError = CodexUsageStatisticsFailure.storageUnavailable.message
            usageErrorAccountID = nil
        }
    }

    func loadAPIPricing() async {
        guard let pricingResolver else { return }
        let configURL = paths.defaultHome.appending(path: "config.toml")
        let model = await Task.detached(priority: .utility) {
            (try? Data(contentsOf: configURL, options: [.mappedIfSafe]))
                .flatMap(CodexAPIPricingResolver.configuredModel)
        }.value
        guard let model, let price = try? await pricingResolver.price(for: model) else { return }
        if apiPrice != price { apiPrice = price }
    }

    func prepareUsageCache() async {
        guard usageCache == nil, let manager else { return }
        do {
            let cache = try await manager.usageHistoryCache()
            usageCache = cache
            await chatHistoryProvider?.attachActivityCache(cache)
        } catch {
            usageError = "Usage history is unavailable. \(error.localizedDescription)"
            usageErrorAccountID = nil
        }
    }

    private func recordUsageFailure(
        _ failure: CodexUsageStatisticsFailure,
        accountID: UUID
    ) async throws {
        await prepareUsageCache()
        guard let usageCache else { return }
        try await usageCache.recordFailure(accountID: accountID, failure: failure)
        await loadCachedUsage()
    }

    func rebuildableCacheSizes() async -> RebuildableCacheSizes {
        let usageURL = usageDatabaseURL
        let conversationURL = paths.applicationSupport.appending(path: "cache/chat-history-v1.json")
        return await Task.detached(priority: .utility) {
            let usageBytes = usageURL.map { databaseURL in
                ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
                    total + Self.regularFileSize(
                        at: URL(fileURLWithPath: databaseURL.path + suffix))
                }
            } ?? 0
            return RebuildableCacheSizes(
                usageBytes: usageBytes,
                conversationBytes: Self.regularFileSize(at: conversationURL))
        }.value
    }

    func clearUsageCache() async {
        await perform(failure: "Couldn’t clear the usage cache.") {
            await prepareUsageCache()
            try await usageCache?.purgeAll()
            accountUsage.removeAll()
            usageSnapshots.removeAll()
            usageError = nil
            usageErrorAccountID = nil
            notice = "Usage cache cleared."
        }
    }

    nonisolated private static func regularFileSize(at url: URL) -> Int64 {
        guard let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true
        else { return 0 }
        return Int64(values.fileSize ?? 0)
    }
}
