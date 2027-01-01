import Foundation
import Darwin
import AIManagerCore
import SwitchAppModel

/// A disposable copy of the compact Overview response. No transcripts or individual ledger rows.
enum OverviewDiskCache {
    static let maxBytes = 16 * 1024 * 1024

    static func load(_ url: URL, today: String) -> UsageHistorySnapshot? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= maxBytes,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(UsageHistorySnapshot.self, from: data),
              snapshot.today == today, snapshot.points.isEmpty, snapshot.pointCount > 0,
              !snapshot.unavailableSources.contains("ledger") else { return nil }
        return snapshot
    }

    @discardableResult
    static func save(_ snapshot: UsageHistorySnapshot, to url: URL) -> DispatchGroup? {
        guard snapshot.points.isEmpty, !snapshot.unavailableSources.contains("ledger") else { return nil }
        return SnapshotFileWriter.shared.submit(to: url) {
            let data = try JSONEncoder().encode(snapshot)
            if data.count <= maxBytes {
                try PrivateFiles.write(data, to: url)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}

extension AccountViewModel {
    var historyHelper: URL? {
        #if AI_MANAGER_PREVIEW
        // Demo sources live under the temporary preview root, unknown to the installed CLI.
        if isDemo { return nil }
        #endif
        // An isolated home must never start a process against the user's real data.
        guard paths.isolationRoot == nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return Bundle.main.bundleURL.appending(path: "Contents/Helpers/ai-manager")
    }

    func history(for account: AccountRecord) -> HistorySummary {
        accountHistory[account.id] ?? HistorySummary()
    }

    func usage(for accountID: UUID) -> CodexAccountUsageSnapshot? {
        if status?.accounts.first(where: { $0.id == accountID })?.verification.state == .needsSignIn {
            return nil
        }
        return providerUsage[accountID]?.codexSnapshot
    }

    func cachedUsage(for accountID: UUID) -> CachedCodexAccountUsage? {
        providerUsage[accountID]?.codexCache
    }

    func dailyUsage(for accountID: UUID) -> [CodexDailyUsageSnapshot] {
        providerUsage[accountID]?.retainedDaily ?? usage(for: accountID)?.dailyUsage ?? []
    }

    func projectActivity(on date: Date) async -> [CodexProjectDailyActivity] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return (try? await usageCache?.projectActivity(on: formatter.string(from: date))) ?? []
    }

    func usageError(for account: AccountRecord) -> String? {
        let state = providerUsage[account.id]
        if UsageRefreshSource(account.identity.providerID) == .provider { return state?.error }
        if usageErrorAccountID == nil || usageErrorAccountID == account.id {
            if let usageError { return usageError }
        }
        return state?.codexCache?.failureMessage ?? state?.codexCache?.failure?.message
    }

    var shouldRefreshDefaultUsage: Bool {
        guard let id = status?.defaultAccountID else { return false }
        return shouldRefreshCodexUsage(accountID: id, onCadence: false)
    }

    private func shouldRefreshCodexUsage(accountID: UUID, onCadence: Bool) -> Bool {
        guard paths.isolationRoot == nil, !UsageRefreshPause.isPaused(accountID),
              providerUsage[accountID]?.pace.allows(.codex) != false else { return false }
        guard let cached = cachedUsage(for: accountID) else { return true }
        return Self.automaticUsageRefreshIsDue(
            fetchedAt: cached.snapshot == nil ? nil : cached.fetchedAt,
            failedAt: cached.failure == nil ? nil : cached.lastAttemptAt,
            onCadence: onCadence)
    }

    func refreshAutomaticUsage(
        onCadence: Bool = false, sources: Set<UsageRefreshSource> = [.codex, .provider]
    ) async {
        async let codex: Void = refreshDueCodexUsage(enabled: sources.contains(.codex), onCadence: onCadence)
        if sources.contains(.provider) {
            if onCadence, (try? await manager?.droidConversationBindingIsDue()) == true {
                await refreshDroidConversations()
            }
            let due = usageAccountIDs(for: .provider).filter {
                ProviderUsagePolicy.isDue(providerUsage[$0], onCadence: onCadence) && paceIsDue($0)
            }
            Task { await self.refreshSideChecks() }
            await runProviderUsage(due, automatic: true)
        }
        await codex
        if !isMainWindowOpen {
            DispatchQueue.global(qos: .utility).async { malloc_zone_pressure_relief(nil, 0) }
        }
    }

    private func refreshDueCodexUsage(enabled: Bool, onCadence: Bool) async {
        guard enabled, usageRefreshAccountID == nil else { return }
        // Each Codex read starts a 71 MB app-server, so with no usage surface open only accounts whose
        // popover row, alerts or auto-switch need usage refresh.
        let background = onCadence && !usageSurfacesVisible()
        // Check each deadline at launch. Later accounts can become due while an earlier one runs.
        for id in usageAccountIDs(for: .codex) {
            guard !background || Self.usageDrivesBackgroundWork(id),
                  shouldRefreshCodexUsage(accountID: id, onCadence: onCadence), paceIsDue(id) else { continue }
            await refreshCodexUsage(accountID: id)
        }
    }

    private func paceIsDue(_ accountID: UUID) -> Bool {
        guard let pace = providerUsage[accountID]?.pace,
              let provider = status?.accounts.first(where: { $0.id == accountID })?.identity.providerID
        else { return true }
        return pace.isDue(provider)
    }

    private func refreshCodexUsage(accountID: UUID) async {
        guard paths.isolationRoot == nil,
              usageRefreshAccountID == nil,
              let manager,
              usageAccountIDs(for: .codex).contains(accountID) else { return }
        usageRefreshAccountID = accountID
        providerUsage[accountID, default: ProviderUsageState()].isRefreshing = true
        providerUsage[accountID]?.pace.started()
        usageError = nil
        usageErrorAccountID = nil
        defer {
            providerUsage[accountID]?.isRefreshing = false
            usageRefreshAccountID = nil
        }
        let result = await manager.checkAccount(accountID: accountID)
        try? await reloadStatus(using: manager, refreshHistory: false)
        if result.verification.state == .needsSignIn {
            providerUsage[accountID]?.codexSnapshot = nil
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
        providerUsage[accountID]?.codexSnapshot = snapshot
        if let account = status?.accounts.first(where: { $0.id == accountID }),
           let windows = providerUsage[accountID]?.windows(for: account, hidden: []) {
            providerUsage[accountID]?.pace.record(windows)
        }
        guard let usageCache else { return }
        do {
            try await usageCache.upsertSuccess(accountID: accountID, snapshot: snapshot)
            await loadCachedUsage(only: [accountID])
        } catch {
            usageError = CodexUsageStatisticsFailure.storageUnavailable.message
            usageErrorAccountID = nil
        }
    }

    // MARK: Generic provider usage

    func usageAccountIDs(for source: UsageRefreshSource) -> [UUID] {
        status?.accounts.filter { UsageRefreshSource($0.identity.providerID) == source }.map(\.id) ?? []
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
        let known = Set(usageAccountIDs(for: .provider))
        var merged = providerUsage
        for (id, usage) in cached where known.contains(id) && merged[id] == nil {
            var state = ProviderUsageState(usage: usage, checkedAt: usage.fetchedAt)
            // A restart must not bypass the provider floor. The cache only stores completion time.
            let fetched = min(usage.fetchedAt, Date())
            state.pace.started(at: fetched)
            state.pace.record(usage.windows, cost: usage.cost, at: fetched)
            merged[id] = state
        }
        if merged != providerUsage { providerUsage = merged }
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
            // A pending update with no failure is only waiting (Droid is open); it retries on its own.
            if report.pending, report.failedCount > 0 {
                postProblem(.droidChats)
            } else if !report.pending, count > 0 {
                notice = "\(count) Droid \(count == 1 ? "chat" : "chats") moved to your account."
            }
        } catch {
            errorMessage = "Droid chats could not move to the new account. \(error.localizedDescription)"
        }
    }

    /// Stays on the Droid account row while chats wait for the owner.
    func droidChatsNote(for account: AccountRecord) -> String? {
        guard account.identity.providerID == .droid, status?.defaultAccountID(for: .droid) == account.id,
              let report = lastDroidBindingReport, report.pending, report.failedCount > 0 else { return nil }
        return ProblemMessage.droidChats.body
    }

    /// Provider incident status and the Claude log scan ride along with every refresh pass. Both
    /// throttle themselves, so extra calls are cheap. Only the main window shows them, so with it
    /// closed nothing runs; `mainWindowOpened` catches up.
    func refreshSideChecks(forceClaudeActivity: Bool = false) async {
        guard isMainWindowOpen else { return }
        async let status: Void = refreshProviderStatus()
        async let activity: Void = refreshClaudeActivity(force: forceClaudeActivity)
        async let droid: Void = refreshDroidActivity(force: forceClaudeActivity)
        async let missions: Void = refreshDroidMissions()
        async let tokens: Void = refreshTokenActivity(force: forceClaudeActivity)
        _ = await (status, activity, droid, missions, tokens)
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
        guard isMainWindowOpen, paths.isolationRoot == nil, manager != nil, !isClaudeActivityLoading,
              let scanner = claudeScanner,
              status?.accounts.contains(where: { $0.identity.providerID == .claudeCode }) == true,
              ClaudeActivity.isDue(computedAt: claudeActivity?.computedAt, force: force)
        else { return }
        let generation = windowGeneration, reads = windowReads
        isClaudeActivityLoading = true
        defer { if generation == windowGeneration { isClaudeActivityLoading = false } }
        await scanner.setProfileHomes(Array(UsageHistory.claudeProfileHomes(accounts: status?.accounts ?? []).values))
        let summary = try? await Task.detached(priority: .utility) { [historyHelper] in
            if let historyHelper {
                let days: [ClaudeDailyCost] = try await Self.readUsage(historyHelper, ["_window-claude"], reads)
                return ClaudeActivity.summarize(days, now: Date())
            }
            return try await ClaudeActivity.compute(scanner: scanner)
        }.value
        guard generation == windowGeneration else { return }
        if let summary { claudeActivity = summary }  // a failed scan keeps the last good numbers
    }

    /// Reads Droid's local session files off the main actor, at most every 15 minutes unless `force`.
    func refreshDroidActivity(force: Bool = false) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard isMainWindowOpen, paths.isolationRoot == nil, manager != nil, !isDroidActivityLoading,
              let pricing = claudePricing,
              status?.accounts.contains(where: { $0.identity.providerID == .droid }) == true,
              ClaudeActivity.isDue(computedAt: droidActivity?.computedAt, force: force)
        else { return }
        let generation = windowGeneration, reads = windowReads
        isDroidActivityLoading = true
        defer { if generation == windowGeneration { isDroidActivityLoading = false } }
        let sessions = DroidUsage.sessionsFolder(droidHome: paths.droidHome)
        let scanner = droidScanner
        let summary = try? await Task.detached(priority: .utility) { [historyHelper] in
            if let historyHelper {
                let days: [ClaudeDailyCost] = try await Self.readUsage(historyHelper, ["_window-droid"], reads)
                return ClaudeActivity.summarize(days, now: Date(), chartID: "droid-daily")
            }
            return await ClaudeActivity.computeDroid(scanner: scanner, sessions: sessions, pricing: pricing)
        }.value
        if generation == windowGeneration, let summary { droidActivity = summary }
    }

    /// Reads every other provider's last 30 days from the token_usage ledger off the main actor, at
    /// most every 15 minutes unless `force`. The ingest keeps the ledger current; this only reads it.
    func refreshTokenActivity(force: Bool = false) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard isMainWindowOpen, paths.isolationRoot == nil, manager != nil, !isTokenActivityLoading,
              ClaudeActivity.isDue(computedAt: tokenActivityAt, force: force)
        else { return }
        let generation = windowGeneration, reads = windowReads
        isTokenActivityLoading = true
        defer { if generation == windowGeneration { isTokenActivityLoading = false } }
        await prepareUsageCache()
        guard let ledger = usageCache else { return }
        let pricing = claudePricing?.loader()
        let summaries = try? await Task.detached(priority: .utility) { [historyHelper] in
            if let historyHelper {
                let points: [UsageHistoryPoint] = try await Self.readUsage(historyHelper, ["_window-activity"], reads)
                return ClaudeActivity.summarize(ledger: points, now: Date())
            }
            return try await ClaudeActivity.computeLedger(ledger: ledger, pricing: pricing)
        }.value
        guard generation == windowGeneration, let summaries else { return }  // a failed read keeps the last numbers
        tokenActivity = summaries
        tokenActivityAt = Date()
    }

    // MARK: Main window lifetime

    /// The window opened: keep the window state and fill the activity cards off the main actor.
    /// The Overview page loads its own history when it appears.
    func mainWindowOpened() {
        windowRelease?.cancel()
        windowRelease = nil
        isMainWindowOpen = true
        guard windowLoad == nil else { return }
        windowLoad = Task { [weak self] in
            if self?.providerUsage.values.contains(where: { $0.codexCache != nil && $0.retainedDaily == nil }) == true {
                await self?.loadCachedUsage()
            }
            guard !Task.isCancelled else { return }
            await self?.refreshSideChecks()
            guard !Task.isCancelled else { return }
            self?.windowLoad = nil
        }
    }

    /// The window closed or hid to the menu bar: free its state after `delay`, unless it opens again.
    func mainWindowClosed(after delay: Duration = .seconds(30)) {
        isMainWindowOpen = false
        windowRelease?.cancel()
        windowRelease = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.releaseWindowState()
        }
    }

    /// Drops charts, the history engine and the activity scans. The token_usage ledger stays on
    /// disk, and the menu bar keeps reading `providerUsage`.
    func releaseWindowState() {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        windowRelease = nil
        windowLoad?.cancel()
        windowLoad = nil
        windowGeneration += 1
        windowReads.cancel()
        windowReads = Progress(totalUnitCount: 1)
        isClaudeActivityLoading = false
        isDroidActivityLoading = false
        isTokenActivityLoading = false
        usageHistory = nil
        usageHistoryRefreshFailed = false
        usageEngine = nil
        usageHistoryLoadedAt = nil
        needsUsageHistoryReload = false
        claudeActivity = nil
        droidActivity = nil
        tokenActivity = [:]
        tokenActivityAt = nil
        droidScanner = DroidSessionScanner()
        var compact = providerUsage
        for id in compact.keys where compact[id]?.retainedDaily != nil { compact[id]?.releaseHistory() }
        if compact != providerUsage { providerUsage = compact }
        Task.detached(priority: .background) { [claudeScanner] in
            await claudeScanner?.releaseCachedRecords()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    func homeSummary(snapshot: UsageHistorySnapshot, period: UsagePeriod, grouping: UsageGrouping,
                     now: Date, fromDay: String?, throughDay: String?) async -> UsageSummary {
        guard let fromDay else {
            return await Task.detached(priority: .userInitiated) {
                snapshot.summary(period: period, grouping: grouping, now: now)
            }.value
        }
        let end = throughDay ?? snapshot.today
        #if AI_MANAGER_PREVIEW
        if isDemo {
            return snapshot.rangeSummary(period: period, grouping: grouping, fromDay: fromDay, throughDay: end)
        }
        #endif
        if usageCache == nil { await prepareUsageCache() }
        let engine = usageEngine ?? UsageHistory(sources: .init(ledger: usageCache, pricing: claudePricing?.loader()))
        do {
            return try await engine.rangeSummary(period: period, grouping: grouping, fromDay: fromDay,
                                                 throughDay: end, now: now)
        } catch {
            if !Task.isCancelled { usageHistoryRefreshFailed = true }
            return snapshot.rangeSummary(period: period, grouping: grouping, fromDay: fromDay, throughDay: end)
        }
    }

    /// Reads the Overview history off the main actor. A snapshot younger than `maxAge` stays, so a
    /// page switch shows the last charts at once. The scanners keep their own disk caches.
    func loadUsageHistory(maxAge: TimeInterval = 60) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard isMainWindowOpen, manager != nil, hasLoaded else { return }
        if isUsageHistoryLoading {
            if maxAge == 0 { needsUsageHistoryReload = true }
            return
        }
        if let loadedAt = usageHistoryLoadedAt, Date().timeIntervalSince(loadedAt) < maxAge { return }
        let generation = windowGeneration
        isUsageHistoryLoading = true
        usageHistoryRefreshFailed = false
        defer {
            isUsageHistoryLoading = false
            if needsUsageHistoryReload || (generation != windowGeneration && isMainWindowOpen) {
                needsUsageHistoryReload = false
                Task { await self.loadUsageHistory(maxAge: 0) }
            }
        }
        let cacheURL = paths.applicationSupport.appending(path: "cache/overview_v1.json")
        let reads = windowReads
        if usageHistory == nil, let helper = historyHelper {
            let today = ClaudeActivitySummary.dayName(Date())
            var saved = await Task.detached(priority: .userInitiated) {
                OverviewDiskCache.load(cacheURL, today: today)
            }.value
            guard generation == windowGeneration else { return }
            if saved == nil {
                // The first open after upgrading has no snapshot yet. Read committed totals
                // before scanning the tool homes, even when a background scan is running.
                saved = try? await Self.readUsage(helper, ["_window-overview"], reads)
                if let saved, !reads.isCancelled { OverviewDiskCache.save(saved, to: cacheURL) }
            }
            guard generation == windowGeneration else { return }
            if let saved, saved.pointCount > 0, !saved.unavailableSources.contains("ledger") {
                usageHistory = saved
                usageHistoryVersion += 1
            }
        }
        // Charts fill in as each source is scanned. These reads are never saved or marked complete.
        if let helper = historyHelper {
            scanReads = ScanReads {
                try? await Self.readUsage(helper, ["_window-overview"], reads)
            } show: { [weak self] partial in
                guard let self, generation == self.windowGeneration else { return }
                self.usageHistory = partial
                self.usageHistoryVersion += 1
            }
        }
        let failures = await ingestTokenUsage()
        scanReads?.stop()
        scanReads = nil
        guard generation == windowGeneration else { return }
        await prepareUsageCache()
        guard generation == windowGeneration else { return }
        let charts = UsageHistorySourceList.charts(accounts: status?.accounts ?? [], providerUsage: providerUsage.compactMapValues(\.usage))
        let sources = UsageHistorySources(ledger: usageCache, charts: charts, pricing: claudePricing?.loader())
        let engine: UsageHistory
        if let usageEngine {
            engine = usageEngine
            await engine.updateSources(sources)
        } else {
            engine = UsageHistory(sources: sources)
        }
        let snapshot: UsageHistorySnapshot
        if let historyHelper {
            var unavailable = failures
            do { try await engine.retainCharts() } catch { unavailable.append("provider-charts") }
            do {
                guard generation == windowGeneration else { return }
                var read: UsageHistorySnapshot = try await Self.readUsage(historyHelper, ["_window-overview"], windowReads)
                read.unavailableSources.insert(contentsOf: unavailable, at: 0)
                snapshot = read
            } catch {
                // A helper failure must not erase the last usable chart.
                guard generation == windowGeneration else { return }
                usageHistoryRefreshFailed = true
                guard usageHistory == nil else { return }
                snapshot = .init(points: [], today: ClaudeActivitySummary.dayName(Date()),
                                 unavailableSources: unavailable + ["ledger"])
            }
        } else {
            snapshot = await engine.snapshot(nativeFailures: failures)
        }
        // A failed refresh must leave the saved chart usable.
        guard generation == windowGeneration else { return }
        if snapshot.unavailableSources.contains("ledger") {
            usageHistoryRefreshFailed = true
            if usageHistory != nil { return }
        }
        if historyHelper != nil { OverviewDiskCache.save(snapshot, to: cacheURL) }
        usageHistory = snapshot
        usageEngine = engine
        usageHistoryVersion += 1
        usageHistoryLoadedAt = Date()
    }

    /// Keeps token_usage current with no window open: every pass reads only the logs that changed
    /// since their cursor and builds no chart. Runs until its task is cancelled.
    func watchTokenUsage(every interval: Duration = .seconds(300)) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        while !Task.isCancelled {
            if !isUsageHistoryLoading { _ = await ingestTokenUsage() }
            try? await Task.sleep(for: interval)
        }
    }

    func ingestTokenUsage() async -> [String] {
        if let tokenIngest { return await tokenIngest.value }
        guard let manager, hasLoaded else { return ["native-history"] }
        let scanned: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.scanReads?.notice() }
        }
        let task = Task.detached(priority: .utility) { [paths, historyHelper] () -> [String] in
            do {
                guard let historyHelper else {
                    defer { malloc_zone_pressure_relief(nil, 0) }
                    return try await UsageHistorySourceList.scan(paths: paths, manager: manager)
                }
                return try await Self.runHistoryHelper(historyHelper, scanned: scanned)
            } catch {
                EventLog.shared(directory: paths.applicationSupport.appending(path: "logs"))
                    .record(.warn, area: "history", event: "scan_failed", dedupe: true)
                return ["native-history"]
            }
        }
        tokenIngest = task
        let failures = await task.value
        tokenIngest = nil
        return failures
    }

    nonisolated static func runHistoryHelper(_ executable: URL,
                                             scanned: (@Sendable () -> Void)? = nil) async throws -> [String] {
        try await readUsage(executable, ["_scan-history"], scanned: scanned)
    }

    // Serialize page reads. The single shared ingest can run independently of a waiting day sheet.
    private nonisolated static let historyQueue = DispatchQueue(label: "Switch.history", qos: .utility)
    private nonisolated static let overviewQueue = DispatchQueue(label: "Switch.overview", qos: .userInitiated)

    nonisolated static func readUsage<Value: Decodable & Sendable>(
        _ executable: URL, _ arguments: [String], _ reads: Progress? = nil,
        scanned: (@Sendable () -> Void)? = nil
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let queue = reads == nil ? DispatchQueue.global(qos: .utility)
                : arguments.first == "_window-overview" ? overviewQueue : historyQueue
            queue.async {
                guard reads?.isCancelled != true else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let result = autoreleasepool {
                    Result { () throws -> Value in
                        let data = try usageData(executable, arguments, reads, scanned: scanned)
                        if reads?.isCancelled == true { throw CancellationError() }
                        return try JSONDecoder().decode(Value.self, from: data)
                    }
                }
                malloc_zone_pressure_relief(nil, 0)
                continuation.resume(with: result)
            }
        }
    }

    private nonisolated static func usageData(_ executable: URL, _ arguments: [String], _ reads: Progress?,
                                              scanned: (@Sendable () -> Void)?) throws -> Data {
        let process = Process(), output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        let overview = arguments.first == "_window-overview"
        process.qualityOfService = overview ? .userInitiated : .utility
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        let notices = scanned.map { notice in
            let pipe = Pipe()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                else if String(decoding: data, as: UTF8.self).contains("scanned ") { notice() }
            }
            process.standardError = pipe
            return pipe
        }
        defer { notices?.fileHandleForReading.readabilityHandler = nil }
        try process.run()
        let watchdog = Task {
            for _ in 0..<(overview ? 30 : 600) {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if reads?.isCancelled == true { break }
            }
            if process.isRunning { process.terminate() }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        defer {
            watchdog.cancel()
            if process.isRunning { process.terminate() }
        }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return data
    }

    /// What the Overview day sheet needs for one UTC day, read off the main actor: the day's history
    /// points and its sessions (nil when no engine ran).
    func loadUsageDay(_ day: String) async -> OverviewDayInput {
        #if AI_MANAGER_PREVIEW
        if isDemo { return DemoData.usageDay(day, points: usageHistory?.points ?? []) }
        #endif
        let points = usageHistory?.points
        let engine = usageEngine
        return await Task.detached(priority: .userInitiated) { [historyHelper, windowReads] in
            var dayPoints = (points ?? []).filter { $0.day == day }
            if let historyHelper,
               let detail: UsageDayDetail = try? await Self.readUsage(historyHelper, ["_window-day", day], windowReads) {
                return OverviewDayInput(points: detail.points, sessions: detail.sessions)
            }
            guard !windowReads.isCancelled else { return OverviewDayInput(points: [], sessions: nil) }
            guard let engine else { return OverviewDayInput(points: dayPoints, sessions: nil) }
            // The compact chart has no raw rows. Retry only the selected day if the helper failed.
            if dayPoints.isEmpty {
                dayPoints = (try? await engine.dayPoints(day: day)) ?? []
            }
            return OverviewDayInput(points: dayPoints, sessions: await engine.daySessions(day: day))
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

    func refreshAnyUsage(accountID: UUID) async {
        #if AI_MANAGER_PREVIEW
        if isDemo, !usageAccountIDs(for: .codex).contains(accountID) {
            notice = "Demo usage is illustrative. No provider was contacted."
            return
        }
        #endif
        await refreshAnyUsage(accountIDs: [accountID])
    }

    func refreshAllUsage() async {
        await refreshAnyUsage(accountIDs: status?.accounts.map(\.id) ?? [])
    }

    /// Manual refresh bypasses cache age and failure cooldowns; an automatic one (popover open)
    /// reads only Codex accounts whose cached usage is due.
    func refreshAnyUsage(accountIDs: [UUID], automatic: Bool = false) async {
        let requested = Set(accountIDs)
        for id in usageAccountIDs(for: .codex) where requested.contains(id)
            && (!automatic || shouldRefreshCodexUsage(accountID: id, onCadence: false)) {
            await refreshCodexUsage(accountID: id)
        }
        await runProviderUsage(accountIDs, automatic: automatic)
    }

    /// Used by the Allow access buttons: the focused Droid card, the Accounts table row, and the menu bar row.
    func allowDroidUsageAccess(accountID: UUID) async {
        guard status?.accounts.contains(where: { $0.id == accountID && $0.identity.providerID == .droid }) == true,
              providerUsage[accountID]?.needsKeychainAccess == true,
              providerUsage[accountID]?.isRefreshing != true else { return }
        await runProviderUsage([accountID], interactive: true)
    }

    /// An automatic read, the popover opening included, stays inside the provider's limit and the wait
    /// after a failure.
    private func allowsAutomaticRead(_ id: UUID) -> Bool {
        guard !UsageRefreshPause.isPaused(id) else { return false }
        guard let state = providerUsage[id],
              let provider = status?.accounts.first(where: { $0.id == id })?.identity.providerID
        else { return true }
        return ProviderUsagePolicy.isDue(state, onCadence: true) && state.pace.allows(provider)
    }

    private func runProviderUsage(_ requested: [UUID], automatic: Bool = false, interactive: Bool = false) async {
        let requested = Set(requested)
        let ids = usageAccountIDs(for: .provider).filter {
            requested.contains($0) && !queuedUsageIDs.contains($0) && providerUsage[$0]?.isRefreshing != true
                && (!automatic || allowsAutomaticRead($0))
        }
        guard !ids.isEmpty, paths.isolationRoot == nil, let manager else { return }
        let claudeIDs = Set(status?.accounts.filter { $0.identity.providerID == .claudeCode }.map(\.id) ?? [])
        queuedUsageIDs.formUnion(ids)
        await withTaskGroup(of: (UUID, Result<ProviderUsage, Error>).self) { group in
            var pending = ids[...]
            @MainActor func launchNext() {
                // A queued account may have been paused while another read was in flight.
                while let id = pending.first, (automatic && UsageRefreshPause.isPaused(id))
                    || status?.accounts.contains(where: { $0.id == id }) != true {
                    queuedUsageIDs.remove(pending.removeFirst())
                }
                guard let id = pending.popFirst() else { return }
                queuedUsageIDs.remove(id)
                var state = providerUsage[id] ?? ProviderUsageState()
                state.isRefreshing = true
                state.pace.started()
                setProviderUsage(id, state)
                let claudeRefresh: ClaudeUsageRefresh? = claudeIDs.contains(id)
                    ? (automatic ? .automatic(cached: providerUsage[id]?.usage, surfacesVisible: usageSurfacesVisible)
                                 : .manual)
                    : nil
                group.addTask {
                    await Self.fetchProviderUsage(manager, id, interactive: interactive, claudeRefresh: claudeRefresh)
                }
            }
            for _ in 0..<min(ProviderUsagePolicy.maxConcurrent, ids.count) { launchNext() }
            while let (id, result) = await group.next() {
                applyProviderUsage(id, result)
                launchNext()
            }
        }
        persistProviderUsage()
    }

    nonisolated private static func fetchProviderUsage(
        _ manager: AccountManager, _ id: UUID, interactive: Bool, claudeRefresh: ClaudeUsageRefresh?
    ) async -> (UUID, Result<ProviderUsage, Error>) {
        do {
            // The Claude reader bounds the probe itself. Queue time is separate from its run time.
            if let claudeRefresh {
                let usage = try await manager.readProviderUsage(accountID: id, interactive: interactive,
                                                                claudeRefresh: claudeRefresh)
                return (id, .success(usage))
            }
            let usage = try await ProviderUsageCache.withTimeout(ProviderUsagePolicy.fetchTimeout) {
                try await manager.readProviderUsage(accountID: id, interactive: interactive)
            }
            return (id, .success(usage))
        } catch {
            return (id, .failure(error))
        }
    }

    private func applyProviderUsage(_ id: UUID, _ result: Result<ProviderUsage, Error>) {
        guard usageAccountIDs(for: .provider).contains(id) else {
            providerUsage[id] = nil
            return
        }
        var state = providerUsage[id] ?? ProviderUsageState()
        state.isRefreshing = false
        state.checkedAt = Date()
        switch result {
        case .success(let usage):
            state.pace.record(usage.windows, cost: usage.cost)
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
            // Stale numbers never sit beside a sign-in request or a "can't read limits" note.
            if failure.needsSignIn || AntigravityLimits.help(for: failure.message) != nil { state.usage = nil }
        }
        setProviderUsage(id, state)
    }

    func persistProviderUsage() {
        guard let url = providerUsageCacheURL, providerUsageCacheLoaded else { return }
        let snapshot = providerUsage.compactMapValues(\.usage)
        ProviderUsageCache.saveLatest(snapshot, to: url)
    }

    /// `only` limits the reread to the accounts a refresh just saved; nil rereads every Codex account.
    func loadCachedUsage(only: Set<UUID>? = nil) async {
        await prepareUsageCache()
        guard let usageCache else { return }
        do {
            let codexIDs = usageAccountIDs(for: .codex).filter { only?.contains($0) ?? true }
            let cached = try await usageCache.latest(for: codexIDs)
            let entries = Dictionary(uniqueKeysWithValues: cached.map { ($0.accountID, $0) })
            var daily: [UUID: [CodexDailyUsageSnapshot]] = [:]
            for id in codexIDs { daily[id] = try await usageCache.dailyUsage(for: id) }

            let known = Set(status?.accounts.map(\.id) ?? [])
            var merged = providerUsage.filter { known.contains($0.key) }
            for id in codexIDs where known.contains(id) {
                var state = merged[id] ?? ProviderUsageState()
                state.codexCache = entries[id]
                state.codexSnapshot = entries[id]?.snapshot
                if state.pace.startedAt == nil, let fetched = entries[id]?.fetchedAt {
                    state.pace.started(at: min(fetched, Date()))
                }
                state.retainedDaily = daily[id]
                state.menuTotals = [:]
                if !isMainWindowOpen { state.releaseHistory() }
                merged[id] = state
            }
            if merged != providerUsage { providerUsage = merged }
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
        return await Task.detached(priority: .utility) {
            let usageBytes = usageURL.map { databaseURL in
                ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
                    total + Self.regularFileSize(
                        at: URL(fileURLWithPath: databaseURL.path + suffix))
                }
            } ?? 0
            return RebuildableCacheSizes(usageBytes: usageBytes)
        }.value
    }

    func clearUsageCache() async {
        await perform(failure: "Couldn’t clear the usage cache.") {
            await prepareUsageCache()
            try await usageCache?.purgeAll()
            let cleared = providerUsage.mapValues { state in
                var state = state
                state.codexCache = nil
                state.codexSnapshot = nil
                state.menuTotals = [:]
                return state
            }
            if cleared != providerUsage { providerUsage = cleared }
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

/// Turns scan notices into Overview reads: one at a time, and at most one per `pause`.
@MainActor final class ScanReads {
    private let pause: Duration
    private let read: @MainActor () async -> UsageHistorySnapshot?
    private let show: @MainActor (UsageHistorySnapshot) -> Void
    private var pending = false
    private var stopped = false
    private(set) var task: Task<Void, Never>?

    init(pause: Duration = .milliseconds(250), read: @escaping @MainActor () async -> UsageHistorySnapshot?,
         show: @escaping @MainActor (UsageHistorySnapshot) -> Void) {
        (self.pause, self.read, self.show) = (pause, read, show)
    }

    /// Notices that arrive during a read share one more read after it.
    func notice() {
        guard !stopped else { return }
        pending = true
        guard task == nil else { return }
        task = Task {
            while pending && !stopped {
                pending = false
                let partial = await read()
                // A read that finishes after the scan must not replace the final one.
                if !stopped, let partial, partial.pointCount > 0, !partial.unavailableSources.contains("ledger") {
                    show(partial)
                }
                try? await Task.sleep(for: pause)
            }
            task = nil
        }
    }

    func stop() { stopped = true }
}
