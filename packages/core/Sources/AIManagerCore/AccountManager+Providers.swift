import Foundation

import Darwin

extension AccountManager {
    private struct UsageReadLease {
        var accountID: UUID
        var defaultAccountID: UUID?
        var identity: AccountIdentity
        var credentialDigest: String
        var sourceCredentialDigest: String
        var usesLiveCredential: Bool
        var root: URL
        var directoryLock: FileHandle
        var source: CodexAppServerSource
        var executable: URL
    }

    public func readCodexAccountUsage(
        accountID: UUID,
        reader: CodexAppServerAccountReader = .init(),
        limits: CodexAppServerLimits = .init(),
        now: Date = Date()
    ) async throws -> CodexAccountUsageSnapshot {
        let lease = try lock.withLock {
            try prepareUsageRead(accountID: accountID)
        }
        defer {
            removeUsageRead(at: lease.root)
            try? lease.directoryLock.close()
        }

        // ChatGPT's daily reports change slowly: read them at most once an hour per account.
        let last = codexHistory[accountID]
        let due = last.map { now.timeIntervalSince($0.attemptedAt) >= 3_600 || now < $0.attemptedAt } ?? true
        let snapshot = try await reader.read(
            executable: lease.executable,
            source: lease.source,
            limits: limits,
            history: due
        )
        try lock.withLock {
            try validateUsageRead(lease)
        }
        guard due else { return snapshot.replacing(extras: snapshot.extras, charts: last?.charts) }
        if let charts = snapshot.charts {
            codexHistory[accountID] = (now, charts, false)
            return snapshot
        }
        // A failed history read never fails the usage read: log it once and keep the last good charts.
        if last == nil || last?.failed == false {
            eventLog.record(.warn, area: "usage", event: "history_failed", provider: ProviderID.codex.rawValue,
                            account: accountID, dedupe: true)
        }
        codexHistory[accountID] = (now, last?.charts, true)
        return snapshot.replacing(extras: snapshot.extras, charts: last?.charts)
    }

    // MARK: Generic providers

    public func addProviderAccount(providerID: ProviderID, fields: [String: String]) async throws -> AccountRecord {
        try providerStore.addSecret(providerID, fields: fields)
    }

    /// The helper's add flow: a key that a saved account holds returns that account (`existing`), and the provider
    /// checks a new key before it is saved, so a rejected key never reaches the store. A check that fails for
    /// another reason (offline, provider down) saves the key unverified, as the Mac add does.
    public func addCheckedProviderAccount(providerID: ProviderID, fields: [String: String]) async throws
        -> (record: AccountRecord, existing: Bool) {
        let (spec, values) = try providerStore.secretFields(providerID, fields)
        if let saved = try providerStore.savedSecret(spec, values) { return (named(saved), true) }
        do {
            _ = try await ProviderPaths.$managerPaths.withValue(paths) {
                try await spec.fetch(ProviderCredential(fields: values))
            }
        } catch let error as ProviderError where error.needsSignIn {
            throw error
        } catch {}
        return (try providerStore.addSecret(providerID, fields: values), false)
    }

    @discardableResult
    public func importLiveProviderAccount(providerID: ProviderID) throws -> AccountRecord {
        if providerID == .droid { return try importDroidAccount(name: "Droid 1") }
        return named(try providerStore.importLive(providerID))
    }

    /// Shows each live CLI login that no saved or deleted account covers. Only the small login file is
    /// saved (so a later switch can restore it); conversations, logs and databases stay where they are.
    /// Claude Code is read fully in place. The account becomes its provider's default (the live files
    /// belong to it); no live file is written. Never throws: a failed import is retried on the next refresh.
    /// Codex is adopted by `refreshAccounts` (it needs the async import plan).
    @discardableResult
    public func importLiveLogins() -> [AccountRecord] {
        let removed = Set(removedLogins())
        var added: [AccountRecord] = []
        let skipped: Set<ProviderID> = [.codex, .grokBuild, .claudeCode, .droid]
        for spec in providerSpecs where spec.style == .files && !skipped.contains(spec.id) {
            if let record = try? providerStore.autoImportLive(spec.id, removed: removed) { added.append(record) }
        }
        migrateRemovedLogins()
        // Claude and Grok read the removed list again under their locks, so a delete that lands meanwhile holds.
        if let record = try? claudeProfiles.adoptLive(removed: { Set(self.removedLogins()) }) { added.append(record) }
        if let record = try? lock.withLock({ try adoptLiveGrok(removed: Set(removedLogins())) }) { added.append(record) }
        if let record = try? lock.withLock({
            try ensureNoRecovery()
            return try importLiveDroidLogin(removed: removed)
        }) { added.append(record) }
        for key in ZCodeCredentials.apiKeys(home: paths.userHome) {
            if let record = try? providerStore.autoImportSecret(
                ProviderID(rawValue: "zai"), fields: ["apiKey": key.apiKey], name: key.accountName, removed: removed) {
                added.append(record)
            }
        }
        // OpenCode 2 keeps its z.ai coding-plan key in its database; the same key as a Z Code one is skipped.
        let openCode = ProviderPaths(home: paths.userHome, env: ProcessInfo.processInfo.environment).root(.openCode)
        if paths.allowsRead(openCode), let login = OpenCodeGoUsage.databaseLogin("zai-coding-plan", directory: openCode),
           let record = try? providerStore.autoImportSecret(
               ProviderID(rawValue: "zai"), fields: ["apiKey": login.key], name: "OpenCode z.ai coding plan", removed: removed) {
            added.append(record)
        }
        if (try? droidConversationBindingIsDue()) == true {
            _ = try? lock.withLock { try refreshDroidBinding() }
        }
        return added
    }

