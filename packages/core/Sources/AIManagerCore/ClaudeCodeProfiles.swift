import Foundation

struct ClaudeCodeAuthStatus: Sendable {
    let loggedIn: Bool
    let email: String?
    /// `subscriptionType` ("max", "pro") and `orgName` from `claude auth status`.
    let subscriptionType: String?
    let organization: String?

    init(loggedIn: Bool, email: String?, subscriptionType: String? = nil, organization: String? = nil) {
        self.loggedIn = loggedIn
        self.email = email
        self.subscriptionType = subscriptionType
        self.organization = organization
    }
}

struct ClaudeCodeProfiles {
    typealias StatusCheck = @Sendable (LaunchSpec) async throws -> ClaudeCodeAuthStatus
    typealias Logout = @Sendable (LaunchSpec) async throws -> Void

    private struct Index: Codable {
        var accounts: [AccountRecord] = []
        var pending: [AccountLoginSession] = []
        var defaultID: UUID?
        var accountOrder: [UUID] = []
    }

    private let paths: ManagerPaths
    private let fileManager: FileManager
    private let loginRunner: AccountLoginRunner
    private let statusCheck: StatusCheck
    private let logout: Logout
    private let lock: OperationLock
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(paths: ManagerPaths, fileManager: FileManager, loginRunner: AccountLoginRunner,
         statusCheck: @escaping StatusCheck = { try await ClaudeCodeProfiles.cliStatus($0) },
         logout: @escaping Logout = { try await ClaudeCodeProfiles.cliLogout($0) }) throws {
        self.paths = paths
        self.fileManager = fileManager
        self.loginRunner = loginRunner
        self.statusCheck = statusCheck
        self.logout = logout
        self.lock = try OperationLock(
            at: paths.applicationSupport.appending(path: "claude-code-profiles/profiles.lock"),
            fileManager: fileManager)
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        _ = repairSharedHistory()
    }

    private var root: URL {
        paths.applicationSupport.appending(path: "claude-code-profiles", directoryHint: .isDirectory)
    }
    private var indexURL: URL { root.appending(path: "profiles.json") }
    private func managedHome(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
            .appending(path: "config", directoryHint: .isDirectory)
    }

    private func home(_ id: UUID) -> URL {
        (try? readIndex().accounts.first(where: { $0.id == id })?.home) ?? managedHome(id)
    }

    /// The plain `~/.claude` login, read in place: Switch never copies, links or signs it out.
    func isLive(_ home: URL) -> Bool { home.standardizedFileURL.path == sharedHome.standardizedFileURL.path }

    /// `.claude.json` holds the signed-in account; plain `claude` keeps it beside `~/.claude`, not inside.
    private func configFile(_ home: URL) -> URL {
        isLive(home) ? paths.userHome.appending(path: ".claude.json") : home.appending(path: ".claude.json")
    }

    static func removedKey(_ email: String) -> String {
        ProviderAccountStore.removedKey(.claudeCode, email.lowercased())
    }

    /// The email plain `claude` is signed in as, from `~/.claude.json` (no token is read).
    func liveEmail() -> String? { signedIn(sharedHome)?.email }

    func knownOrganizations() throws -> Set<String> {
        let homes = try accounts().map(\.home) + [sharedHome]
        return Set(homes.compactMap { signedIn($0)?.organization?.lowercased() })
    }

    private func signedIn(_ home: URL) -> (email: String, organization: String?)? {
        guard CoreSupport.entryExists(home), let data = Self.boundedRead(configFile(home)),
              let account = try? JSON(data: data)["oauthAccount"],
              let email = account["emailAddress"].string, !email.isEmpty else { return nil }
        return (email, account["organizationUuid"].string)
    }

    /// The running sessions that use this account's login. A session belongs to the login of its folder: the
    /// account's own profile, the folder from before a new sign-in, or `~/.claude`. One email can have a saved
    /// account for each organization. A folder Switch does not manage keeps its own history, so its sessions
    /// could not resume and are left alone.
    func sessions(_ found: [RunningCLI], on id: UUID) throws -> [RunningCLI] {
        let saved = try accounts()
        guard let account = saved.first(where: { $0.id == id }) else { throw AIManagerError.accountNotFound }
        func path(_ url: URL) -> String { url.standardizedFileURL.path }
        let own = path(account.home)
        let others = Set(saved.filter { $0.id != id }.map { path($0.home) })
        let organization = signedIn(account.home)?.organization
        return found.filter { cli in
            guard let dir = cli.configDir.map({ URL(fileURLWithPath: $0) }), !others.contains(path(dir)),
                  isLive(dir) || path(dir) == own || path(dir).hasPrefix(path(root) + "/") else { return false }
            guard let login = signedIn(dir), let email = account.identity.email else { return path(dir) == own }
            return login.email.caseInsensitiveCompare(email) == .orderedSame
                && (organization == nil || login.organization == nil || login.organization == organization)
        }
    }

