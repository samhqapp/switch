import Foundation

public enum WriterState: Sendable { case inactive, active, unknown }
public enum FaultPoint: Sendable, Equatable { case duringHistoryCopy, afterTemporaryCopy, afterHomePublication, afterCredentialPublication, afterDefaultCredentialPublication, afterRegistryCommit, afterRecoveryConflictRestore, afterProcessStart }

public actor AccountManager {
    public typealias WriterCheck = @Sendable (URL) async -> WriterState
    public typealias CapacityCheck = @Sendable (URL) -> Int64?
    /// Set when an old and a new data folder both exist (architecture.md section 5); the app shows it once.

    struct Registry: Codable {
        var accounts: [AccountRecord] = []
        var defaultAccountIDs: [String: UUID] = [:]
        /// Read only: names that the first rename build kept here. They now live in account-labels.json.
        var labels: [String: String] = [:]
        var needsDefaultMigration = false

        var defaultAccountID: UUID? {
            get { defaultAccountID(for: .codex) }
            set { setDefaultAccountID(newValue, for: .codex) }
        }

        init() {}

        func defaultAccountID(for providerID: ProviderID) -> UUID? {
            defaultAccountIDs[providerID.rawValue]
        }

        mutating func setDefaultAccountID(_ accountID: UUID?, for providerID: ProviderID) {
            if let accountID {
                defaultAccountIDs[providerID.rawValue] = accountID
            } else {
                defaultAccountIDs.removeValue(forKey: providerID.rawValue)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case accounts, defaultAccountID, defaultAccountIDs, labels
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            accounts = try values.decodeIfPresent([AccountRecord].self, forKey: .accounts) ?? []
            // Only the unreleased first rename build wrote these; a malformed map is dropped, never fatal.
            labels = (try? values.decodeIfPresent([String: String].self, forKey: .labels)) ?? [:]
            let decodedDefaults = try values.decodeIfPresent(
                [String: UUID].self, forKey: .defaultAccountIDs)
            defaultAccountIDs = decodedDefaults ?? [:]
            needsDefaultMigration = decodedDefaults == nil
            if let legacy = try values.decodeIfPresent(UUID.self, forKey: .defaultAccountID),
               let providerID = accounts.first(where: { $0.id == legacy })?.identity.providerID,
               defaultAccountIDs[providerID.rawValue] == nil {
                defaultAccountIDs[providerID.rawValue] = legacy
            }
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(accounts, forKey: .accounts)
            try values.encodeIfPresent(defaultAccountID, forKey: .defaultAccountID)
            try values.encode(defaultAccountIDs, forKey: .defaultAccountIDs)
        }
    }

    let paths: ManagerPaths
    var nextRecoveryBackupPrune = Date.distantPast
    var nextSignInPurge = Date.distantPast
    public nonisolated let eventLog: EventLog
    /// Per store account: the digest of the credential the provider rejected (see `readProviderUsage`).
    var rejectedCredentials: [UUID: String] = [:]
    /// Last ChatGPT daily-report read per Codex account: when, the last good charts, and whether it failed.
    var codexHistory: [UUID: (attemptedAt: Date, charts: [UsageChart]?, failed: Bool)] = [:]
    let fileManager: FileManager
    let provider: CodexProviderAdapter
    let grokProvider: GrokProviderAdapter
    let droidProvider: DroidProviderAdapter
    let droidLoginReader: DroidLoginReader
    let droidProcessLister: @Sendable () throws -> [DroidProcess]
    let droidSessionInitializer: (@Sendable (UUID, URL, String) throws -> Void)?
    let claudeProfiles: ClaudeCodeProfiles
    let providerStore: ProviderAccountStore
    let providerSpecs: [ProviderSpec]
    let writerCheck: WriterCheck
    let faultInjector: @Sendable (FaultPoint) throws -> Void
    let verificationTimeout: TimeInterval
    let capacityCheck: CapacityCheck
    let loginRunner: AccountLoginRunner
    let lock: OperationLock
    let encoder: JSONEncoder
    let decoder: JSONDecoder
    var grokRefreshAttempts: [String: Date] = [:]
    var grokRefreshTimeout: TimeInterval = 20
    var retainedUsageCache: CodexUsageStatisticsCache?
    /// Digest of the live Droid login that discovery last examined, so doctor runs once per login.
    var droidProbe: String?

    public init(paths: ManagerPaths = .standard(),fileManager: FileManager = .default, writerCheck: WriterCheck? = nil, capacityCheck: CapacityCheck? = nil, verificationTimeout: TimeInterval = 10, loginRunner: AccountLoginRunner = .foundation, faultInjector: @escaping @Sendable (FaultPoint) throws -> Void = { _ in }, providerSpecs: [ProviderSpec] = ProviderCatalog.all, droidProcessLister: (@Sendable () throws -> [DroidProcess])? = nil, droidLoginReader: DroidLoginReader = .init(), droidSessionInitializer: (@Sendable (UUID, URL, String) throws -> Void)? = nil) throws {
        // First, before anything creates the new data folder.
        self.paths = paths
        self.eventLog = .shared(directory: paths.applicationSupport.appending(path: "logs", directoryHint: .isDirectory))
        self.fileManager = fileManager
        self.provider = CodexProviderAdapter(fileManager: fileManager)
        self.grokProvider = GrokProviderAdapter(fileManager: fileManager)
        self.droidProvider = DroidProviderAdapter(fileManager: fileManager)
        self.droidLoginReader = droidLoginReader
        self.droidProcessLister = droidProcessLister ?? { try DroidProviderAdapter.processes() }
        self.droidSessionInitializer = droidSessionInitializer
        self.claudeProfiles = try ClaudeCodeProfiles(paths: paths, fileManager: fileManager,
                                                      loginRunner: loginRunner)
        self.providerSpecs = providerSpecs
        self.providerStore = try ProviderAccountStore(paths: paths, fileManager: fileManager,
                                                      specs: providerSpecs)
        self.writerCheck = writerCheck ?? { home in
            if CoreSupport.sameLocation(home, paths.grokHome) {
                return ToolWriterProbe.check(tool: .grok, home: home)
            }
            return await AccountManager.systemWriterCheck(home: home)
        }
        self.faultInjector = faultInjector
        self.verificationTimeout = verificationTimeout
        self.capacityCheck = capacityCheck ?? { AccountManager.systemCapacity(at: $0) }
        self.loginRunner = loginRunner
        self.lock = try OperationLock(at: paths.applicationSupport.appending(path: "manager.lock"), fileManager: fileManager)
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    public func status() throws -> ManagerStatus {
        let (registry, labels) = try lock.withLock {
            let registry = try loadRegistryLocked()
            // An unreadable names file shows automatic names; it never stops the account list.
            return (registry, (try? loadLabelsLocked(registry)) ?? [:])
        }
        let codexAccounts = registry.accounts.filter { $0.identity.providerID == provider.id }
        let claudeAccounts = try claudeProfiles.accounts()
        let allAccounts = registry.accounts + claudeAccounts + (try providerStore.accounts())
        let savedOrder = try claudeProfiles.accountOrder()
        let positions = Dictionary(uniqueKeysWithValues: savedOrder.enumerated().map { ($0.element, $0.offset) })
        var defaults = registry.defaultAccountIDs
        defaults[ProviderID.claudeCode.rawValue] = try claudeProfiles.defaultID()
        defaults.merge(try providerStore.defaults()) { _, new in new }
        let visible = Self.listedAccounts(allAccounts, defaults: defaults, labels: labels)
        return .init(
            accounts: visible.enumerated().sorted { left, right in
                (positions[left.element.id] ?? savedOrder.count + left.offset)
                    < (positions[right.element.id] ?? savedOrder.count + right.offset)
            }.map(\.element),
            defaultAccountID: registry.defaultAccountID,
            defaultAccountIDs: defaults,
            sharedRoot: paths.sharedRoot,
            pendingRecovery: try pendingOperations(),
            linkedSettingsDivergences: try inspectLinkedSettings(accounts: codexAccounts)
        )
    }

    /// Older builds listed agy's changing file digest as a separate login. Leave those
    /// snapshots on disk and never hide an active, named or previously chosen account.
    static func listedAccounts(_ records: [AccountRecord], defaults: [String: UUID],
                               labels: [String: String]) -> [AccountRecord] {
        let accounts = records.map { account in
            var named = account
            named.identity.label = labels[account.id.uuidString.lowercased()]
            return named
        }
        guard let active = defaults[ProviderID.antigravityCLI.rawValue],
              accounts.contains(where: { $0.id == active && $0.identity.providerID == .antigravityCLI && $0.identity.email != nil })
        else { return accounts }
        return accounts.filter { row in
            guard row.identity.providerID == .antigravityCLI, row.id != active, row.lastUsedAt == nil,
                  row.identity.email == nil, row.identity.label == nil, row.identity.accountID == nil,
                  row.source == row.home || row.autoImported, let key = row.identity.userID else { return true }
            return key.utf8.count != 64 || !key.allSatisfy(\.isHexDigit)
        }
    }

    public func reorderAccounts(_ accountIDs: [UUID]) throws -> ManagerStatus {
        let claudeIDs = Set(try claudeProfiles.accounts().map(\.id))
        let external = try providerStore.accounts()
        let defaults = try providerStore.defaults()
        try lock.withLock {
            try ensureNoRecovery()
            var registry = try loadRegistryLocked()
            let labels = (try? loadLabelsLocked(registry)) ?? [:]
            let visible = Self.listedAccounts(external, defaults: defaults, labels: labels)
            let externalIDs = claudeIDs.union(visible.map(\.id))
            let registryIDs = accountIDs.filter { !externalIDs.contains($0) }
            guard accountIDs.count == registry.accounts.count + externalIDs.count,
                  Set(registryIDs) == Set(registry.accounts.map(\.id)),
                  accountIDs.count == Set(accountIDs).count else {
                throw AIManagerError.sourceChanged
            }
            if registryIDs != registry.accounts.map(\.id) {
                let accounts = Dictionary(uniqueKeysWithValues: registry.accounts.map { ($0.id, $0) })
                registry.accounts = registryIDs.compactMap { accounts[$0] }
                try saveRegistry(registry)
            }
            if !externalIDs.isEmpty { try claudeProfiles.reorder(accountIDs) }
        }
        return try status()
    }

    /// Names any account with the owner's own name, stored in Switch's account-labels.json and never in the
    /// provider's files. An empty name goes back to the automatic name. The login, default, and missions stay keyed by id.
    public func renameAccount(_ accountID: UUID, to name: String) throws -> ManagerStatus {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmed.isEmpty ? nil : try Self.accountName(trimmed)
        try lock.withLock {
            try ensureNoRecovery()
            let registry = try loadRegistryLocked()
            let known = Set((registry.accounts + (try claudeProfiles.accounts()) + (try providerStore.accounts()))
                .map { $0.id.uuidString.lowercased() })
            let key = accountID.uuidString.lowercased()
            guard known.contains(key) else { throw AIManagerError.accountNotFound }
            let saved = try loadLabelsLocked(registry)
            var labels = saved
            labels[key] = label
            guard labels != saved else { return }
            try saveLabels(labels)
        }
        return try status()
    }

    public static func accountName(_ name: String) throws -> String {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Zero-width joiners are format characters, but emoji such as 👩‍💻 need them.
        let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]
        // controlCharacters misses U+2028 and U+2029; `newlines` holds every line and paragraph break.
        let refused = CharacterSet.controlCharacters.union(.newlines)
        guard !label.isEmpty, label.count <= 100, label.utf8.count <= 400,
              !label.unicodeScalars.contains(where: { !joiners.contains($0) && refused.contains($0) }) else {
            throw AIManagerError.invalidSource("Enter an account name with 1 to 100 characters.")
        }
        return label
    }

    public static let providerCatalog: [ProviderDescriptor] = descriptors(for: ProviderCatalog.all)

    /// Codex, Grok Build, and Claude Code first, then every generic spec. A spec supersedes the
    /// disabled placeholder with the same id.
    static func descriptors(for specs: [ProviderSpec]) -> [ProviderDescriptor] {
        let builtIn: [ProviderID] = [.codex, .grokBuild, .droid, .claudeCode]
        let generic = specs.filter { !builtIn.contains($0.id) }
        let placeholders: [ProviderDescriptor] = [
            .init(
                id: .geminiCLI, displayName: "Gemini CLI", availability: .disabled,
                unavailableReason: "Gemini CLI account setup is not available yet."),
            .init(
                id: .antigravityCLI, displayName: "Antigravity CLI", availability: .disabled,
                unavailableReason: "Antigravity CLI account setup is not available yet."),
        ].filter { placeholder in !generic.contains { $0.id == placeholder.id } }
        return [
            .init(id: .codex, displayName: "Codex CLI", availability: .enabled),
            .init(id: .grokBuild, displayName: "Grok Build", availability: .enabled),
            .init(id: .droid, displayName: "Droid", availability: .enabled),
            .init(id: .claudeCode, displayName: "Claude Code", availability: .enabled),
        ] + placeholders + generic.map {
            ProviderDescriptor(id: $0.id, displayName: $0.name, availability: .enabled)
        }
    }

    public func refreshAccounts(includeDiscoveries: Bool = true) async throws -> AccountSnapshot {
        if try !pendingOperations().isEmpty {
            _ = try await recover()
        }
        pruneRecoveryBackupsIfDue()
        purgeDeletedSignInsIfDue()
        try await pruneRetiredLoginSessions()
        if try pendingOperations().isEmpty { importLiveLogins() }
        var current = try status()
        if current.pendingRecovery.isEmpty {
            let live = provider.inspect(home: paths.defaultHome)
            if live.support == .supportedChatGPT, let identity = live.identity, identity.isResolved,
               !isRemoved(identity),
               !current.accounts.contains(where: { provider.sameIdentity($0.identity, identity) }) {
                do {
                    try provider.validatePrivateCredentialFile(
                        paths.defaultHome.appending(path: "auth.json"))
                    _ = try await adoptLiveAccount()
                } catch {
                    // Other accounts still load; the live Codex login is retried on the next refresh.
                    if current.accounts.isEmpty { throw error }
                }
                current = try status()
            }
        }
        return .init(
            status: current,
            providers: Self.descriptors(for: providerSpecs),
            discoveries: includeDiscoveries ? await discover() : [],
            pendingLoginSessions: try loadLoginSessions() + claudeProfiles.pending()
                + providerStore.pending()
        )
    }

    public static let usageRefreshInterval: TimeInterval = 3 * 60

    public static func systemCapacity(at destination: URL) -> Int64? {
        var candidate = destination
        while !FileManager.default.fileExists(atPath: candidate.path), candidate.pathComponents.count > 1 { candidate.deleteLastPathComponent() }
        let values = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let capacity = values?.volumeAvailableCapacity, capacity > 0 else { return nil }
        return Int64(capacity)
    }

    public static func systemWriterCheck(home: URL) async -> WriterState {
        CodexWriterProbe.check(home: home)
    }

    private var registryURL: URL { paths.applicationSupport.appending(path: "accounts.json") }

    var accountsRoot: URL {
        paths.applicationSupport.appending(path: "accounts", directoryHint: .isDirectory)
    }
    func credentialFile(
        for accountID: UUID,
        providerID: ProviderID = .codex
    ) -> URL {
        if providerID == .droid { return paths.droidCredentialStore.appending(path: accountID.uuidString) }
        let root = providerID == .grokBuild
            ? paths.grokCredentialStore : paths.credentialStore
        return root.appending(path: "\(accountID.uuidString).json")
    }

    func loadRegistry() throws -> Registry {
        try lock.withLock { try loadRegistryLocked() }
    }

    func loadRegistryLocked() throws -> Registry {
        guard CoreSupport.entryExists(registryURL) else { return Registry() }
        let values = try registryURL.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= 16 * 1_024 * 1_024 else {
            throw AIManagerError.unsafePath("account registry is not a bounded regular file")
        }
        var registry = try decoder.decode(Registry.self, from: Data(contentsOf: registryURL))
        guard Set(registry.accounts.map(\.id)).count == registry.accounts.count else {
            throw AIManagerError.invalidSource("The account registry contains duplicate identifiers.")
        }
        var migratedCredential = false
        for index in registry.accounts.indices {
            let account = registry.accounts[index]
            let expected = accountsRoot.appending(path: account.id.uuidString)
                .appending(path: "home", directoryHint: .isDirectory)
            guard CoreSupport.sameLocation(account.home, expected) else {
                throw AIManagerError.unsafePath("managed account home is outside the private account root")
            }
            let expectedCredential = credentialFile(
                for: account.id, providerID: account.identity.providerID)
            let legacyCredential = account.home.appending(path: "auth.json")
            if account.identity.providerID == .codex,
               account.credentialFile.standardizedFileURL.path == legacyCredential.standardizedFileURL.path {
                let legacy = provider.inspect(credentialFile: legacyCredential)
                guard legacy.support == .supportedChatGPT,
                      let identity = legacy.identity,
                      provider.sameIdentity(account.identity, identity) else {
                    throw AIManagerError.credentialConflict
                }
                if CoreSupport.entryExists(expectedCredential) {
                    let saved = provider.inspect(credentialFile: expectedCredential)
                    guard saved.support == .supportedChatGPT,
                          let savedIdentity = saved.identity,
                          provider.sameIdentity(identity, savedIdentity),
                          saved.digest == legacy.digest else {
                        throw AIManagerError.credentialConflict
                    }
                } else {
                    try CoreSupport.atomicWrite(legacy.data, to: expectedCredential, fileManager: fileManager)
                }
                registry.accounts[index].credentialFile = expectedCredential
                registry.accounts[index].credentialDigest = legacy.digest
                migratedCredential = true
            } else {
                guard account.credentialFile.standardizedFileURL.path
                    == expectedCredential.standardizedFileURL.path else {
                    throw AIManagerError.unsafePath("saved credential is outside the private credential store")
                }
                if account.identity.providerID == .droid {
                    // Recovery may temporarily differ from the committed digest.
                    try droidProvider.requireLogin(droidProvider.files(in: account.credentialFile))
                } else if account.identity.providerID == .grokBuild {
                    try grokProvider.validateManagedCredential(account)
                } else {
                    try provider.validatePrivateCredentialFile(account.credentialFile)
                    let saved = provider.inspect(credentialFile: account.credentialFile)
                    guard saved.support == .supportedChatGPT,
                          let savedIdentity = saved.identity,
                          provider.sameIdentity(account.identity, savedIdentity) else {
                        throw AIManagerError.credentialConflict
                    }
                }
            }
        }
        let migratedDefaults = registry.needsDefaultMigration
        if registry.needsDefaultMigration {
            for providerID in [ProviderID.codex, .grokBuild]
                where registry.defaultAccountID(for: providerID) == nil {
                if let accountID = liveDefaultAccountID(
                    for: providerID, accounts: registry.accounts) {
                    registry.setDefaultAccountID(accountID, for: providerID)
                }
            }
        }
        for (provider, defaultID) in registry.defaultAccountIDs {
            guard registry.accounts.contains(where: {
                $0.id == defaultID && $0.identity.providerID.rawValue == provider
            }) else {
                throw AIManagerError.invalidSource(
                    "A provider default account is missing from the registry.")
            }
        }
        registry.needsDefaultMigration = false
        if migratedCredential || migratedDefaults { try saveRegistry(registry) }
        return registry
    }

    private func liveDefaultAccountID(
        for providerID: ProviderID,
        accounts: [AccountRecord]
    ) -> UUID? {
        switch providerID {
        case .codex:
            let live = provider.inspect(home: paths.defaultHome)
            guard live.support == .supportedChatGPT, let identity = live.identity else { return nil }
            return accounts.first {
                $0.identity.providerID == providerID
                    && provider.sameIdentity($0.identity, identity)
            }?.id
        case .grokBuild:
            let live = grokProvider.inspect(home: paths.grokHome)
            guard live.support == .supportedOAuth, let identity = live.identity else { return nil }
            return accounts.first {
                $0.identity.providerID == providerID
                    && grokProvider.sameIdentity($0.identity, identity)
            }?.id
        default:
            return nil
        }
    }

    func saveRegistry(_ registry: Registry) throws {
        // The registry no longer writes names; move the first rename build's names out before they are dropped.
        // Best effort: names that do not fit are dropped, and never block the registry write.
        if !registry.labels.isEmpty, !CoreSupport.entryExists(labelsURL) {
            try? saveLabels(registry.labels.filter { (try? Self.accountName($0.value)) == $0.value })
        }
        try CoreSupport.atomicWrite(try encoder.encode(registry), to: registryURL, fileManager: fileManager)
    }

    /// The owner's account names by lowercased account id. Its own file, so an older Switch that rewrites
    /// accounts.json cannot drop them.
    private var labelsURL: URL { paths.applicationSupport.appending(path: "account-labels.json") }

    private static let labelsLimit = 1_024 * 1_024

    /// Throws when the file is there but unreadable, so no write ever replaces names it could not read.
    private func loadLabelsLocked(_ registry: Registry) throws -> [String: String] {
        guard CoreSupport.entryExists(labelsURL) else { return registry.labels }
        do {
            let values = try labelsURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= Self.labelsLimit else {
                throw AIManagerError.unsafePath("account names file is not a bounded regular file")
            }
            return try decoder.decode([String: String].self, from: Data(contentsOf: labelsURL))
        } catch {
            eventLog.record(.warn, area: "accounts", event: "names_unreadable", message: EventLog.errorName(error),
                            dedupe: true)
            throw AIManagerError.invalidSource("Switch can’t read its account names file, so no name was changed.")
        }
    }

    private func saveLabels(_ labels: [String: String]) throws {
        let data = try encoder.encode(labels)
        // The reader skips a bigger file, so never write one.
        guard data.count <= Self.labelsLimit else {
            throw AIManagerError.invalidSource("Switch can’t save more account names. Remove some names and try again.")
        }
        try CoreSupport.atomicWrite(data, to: labelsURL, fileManager: fileManager)
    }

    func savedLabel(_ accountID: UUID) throws -> String? {
        // Only for display: an unreadable names file shows the automatic name and never blocks a sign-in.
        try lock.withLock { (try? loadLabelsLocked(try loadRegistryLocked())) ?? [:] }[accountID.uuidString.lowercased()]
    }

    /// Best effort, after the account is already gone: a failure is logged, never thrown.
    func forgetLabel(_ accountID: UUID) {
        do {
            try lock.withLock {
                var labels = try loadLabelsLocked(try loadRegistryLocked())
                guard labels.removeValue(forKey: accountID.uuidString.lowercased()) != nil else { return }
                try saveLabels(labels)
            }
        } catch {
            eventLog.record(.warn, area: "accounts", event: "name_not_cleared", account: accountID,
                            message: EventLog.errorName(error))
        }
    }

    /// An account record with the owner's saved name, for results that skip `status()`.
    func named(_ record: AccountRecord) -> AccountRecord {
        var named = record
        named.identity.label = try? savedLabel(record.id)
        return named
    }

    func recordAccountCheck(
        _ result: VerificationResult,
        accountID: UUID,
        expected: AccountRecord?,
        authoritativeEmail: String? = nil
    ) throws {
        if result.state == .needsSignIn {
            eventLog.record(.warn, area: "auth", event: "sign_in_required", provider: providerLogID(accountID),
                            account: accountID, dedupe: true)
        }
        try lock.withLock {
            var registry = try loadRegistry()
            guard let index = registry.accounts.firstIndex(where: { $0.id == accountID }) else {
                throw AIManagerError.accountNotFound
            }
            if let expected {
                guard registry.accounts[index].identity.login == expected.identity.login,
                      registry.accounts[index].credentialDigest == expected.credentialDigest else {
                    throw AIManagerError.sourceChanged
                }
            }
            let before = registry.accounts[index]
            if let email = authoritativeEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !email.isEmpty {
                registry.accounts[index].identity.email = String(email.prefix(320))
            }
            registry.accounts[index].verification = result
            // A check that only moves `checkedAt` does not rewrite accounts.json, so the app's
            // status stays equal and nothing republishes.
            var unchanged = registry.accounts[index]
            unchanged.verification.checkedAt = before.verification.checkedAt
            guard unchanged != before else { return }
            try saveRegistry(registry)
        }
    }
}