    // MARK: Removed logins

    private var removedLoginsURL: URL {
        paths.applicationSupport.appending(path: "provider-accounts/removed-logins.json")
    }

    /// Identities of deleted accounts (provider plus identity key or Droid mask or login digest; no secrets).
    private func removedLogins() -> [String] {
        (try? decoder.decode([String].self, from: Data(contentsOf: removedLoginsURL))) ?? []
    }

    /// Codex and Grok: provider, user, account and workspace (the fields `sameIdentity` compares).
    static func registryRemovalKey(_ identity: AccountIdentity) -> String {
        ProviderAccountStore.removedKey(identity.providerID,
            [identity.userID, identity.accountID, identity.workspaceID].map { $0 ?? "" }.joined(separator: ":"))
    }

    func isRemoved(_ identity: AccountIdentity, removed: Set<String>? = nil) -> Bool {
        (removed ?? Set(removedLogins())).contains(Self.registryRemovalKey(identity))
    }

    /// Saves the live Grok login (auth file only) when no saved or deleted account has it.
    func adoptLiveGrok(removed: Set<String>) throws -> AccountRecord? {
        try ensureNoRecovery()
        let live = grokProvider.inspect(home: paths.grokHome)
        guard live.support == .supportedOAuth, let identity = live.identity, identity.isResolved,
              !isRemoved(identity, removed: removed),
              try !loadRegistry().accounts.contains(where: { grokProvider.sameIdentity($0.identity, identity) })
        else { return nil }
        var account = try performGrokImport(inspection: live, source: paths.grokHome, keepExistingCredential: false)
        var registry = try loadRegistry()
        if let index = registry.accounts.firstIndex(where: { $0.id == account.id }) {
            registry.accounts[index].autoImported = true
            account = registry.accounts[index]
        }
        registry.setDefaultAccountID(account.id, for: .grokBuild)
        try saveRegistry(registry)
        return account
    }

    func removalKeys(of accountID: UUID) throws -> [String] {
        if let stored = try providerStore.accounts().first(where: { $0.id == accountID }) {
            return stored.identity.userID.map { [ProviderAccountStore.removedKey(stored.identity.providerID, $0)] } ?? []
        }
        if let claude = try claudeProfiles.accounts().first(where: { $0.id == accountID }) {
            return claude.identity.email.map { [ClaudeCodeProfiles.removedKey($0)] } ?? []
        }
        let registry = try loadRegistry().accounts
        if let saved = registry.first(where: { $0.id == accountID }),
           [.codex, .grokBuild].contains(saved.identity.providerID) {
            return [Self.registryRemovalKey(saved.identity)]
        }
        guard let droid = registry.first(where: { $0.id == accountID && $0.identity.providerID == .droid })
        else { return [] }
        let digest = (try? droidProvider.files(in: droid.credentialFile)).map(Self.loginDigest)
        return ([droid.identity.email] + [digest]).compactMap { $0 }.map(Self.droidKey)
    }

    /// Adds keys to the removed list; returns the ones that were new.
    @discardableResult
    func forgetLogins(_ keys: [String]) -> [String] {
        let current = Set(removedLogins())
        let added = Set(keys).subtracting(current)
        guard !added.isEmpty else { return [] }
        writeRemovedLogins(current.union(added))
        return Array(added)
    }

    func unforgetLogins(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        writeRemovedLogins(Set(removedLogins()).subtracting(keys))
    }

    private func writeRemovedLogins(_ all: Set<String>) {
        try? CoreSupport.privateDirectory(removedLoginsURL.deletingLastPathComponent(), fileManager: fileManager)
        try? CoreSupport.atomicWrite(try encoder.encode(all.sorted()), to: removedLoginsURL, fileManager: fileManager)
    }