    /// Shows the plain `claude` login (from `~/.claude.json`) when no saved or deleted profile has it.
    /// The token stays in Claude Code's own store; only the email is read here. `removed` is read under
    /// the lock, so a delete that wrote its removal key first can never be undone by a running refresh.
    func adoptLive(removed: () -> Set<String>) throws -> AccountRecord? {
        guard let email = liveEmail() else { return nil }
        func same(_ account: AccountRecord) -> Bool {
            account.identity.email?.caseInsensitiveCompare(email) == .orderedSame
        }
        return try lock.withLock {
            var index = try readIndex()
            let livePosition = index.accounts.firstIndex(where: { isLive($0.home) })
            if let livePosition, same(index.accounts[livePosition]) { return nil }
            if removed().contains(Self.removedKey(email)) || index.accounts.contains(where: same) {
                // Plain `claude` is now a saved or deleted login: the in-place card would run it under the old name.
                guard let livePosition else { return nil }
                let id = index.accounts[livePosition].id
                index.accounts.remove(at: livePosition)
                index.accountOrder.removeAll { $0 == id }
                if index.defaultID == id { index.defaultID = nil }
                try writeIndex(index)
                Self.usageCache.remove(id)
                return nil
            }
            if let position = livePosition {
                // Plain `claude` signed in as someone new: the in-place account follows it.
                index.accounts[position].identity.email = email
                index.accounts[position].identity.userID = email
                try writeIndex(index)
                Self.usageCache.remove(index.accounts[position].id)
                return index.accounts[position]
            }
            let id = UUID()
            let account = AccountRecord(
                id: id,
                identity: .init(providerID: .claudeCode, email: email, userID: email, accountID: id.uuidString,
                                authMode: .oauth),
                credentialFile: sharedHome, home: sharedHome, source: sharedHome, importedAt: Date(),
                verification: .init(state: .verifiedLocally, checkedAt: Date(),
                                    detail: "Claude Code is signed in on this Mac."),
                credentialDigest: "", autoImported: true)
            index.accounts.append(account)
            if index.defaultID == nil {
                index.defaultID = id
                try? writeActive(id, config: sharedHome)
            }
            try writeIndex(index)
            return account
        }
    }

    /// Emails in old index backups (one per Use) that the index no longer has: profiles deleted by a build
    /// that kept no removal key.
    func deletedEmails() -> Set<String> {
        let current = Set(((try? accounts()) ?? []).compactMap { $0.identity.email?.lowercased() })
        let files = (try? fileManager.contentsOfDirectory(at: root.appending(path: "backups"),
                                                         includingPropertiesForKeys: nil)) ?? []
        let saved = files.filter { $0.pathExtension == "json" }.compactMap(Self.boundedRead)
            .compactMap { try? decoder.decode(Index.self, from: $0) }
            .flatMap { $0.accounts.compactMap { $0.identity.email?.lowercased() } }
        return Set(saved).subtracting(current)
    }

    func accounts() throws -> [AccountRecord] { try lock.withLock { try readIndex().accounts } }
    func pending() throws -> [AccountLoginSession] { try lock.withLock { try readIndex().pending } }
    func defaultID() throws -> UUID? { try lock.withLock { try readIndex().defaultID } }
    func accountOrder() throws -> [UUID] { try lock.withLock { try readIndex().accountOrder } }

    func reorder(_ ids: [UUID]) throws {
        try lock.withLock {
            var index = try readIndex()
            guard ids.count == Set(ids).count,
                  Set(index.accounts.map(\.id)).isSubset(of: ids) else {
                throw AIManagerError.sourceChanged
            }
            index.accountOrder = ids
            try writeIndex(index)
        }
    }

    func startLogin(accountID: UUID? = nil) throws -> AccountLoginStart {
        guard let executable = executable() else {
            throw AIManagerError.operationFailed("Claude Code CLI was not found.")
        }
        let session = AccountLoginSession(id: UUID(), providerID: .claudeCode, createdAt: Date(), accountID: accountID)
        let config = managedHome(session.id)
        let spec = launchSpec(executable: executable, home: config, arguments: ["auth", "login", "--claudeai"])
        do {
            try lock.withLock {
                var index = try readIndex()
                let target = index.accounts.first(where: { $0.id == accountID })
                if accountID != nil, target == nil { throw AIManagerError.accountNotFound }
                try CoreSupport.privateDirectory(config, fileManager: fileManager)
                if let target { try seedConfig(config, source: configFile(target.home)) }
                linkSharedHistory(session.id)
                index.pending.append(session)
                try writeIndex(index)
            }
            try loginRunner.launch(session.id, spec)
        } catch {
            try? lock.withLock {
                var index = try readIndex()
                index.pending.removeAll { $0.id == session.id }
                try writeIndex(index)
                try fileManager.removeItem(at: config.deletingLastPathComponent())
            }
            throw error
        }
        return .init(session: session, launchSpec: spec)
    }

    func checkLogin(_ id: UUID) async throws -> AccountLoginCheck {
        let session = try lock.withLock {
            guard let session = try readIndex().pending.first(where: { $0.id == id }) else {
                throw AIManagerError.invalidSource("Claude Code sign-in is no longer active.")
            }
            return session
        }
        guard let executable = executable() else {
            throw AIManagerError.operationFailed("Claude Code CLI was not found.")
        }
        let status = try await statusCheck(launchSpec(executable: executable, home: home(id),
                                                       arguments: ["auth", "status"]))
        guard status.loggedIn, let email = status.email, !email.isEmpty else {
            return .init(session: session, state: .waitingForLogin,
                         message: "Claude Code sign-in has not produced an account identity yet.")
        }
        let account = try lock.withLock {
            var index = try readIndex()
            guard index.pending.contains(where: { $0.id == id }) else {
                throw AIManagerError.sourceChanged
            }
            if let accountID = session.accountID {
                guard let position = index.accounts.firstIndex(where: { $0.id == accountID }) else {
                    throw AIManagerError.accountNotFound
                }
                let target = index.accounts[position]
                guard target.identity.email?.caseInsensitiveCompare(email) == .orderedSame else {
                    _ = loginRunner.cancel(id)
                    index.pending.removeAll { $0.id == id }
                    try writeIndex(index)
                    try fileManager.removeItem(at: home(id).deletingLastPathComponent())
                    throw target.identity.signInMismatch(email)
                }
                // Native credentials belong to this exact config path, including on macOS.
                let config = managedHome(id)
                index.accounts[position].home = config
                index.accounts[position].credentialFile = config
                index.accounts[position].source = config
                index.accounts[position].autoImported = false // now a managed profile, no longer this Mac's login
                index.accounts[position].verification = .init(state: .verifiedLocally, checkedAt: Date(),
                                                              detail: "Claude Code reports this profile is signed in.")
                index.pending.removeAll { $0.id == id }
                if index.defaultID == accountID {
                    try writeActive(accountID, config: config)
                    do {
                        try writeIndex(index)
                    } catch {
                        try writeActive(accountID, config: target.home)
                        throw error
                    }
                } else {
                    try writeIndex(index)
                }
                Self.usageCache.remove(accountID)
                Self.statusCache.store(accountID, status)
                return index.accounts[position]
            }
            let identity = AccountIdentity(providerID: .claudeCode, email: email,
                                           userID: email, accountID: id.uuidString,
                                           authMode: .oauth)
            let account = AccountRecord(id: id, identity: identity, credentialFile: home(id),
                                        home: home(id), source: home(id), importedAt: Date(),
                                        verification: .init(state: .verifiedLocally, checkedAt: Date(),
                                                            detail: "Claude Code reports this profile is signed in."),
                                        credentialDigest: "")
            index.accounts.append(account)
            index.pending.removeAll { $0.id == id }
            if index.defaultID == nil {
                index.defaultID = id
                try? writeActive(id)
            }
            try writeIndex(index)
            return account
        }
        _ = loginRunner.cancel(id)
        return .init(session: session, state: .completed, account: account,
                     message: "Claude Code profile was saved.")
    }

