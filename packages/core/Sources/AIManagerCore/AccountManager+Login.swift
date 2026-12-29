import Foundation

import Darwin

extension AccountManager {
    public func startAccountLogin(accountID: UUID, confirmDroidAccount: Bool = false) async throws -> AccountLoginStart {
        let accounts = try loadRegistry().accounts + claudeProfiles.accounts() + providerStore.accounts()
        guard let account = accounts.first(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        if account.identity.providerID == .droid, !confirmDroidAccount {
            throw DroidAccountError.confirmSignIn(try savedLabel(accountID) ?? account.identity.accountID ?? "Droid")
        }
        return try await startAccountLogin(providerID: account.identity.providerID, accountID: accountID)
    }

    public func startAccountLogin(providerID: ProviderID) async throws -> AccountLoginStart {
        try await startAccountLogin(providerID: providerID, accountID: nil)
    }

    private func startAccountLogin(providerID: ProviderID, accountID: UUID?) async throws -> AccountLoginStart {
        try ensureNoRecovery()
        if providerID == .droid { return try lock.withLock { try startDroidLogin(accountID: accountID) } }
        if providerID == .claudeCode { return try claudeProfiles.startLogin(accountID: accountID) }
        if ![.codex, .grokBuild].contains(providerID),
           let spec = providerSpecs.first(where: { $0.id == providerID }) {
            if spec.style == .files, spec.login != nil {
                var start = try providerStore.startLogin(providerID, accountID: accountID)
                start.opensInTerminal = true
                return start
            }
            if spec.style == .secret, !spec.fields.isEmpty {
                throw AIManagerError.unsupportedSource(
                    "\(spec.name) uses an API key and cannot sign in again. Add a new key, then delete the expired account.")
            }
            throw AIManagerError.unsupportedSource(
                "\(spec.name) has no CLI sign-in command. Sign in with the official \(spec.name) app, then import it.")
        }
        guard Self.providerCatalog.first(where: { $0.id == providerID })?.availability == .enabled else {
            throw AIManagerError.unsupportedSource(
                Self.providerCatalog.first(where: { $0.id == providerID })?.unavailableReason
                    ?? "Provider \(providerID.rawValue) is not available.")
        }
        guard [ProviderID.codex, .grokBuild].contains(providerID) else {
            throw AIManagerError.unsupportedSource(
                "Provider \(providerID.rawValue) is not supported by this release.")
        }
        let executable = providerID == .codex ? resolveExecutable() : resolveGrokExecutable()
        guard let executable else { throw AIManagerError.cliNotFound }
        let session = AccountLoginSession(id: UUID(), providerID: providerID, createdAt: Date(), accountID: accountID)
        let home = loginHome(session.id)
        try CoreSupport.privateDirectory(loginSessionsURL, fileManager: fileManager)
        try CoreSupport.privateDirectory(loginRoot(session.id), fileManager: fileManager)
        try CoreSupport.privateDirectory(home, fileManager: fileManager)
        try saveLoginSession(session)
        var environment = ProcessInfo.processInfo.environment
        let arguments: [String]
        if providerID == .codex {
            environment.removeValue(forKey: "OPENAI_API_KEY")
            environment.removeValue(forKey: "CODEX_ACCESS_TOKEN")
            environment["CODEX_HOME"] = home.path
            arguments = ["-c", "cli_auth_credentials_store=\"file\"", "login"]
        } else {
            environment.removeValue(forKey: "XAI_API_KEY")
            environment["GROK_HOME"] = home.path
            arguments = ["login", "--oauth"]
        }
        if let isolationRoot = paths.isolationRoot { environment["HOME"] = isolationRoot.path }
        let spec = LaunchSpec(
            executable: executable,
            arguments: arguments,
            environment: environment
        )
        do {
            try loginRunner.launch(session.id, spec)
        } catch {
            if session.accountID == nil { _ = loginRunner.cancel(session.id) }
            try? fileManager.removeItem(at: loginRoot(session.id))
            throw error
        }
        return .init(session: session, launchSpec: spec)
    }

    public func checkAccountLogin(
        id: UUID,
        credentialChoice: ConflictChoice? = nil,
        droidName: String = "Droid 1",
        allowRunningDroid: Bool = false,
        allowDuplicateDroid: Bool = false
    ) async throws -> AccountLoginCheck {
        // A sign-in again keeps the owner's name; every result below skips status().
        var check = try await checkLogin(id: id, credentialChoice: credentialChoice, droidName: droidName,
                                         allowRunningDroid: allowRunningDroid, allowDuplicateDroid: allowDuplicateDroid)
        check.account = check.account.map(named)
        return check
    }

    private func checkLogin(
        id: UUID, credentialChoice: ConflictChoice?, droidName: String, allowRunningDroid: Bool, allowDuplicateDroid: Bool
    ) async throws -> AccountLoginCheck {
        try? rollBackFailedSignIns()
        try ensureNoRecovery()
        if try claudeProfiles.pending().contains(where: { $0.id == id }) {
            return try await claudeProfiles.checkLogin(id)
        }
        if try providerStore.pending().contains(where: { $0.id == id }) {
            return try providerStore.checkLogin(id)
        }
        let session = try loadLoginSession(id)
        if session.providerID == .droid { return try checkDroidLogin(session, name: droidName, allowRunning: allowRunningDroid, allowDuplicate: allowDuplicateDroid) }
        if session.accountID != nil { return try await refreshLoginAccount(session) }
        if session.providerID == .grokBuild {
            return try await checkGrokAccountLogin(
                session: session, credentialChoice: credentialChoice)
        }
        try provider.requireSupported(session.providerID)
        let inspection = provider.inspect(home: loginHome(id))
        guard inspection.support == .supportedChatGPT, inspection.identity?.isResolved == true else {
            let waiting = inspection.support == .missingAuth
            return .init(
                session: session,
                state: waiting ? .waitingForLogin : .needsAttention,
                message: waiting
                    ? "Codex sign-in has not produced account access yet."
                    : (inspection.error ?? "Codex sign-in did not produce supported account access.")
            )
        }
        try provider.validatePrivateCredentialFile(loginHome(id).appending(path: "auth.json"))
        let plan = try await makeImportPlan(
            source: loginHome(id), mode: .authOnly, allowApplicationSupportSource: true)
        if plan.conflicts.contains(where: { $0.relativePath == "auth.json" }), credentialChoice == nil {
            return .init(
                session: session,
                state: .credentialChoiceRequired,
                message: "This login matches a saved account with different access. Choose which credential to keep."
            )
        }
        let decisions = credentialChoice.map { ["auth.json": $0] } ?? [:]
        let ownedLogin = loginRunner.cancel(id)
        let result: ImportResult
        do { result = try await importAccount(plan: plan, decisions: decisions) } catch {
            try? rollBackFailedSignIns()
            throw error
        }
        try await activateLoginAccountIfNeeded(result.account.id)
        if ownedLogin {
            try fileManager.removeItem(at: loginRoot(id))
        } else {
            try retireLoginSession(id)
        }
        return .init(
            session: session,
            state: .completed,
            account: result.account,
            message: "Codex account access was saved."
        )
    }

    public func submitAccountLoginCode(id: UUID, input: String) throws {
        try ensureNoRecovery()
        let session = try loadLoginSession(id)
        guard session.providerID == .grokBuild else {
            throw AIManagerError.unsupportedSource(
                "Manual authorization codes are supported only for Grok Build.")
        }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 8_192,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            throw AIManagerError.operationFailed(
                "Paste a valid Grok authorization code or callback URL.")
        }
        guard try loginRunner.submit(id, value) else {
            throw AIManagerError.operationFailed(
                "Grok sign-in is no longer waiting for an authorization code. Start sign-in again.")
        }
    }