    /// Builds before live logins kept no removal key for deleted Claude Code, Codex and Grok accounts.
    /// Once, on the first run after an update: deleted Claude profiles come from the profile index backups;
    /// an unsaved live Codex or Grok login counts as deleted, since no record tells "deleted" from
    /// "never imported" (Advanced Import still adds it). A fresh install has nothing to migrate.
    func migrateRemovedLogins() {
        let marker = paths.applicationSupport.appending(path: "provider-accounts/removed-logins-migrated")
        guard !CoreSupport.entryExists(marker) else { return }
        let profiles = paths.applicationSupport.appending(path: "claude-code-profiles/profiles.json")
        if CoreSupport.entryExists(paths.applicationSupport.appending(path: "accounts.json"))
            || CoreSupport.entryExists(profiles) {
            var keys = claudeProfiles.deletedEmails().map(ClaudeCodeProfiles.removedKey)
            let saved = (try? loadRegistry().accounts) ?? []
            if let codex = provider.inspect(home: paths.defaultHome).identity, codex.isResolved,
               !saved.contains(where: { provider.sameIdentity($0.identity, codex) }) {
                keys.append(Self.registryRemovalKey(codex))
            }
            if let grok = grokProvider.inspect(home: paths.grokHome).identity, grok.isResolved,
               !saved.contains(where: { grokProvider.sameIdentity($0.identity, grok) }) {
                keys.append(Self.registryRemovalKey(grok))
            }
            forgetLogins(keys)
        }
        try? CoreSupport.privateDirectory(marker.deletingLastPathComponent(), fileManager: fileManager)
        try? CoreSupport.atomicWrite(Data(), to: marker, fileManager: fileManager)
    }

    /// Read-only identity of the login currently in the provider's real home.
    public func liveProviderIdentity(providerID: ProviderID) -> CredentialIdentity? {
        return providerStore.liveIdentity(providerID)
    }

    public func providerCredentialPaths(_ providerID: ProviderID) -> [String] {
        switch providerID {
        case .codex: return [paths.defaultHome.appending(path: "auth.json").path]
        case .grokBuild: return [paths.grokHome.appending(path: "auth.json").path]
        default: return providerStore.credentialPaths(providerID)
        }
    }

    /// Whether the opt-in shell function that makes a plain `claude` use the default Claude account is installed.
    public func claudeShellIntegrationInstalled() -> Bool {
        claudeProfiles.shellIntegrationInstalled()
    }

    /// Adds (or removes) the Claude shell integration. Install keeps a one-time `.switch-backup` of each rc file.
    public func setClaudeShellIntegration(_ enabled: Bool) throws {
        if enabled {
            try claudeProfiles.installShellIntegration()
        } else {
            try claudeProfiles.removeShellIntegration()
        }
    }

    /// Reads usage through the provider's `ProviderSpec`. Refreshed credentials are saved for store
    /// accounts only; Codex and Grok registry accounts are never rewritten from here.
    /// A store account whose credential the provider rejected is saved as `.needsSignIn`. Automatic reads
    /// with that same credential answer from that state without a request; signing in again, a changed
    /// credential, or an `interactive` read (an explicit check) asks the provider again.
    public func readProviderUsage(
        accountID: UUID, interactive: Bool = false, claudeRefresh: ClaudeUsageRefresh = .automatic()
    ) async throws -> ProviderUsage {
        let digest = storeCredentialDigest(accountID)
        let verification = try? providerStore.accounts().first { $0.id == accountID }?.verification
        let saved = verification?.state
        if !interactive, let digest, saved == .needsSignIn,
           (rejectedCredentials[accountID] ?? verification?.rejectedCredential) == digest {
            throw ProviderError.unauthorized("The provider rejected this credential. Sign in again or replace it.")
        }
        let probe = HTTPStatusProbe()
        do {
            let usage: ProviderUsage = try await UsageLogContext.$current.withValue(
                .init(log: eventLog, account: accountID, probe: probe)
            ) {
                let ledger = try? usageHistoryCache()
                let fetched = try await ProviderPaths.$managerPaths.withValue(paths) {
                    try await ProviderPaths.$ledger.withValue(ledger) {
                        try await fetchProviderUsage(accountID: accountID, interactive: interactive, claudeRefresh: claudeRefresh)
                    }
                }
                var usage = fetched.usage.sanitized()
                try await retainProviderUsage(account: .init(id: accountID, providerID: fetched.providerID), usage: usage)
                usage.tokenRows = []
                return usage
            }
            if eventLog.isFailing(accountID) { eventLog.usageRecovered(provider: providerLogID(accountID), account: accountID) }
            rejectedCredentials[accountID] = nil
            if saved == .needsSignIn {
                try? providerStore.recordCheck(accountID, .init(state: .verifiedLocally, checkedAt: Date(),
                                                                detail: "The provider accepted this account and returned usage."))
            }
            return usage
        } catch {
            if let digest, let rejected = error as? ProviderError, rejected.needsSignIn {
                rejectedCredentials[accountID] = digest
                try? providerStore.recordCheck(accountID, .init(state: .needsSignIn, checkedAt: Date(),
                                                                detail: rejected.errorDescription ?? "Sign in again.",
                                                                rejectedCredential: digest))
            }
            eventLog.usageFailed(provider: providerLogID(accountID), account: accountID, error: error, status: probe.status)
            throw error
        }
    }

