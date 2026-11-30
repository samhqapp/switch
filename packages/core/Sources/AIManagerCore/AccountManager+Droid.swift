import Foundation

import Darwin

extension AccountManager {
    private struct DroidBindingState: Codable {
        var completedLoginDigest: String?
        var pendingAccountID: UUID?
        var pendingLoginDigest: String?
        var retryAt: Date?
        var retryDelay: Int?
    }

    /// Droid hides its identity: import when no Droid account is saved, or when the doctor mask
    /// differs from every saved one. Equal or unknown masks skip, because they prove nothing.
    func importLiveDroidLogin(removed: Set<String>) throws -> AccountRecord? {
        let files = try droidProvider.files(in: paths.droidHome)
        guard (try? droidProvider.requireLogin(files)) != nil else { return nil }
        let live = Self.loginDigest(files)
        guard live != droidProbe else { return nil }
        guard !removed.contains(Self.droidKey(live)) else { droidProbe = live; return nil }
        var registry = try loadRegistry()
        let saved = registry.accounts.filter { $0.identity.providerID == .droid }
        let matches = saved.filter { (try? droidProvider.files(in: $0.credentialFile)).map(Self.loginDigest) == live }
        if !matches.isEmpty {
            let previous = registry.defaultAccountID(for: .droid)
            if matches.count == 1, let account = matches.first, previous != account.id {
                registry.setDefaultAccountID(account.id, for: .droid)
                try saveRegistry(registry)
                try markDroidBindingPending(for: account.id, login: live)
                recordDroidMissionSwitch(from: previous, to: account.id)
            }
            droidProbe = live
            return nil
        }
        let hint = droidIdentityHint(home: paths.droidHome)
        if let hint, removed.contains(Self.droidKey(hint)) { droidProbe = live; return nil }
        if !saved.isEmpty, hint == nil || droidMaskTwin(of: files, hint: hint, in: saved) != nil {
            droidProbe = live
            return nil
        }
        let record = try importDroidAccount(name: "Droid \(saved.count + 1)", automatic: true)
        droidProbe = live
        return record
    }

    /// The saved Droid account that may be this login: the same doctor mask, and no token subject
    /// that proves a different person. The mask keeps only the first letter and the domain.
    private func droidMaskTwin(of files: [String: Data], hint: String?, in accounts: [AccountRecord]) -> AccountRecord? {
        guard let hint else { return nil }
        let twins = accounts.filter { $0.identity.providerID == .droid && $0.identity.email?.lowercased() == hint }
        guard !twins.isEmpty else { return nil }
        guard let subject = droidLoginReader.subject(files: files) else { return twins.first }
        return twins.first { account in
            let saved = (try? droidProvider.files(in: account.credentialFile)).flatMap(droidLoginReader.subject)
            return saved == nil || saved == subject
        }
    }

    static func loginDigest(_ files: [String: Data]) -> String {
        CoreSupport.digest(Data(files.sorted { $0.key < $1.key }.flatMap { Array($0.key.utf8) + [0] + Array($0.value) + [0] }))
    }

    static func droidKey(_ identity: String) -> String {
        ProviderAccountStore.removedKey(.droid, identity.lowercased())
    }

    // MARK: Droid opaque file logins

    public func importDroidAccount(name: String, apiKey: String? = nil, allowDuplicate: Bool = false, automatic: Bool = false) throws -> AccountRecord {
        let account = try lock.withLock {
            try ensureNoRecovery()
            // Import takes the same writer lock but never changes live authentication.
            try droidProvider.requireLogin(droidProvider.files(in: paths.droidHome))
            let hint = droidIdentityHint(home: paths.droidHome)
            return try droidProvider.withWriteLock(home: paths.droidHome) {
                let account = try saveDroidAccount(from: paths.droidHome, hint: hint, name: name, targetID: nil, adoptLive: true, allowDuplicate: allowDuplicate, automatic: automatic)
                if let apiKey, !apiKey.isEmpty { try saveDroidUsageKey(apiKey, accountID: account.id) }
                return account
            }
        }
        if !automatic { _ = try? lock.withLock { try refreshDroidBinding() } }
        return named(account)
    }