    private func refreshLoginAccount(_ session: AccountLoginSession) async throws -> AccountLoginCheck {
        let isGrok = session.providerID == .grokBuild
        let home = loginHome(session.id)
        let inspection = isGrok ? grokProvider.inspect(home: home) : provider.inspect(home: home)
        guard inspection.support == (isGrok ? .supportedOAuth : .supportedChatGPT),
              let identity = inspection.identity, identity.isResolved else {
            return .init(session: session,
                         state: inspection.support == .missingAuth ? .waitingForLogin : .needsAttention,
                         message: inspection.error ?? "Sign-in has not produced account access yet.")
        }
        try provider.validatePrivateCredentialFile(home.appending(path: "auth.json"))
        let account = try await lock.withAsyncLock {
            try ensureNoRecovery()
            var registry = try loadRegistry()
            guard let index = registry.accounts.firstIndex(where: {
                $0.id == session.accountID && $0.identity.providerID == session.providerID
            }) else { throw AIManagerError.accountNotFound }
            let target = registry.accounts[index]
            guard isGrok ? grokProvider.sameIdentity(target.identity, identity)
                         : provider.sameIdentity(target.identity, identity) else {
                try fileManager.removeItem(at: loginRoot(session.id))
                throw target.identity.signInMismatch(identity.email ?? identity.accountID ?? identity.userID ?? "another account")
            }
            let isDefault = registry.defaultAccountID(for: session.providerID) == target.id
            if isDefault {
                let live = isGrok ? grokProvider.inspect(home: paths.grokHome) : provider.inspect(home: paths.defaultHome)
                if let liveIdentity = live.identity {
                    guard isGrok ? grokProvider.sameIdentity(target.identity, liveIdentity)
                                 : provider.sameIdentity(target.identity, liveIdentity) else {
                        throw AIManagerError.credentialConflict
                    }
                } else if live.support != .missingAuth {
                    throw AIManagerError.credentialConflict
                }
            }
            try validateDeleteTargets(target)
            let validatedAuth = loginRoot(session.id).appending(path: "validated-auth.json")
            try CoreSupport.atomicWrite(inspection.data, to: validatedAuth, fileManager: fileManager)
            let operationID = UUID()
            var operation = RecoveryOperation(
                id: operationID, kind: "account-login-refresh", phase: .prepared,
                source: validatedAuth, destination: target.credentialFile,
                backup: paths.applicationSupport.appending(path: "backups/\(operationID.uuidString)"),
                expectedDigest: inspection.digest, previousDigest: try treeDigest(target.credentialFile),
                registryAccountID: target.id, registryCredentialDigest: inspection.digest, previousAccount: target)
            try saveOperation(operation)
            try replaceRecoverably(source: operation.source, destination: target.credentialFile,
                                   operation: &operation, backupName: "auth.json")
            guard try treeDigest(target.credentialFile) == inspection.digest else { throw AIManagerError.sourceChanged }
            try faultInjector(.afterCredentialPublication)
            registry.accounts[index].credentialDigest = inspection.digest
            registry.accounts[index].verification = .init(state: .imported, checkedAt: Date(),
                                                          detail: "Account access was refreshed for the saved identity.")
            try saveRegistry(registry)
            try faultInjector(.afterRegistryCommit)
            try finishOperation(&operation)
            if isDefault {
                if isGrok { _ = try performGrokSwitch(to: target.id, captureOutgoingCredential: false, refreshOnly: true) }
                else { _ = try performSwitch(to: target.id, captureOutgoingCredential: false, refreshOnly: true) }
            }
            return registry.accounts[index]
        }
        try fileManager.removeItem(at: loginRoot(session.id))
        return .init(session: session, state: .completed, account: account,
                     message: "Account access was refreshed.")
    }