    /// Digest of the credential a store account sends now (vault or live files); nil for other accounts.
    private func storeCredentialDigest(_ accountID: UUID) -> String? {
        guard (try? providerStore.contains(accountID)) == true,
              let stored = try? providerStore.credential(for: accountID) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(stored.credential)).map(CoreSupport.digest)
    }

    func providerLogID(_ accountID: UUID) -> String? {
        (try? providerStore.spec(forAccount: accountID).id.rawValue)
            ?? (try? loadRegistry().accounts.first { $0.id == accountID }?.identity.providerID.rawValue)
            ?? ((try? claudeProfiles.accounts().contains { $0.id == accountID }) == true ? ProviderID.claudeCode.rawValue : nil)
    }

    /// Shares the quota samples and retained activity ledger with the account model.
    public func usageHistoryCache() throws -> CodexUsageStatisticsCache {
        if let retainedUsageCache { return retainedUsageCache }
        let cache = try CodexUsageStatisticsCache(
            databaseURL: paths.applicationSupport.appending(path: "cache/account-usage.sqlite"),
            policy: .init(staleAfter: Self.usageRefreshInterval),
            activityDatabaseURL: paths.applicationSupport.appending(path: "activity/daily.sqlite"))
        retainedUsageCache = cache
        return cache
    }

    public func usageHistoryAccounts() async throws -> [HistoricalUsageAccount] {
        let cache = try usageHistoryCache()
        let accounts = try status().accounts
        try await cache.retainUsageAccounts(accounts.map { .init(id: $0.id, providerID: $0.identity.providerID) })
        try await retainLegacyProviderUsage(accounts)
        return try await cache.usageHistoryAccounts()
    }

    /// Retains parsed token history and daily chart values, including chart-only legacy snapshots.
    public func retainProviderUsage(accountID: UUID, usage: ProviderUsage) async throws {
        guard !usage.tokenRows.isEmpty || usage.charts.contains(where: { ["tokens", "usd"].contains($0.unit.lowercased()) }) else { return }
        guard let account = try status().accounts.first(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        try await retainProviderUsage(account: .init(id: accountID, providerID: account.identity.providerID), usage: usage)
    }

    private func retainProviderUsage(account: HistoricalUsageAccount, usage: ProviderUsage) async throws {
        let pi = account.providerID.rawValue == "pi"
        // Old Cursor snapshots identify the local cache in their section title.
        let shared = pi || usage.sharedTokenRows
            || (account.providerID.rawValue == "cursor" && usage.sections.contains { $0.title == "Spend (Tokscale cache)" })
        let charts = usage.charts.filter {
            $0.unit.lowercased() != "tokens" || (usage.tokenRows.isEmpty && !shared)
        }.map {
            ProviderChartSource(service: account.providerID.rawValue,
                                accountID: account.id.uuidString.lowercased(), chart: $0)
        }
        let points = UsageHistory.retainedChartPoints(charts, fetchedAt: usage.fetchedAt)
        guard !points.isEmpty || !usage.tokenRows.isEmpty else { return }
        let cache = try usageHistoryCache()
        try await cache.retainUsageAccounts([account])
        if !usage.tokenRows.isEmpty {
            let workspaces = Dictionary(grouping: usage.tokenRows) { row -> String? in
                guard shared, account.providerID.rawValue == "openrouter",
                      let workspace = row.project, !workspace.isEmpty else { return nil }
                return "workspace-" + CoreSupport.digest(Data(workspace.utf8))
            }
            for (scope, rows) in workspaces {
                try await cache.upsertTokenUsage(provider: account.providerID.rawValue, accountID: shared ? nil : account.id,
                                                 rows: rows, observedAt: usage.fetchedAt, scope: scope)
            }
        }
        if !points.isEmpty { try await cache.retainHistoryPoints(points) }
    }

    private func retainLegacyProviderUsage(_ accounts: [AccountRecord]) async throws {
        struct LegacyUsageCache: Decodable { let usage: [String: ProviderUsage] }
        let legacy = paths.applicationSupport.appending(path: "provider-usage-cache.json")
        if CoreSupport.entryExists(legacy) {
            let values = try legacy.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 32_000_000 else {
                throw AIManagerError.invalidSource("Saved usage is not a bounded regular file.")
            }
            let old = try JSONDecoder().decode(LegacyUsageCache.self, from: Data(contentsOf: legacy))
            for account in accounts {
                if let usage = old.usage[account.id.uuidString] ?? old.usage[account.id.uuidString.lowercased()] {
                    try await retainProviderUsage(accountID: account.id, usage: usage)
                }
            }
        }
    }

    func retainUsageBeforeDeletion(_ accountID: UUID) async throws {
        let accounts = try status().accounts
        guard let target = accounts.first(where: { $0.id == accountID }) else { throw AIManagerError.accountNotFound }
        _ = try await usageHistoryAccounts()
        let cache = try usageHistoryCache()
        if target.identity.providerID == .codex {
            try await CodexTokenScanner.scan(paths: paths, accounts: accounts, ledger: cache)
        } else if target.identity.providerID == .claudeCode, target.home.lastPathComponent != ".claude" {
            // The in-place `~/.claude` account owns no profile folder; its shared history stays for every profile.
            let projects = target.home.appending(path: "projects", directoryHint: .isDirectory)
            let scanner = ClaudeCostScanner(roots: [projects], cacheURL: nil, pricing: { [:] })
            let candidates = try await cache.usageHistoryAccounts()
            let owners = Dictionary(grouping: candidates, by: { $0.providerID.rawValue })
                .mapValues { $0.map { $0.id.uuidString.lowercased() } }
            let history = UsageHistory(sources: .init(
                ledger: cache, claude: scanner, claudeHomes: [accountID.uuidString.lowercased(): target.home],
                accounts: owners))
            let snapshot = await history.snapshot()
            guard snapshot.unavailableSources.isEmpty else {
                throw AIManagerError.operationFailed("Usage history could not be saved before deleting this account.")
            }
        }
    }

    private func fetchProviderUsage(accountID: UUID, interactive: Bool, claudeRefresh: ClaudeUsageRefresh) async throws
        -> (providerID: ProviderID, usage: ProviderUsage) {
        if try providerStore.contains(accountID) {
            let spec = try providerStore.spec(forAccount: accountID)
            let stored = try providerStore.credential(for: accountID)
            let result = try await spec.fetch(stored.credential)
            if let updated = result.updated {
                try providerStore.persist(accountID, updated, live: stored.live, liveDigest: stored.liveDigest)
            }
            return (spec.id, result.usage)
        }
        guard let account = try loadRegistry().accounts.first(where: { $0.id == accountID }) else {
            if try claudeProfiles.accounts().contains(where: { $0.id == accountID }) {
                return (.claudeCode, try await claudeProfiles.usage(accountID: accountID, refresh: claudeRefresh))
            }
            throw AIManagerError.accountNotFound
        }
        if account.identity.providerID == .droid {
            let file = droidUsageKey(accountID)
            let credential: ProviderCredential
            if CoreSupport.entryExists(file) {
                try provider.validatePrivateCredentialFile(file)
                credential = try decoder.decode(ProviderCredential.self, from: Data(contentsOf: file))
            } else {
                let active = try loadRegistry().defaultAccountID(for: .droid) == accountID
                let home = active ? paths.droidHome : account.credentialFile
                let login: DroidLoginReader.Login
                do {
                    login = try droidLoginReader.read(files: droidProvider.files(in: home), interactive: interactive)
                } catch DroidLoginError.expired {
                    // Only Droid may refresh its login. Report a sign-in, so the UI drops old numbers instead of
                    // showing them for days when Factory has ended the session ("invalid_grant").
                    throw ProviderError.unauthorized(
                        "Droid's sign-in expired. Run Droid once; if it still fails, sign in to Droid again.")
                }
                credential = ProviderCredential(fields: ["apiKey": login.accessToken])
            }
            let factory = providerSpecs.first { $0.id.rawValue == "factory" } ?? ProviderCatalog.agentFactory
            return (.droid, try await factory.fetch(credential).usage)
        }
        guard let spec = providerSpecs.first(where: { $0.id == account.identity.providerID }),
              let file = spec.files.first else {
            throw ProviderError.unsupported(
                "Usage for \(account.identity.providerID.displayName) accounts is not available yet.")
        }
        var credential = try registryCredential(account, fileID: file.id)
        if credential.isLive, account.identity.providerID == .grokBuild,
           GrokBuildUsage.expiresSoon(credential.files[file.id]), await refreshLiveGrokLogin() {
            credential = try registryCredential(account, fileID: file.id)
        }
        let result = try await spec.fetch(credential)
        if let refreshed = result.updated?.files[file.id], !credential.isLive,
           account.identity.providerID == .grokBuild {
            try? persistRefreshedGrokCredential(account, refreshed)
        }
        return (account.identity.providerID, result.usage)
    }

    /// Grok access tokens last about 6 hours and only the official CLI may refresh the live login. When the
    /// token is (nearly) expired, run `grok models` once per 5 minutes per home so the CLI refreshes its own
    /// `auth.json` under its own lock. No arguments carry secrets; output is discarded. True when it exited 0.
    private func refreshLiveGrokLogin() async -> Bool {
        let key = paths.grokHome.path
        if let last = grokRefreshAttempts[key], Date().timeIntervalSince(last) < 300 { return false }
        guard let executable = resolveGrokExecutable() else { return false }
        grokRefreshAttempts[key] = Date()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["models"]
        process.environment = ProcessInfo.processInfo.environment.merging(["GROK_HOME": key]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let timeout = grokRefreshTimeout
        var watchdog: Task<Void, Error>?
        // The termination handler, set before run(), fires even when the child exits at once.
        // waitUntilExit on a worker thread can miss that exit and block forever.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume()
                return
            }
            watchdog = Task.detached {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                process.terminate()
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        watchdog?.cancel()
        guard watchdog != nil else { return false }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    func setGrokRefreshTimeout(_ seconds: TimeInterval) { grokRefreshTimeout = seconds }

    /// Saves tokens that Switch refreshed for a non-default Grok account. The vault copy is the only
    /// holder of that refresh token. The write is dropped when anything changed since the fetch began.
    private func persistRefreshedGrokCredential(_ account: AccountRecord, _ data: Data) throws {
        try lock.withLock {
            try ensureNoRecovery()
            var registry = try loadRegistryLocked()
            guard let index = registry.accounts.firstIndex(where: { $0.id == account.id }),
                  registry.defaultAccountID(for: .grokBuild) != account.id,
                  grokProvider.inspect(credentialFile: registry.accounts[index].credentialFile).digest
                    == registry.accounts[index].credentialDigest,
                  registry.accounts[index].credentialDigest == account.credentialDigest else { return }
            let scratch = registry.accounts[index].credentialFile.deletingLastPathComponent()
                .appending(path: ".refresh-\(UUID().uuidString).tmp")
            defer { try? fileManager.removeItem(at: scratch) }
            try CoreSupport.atomicWrite(data, to: scratch, fileManager: fileManager)
            let inspection = grokProvider.inspect(credentialFile: scratch)
            guard inspection.support == .supportedOAuth, let identity = inspection.identity,
                  grokProvider.sameIdentity(registry.accounts[index].identity, identity) else { return }
            try CoreSupport.atomicWrite(data, to: registry.accounts[index].credentialFile, fileManager: fileManager)
            registry.accounts[index].credentialDigest = inspection.digest
            try saveRegistry(registry)
        }
    }

    private func registryCredential(_ account: AccountRecord, fileID: String) throws -> ProviderCredential {
        let providerID = account.identity.providerID
        if try loadRegistry().defaultAccountID(for: providerID) == account.id {
            let live: Data?
            switch providerID {
            case .grokBuild:
                let found = grokProvider.inspect(home: paths.grokHome)
                live = found.support == .supportedOAuth
                    && found.identity.map({ grokProvider.sameIdentity(account.identity, $0) }) == true
                    ? found.data : nil
            case .codex:
                let found = provider.inspect(home: paths.defaultHome)
                live = found.support == .supportedChatGPT
                    && found.identity.map({ provider.sameIdentity(account.identity, $0) }) == true
                    ? found.data : nil
            default:
                live = nil
            }
            if let live { return ProviderCredential(files: [fileID: live], isLive: true) }
        }
        let values = try account.credentialFile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= CoreSupport.maxAuthBytes else {
            throw AIManagerError.credentialConflict
        }
        return ProviderCredential(files: [fileID: try Data(contentsOf: account.credentialFile)])
    }

    private func checkProviderAccount(_ accountID: UUID) async -> AccountCheckResult {
        let result: VerificationResult
        do {
            _ = try await readProviderUsage(accountID: accountID, interactive: true)
            result = .init(state: .verifiedLocally, checkedAt: Date(),
                           detail: "The provider accepted this account and returned usage.")
        } catch let error as ProviderError {
            let state: VerificationState = error.needsSignIn ? .needsSignIn
                : { if case .unsupported = error { return .unsupported } else { return .imported } }()
            result = .init(state: state, checkedAt: Date(),
                           detail: error.errorDescription ?? "The provider check failed.")
        } catch {
            result = .init(state: .imported, checkedAt: Date(),
                           detail: error.localizedDescription)
        }
        try? providerStore.recordCheck(accountID, result)
        return .init(verification: result)
    }

    public func checkAccount(
        accountID: UUID,
        reader: CodexAppServerAccountReader = .init(),
        limits: CodexAppServerLimits = .init()
    ) async -> AccountCheckResult {
        if (try? providerStore.contains(accountID)) == true {
            return await checkProviderAccount(accountID)
        }
        if (try? claudeProfiles.accounts().contains(where: { $0.id == accountID })) == true {
            return await claudeProfiles.check(accountID)
        }
        let account: AccountRecord
        do {
            let registry = try loadRegistry()
            guard let found = registry.accounts.first(where: { $0.id == accountID }) else {
                throw AIManagerError.accountNotFound
            }
            account = found
            if account.identity.providerID == .droid {
                try validateDroidCredential(account)
                let result = VerificationResult(state: .verifiedLocally, checkedAt: Date(),
                    detail: "The encrypted Droid files passed digest and permission checks. Switch cannot check their account identity.")
                try? recordAccountCheck(result, accountID: accountID, expected: account)
                return .init(verification: result)
            }
            if account.identity.providerID == .grokBuild {
                try grokProvider.validateManagedCredential(account)
                let result = VerificationResult(
                    state: .verifiedLocally,
                    checkedAt: Date(),
                    detail: "The saved Grok subscription OAuth session passed its local identity, digest, and permission checks."
                )
                try? recordAccountCheck(result, accountID: accountID, expected: account)
                return .init(verification: result)
            }
            guard account.identity.providerID == provider.id else {
                let result = VerificationResult(
                    state: .unsupported,
                    checkedAt: Date(),
                    detail: "Provider \(account.identity.providerID.rawValue) is not supported by this release."
                )
                try? recordAccountCheck(result, accountID: accountID, expected: account)
                return .init(verification: result)
            }
            try provider.validateManagedCredential(account)
        } catch {
            let result = VerificationResult(
                state: .needsSignIn,
                checkedAt: Date(),
                detail: "The saved auth.json failed its local format, identity, digest, or permission check."
            )
            try? recordAccountCheck(result, accountID: accountID, expected: nil)
            return .init(verification: result)
        }

        do {
            let snapshot = try await readCodexAccountUsage(
                accountID: accountID,
                reader: reader,
                limits: limits
            )
            let accountIDMatches = snapshot.rateLimits?.accountID.map {
                $0 == account.identity.accountID
            } ?? true
            let authenticated = accountIDMatches && snapshot.account != nil
            let result: VerificationResult
            if !accountIDMatches
                || (snapshot.account == nil && snapshot.requiresOpenAIAuthentication == true) {
                result = .init(
                    state: .needsSignIn,
                    checkedAt: snapshot.fetchedAt,
                    detail: !accountIDMatches
                        ? "Codex returned a different account for this saved auth.json."
                        : "Codex requires sign-in for this saved auth.json."
                )
            } else if authenticated {
                result = .init(
                    state: .verifiedWithCodex,
                    checkedAt: snapshot.fetchedAt,
                    detail: "Codex CLI returned account and usage data without a model request."
                )
            } else {
                result = .init(
                    state: .verifiedLocally,
                    checkedAt: snapshot.fetchedAt,
                    detail: "The saved auth.json passed local checks. Codex returned no account identity."
                )
            }
            let email = authenticated ? snapshot.account?.email : nil
            try recordAccountCheck(
                result,
                accountID: accountID,
                expected: account,
                authoritativeEmail: email
            )
            if result.state != .needsSignIn, eventLog.isFailing(accountID) {
                eventLog.usageRecovered(provider: providerLogID(accountID), account: accountID)
            }
            return .init(
                verification: result,
                usage: result.state == .needsSignIn ? nil : snapshot
            )
        } catch {
            // Codex reports an expired or revoked sign-in as an RPC failure carrying the HTTP 401.
            if case CodexAppServerError.rpcFailure(_, let message) = error,
               message.contains("token_expired") || message.contains("401 Unauthorized") {
                let result = VerificationResult(
                    state: .needsSignIn,
                    checkedAt: Date(),
                    detail: "Codex says this sign-in expired. Sign in again to read its usage."
                )
                try? recordAccountCheck(result, accountID: accountID, expected: account)
                return .init(verification: result)
            }
            eventLog.usageFailed(provider: provider.id.rawValue, account: accountID, error: error, status: nil)
            let detail = error as? AIManagerError == .cliNotFound
                ? "The saved auth.json passed local checks. Codex CLI was not found, so account and usage checks were unavailable."
                : "The saved auth.json passed local checks. Codex account and usage checks were unavailable."
            let result = VerificationResult(
                state: .verifiedLocally,
                checkedAt: Date(),
                detail: detail
            )
            try? recordAccountCheck(result, accountID: accountID, expected: account)
            return .init(verification: result)
        }
    }

    public func verifyLocal(accountID: UUID) async -> VerificationResult {
        await checkAccount(
            accountID: accountID,
            limits: .init(timeout: verificationTimeout)
        ).verification
    }

    private var usageReadsURL: URL {
        paths.applicationSupport.appending(path: "usage-reads", directoryHint: .isDirectory)
    }

    public func pruneUsageReads(now: Date = Date()) {
        let root = usageReadsURL
        let rootType = try? fileManager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType
        guard rootType == .typeDirectory,
              let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return }
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        for entry in entries {
            guard let attributes = try? fileManager.attributesOfItem(atPath: entry.path),
                  let modified = attributes[.modificationDate] as? Date, modified <= cutoff,
                  let directoryLock = lockUsageReadDirectory(entry) else { continue }
            defer { try? directoryLock.close() }
            removeUsageRead(at: entry)
        }
    }

    // Lock the directory itself so taking a lease does not change its modification date.
    private func lockUsageReadDirectory(_ url: URL) -> FileHandle? {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func prepareUsageRead(accountID: UUID) throws -> UsageReadLease {
        try ensureNoRecovery()
        let registry = try loadRegistry()
        guard let account = registry.accounts.first(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        try provider.requireSupported(account.identity.providerID)
        guard account.identity.isResolved else { throw AIManagerError.unresolvedIdentity }
        try provider.validateManagedCredential(account)

        let authData: Data
        let sourceCredentialDigest: String
        let usesLiveCredential: Bool
        if registry.defaultAccountID == accountID {
            let liveAuth = paths.defaultHome.appending(path: "auth.json")
            try provider.validatePrivateCredentialFile(liveAuth)
            let live = provider.inspect(home: paths.defaultHome)
            guard live.support == .supportedChatGPT,
                  let liveIdentity = live.identity,
                  provider.sameIdentity(account.identity, liveIdentity) else {
                throw AIManagerError.credentialConflict
            }
            authData = live.data
            sourceCredentialDigest = live.digest
            usesLiveCredential = true
        } else {
            let saved = provider.inspect(credentialFile: account.credentialFile)
            authData = saved.data
            sourceCredentialDigest = saved.digest
            usesLiveCredential = false
        }
        guard let executable = resolveExecutable() else { throw AIManagerError.cliNotFound }

        let root = usageReadsURL.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        guard CoreSupport.isContained(root, by: usageReadsURL) else {
            throw AIManagerError.unsafePath("usage read escaped its private root")
        }
        do {
            try CoreSupport.privateDirectory(usageReadsURL, fileManager: fileManager)
            try CoreSupport.privateDirectory(root, fileManager: fileManager)
            guard let directoryLock = lockUsageReadDirectory(root) else {
                throw AIManagerError.operationFailed("Could not lock the temporary usage read folder.")
            }
            try CoreSupport.privateDirectory(home, fileManager: fileManager)
            let auth = home.appending(path: "auth.json")
            try CoreSupport.atomicWrite(authData, to: auth, fileManager: fileManager)
            try provider.validatePrivateCredentialFile(auth)
            return .init(
                accountID: accountID,
                defaultAccountID: registry.defaultAccountID,
                identity: account.identity,
                credentialDigest: account.credentialDigest,
                sourceCredentialDigest: sourceCredentialDigest,
                usesLiveCredential: usesLiveCredential,
                root: root,
                directoryLock: directoryLock,
                source: .init(codexHome: home, authFile: auth),
                executable: executable
            )
        } catch {
            removeUsageRead(at: root)
            throw error
        }
    }

    private func validateUsageRead(_ lease: UsageReadLease) throws {
        try ensureNoRecovery()
        let registry = try loadRegistry()
        guard registry.defaultAccountID == lease.defaultAccountID,
              let account = registry.accounts.first(where: { $0.id == lease.accountID }),
              account.identity.login == lease.identity.login,
              account.credentialDigest == lease.credentialDigest else {
            throw AIManagerError.sourceChanged
        }

        guard CoreSupport.isContained(lease.root, by: usageReadsURL) else {
            throw AIManagerError.sourceChanged
        }
        do {
            try provider.validatePrivateCredentialFile(lease.source.authFile)
        } catch {
            throw AIManagerError.sourceChanged
        }
        let isolated = provider.inspect(home: lease.source.codexHome)
        guard isolated.support == .supportedChatGPT,
              let isolatedIdentity = isolated.identity,
              provider.sameIdentity(lease.identity, isolatedIdentity) else {
            throw AIManagerError.sourceChanged
        }

        do {
            try provider.validatePrivateCredentialFile(account.credentialFile)
        } catch {
            throw AIManagerError.sourceChanged
        }
        let saved = provider.inspect(credentialFile: account.credentialFile)
        guard saved.support == .supportedChatGPT,
              let savedIdentity = saved.identity,
              provider.sameIdentity(lease.identity, savedIdentity),
              saved.digest == lease.credentialDigest else {
            throw AIManagerError.sourceChanged
        }
        if lease.usesLiveCredential {
            let liveAuth = paths.defaultHome.appending(path: "auth.json")
            do {
                try provider.validatePrivateCredentialFile(liveAuth)
            } catch {
                throw AIManagerError.sourceChanged
            }
            let live = provider.inspect(home: paths.defaultHome)
            guard live.support == .supportedChatGPT,
                  let liveIdentity = live.identity,
                  provider.sameIdentity(lease.identity, liveIdentity),
                  live.digest == lease.sourceCredentialDigest else {
                throw AIManagerError.sourceChanged
            }
        }
    }

    private func removeUsageRead(at root: URL) {
        guard CoreSupport.isContained(root, by: usageReadsURL) else { return }
        do {
            try fileManager.removeItem(at: root)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            eventLog.record(.warn, area: "usage", event: "temporary_home_cleanup_failed", provider: "codex", dedupe: true)
        }
    }

    func credentialFingerprintIfPresent(_ credential: URL) throws -> String? {
        guard CoreSupport.entryExists(credential) else { return nil }
        try provider.validatePrivateCredentialFile(
            credential,
            requireOwnerOnlyPermissions: false
        )
        return try CoreSupport.digest(file: credential)
    }
}