    func cancelLogin(_ id: UUID) async throws {
        guard try pending().contains(where: { $0.id == id }) else {
            throw AIManagerError.invalidSource("Claude Code sign-in is no longer active.")
        }
        _ = loginRunner.cancel(id)
        if let executable = executable() {
            let status = try await statusCheck(launchSpec(executable: executable, home: home(id),
                                                           arguments: ["auth", "status"]))
            if status.loggedIn {
                try await logout(launchSpec(executable: executable, home: home(id),
                                            arguments: ["auth", "logout"]))
            }
        }
        try lock.withLock {
            var index = try readIndex()
            index.pending.removeAll { $0.id == id }
            try writeIndex(index)
            try fileManager.removeItem(at: home(id).deletingLastPathComponent())
        }
    }

    func makeDefault(_ id: UUID) throws -> SwitchResult {
        try lock.withLock {
            var index = try readIndex()
            guard index.accounts.contains(where: { $0.id == id }) else { throw AIManagerError.accountNotFound }
            let previous = index.defaultID
            let backup = root.appending(path: "backups/\(UUID().uuidString).json")
            try CoreSupport.privateDirectory(backup.deletingLastPathComponent(), fileManager: fileManager)
            try CoreSupport.atomicWrite(try encoder.encode(index), to: backup, fileManager: fileManager)
            linkSharedHistory(id)
            try writeActive(id)
            index.defaultID = id
            try writeIndex(index)
            // Without the shell hook plain `claude` never reads `active`; reinstalling also replaces an older hook.
            if !CoreSupport.entryExists(shellOffMarker) { try? installShellIntegration() }
            return .init(accountID: id, backup: backup, previousAccountID: previous)
        }
    }

    func launchSpec(_ id: UUID, arguments: [String], workingDirectory: URL?) throws -> LaunchSpec {
        let index = try lock.withLock { try readIndex() }
        guard index.accounts.contains(where: { $0.id == id }) else { throw AIManagerError.accountNotFound }
        guard index.defaultID == id else {
            throw AIManagerError.operationFailed("Use this Claude Code profile before opening it.")
        }
        guard let executable = executable() else {
            throw AIManagerError.operationFailed("Claude Code CLI was not found.")
        }
        try? lock.withLock { linkSharedHistory(id) }
        var spec = launchSpec(executable: executable, home: home(id), arguments: arguments)
        spec.workingDirectory = workingDirectory
        if let i = arguments.firstIndex(where: { ["--resume", "-r"].contains($0) }),
           arguments.indices.contains(i + 1),
           arguments.prefix(i).allSatisfy({ ["--verbose", "--dangerously-skip-permissions", "-p", "--print"].contains($0) }),
           arguments.dropFirst(i + 2).allSatisfy({ !$0.hasPrefix("-") }),
           ClaudeResume(paths: paths).allows(home: home(id), cwd: workingDirectory?.path ?? fileManager.currentDirectoryPath,
                                              session: arguments[i + 1]) {
            spec.environment[ClaudeResume.dialog] = "1"
        }
        return spec
    }

    func check(_ id: UUID) async -> AccountCheckResult {
        guard let account = try? accounts().first(where: { $0.id == id }) else {
            return .init(verification: .init(state: .needsSignIn, checkedAt: Date(),
                                             detail: "Claude Code profile was not found."))
        }
        guard let executable = executable() else {
            return .init(verification: .init(state: .needsSignIn, checkedAt: Date(),
                                             detail: "Claude Code CLI was not found."))
        }
        let result: VerificationResult
        if isLive(account.home) {
            // Never run `claude` on the real `~/.claude`: it rewrites `~/.claude.json` under the owner's sessions.
            let matches = liveEmail()?.caseInsensitiveCompare(account.identity.email ?? "") == .orderedSame
            result = .init(state: matches ? .verifiedLocally : .needsSignIn, checkedAt: Date(),
                           detail: matches ? "Claude Code is signed in on this Mac."
                               : "Claude Code on this Mac is signed in as someone else.")
        } else {
            do {
                let status = try await statusCheck(launchSpec(executable: executable, home: home(id),
                                                               arguments: ["auth", "status"]))
                let matches = status.loggedIn
                    && status.email?.caseInsensitiveCompare(account.identity.email ?? "") == .orderedSame
                result = .init(state: matches ? .verifiedLocally : .needsSignIn,
                               checkedAt: Date(),
                               detail: matches ? "Claude Code reports this profile is signed in."
                                   : "Sign in to this Claude Code profile again; its saved identity does not match.")
            } catch {
                result = .init(state: .needsSignIn, checkedAt: Date(),
                               detail: "Claude Code could not check this profile.")
            }
        }
        try? lock.withLock {
            var index = try readIndex()
            if let position = index.accounts.firstIndex(where: { $0.id == id }) {
                index.accounts[position].verification = result
                try writeIndex(index)
            }
        }
        return .init(verification: result)
    }