    public func setDroidUsageAPIKey(accountID: UUID, apiKey: String) throws {
        try lock.withLock {
            try ensureNoRecovery()
            guard try loadRegistry().accounts.contains(where: { $0.id == accountID && $0.identity.providerID == .droid }) else {
                throw AIManagerError.accountNotFound
            }
            try saveDroidUsageKey(apiKey, accountID: accountID)
        }
    }

    /// Whether a usage key is saved for the account. Never returns the key.
    public nonisolated func hasDroidUsageAPIKey(accountID: UUID) -> Bool {
        CoreSupport.entryExists(droidUsageKey(accountID))
    }

    nonisolated func droidUsageKey(_ id: UUID) -> URL {
        paths.applicationSupport.appending(path: "droid-usage/\(id.uuidString).json")
    }

    private func saveDroidUsageKey(_ key: String, accountID: UUID) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            if CoreSupport.entryExists(droidUsageKey(accountID)) { try fileManager.removeItem(at: droidUsageKey(accountID)) }
        } else {
            try CoreSupport.atomicWrite(try encoder.encode(ProviderCredential(fields: ["apiKey": value])),
                                        to: droidUsageKey(accountID), fileManager: fileManager)
        }
    }

    func validateDroidCredential(_ account: AccountRecord) throws {
        try validateDeleteTargets(account)
        try droidProvider.requireLogin(droidProvider.files(in: account.credentialFile))
        let names = try fileManager.contentsOfDirectory(atPath: account.credentialFile.path)
        guard Set(names).isSubset(of: Set(DroidProviderAdapter.authNames)),
              try treeDigest(account.credentialFile) == account.credentialDigest else {
            throw AIManagerError.credentialConflict
        }
    }

    func guardDroidProcesses(allowRunning: Bool) throws {
        let running = try droidProcessLister().filter {
            $0.home == nil || CoreSupport.sameLocation($0.home!, paths.droidHome)
        }
        if !running.isEmpty, !allowRunning { throw DroidAccountError.running(running) }
    }

    func touchesDroidLive(_ operation: RecoveryOperation) -> Bool {
        operation.kind == "switch-droid" || (operation.kind == "import-droid" && (operation.touchedItems ?? []).contains {
            DroidProviderAdapter.authNames.contains($0.destination.lastPathComponent)
                && CoreSupport.sameLocation($0.destination.deletingLastPathComponent(), paths.droidHome)
        })
    }

    func resolveDroidExecutable() -> URL? {
        if let explicit = paths.droidExecutable { return validatedExecutable(explicit) }
        guard paths.isolationRoot == nil else { return nil }
        let candidates = executableCandidates(named: "droid", environment: ProcessInfo.processInfo.environment)
            + [paths.userHome.appending(path: ".local/bin/droid"), URL(fileURLWithPath: "/Applications/Factory.app/Contents/Resources/bin/droid")]
        return candidates.compactMap(validatedExecutable).first
    }

    func startDroidLogin(accountID: UUID?) throws -> AccountLoginStart {
        guard try !loadLoginSessions().contains(where: { $0.providerID == .droid }) else {
            throw DroidAccountError.loginInProgress
        }
        let live = try droidProvider.files(in: paths.droidHome)
        try droidProvider.requireLogin(live)
        guard let executable = resolveDroidExecutable() else { throw AIManagerError.cliNotFound }
        let session = AccountLoginSession(id: UUID(), providerID: .droid, createdAt: Date(), accountID: accountID)
        try CoreSupport.privateDirectory(loginHome(session.id), fileManager: fileManager)
        try saveLoginSession(session)
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "FACTORY_API_KEY")
        environment["FACTORY_HOME_OVERRIDE"] = loginHome(session.id).path
        environment["FACTORY_DISABLE_KEYRING"] = live["auth.v2.loginkeychain"] == nil ? "1" : "0"
        if let root = paths.isolationRoot { environment["HOME"] = root.path }
        // The help exposes only an initial prompt, not a login command. Do not submit /login as an AI request.
        let spec = LaunchSpec(executable: executable, arguments: [], environment: environment,
                              workingDirectory: loginHome(session.id))
        var start = AccountLoginStart(session: session, launchSpec: spec)
        start.opensInTerminal = true
        return start
    }

    func checkDroidLogin(_ session: AccountLoginSession, name: String, allowRunning: Bool, allowDuplicate: Bool) throws -> AccountLoginCheck {
        let home = loginHome(session.id).appending(path: ".factory")
        guard ["auth.v2.loginkeychain", "auth.v2.file"].contains(where: { CoreSupport.entryExists(home.appending(path: $0)) }) else {
            return .init(session: session, state: .waitingForLogin,
                         message: "In Terminal, type /login and finish signing in. Then exit Droid to save the account.")
        }
        let account: AccountRecord
        do { account = try lock.withLock {
            try ensureNoRecovery()
            let registry = try loadRegistry()
            let target = registry.accounts.first { $0.id == session.accountID && $0.identity.providerID == .droid }
            if session.accountID != nil, target == nil { throw AIManagerError.accountNotFound }
            let refreshLive = target != nil && registry.defaultAccountID(for: .droid) == target?.id
            if refreshLive { try guardDroidProcesses(allowRunning: allowRunning) }
            let hint = droidIdentityHint(home: home)
            return try droidProvider.withWriteLock(home: home) {
                if refreshLive {
                    return try droidProvider.withWriteLock(home: paths.droidHome) {
                        try saveDroidAccount(from: home, hint: hint, name: target?.identity.accountID ?? name,
                                             targetID: target?.id, adoptLive: false, refreshLive: true, allowDuplicate: allowDuplicate)
                    }
                }
                return try saveDroidAccount(from: home, hint: hint, name: target?.identity.accountID ?? name,
                                            targetID: target?.id, adoptLive: false, allowDuplicate: allowDuplicate)
            }
        } } catch let error as AIManagerError {
            if case .signInIdentityMismatch = error {
                try fileManager.removeItem(at: loginRoot(session.id))
            }
            throw error
        } catch DroidAccountError.writeLockBusy {
            return .init(session: session, state: .waitingForLogin,
                         message: "Droid is still saving the login. Switch will check it again.")
        }
        // Terminal owns the process. Retire metadata without killing it or deleting an open home.
        try retireLoginSession(session.id)
        if try loadRegistry().defaultAccountID(for: .droid) == account.id {
            _ = try? lock.withLock { try refreshDroidBinding() }
        }
        return .init(session: session, state: .completed, account: account,
                     message: "Droid account saved. Choose Switch to use this login for new requests. \(account.verification.detail)")
    }

    /// Runs `droid doctor --auth --json` on the login's own home, never a copy. Doctor may refresh an expired token, and a
    /// copy would spend a rotating refresh token that the live login still holds, which could sign Factory.app out.
    /// Order: doctor first, then the write lock, then read the files. Droid takes `auth.v2.write.lock` itself to save a
    /// refresh, so Switch must not hold it while doctor runs. The files read after the lock hold whatever doctor left.
    private func droidIdentityHint(home: URL) -> String? {
        let live = CoreSupport.sameLocation(home, paths.droidHome)
        let bundled = live ? paths.droidBundledExecutable.flatMap(validatedExecutable) : nil
        guard let executable = bundled ?? resolveDroidExecutable() else { return nil }
        return droidProvider.doctor(executable: executable, factoryHome: home,
                                    scratch: paths.applicationSupport.appending(path: "staging"),
                                    keyring: CoreSupport.entryExists(home.appending(path: "auth.v2.loginkeychain")),
                                    home: paths.isolationRoot)
    }

    private func saveDroidAccount(from source: URL, hint: String?, name: String, targetID: UUID?, adoptLive: Bool, refreshLive: Bool = false, allowDuplicate: Bool = false, automatic: Bool = false) throws -> AccountRecord {
        // Only a new name is checked; a saved Droid name from an older build may break today's limits, and
        // signing in again must still work.
        let label = targetID == nil ? try Self.accountName(name) : name
        let files = try droidProvider.files(in: source)
        try droidProvider.requireLogin(files)
        var registry = try loadRegistry()
        let detail = hint.map { "Droid doctor reported \($0). Equal masks can belong to different people." }
            ?? "Droid doctor could not confirm a masked email. Saved using the account name only."
        let previous = registry.accounts.first { $0.id == targetID }
        if let hint, let savedHint = previous?.identity.email, hint != savedHint.lowercased() {
            throw AIManagerError.signInIdentityMismatch(signedIn: hint, target: savedHint)
        }
        if targetID == nil, !allowDuplicate, let hint,
           let existing = droidMaskTwin(of: files, hint: hint, in: registry.accounts) {
            throw DroidAccountError.duplicateIdentity(name: try savedLabel(existing.id) ?? existing.identity.accountID ?? "Droid", hint: hint)
        }
        let id = targetID ?? UUID(), operationID = UUID()
        let staged = paths.applicationSupport.appending(path: "staging/\(operationID.uuidString)/droid-auth")
        try CoreSupport.privateDirectory(staged, fileManager: fileManager)
        for (name, bytes) in files { try CoreSupport.atomicWrite(bytes, to: staged.appending(path: name), fileManager: fileManager) }
        let digest = try treeDigest(staged)
        if targetID == nil, let index = registry.accounts.firstIndex(where: { $0.identity.providerID == .droid && $0.credentialDigest == digest }) {
            var existing = registry.accounts[index]
            existing.identity.email = hint ?? existing.identity.email
            existing.verification.detail = detail
            registry.accounts[index] = existing
            try fileManager.removeItem(at: staged.deletingLastPathComponent())
            let changesDefault = adoptLive && registry.defaultAccountID(for: .droid) != existing.id
            if changesDefault { registry.setDefaultAccountID(existing.id, for: .droid) }
            try saveRegistry(registry)
            if changesDefault { try markDroidBindingPending(for: existing.id, login: Self.loginDigest(files)) }
            return existing
        }
        let saved = credentialFile(for: id, providerID: .droid)
        let home = accountsRoot.appending(path: "\(id.uuidString)/home")
        var operation = RecoveryOperation(id: operationID, kind: "import-droid", phase: .prepared,
            source: staged, destination: saved, backup: paths.applicationSupport.appending(path: "backups/\(operationID.uuidString)"),
            expectedDigest: digest, previousDigest: CoreSupport.entryExists(saved) ? try treeDigest(saved) : nil,
            registryAccountID: id, previousDefaultAccountID: registry.defaultAccountID(for: .droid),
            registryCredentialDigest: digest, previousAccount: previous, setsDefaultAccount: adoptLive)
        try saveOperation(operation)
        if adoptLive || refreshLive {
            try stageDroidBinding(for: id, login: Self.loginDigest(files), operation: &operation)
        }
        try replaceRecoverably(source: staged, destination: saved, operation: &operation, backupName: "account-home")
        try faultInjector(.afterCredentialPublication)
        if refreshLive { try publishDroidFiles(from: staged, files: files, operation: &operation) }
        try CoreSupport.privateDirectory(home, fileManager: fileManager)
        let account = AccountRecord(id: id, identity: .init(providerID: .droid, email: hint ?? previous?.identity.email, accountID: label, authMode: .oauth),
            credentialFile: saved, home: home, source: source, importedAt: previous?.importedAt ?? Date(),
            verification: .init(state: .imported, detail: detail), credentialDigest: digest,
            autoImported: previous?.autoImported ?? automatic)
        if let index = registry.accounts.firstIndex(where: { $0.id == id }) { registry.accounts[index] = account }
        else { registry.accounts.append(account) }
        if adoptLive { registry.setDefaultAccountID(id, for: .droid) }
        try saveRegistry(registry)
        try faultInjector(.afterRegistryCommit)
        operation.phase = .registryCommitted
        try saveOperation(operation)
        try finishOperation(&operation)
        try fileManager.removeItem(at: staged.deletingLastPathComponent())
        return account
    }

    func switchDroidAccount(to accountID: UUID, allowRunning: Bool) throws -> SwitchResult {
        try guardDroidProcesses(allowRunning: allowRunning)
        _ = try readDroidBindingState()
        var result = try droidProvider.withWriteLock(home: paths.droidHome) {
            try performDroidSwitch(to: accountID)
        }
        do {
            result.droidSessionBinding = try refreshDroidBinding()
            if droidBindingJournalExists {
                var report = result.droidSessionBinding ?? .init(warnings: ["An interrupted conversation update is pending."])
                report.pending = true
                result.droidSessionBinding = report
            } else if result.droidSessionBinding == nil, try readDroidBindingState().pendingAccountID == accountID {
                result.droidSessionBinding = .init(pending: true, warnings: ["The next conversation update is scheduled."])
            }
        } catch {
            result.droidSessionBinding = .init(failedCount: 1, pending: true,
                warnings: ["Conversation updates remain pending. \(error.localizedDescription)"])
        }
        return result
    }

    /// Retries deferred conversation work without starting discovery or reading the Keychain.
    public func refreshDroidConversationBinding() async throws -> DroidSessionBindingReport? {
        try await lock.withAsyncLock { try refreshDroidBinding() }
    }

    /// The usage timer checks this small private file before taking the operation lock or inspecting a login.
    public func droidConversationBindingIsDue() throws -> Bool {
        try droidBindingIsDue(readDroidBindingState(), at: Date())
    }

    private var droidBindingDirectory: URL { paths.applicationSupport.appending(path: "droid-session-binding") }
    private var droidBindingJournalExists: Bool { CoreSupport.entryExists(droidBindingDirectory.appending(path: "pending.json")) }

    private func droidBindingIsDue(_ state: DroidBindingState, at now: Date) -> Bool {
        if let retryAt = state.retryAt, retryAt > now { return false }
        if state.pendingAccountID != nil { return true }
        // Older versions wrote {} even with no work. Only an actual journal needs crash recovery.
        return droidBindingJournalExists
    }

    private var droidBindingStateURL: URL {
        paths.applicationSupport.appending(path: "droid-session-binding-state.json")
    }

    private func readDroidBindingState() throws -> DroidBindingState {
        let url = droidBindingStateURL
        guard CoreSupport.entryExists(url) else { return .init(completedLoginDigest: nil) }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw AIManagerError.unsafePath("Droid conversation state is not a safe regular file.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= 1024 else {
            close(descriptor)
            throw AIManagerError.unsafePath("Droid conversation state is not a safe private file.")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 1025) ?? Data()
        guard data.count <= 1024 else { throw AIManagerError.sourceChanged }
        let state = try decoder.decode(DroidBindingState.self, from: data)
        for digest in [state.completedLoginDigest, state.pendingLoginDigest].compactMap({ $0 }) {
            guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw AIManagerError.invalidSource("Droid conversation state has an invalid login fingerprint.")
            }
        }
        guard (state.pendingAccountID == nil) == (state.pendingLoginDigest == nil),
              (state.retryDelay == nil) == (state.retryAt == nil),
              state.retryDelay.map({ state.completedLoginDigest == nil && (300...21600).contains($0) }) ?? true else {
            throw AIManagerError.invalidSource("Droid conversation state has an invalid pending update.")
        }
        return state
    }

    private func saveDroidBindingState(_ state: DroidBindingState) throws {
        _ = try readDroidBindingState()
        try CoreSupport.atomicWrite(encoder.encode(state), to: droidBindingStateURL, fileManager: fileManager)
    }

    private func markDroidBindingPending(for accountID: UUID, login: String) throws {
        try saveDroidBindingState(.init(pendingAccountID: accountID, pendingLoginDigest: login))
        droidProbe = nil
    }

    private func stageDroidBinding(for accountID: UUID, login: String, operation: inout RecoveryOperation) throws {
        _ = try readDroidBindingState()
        let source = paths.applicationSupport.appending(path: "staging/\(operation.id.uuidString)/droid-binding.json")
        let state = DroidBindingState(pendingAccountID: accountID, pendingLoginDigest: login)
        try CoreSupport.atomicWrite(encoder.encode(state), to: source, fileManager: fileManager)
        try replaceRecoverably(source: source, destination: droidBindingStateURL, operation: &operation, backupName: "droid-binding.json")
        droidProbe = nil
    }

    func isDroidBindingRecoveryTarget(_ url: URL) throws -> Bool {
        guard url.path == droidBindingStateURL.path else { return false }
        _ = try readDroidBindingState()
        return true
    }

    func refreshDroidBinding() throws -> DroidSessionBindingReport? {
        var state = try readDroidBindingState()
        let now = Date()
        guard droidBindingIsDue(state, at: now) else { return nil }
        try ensureNoRecovery()
        if let accountID = state.pendingAccountID, try loadRegistry().defaultAccountID(for: .droid) != accountID {
            try saveDroidBindingState(.init())
            return nil
        }
        // An ended login only makes Droid ask the owner to sign in. Wait for a fresh login and keep the retry.
        if state.pendingLoginDigest != nil, let files = try? droidProvider.files(in: paths.droidHome),
           case .failure(DroidLoginError.expired) = Result(catching: { try droidLoginReader.read(files: files) }) {
            eventLog.record(.info, area: "droid_binding", event: "login_ended", provider: "droid", dedupe: true)
            return nil
        }
        // Reserve the retry before starting. A stopped process observes the same delay after restart.
        let delay = state.retryDelay.map { min(6 * 60 * 60, $0 * 2) } ?? 5 * 60
        state.completedLoginDigest = nil
        state.retryDelay = delay
        state.retryAt = now.addingTimeInterval(TimeInterval(delay))
        try saveDroidBindingState(state)
        let deadline = Date().addingTimeInterval(60)
        var failureEvent = "batch_failed"
        func deferRetry(_ event: String) throws {
            eventLog.record(.warn, area: "droid_binding", event: event, provider: "droid", dedupe: true)
            state.retryAt = Date().addingTimeInterval(TimeInterval(delay))
            try saveDroidBindingState(state)
        }
        func beforeWrite() throws {
            guard Date() < deadline else {
                failureEvent = "deadline"
                throw AIManagerError.operationFailed("Conversation updates reached their time limit. A retry is scheduled.")
            }
            try guardDroidProcesses(allowRunning: false)
        }
        do {
            try guardDroidProcesses(allowRunning: false)
            guard let expected = state.pendingLoginDigest else {
                try DroidSessionBinding.recoverPending(home: paths.droidHome, state: droidBindingDirectory, beforeWrite: beforeWrite)
                try saveDroidBindingState(.init())
                return .init()
            }
            let files = try droidProvider.files(in: paths.droidHome)
            guard !files.isEmpty else {
                try deferRetry("missing_login")
                return .init(pending: true, warnings: ["Waiting for the queued login."])
            }
            try droidProvider.requireLogin(files)
            let loginDigest = Self.loginDigest(files)
            guard loginDigest == expected else {
                try saveDroidBindingState(.init())
                eventLog.record(.warn, area: "droid_binding", event: "login_changed", provider: "droid", dedupe: true)
                return .init(pending: droidBindingJournalExists, warnings: ["The login changed after this conversation update was queued."])
            }
            var report = try DroidSessionBinding.rebind(home: paths.droidHome,
                state: droidBindingDirectory,
                initialize: { id, cwd, title in
                    try guardDroidProcesses(allowRunning: false)
                    if let droidSessionInitializer {
                        try droidSessionInitializer(id, cwd, title)
                    } else {
                        guard let executable = resolveDroidExecutable() else { throw AIManagerError.cliNotFound }
                        let settings = paths.applicationSupport.appending(path: "staging/droid-binding-settings.json")
                        try CoreSupport.atomicWrite(Data("{\"cloudSessionSync\":false,\"hooksDisabled\":true}".utf8), to: settings, fileManager: fileManager)
                        defer { try? fileManager.removeItem(at: settings) }
                        try DroidSessionRPC.initialize(executable: executable, home: paths.droidHome,
                            sessionID: id, cwd: cwd, title: title, settingsFile: settings)
                    }
                }, beforeWrite: beforeWrite, beforePublish: {
                    guard try Self.loginDigest(droidProvider.files(in: paths.droidHome)) == loginDigest else {
                        throw AIManagerError.sourceChanged
                    }
                })
            if report.failedCount == 0, !droidBindingJournalExists,
               try Self.loginDigest(droidProvider.files(in: paths.droidHome)) == loginDigest {
                try saveDroidBindingState(.init(completedLoginDigest: loginDigest))
            } else {
                try deferRetry(report.failedCount > 0 ? "file_failed" : "completion_deferred")
                report.pending = true
            }
            return report
        } catch let error as DroidAccountError {
            if case .running = error {
                try deferRetry("writer_active")
                return .init(pending: true, warnings: ["Conversations will update automatically after Droid and Factory stop using this home."])
            }
            try deferRetry("account_error")
            throw error
        } catch {
            if case AIManagerError.sourceChanged = error { failureEvent = "login_changed" }
            if error is DroidSessionRPCError { failureEvent = "probe_failed" }
            try deferRetry(failureEvent)
            return .init(failedCount: 1, pending: true,
                warnings: ["Conversations were not updated. \(error.localizedDescription)"])
        }
    }

    private func performDroidSwitch(to accountID: UUID) throws -> SwitchResult {
        var registry = try loadRegistry()
        guard let index = registry.accounts.firstIndex(where: { $0.id == accountID && $0.identity.providerID == .droid }) else {
            throw AIManagerError.accountNotFound
        }
        let requested = registry.accounts[index]
        try validateDroidCredential(requested)
        var incoming = try droidProvider.files(in: requested.credentialFile)
        let outgoing = try droidProvider.files(in: paths.droidHome)
        let previousDefault = registry.defaultAccountID(for: .droid)
        if previousDefault == accountID, !outgoing.isEmpty { incoming = outgoing }
        if !outgoing.isEmpty, previousDefault == nil {
            throw AIManagerError.operationFailed("Import the current Droid login before switching, so Switch can capture it safely.")
        }
        let operationID = UUID()
        let backup = paths.applicationSupport.appending(path: "backups/\(operationID.uuidString)")
        let primaryName = incoming["auth.v2.loginkeychain"] != nil ? "auth.v2.loginkeychain" : "auth.v2.file"
        let primary = paths.droidHome.appending(path: primaryName)
        var operation = RecoveryOperation(id: operationID, kind: "switch-droid", phase: .prepared,
            source: requested.credentialFile, destination: primary, backup: backup,
            expectedDigest: CoreSupport.digest(incoming[primaryName]!), touchedItems: [],
            previousDigest: outgoing[primaryName].map(CoreSupport.digest),
            registryAccountID: accountID, previousDefaultAccountID: previousDefault)
        try saveOperation(operation)
        // Capture rotated outgoing bytes before publishing any incoming file.
        if CoreSupport.entryExists(primary) { try copyPortable(primary, to: backup.appending(path: "auth.json")) }
        if let outgoingIndex = registry.accounts.firstIndex(where: { $0.id == previousDefault }),
           !outgoing.isEmpty {
            let staged = paths.applicationSupport.appending(path: "staging/\(operationID.uuidString)/outgoing")
            try CoreSupport.privateDirectory(staged, fileManager: fileManager)
            for (name, bytes) in outgoing { try CoreSupport.atomicWrite(bytes, to: staged.appending(path: name), fileManager: fileManager) }
            operation.previousAccount = registry.accounts[outgoingIndex]
            try replaceRecoverably(source: staged, destination: registry.accounts[outgoingIndex].credentialFile,
                                   operation: &operation, backupName: "outgoing-auth")
            registry.accounts[outgoingIndex].credentialDigest = try treeDigest(staged)
        }
        if previousDefault != accountID {
            try stageDroidBinding(for: accountID, login: Self.loginDigest(incoming), operation: &operation)
        }
        try publishDroidFiles(from: requested.credentialFile, files: incoming, operation: &operation)
        registry.setDefaultAccountID(accountID, for: .droid)
        registry.accounts[index].lastUsedAt = Date()
        try saveRegistry(registry)
        try faultInjector(.afterRegistryCommit)
        operation.phase = .registryCommitted
        try saveOperation(operation)
        try finishOperation(&operation)
        let staged = paths.applicationSupport.appending(path: "staging/\(operationID.uuidString)")
        if CoreSupport.entryExists(staged) { try fileManager.removeItem(at: staged) }
        recordDroidMissionSwitch(from: previousDefault, to: accountID)
        return .init(accountID: accountID, backup: backup, previousAccountID: previousDefault)
    }

    private func publishDroidFiles(from source: URL, files incoming: [String: Data], operation: inout RecoveryOperation) throws {
        for name in DroidProviderAdapter.authNames {
            let live = paths.droidHome.appending(path: name)
            if incoming[name] != nil {
                try replaceRecoverably(source: source.appending(path: name), destination: live,
                                       operation: &operation, backupName: "live/\(name)")
            } else if CoreSupport.entryExists(live) {
                let protected = operation.backup.appending(path: "live/\(name)")
                try copyPortable(live, to: protected)
                operation.touchedItems!.append(.init(destination: live, backup: protected,
                    expectedDigest: "absent", previousDigest: try treeDigest(live)))
                try saveOperation(operation)
                try fileManager.removeItem(at: live)
            } else { continue }
            try faultInjector(.afterDefaultCredentialPublication)
        }
        guard try droidProvider.files(in: paths.droidHome) == incoming else { throw AIManagerError.sourceChanged }
    }

    // MARK: Droid missions

    private var missionOwnersURL: URL { paths.applicationSupport.appending(path: "droid-missions.json") }

    /// The mission folders, newest first, each with its owner. Owners of deleted accounts read as
    /// unknown. A refresh also gives new missions to the default account (see `DroidMissionOwners`).
    public func droidMissions() throws -> [DroidMission] {
        let registry = try loadRegistry()
        let saved = Set(registry.accounts.filter { $0.identity.providerID == .droid }.map(\.id))
        var missions = DroidMissionReader.list(droidHome: paths.droidHome, fileManager: fileManager)
        var owners = DroidMissionOwners.load(missionOwnersURL)
        let before = owners
        owners.refresh(missions, defaultAccount: registry.defaultAccountID(for: .droid), now: Date())
        if owners != before { try? owners.save(missionOwnersURL, fileManager: fileManager) }
        for index in missions.indices {
            missions[index].owner = owners.owners[missions[index].id].flatMap { saved.contains($0) ? $0 : nil }
        }
        return missions
    }

    public func setDroidMissionOwner(folder: String, accountID: UUID) throws {
        let registry = try loadRegistry()
        guard registry.accounts.contains(where: { $0.id == accountID && $0.identity.providerID == .droid }) else {
            throw AIManagerError.accountNotFound
        }
        var owners = DroidMissionOwners.load(missionOwnersURL)
        owners.owners[folder] = accountID
        try owners.save(missionOwnersURL, fileManager: fileManager)
    }

    /// Writes the "Start here" plan of a mission to application support `Launch/` and returns it.
    public func writeDroidMissionPlan(folder: String) throws -> URL {
        guard DroidMissionReader.list(droidHome: paths.droidHome, fileManager: fileManager).contains(where: { $0.id == folder }),
              let plan = DroidMissionReader.plan(folder: folder, droidHome: paths.droidHome, fileManager: fileManager) else {
            throw AIManagerError.operationFailed("That Droid mission could not be read.")
        }
        let url = paths.applicationSupport.appending(path: "Launch/Droid mission \(folder.prefix(8)) plan.md")
        try CoreSupport.atomicWrite(Data(plan.utf8), to: url, fileManager: fileManager)
        return url
    }

    /// After a switch away from an account: how many missions it started that still have features
    /// left. Zero when the default did not change.
    public func unfinishedDroidMissions(after result: SwitchResult) throws -> Int {
        guard let previous = result.previousAccountID, previous != result.accountID else { return 0 }
        return try droidMissions().filter { $0.owner == previous && $0.left > 0 }.count
    }

    private func recordDroidMissionSwitch(from previous: UUID?, to accountID: UUID) {
        guard previous != accountID else { return }
        var owners = DroidMissionOwners.load(missionOwnersURL)
        let missions = DroidMissionReader.list(droidHome: paths.droidHome, fileManager: fileManager)
        owners.switched(from: previous, to: accountID, missions, now: Date())
        try? owners.save(missionOwnersURL, fileManager: fileManager)
    }
}