    private func checkGrokAccountLogin(
        session: AccountLoginSession,
        credentialChoice: ConflictChoice?
    ) async throws -> AccountLoginCheck {
        let inspection = grokProvider.inspect(home: loginHome(session.id))
        guard inspection.support == .supportedOAuth, inspection.identity?.isResolved == true else {
            let waiting = inspection.support == .missingAuth
            return .init(
                session: session,
                state: waiting ? .waitingForLogin : .needsAttention,
                message: waiting
                    ? "Grok sign-in has not produced account access yet."
                    : (inspection.error ?? "Grok sign-in did not produce supported account access.")
            )
        }
        try grokProvider.validatePrivateCredentialFile(
            loginHome(session.id).appending(path: "auth.json"))
        let registry = try loadRegistry()
        let matching = registry.accounts.first { account in
            account.identity.providerID == .grokBuild
                && inspection.identity.map {
                    grokProvider.sameIdentity(account.identity, $0)
                } == true
        }
        if let matching, matching.credentialDigest != inspection.digest, credentialChoice == nil {
            return .init(
                session: session,
                state: .credentialChoiceRequired,
                message: "This Grok account is already saved with different access. Choose which credential to keep."
            )
        }
        let ownedLogin = loginRunner.cancel(session.id)
        let account = try await lock.withAsyncLock {
            try ensureNoRecovery()
            return try performGrokImport(
                inspection: inspection,
                source: loginHome(session.id),
                keepExistingCredential: credentialChoice == .keepShared)
        }
        try await activateLoginAccountIfNeeded(account.id)
        if ownedLogin {
            try fileManager.removeItem(at: loginRoot(session.id))
        } else {
            try retireLoginSession(session.id)
        }
        return .init(
            session: session,
            state: .completed,
            account: account,
            message: "Grok account access was saved."
        )
    }