    func delete(_ id: UUID, replacement: UUID?) async throws -> AccountDeletionResult {
        let index = try lock.withLock { try readIndex() }
        guard let account = index.accounts.first(where: { $0.id == id }) else { throw AIManagerError.accountNotFound }
        // The in-place `~/.claude` login belongs to plain `claude`: forget it, never sign out or remove it.
        let live = isLive(account.home)
        // Without a replacement the default is cleared and plain `claude` uses `~/.claude` again.
        if index.defaultID == id, let replacement {
            guard replacement != id, index.accounts.contains(where: { $0.id == replacement }) else {
                throw AIManagerError.invalidReplacementAccount
            }
        }
        if !live {
            guard let executable = executable() else {
                throw AIManagerError.operationFailed("Claude Code CLI was not found.")
            }
            try await logout(launchSpec(executable: executable, home: account.home,
                                        arguments: ["auth", "logout"]))
        }
        return try lock.withLock {
            var current = try readIndex()
            guard current.accounts.first(where: { $0.id == id })?.home == account.home else {
                throw AIManagerError.sourceChanged
            }
            current.accounts.removeAll { $0.id == id }
            current.accountOrder.removeAll { $0 == id }
            if current.defaultID == id {
                current.defaultID = replacement
                try? writeActive(replacement)
            }
            try writeIndex(current)
            if !live { try fileManager.removeItem(at: account.home.deletingLastPathComponent()) }
            return .init(accountID: id, replacementDefaultAccountID: replacement,
                         removedManagedHome: !live, removedCredential: !live)
        }
    }

    /// The in-place `~/.claude` account lives in its own file, so `profiles.json` stays readable by older
    /// builds (they reject any home outside the managed profile folders).
    private struct LiveRecord: Codable {
        var account: AccountRecord
        var isDefault: Bool
    }
    private var liveURL: URL { root.appending(path: "live.json") }

    private func readIndex() throws -> Index {
        var index = try readStoredIndex()
        guard CoreSupport.entryExists(liveURL) else { return index }
        let values = try liveURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? .max) <= 65_536,
              let live = try? decoder.decode(LiveRecord.self, from: Data(contentsOf: liveURL)),
              live.account.identity.providerID == .claudeCode, isLive(live.account.home),
              !index.accounts.contains(where: { $0.id == live.account.id || isLive($0.home) }) else {
            throw AIManagerError.invalidSource("Claude Code live login record is invalid.")
        }
        index.accounts.append(live.account)
        if live.isDefault, index.defaultID == nil { index.defaultID = live.account.id }
        return index
    }

    private func readStoredIndex() throws -> Index {
        guard CoreSupport.entryExists(indexURL) else { return Index() }
        let values = try indexURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= 1_048_576 else {
            throw AIManagerError.unsafePath("Claude Code profile index is not a bounded regular file")
        }
        let index = try decoder.decode(Index.self, from: Data(contentsOf: indexURL))
        let savedHomes = index.accounts.map(\.home)
        let pendingHomes = index.pending.map { managedHome($0.id) }
        guard Set(index.accounts.map(\.id)).count == index.accounts.count,
              Set(index.pending.map(\.id)).count == index.pending.count,
              Set(index.accounts.map(\.id)).isDisjoint(with: index.pending.map(\.id)),
              Set((savedHomes + pendingHomes).map(\.path)).count == savedHomes.count + pendingHomes.count,
              pendingHomes.allSatisfy(validManagedHome),
              index.accountOrder.count == Set(index.accountOrder).count,
              index.accounts.allSatisfy({ account in
                  account.identity.providerID == .claudeCode
                      && validManagedHome(account.home)
                      && account.credentialFile.isFileURL && account.source.isFileURL
                      && account.credentialFile.path == account.home.path
                      && account.source.path == account.home.path
              }),
              index.defaultID == nil || index.accounts.contains(where: { $0.id == index.defaultID }) else {
            throw AIManagerError.invalidSource("Claude Code profile index contains invalid account paths or IDs.")
        }
        return index
    }

    private func validManagedHome(_ config: URL) -> Bool {
        guard config.isFileURL, config.lastPathComponent == "config",
              let id = UUID(uuidString: config.deletingLastPathComponent().lastPathComponent),
              config.path == managedHome(id).path else { return false }
        for component in [config.deletingLastPathComponent(), config] {
            if CoreSupport.entryExists(component),
               (try? component.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != false {
                return false
            }
        }
        return true
    }

    private func writeIndex(_ index: Index) throws {
        try CoreSupport.privateDirectory(root, fileManager: fileManager)
        var stored = index
        let live = stored.accounts.first(where: { isLive($0.home) })
        stored.accounts.removeAll { isLive($0.home) }
        if let live, stored.defaultID == live.id { stored.defaultID = nil }
        try CoreSupport.atomicWrite(try encoder.encode(stored), to: indexURL, fileManager: fileManager)
        if let live {
            let record = LiveRecord(account: live, isDefault: index.defaultID == live.id)
            try CoreSupport.atomicWrite(try encoder.encode(record), to: liveURL, fileManager: fileManager)
        } else if CoreSupport.entryExists(liveURL) {
            try fileManager.removeItem(at: liveURL)
        }
    }

    private func executable() -> URL? {
        var candidates = [paths.claudeExecutable].compactMap { $0 }
        if paths.isolationRoot == nil {
            candidates += executableCandidates(named: "claude", environment: ProcessInfo.processInfo.environment)
            candidates += [
                fileManager.homeDirectoryForCurrentUser.appending(path: ".local/bin/claude"),
                URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
                URL(fileURLWithPath: "/usr/local/bin/claude"),
            ]
        }
        return candidates.map { $0.resolvingSymlinksInPath().standardizedFileURL }.first { candidate in
            let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values?.isRegularFile == true && values?.isSymbolicLink != true
                && fileManager.isExecutableFile(atPath: candidate.path)
        }
    }

    static let strippedEnvironmentKeys = [
        ClaudeResume.dialog,
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_AWS_API_KEY", "ANTHROPIC_BASE_URL",
        "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_USE_ANTHROPIC_AWS",
        "ANTHROPIC_PROFILE", "ANTHROPIC_FEDERATION_RULE_ID", "ANTHROPIC_ORGANIZATION_ID",
        "ANTHROPIC_SERVICE_ACCOUNT_ID", "ANTHROPIC_IDENTITY_TOKEN_FILE", "ANTHROPIC_IDENTITY_TOKEN",
        "ANTHROPIC_WORKSPACE_ID",
        // Links to a parent Claude Code or agent session. When Switch itself was started from one,
        // a child that inherits them waits on that session and never draws its screen.
        "CLAUDECODE", "CLAUDE_PID", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_ENTRYPOINT",
        "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_MESSAGING_SOCKET",
        "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS", "CLAUDE_CODE_EXECPATH",
        "CLAUDE_AGENT_SDK_VERSION", "CLAUDE_EFFORT", "ORCA_AGENT_SESSION_ID",
        "ORCA_AGENT_SESSION_SPAWN_TOKEN", "ORCA_STRUCTURED_SESSION",
    ]

    private func launchSpec(executable: URL, home: URL, arguments: [String]) -> LaunchSpec {
        var environment = ProcessInfo.processInfo.environment
        for key in Self.strippedEnvironmentKeys { environment.removeValue(forKey: key) }
        // Plain `claude` finds its `~/.claude` login only with no override (the Keychain item name depends on it).
        environment["CLAUDE_CONFIG_DIR"] = isLive(home) ? nil : home.path
        if let isolationRoot = paths.isolationRoot { environment["HOME"] = isolationRoot.path }
        return .init(executable: executable, arguments: arguments, environment: environment)
    }

    static func cliStatus(_ spec: LaunchSpec) async throws -> ClaudeCodeAuthStatus {
        let data = try await run(spec, captureOutput: true)
        guard !data.isEmpty else { return .init(loggedIn: false, email: nil) }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return .init(loggedIn: object?["loggedIn"] as? Bool == true,
                     email: object?["email"] as? String,
                     subscriptionType: object?["subscriptionType"] as? String,
                     organization: object?["orgName"] as? String)
    }

    static func cliLogout(_ spec: LaunchSpec) async throws {
        _ = try await run(spec, captureOutput: false)
    }

    private static func run(_ spec: LaunchSpec, captureOutput: Bool) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = spec.executable
                process.arguments = spec.arguments
                process.environment = spec.environment
                let output = Pipe()
                process.standardOutput = captureOutput ? output : FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let deadline = Date().addingTimeInterval(10)
                    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                    if process.isRunning {
                        process.terminate()
                        process.waitUntilExit()
                        throw AIManagerError.operationFailed("Claude Code timed out.")
                    }
                    guard process.terminationStatus == 0 || captureOutput else {
                        throw AIManagerError.operationFailed("Claude Code sign-out failed.")
                    }
                    continuation.resume(returning: captureOutput ? output.fileHandleForReading.readDataToEndOfFile() : Data())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Shared history

extension ClaudeCodeProfiles {
    /// Items every profile shares with the canonical `~/.claude`. Never `.claude.json`,
    /// `.credentials.json`, `policy-limits.json` or `remote-settings.json`: those are per account.
    static let sharedItems = [
        "projects", "history.jsonl", "settings.json", "CLAUDE.md", "keybindings.json", "commands",
        "agents", "skills", "plugins", "output-styles", "agent-memory", "plans", "tasks",
        "file-history", "todos", "ide",
    ]
    private static let sharedFiles: Set<String> = ["history.jsonl", "settings.json", "CLAUDE.md", "keybindings.json"]

    var sharedHome: URL { paths.userHome.appending(path: ".claude", directoryHint: .isDirectory) }

    /// Links one profile's shared items to the canonical home. Returns a line per item that could
    /// not be linked; a failed item is left exactly as it was.
    @discardableResult
    func linkSharedHistory(_ id: UUID) -> [String] {
        var problems: [String] = []
        let config = home(id)
        guard !isLive(config) else { return [] }
        do {
            if !CoreSupport.entryExists(sharedHome) {
                try fileManager.createDirectory(at: sharedHome, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
            }
            try CoreSupport.privateDirectory(config, fileManager: fileManager)
        } catch {
            return ["shared home: \(error.localizedDescription)"]
        }
        let stamp = ISO8601DateFormatter.backupStamp()
        for item in Self.sharedItems {
            do { try link(item, id: id, config: config, stamp: stamp) } catch {
                problems.append("\(item): \(error.localizedDescription)")
            }
        }
        do { try seedConfig(config) } catch { problems.append(".claude.json: \(error.localizedDescription)") }
        return problems
    }

    /// Repairs every saved and pending profile; keyed by profile with only the ones that had problems.
    @discardableResult
    func repairSharedHistory() -> [UUID: [String]] {
        (try? lock.withLock {
            let index = try readIndex()
            var report: [UUID: [String]] = [:]
            for id in index.accounts.map(\.id) + index.pending.map(\.id) {
                let problems = linkSharedHistory(id)
                if !problems.isEmpty { report[id] = problems }
            }
            return report
        }) ?? [:]
    }

    private func link(_ item: String, id: UUID, config: URL, stamp: String) throws {
        let target = sharedHome.appending(path: item)
        let local = config.appending(path: item)
        let isFile = Self.sharedFiles.contains(item)
        if let destination = try? Links.destination(of: local, fileManager: fileManager) {
            if destination == target.path { return }
            try fileManager.removeItem(at: local) // a wrong link holds no data
        } else if CoreSupport.entryExists(local) {
            try migrate(item, id: id, local: local, target: target, isFile: isFile, stamp: stamp)
        }
        if !isFile, !CoreSupport.entryExists(target) {
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        try Links.create(at: local, to: target, fileManager: fileManager)
    }

    /// Backs the real item up, merges it into the shared home without overwriting, then removes it.
    private func migrate(_ item: String, id: UUID, local: URL, target: URL, isFile: Bool,
                         stamp: String) throws {
        let backup = root.appending(path: "backups/\(id.uuidString)/\(stamp)/\(item)")
        try CoreSupport.privateDirectory(backup.deletingLastPathComponent(), fileManager: fileManager)
        try fileManager.copyItem(at: local, to: backup)
        guard CoreSupport.entryExists(target) else {
            try fileManager.moveItem(at: local, to: target)
            return
        }
        if isFile {
            if item == "history.jsonl" { try Self.appendNewLines(from: local, to: target) }
            try fileManager.removeItem(at: local)
            return
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue,
              try local.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw AIManagerError.unsafePath("\(item) is not a folder in both places")
        }
        let short = id.uuidString.prefix(8).lowercased()
        for name in try fileManager.contentsOfDirectory(atPath: local.path) {
            var destination = target.appending(path: name)
            var attempt = 0
            while CoreSupport.entryExists(destination) {
                destination = target.appending(path: "\(name).from-\(short)" + (attempt == 0 ? "" : "-\(attempt)"))
                attempt += 1
            }
            try fileManager.moveItem(at: local.appending(path: name), to: destination)
        }
        try fileManager.removeItem(at: local)
    }

    private static func appendNewLines(from source: URL, to target: URL) throws {
        let existing = try Data(contentsOf: target)
        var seen = Set(String(decoding: existing, as: UTF8.self).split(separator: "\n").map(String.init))
        var fresh: [String] = []
        for line in String(decoding: try Data(contentsOf: source), as: UTF8.self).split(separator: "\n")
        where seen.insert(String(line)).inserted {
            fresh.append(String(line))
        }
        guard !fresh.isEmpty else { return }
        var addition = Data()
        if let last = existing.last, last != 0x0A { addition.append(0x0A) }
        addition.append(Data((fresh.joined(separator: "\n") + "\n").utf8))
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: addition)
    }

    /// Keep profile settings while excluding the prior signed-in account.
    private func seedConfig(_ config: URL, source: URL? = nil) throws {
        let url = config.appending(path: ".claude.json")
        let origin = source ?? paths.userHome.appending(path: ".claude.json")
        guard !CoreSupport.entryExists(url), CoreSupport.entryExists(origin) else { return }
        let values = try origin.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let data = Self.boundedRead(origin),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if source != nil { throw AIManagerError.invalidSource("Claude Code profile settings are not a valid JSON file.") }
            return
        }
        object.removeValue(forKey: "oauthAccount")
        try CoreSupport.atomicWrite(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                                    to: url, fileManager: fileManager)
    }

    // MARK: Quick switch for plain `claude`

    private var activeFile: URL { paths.vaultRoot.appending(path: "claude/active") }
    var shellScript: URL { paths.vaultRoot.appending(path: "claude/claude.sh") }
    var resumeScript: URL { paths.vaultRoot.appending(path: "claude/resume.zsh") }
    /// Written when Settings turns the shell hook off, so Use never puts it back.
    var shellOffMarker: URL { paths.vaultRoot.appending(path: "claude/shell-off") }
    private static let beginMarker = "# >>> switch claude >>>"
    private static let endMarker = "# <<< switch claude <<<"

    /// Names the config dir that plain `claude` should use; empty when there is no default.
    func writeActive(_ id: UUID?, config: URL? = nil) throws {
        let path = (config ?? id.map(home)).map { isLive($0) ? "" : $0.path } ?? ""
        try CoreSupport.atomicWrite(Data(path.utf8), to: activeFile, fileManager: fileManager)
    }

    private var shellRCFiles: [URL] {
        let zshrc = paths.userHome.appending(path: ".zshrc")
        let bashrc = paths.userHome.appending(path: ".bashrc")
        return CoreSupport.entryExists(bashrc) ? [zshrc, bashrc] : [zshrc]
    }

    private func rcText(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    func shellIntegrationInstalled() -> Bool {
        CoreSupport.entryExists(shellScript)
            && shellRCFiles.contains { rcText($0).contains(Self.beginMarker) }
    }

    var fishScript: URL { paths.vaultRoot.appending(path: "claude/claude.fish") }
    private var fishDropIn: URL { paths.userHome.appending(path: ".config/fish/conf.d/switch-claude.fish") }

    /// Sets CLAUDE_CONFIG_DIR as each command starts instead of defining `claude()`, so open shells
    /// follow Use and terminal apps that wrap `claude` themselves (Orca) keep their wrapper.
    func installShellIntegration() throws {
        func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func fishQuoted(_ path: String) -> String {
            "'" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
        }
        // Older apps regenerate claude.sh on Use. Keep the zsh resume hook independent.
        let resume = """
        __switch_resume_clear() {
          if [ -n "${__switch_resume_set:-}" ]; then
            unset CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG __switch_resume_set
          fi
        }
        __switch_resume() {
          __switch_resume_clear
          local pattern='^claude +(--resume|-r) +([a-fA-F0-9-]{36}) *$'
          if [[ -z ${CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG+x} && "${1:-}" =~ $pattern ]] &&
              \(quoted(paths.userHome.appending(path: ".local/bin/ai-manager").path)) _claude-resume "$match[2]" 2>/dev/null; then
            export CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1
            __switch_resume_set=1
          fi
        }
        preexec_functions+=(__switch_resume)
        precmd_functions+=(__switch_resume_clear)

        """
        let script = """
        __switch_claude() {
          __switch_claude_dir="$(cat \(quoted(activeFile.path)) 2>/dev/null)"
          if [ -n "$__switch_claude_dir" ] && [ -d "$__switch_claude_dir" ]; then
            export CLAUDE_CONFIG_DIR="$__switch_claude_dir"; __switch_claude_set=1
          elif [ -n "${__switch_claude_set:-}" ]; then
            unset CLAUDE_CONFIG_DIR __switch_claude_set
          fi
          unset __switch_claude_dir
        }
        if [ -n "${ZSH_VERSION:-}" ]; then
          eval 'preexec_functions+=(__switch_claude)'
        elif [ -n "${BASH_VERSION:-}" ]; then
          if [ -z "$(trap -p DEBUG)" ]; then trap 'case "$BASH_COMMAND" in *claude*) __switch_claude ;; esac' DEBUG
          else PROMPT_COMMAND="__switch_claude${PROMPT_COMMAND:+;$PROMPT_COMMAND}"; fi
        fi
        __switch_claude

        """
        let fish = """
        function __switch_claude --on-event fish_preexec
            set -l dir (cat \(fishQuoted(activeFile.path)) 2>/dev/null)
            if test -n "$dir"; and test -d "$dir"
                set -gx CLAUDE_CONFIG_DIR $dir; set -g __switch_claude_set 1
            else if set -q __switch_claude_set
                set -e CLAUDE_CONFIG_DIR; set -e __switch_claude_set
            end
        end
        __switch_claude

        """
        try CoreSupport.atomicWrite(Data(script.utf8), to: shellScript, fileManager: fileManager)
        try CoreSupport.atomicWrite(Data(resume.utf8), to: resumeScript, fileManager: fileManager)
        try CoreSupport.atomicWrite(Data(fish.utf8), to: fishScript, fileManager: fileManager)
        if CoreSupport.entryExists(fishDropIn.deletingLastPathComponent().deletingLastPathComponent()) {
            try fileManager.createDirectory(at: fishDropIn.deletingLastPathComponent(), withIntermediateDirectories: true)
            let line = "test -r \(fishQuoted(fishScript.path)); and source \(fishQuoted(fishScript.path))\n"
            try CoreSupport.atomicWrite(Data(line.utf8), to: fishDropIn, fileManager: fileManager)
        }
        if CoreSupport.entryExists(shellOffMarker) { try fileManager.removeItem(at: shellOffMarker) }
        for rc in shellRCFiles {
            let existing = rcText(rc)
            let extra = rc.lastPathComponent == ".zshrc"
                ? "[ -r \(quoted(resumeScript.path)) ] && . \(quoted(resumeScript.path))\n" : ""
            if existing.contains(Self.beginMarker) {
                if !extra.isEmpty, !existing.contains(extra),
                   let end = existing.range(of: Self.endMarker) {
                    var upgraded = existing
                    upgraded.insert(contentsOf: extra, at: end.lowerBound)
                    try Data(upgraded.utf8).write(to: rc)
                }
                continue
            }
            let block = "\(Self.beginMarker)\n[ -r \(quoted(shellScript.path)) ] && . \(quoted(shellScript.path))\n\(extra)\(Self.endMarker)\n"
            let backup = URL(fileURLWithPath: rc.path + ".switch-backup")
            if CoreSupport.entryExists(rc), !CoreSupport.entryExists(backup) {
                try fileManager.copyItem(at: rc, to: backup)
            }
            let addition = Data(((existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n") + block).utf8)
            if CoreSupport.entryExists(rc) {
                let handle = try FileHandle(forWritingTo: rc)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: addition)
            } else {
                try addition.write(to: rc)
            }
        }
    }

    func removeShellIntegration() throws {
        for rc in shellRCFiles {
            var lines = rcText(rc).components(separatedBy: "\n")
            guard let begin = lines.firstIndex(of: Self.beginMarker),
                  let end = lines[begin...].firstIndex(of: Self.endMarker) else { continue }
            lines.removeSubrange(begin...end)
            try Data(lines.joined(separator: "\n").utf8).write(to: rc)
        }
        for file in [shellScript, resumeScript, fishScript, fishDropIn] where CoreSupport.entryExists(file) {
            try fileManager.removeItem(at: file)
        }
        try CoreSupport.atomicWrite(Data(), to: shellOffMarker, fileManager: fileManager)
    }
}

private extension ISO8601DateFormatter {
    static func backupStamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
    }
}

// MARK: - Usage

public enum ClaudeUsageRefresh: Sendable {
    case automatic(cached: ProviderUsage? = nil, surfacesVisible: @MainActor @Sendable () -> Bool = { true })
    case manual
}

private actor ClaudeUsageProbeQueue {
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var failures: [URL: (error: Error, retryAt: Date, delay: TimeInterval)] = [:]

    func run(
        config: URL, refresh: ClaudeUsageRefresh, lockURL: URL, fileManager: FileManager,
        latestUsage: () -> ProviderUsage?, operation: () async throws -> ProviderUsage
    ) async throws -> ProviderUsage {
        if let cached = try await deferredUsage(config, refresh: refresh, latestUsage: latestUsage) { return cached }
        if running {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            running = true
        }
        defer {
            if waiters.isEmpty { running = false } else { waiters.removeFirst().resume() }
        }

        // The app and its command-line client can both use the same profiles.
        try Task.checkCancellation()
        let lock = try OperationLock(at: lockURL, fileManager: fileManager)
        defer { withExtendedLifetime(lock) {} }
        let deadline = ContinuousClock.now + .seconds(60)
        while !lock.hold() {
            guard ContinuousClock.now < deadline else {
                throw ProviderError.unavailable("Another Switch process is checking Claude Code usage.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        if let cached = try await deferredUsage(config, refresh: refresh, latestUsage: latestUsage) { return cached }

        do {
            let usage = try await operation()
            failures.removeValue(forKey: config)
            return usage
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let delay = failures[config].map { min($0.delay * 2, 3_600) } ?? 300
            failures[config] = (error, Date().addingTimeInterval(delay), delay)
            throw error
        }
    }

    private func deferredUsage(
        _ config: URL, refresh: ClaudeUsageRefresh, latestUsage: () -> ProviderUsage?
    ) async throws -> ProviderUsage? {
        guard case let .automatic(saved, surfacesVisible) = refresh else { return nil }
        let now = Date()
        let cached = [saved, latestUsage()].compactMap { $0 }.max { $0.fetchedAt < $1.fetchedAt }
        if let cached {
            let age = now.timeIntervalSince(cached.fetchedAt)
            if age < ClaudeCodeProfiles.usageInterval { return cached }
            if age < 30 * 60, await !surfacesVisible() { return cached }
        }
        if let failure = failures[config], now < failure.retryAt { throw failure.error }
        return nil
    }
}

private final class ClaudeUsageCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UUID: (at: Date, result: Result<ProviderUsage, Error>)] = [:]

    func value(_ id: UUID, within interval: TimeInterval) -> Result<ProviderUsage, Error>? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[id], Date().timeIntervalSince(entry.at) < interval else { return nil }
        return entry.result
    }

    func latestUsage(_ id: UUID) -> ProviderUsage? {
        lock.lock(); defer { lock.unlock() }
        return try? entries[id]?.result.get()
    }

    func store(_ id: UUID, _ result: Result<ProviderUsage, Error>) {
        lock.lock(); defer { lock.unlock() }
        entries[id] = (Date(), result)
    }

    func remove(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        entries.removeValue(forKey: id)
    }
}

/// The plan and identity change rarely, so `claude auth status` runs at most once an hour per profile.
private final class ClaudeStatusCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UUID: (at: Date, status: ClaudeCodeAuthStatus)] = [:]

    func value(_ id: UUID) -> ClaudeCodeAuthStatus? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[id], Date().timeIntervalSince(entry.at) < 3600 else { return nil }
        return entry.status
    }

    func store(_ id: UUID, _ status: ClaudeCodeAuthStatus) {
        lock.lock(); defer { lock.unlock() }
        entries[id] = (Date(), status)
    }
}