    public func cancelAccountLogin(id: UUID) async throws {
        if try claudeProfiles.pending().contains(where: { $0.id == id }) {
            return try await claudeProfiles.cancelLogin(id)
        }
        if try providerStore.pending().contains(where: { $0.id == id }) {
            return try providerStore.cancelLogin(id)
        }
        let session = try loadLoginSession(id)
        try? rollBackFailedSignIns()
        guard try !pendingOperations().contains(where: {
            CoreSupport.isContained($0.source, by: loginRoot(id))
        }) else { throw AIManagerError.recoveryRequired }
        if session.accountID != nil || loginRunner.cancel(id) {
            try fileManager.removeItem(at: loginRoot(id))
        } else {
            try retireLoginSession(id)
        }
    }

    private func activateLoginAccountIfNeeded(_ accountID: UUID) async throws {
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            let registry = try loadRegistry()
            guard let selected = registry.accounts.first(where: { $0.id == accountID }) else {
                throw AIManagerError.accountNotFound
            }
            let current = registry.defaultAccountID(for: selected.identity.providerID)
            guard current == nil || current == accountID else { return }
            if selected.identity.providerID == .grokBuild {
                try grokProvider.validateManagedCredential(selected)
                _ = try performGrokSwitch(to: accountID, captureOutgoingCredential: false)
            } else {
                try provider.validateManagedCredential(selected)
                _ = try performSwitch(to: accountID, captureOutgoingCredential: false)
            }
        }
    }

    private var loginSessionsURL: URL {
        paths.applicationSupport.appending(path: "account-login", directoryHint: .isDirectory)
    }

    /// A sign-in import that failed before its home was published changed only its own staging and
    /// backup folders. Roll it back, so one failed Check Now never blocks every later action.
    func rollBackFailedSignIns() throws {
        try lock.withLock {
            for operation in try pendingOperations() where operation.kind == "import"
                && [.prepared, .backedUp, .staged].contains(operation.phase)
                && operation.expectedDigest == nil && (operation.touchedItems ?? []).isEmpty
                && CoreSupport.isContained(operation.source, by: loginSessionsURL) {
                _ = try recoverOperation(operation)
            }
        }
    }

    func loginRoot(_ id: UUID) -> URL {
        loginSessionsURL.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func loginHome(_ id: UUID) -> URL {
        loginRoot(id).appending(path: "home", directoryHint: .isDirectory)
    }

    private func loginSessionURL(_ id: UUID) -> URL {
        loginRoot(id).appending(path: "session.json")
    }

    func saveLoginSession(_ session: AccountLoginSession) throws {
        let record = VersionedLoginSession(version: 1, session: session)
        try CoreSupport.atomicWrite(
            try encoder.encode(record), to: loginSessionURL(session.id), fileManager: fileManager)
    }

    private func loadLoginSession(_ id: UUID) throws -> AccountLoginSession {
        let record = try loadLoginSessionRecord(id)
        guard record.retiredAt == nil else {
            throw AIManagerError.invalidSource("Account login session is no longer active.")
        }
        return record.session
    }

    private func loadLoginSessionRecord(_ id: UUID) throws -> VersionedLoginSession {
        let root = loginRoot(id)
        guard CoreSupport.isContained(root, by: loginSessionsURL) else {
            throw AIManagerError.unsafePath(root.path)
        }
        try validatePrivateLoginDirectory(root)
        try validatePrivateLoginDirectory(loginHome(id))
        let url = loginSessionURL(id)
        let values = try url.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= 64 * 1_024 else {
            throw AIManagerError.invalidSource("Account login session is not a bounded regular file.")
        }
        try provider.validatePrivateCredentialFile(url)
        let record = try decoder.decode(VersionedLoginSession.self, from: Data(contentsOf: url))
        guard record.version == 1, record.session.id == id else {
            throw AIManagerError.invalidSource("Account login session version or identity is invalid.")
        }
        return record
    }

    func retireLoginSession(_ id: UUID) throws {
        var record = try loadLoginSessionRecord(id)
        guard record.retiredAt == nil else {
            throw AIManagerError.invalidSource("Account login session is no longer active.")
        }
        record.retiredAt = Date()
        try CoreSupport.atomicWrite(
            try encoder.encode(record), to: loginSessionURL(id), fileManager: fileManager)
    }

    func pruneRetiredLoginSessions() async throws {
        guard CoreSupport.entryExists(loginSessionsURL) else { return }
        try await lock.withAsyncLock {
            guard try pendingOperations().isEmpty else { return }
            try validatePrivateLoginDirectory(loginSessionsURL)
            let entries = try fileManager.contentsOfDirectory(
                at: loginSessionsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for entry in entries {
                guard let id = UUID(uuidString: entry.lastPathComponent) else { continue }
                let reviewed = try loadLoginSessionRecord(id)
                if reviewed.session.providerID == .droid,
                   try !droidProcessLister().filter({
                       $0.home == nil || CoreSupport.sameLocation($0.home!, loginHome(id).appending(path: ".factory"))
                   }).isEmpty { continue }
                guard let retiredAt = reviewed.retiredAt,
                      await writerCheck(loginHome(id)) == .inactive else { continue }
                let current = try loadLoginSessionRecord(id)
                guard current.retiredAt == retiredAt, current.session.createdAt == reviewed.session.createdAt else {
                    throw AIManagerError.sourceChanged
                }
                guard try pendingOperations().isEmpty else { return }
                try fileManager.removeItem(at: loginRoot(id))
            }
        }
    }

    func loadLoginSessions() throws -> [AccountLoginSession] {
        guard CoreSupport.entryExists(loginSessionsURL) else { return [] }
        let values = try loginSessionsURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw AIManagerError.unsafePath("Account login root is not a private directory.")
        }
        try validatePrivateLoginDirectory(loginSessionsURL)
        return try fileManager.contentsOfDirectory(
            at: loginSessionsURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ).compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            let record = try loadLoginSessionRecord(id)
            return record.retiredAt == nil ? record.session : nil
        }.sorted { $0.createdAt < $1.createdAt }
    }

    private func validatePrivateLoginDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700 else {
            throw AIManagerError.unsafePath("Account login directory is not private: \(url.path)")
        }
    }
}

private struct VersionedLoginSession: Codable {
    var version: Int
    var session: AccountLoginSession
    var retiredAt: Date? = nil
}