extension ClaudeCodeProfiles {
    private static let statusCache = ClaudeStatusCache()

    /// One check of a profile at most this often; the usage endpoint rate limits hard and the
    /// terminal probe takes seconds.
    static let usageInterval: TimeInterval = 10 * 60
    private static let usageCache = ClaudeUsageCache()
    private static let usageProbeQueue = ClaudeUsageProbeQueue()

    /// Usage of one profile without ever refreshing its token: Claude Code owns the refresh token.
    func usage(
        accountID id: UUID, refresh: ClaudeUsageRefresh = .automatic(),
        fetchOAuth: (JSON, URL?) async throws -> ProviderUsage = ClaudeUsage.fetch
    ) async throws -> ProviderUsage {
        guard let account = try accounts().first(where: { $0.id == id }) else { throw AIManagerError.accountNotFound }
        let config = account.home
        if let data = Self.boundedRead(config.appending(path: ".credentials.json")),
           let credentials = try? JSON(data: data), ClaudeUsage.liveToken(credentials) != nil {
            if let cached = Self.usageCache.value(id, within: Self.usageInterval) { return try cached.get() }
            do {
                let cli = executable()
                let fetched = try await fetchOAuth(credentials, cli)
                let usage = await usageWithProfileDetails(fetched, accountID: id, config: config, cli: cli)
                Self.usageCache.store(id, .success(usage))
                return usage
            } catch {
                try Task.checkCancellation()
                Self.usageCache.store(id, .failure(error))
                throw error
            }
        }
        // The terminal probe starts `claude`, which rewrites `~/.claude.json` (MCP servers, trusted folders)
        // while the owner's own sessions use it. The in-place login gets usage from its login file only.
        guard !isLive(config) else {
            throw AIManagerError.operationFailed(
                "Usage for this login needs Claude Code's login file. Use Sign in again to let Switch check it.")
        }
        return try await Self.usageProbeQueue.run(
            config: config, refresh: refresh, lockURL: root.appending(path: "usage-probe.lock"), fileManager: fileManager,
            latestUsage: { Self.usageCache.latestUsage(id) }
        ) {
            guard try accounts().contains(where: { $0.id == id && $0.home == config }) else {
                throw AIManagerError.sourceChanged
            }
            guard let cli = executable() else { throw AIManagerError.operationFailed("Claude Code CLI was not found.") }
            _ = try? lock.withLock { linkSharedHistory(id) }
            let fetched = try await ClaudeUsageProbe.run(
                configDir: config, executable: cli,
                environment: launchSpec(executable: cli, home: config, arguments: []).environment,
                workingDirectory: paths.isolationRoot?.appending(path: "switch-claude-probe"))
            let usage = await usageWithProfileDetails(fetched, accountID: id, config: config, cli: cli)
            Self.usageCache.store(id, .success(usage))
            return usage
        }
    }

    private func usageWithProfileDetails(
        _ fetched: ProviderUsage, accountID id: UUID, config: URL, cli: URL?
    ) async -> ProviderUsage {
        var usage = fetched
        var status = Self.statusCache.value(id)
        if status == nil, !isLive(config), let cli, let fresh = try? await statusCheck(launchSpec(executable: cli, home: config, arguments: ["auth", "status"])),
           fresh.loggedIn {
            Self.statusCache.store(id, fresh)
            status = fresh
        }
        var tier: String?
        if let data = Self.boundedRead(configFile(config)),
           let identity = try? JSON(data: data) {
            let account = identity["oauthAccount"]
            usage.email = usage.email ?? account["emailAddress"].string
            usage.organization = usage.organization ?? account["organizationName"].string
            tier = account["userRateLimitTier"].string ?? account["organizationRateLimitTier"].string
        }
        usage.email = usage.email ?? status?.email
        usage.organization = usage.organization ?? status?.organization
        // "max" from the CLI plus the multiplier from the tier text: "Max 5x".
        let type = status?.subscriptionType ?? usage.plan?.split(separator: " ").first.map(String.init)?.lowercased()
        if let plan = ClaudeUsage.planName(type: type, tier: tier), usage.plan?.contains(" ") != true {
            usage.plan = plan
        }
        return usage
    }

    private static func boundedRead(_ url: URL) -> Data? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32_000_000 else { return nil }
        return try? Data(contentsOf: url)
    }
}
