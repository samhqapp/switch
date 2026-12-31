import Foundation

extension AccountManager {
    /// Scans one source. It reads only metadata and runs without the manager lock.
    public static func scanCleanup(_ source: CleanupSource, includeImages: Bool = true,
                                   progress: ((CleanupScanProgress) -> Void)? = nil) throws -> CleanupScan {
        try CleanupScanner(source: source).scan(includeImages: includeImages, progress: progress)
    }

    public static func cleanupImages(_ source: CleanupSource, transcripts: [CleanupItem]) -> CleanupCategory? {
        guard [.codex, .claude].contains(source.tool) else { return nil }
        let images = CleanupScanner(source: source).imageRewrites(transcripts)
        guard !images.isEmpty else { return nil }
        return CleanupCategory(id: "images", title: "Pasted images in old conversations",
            detail: "Removes pasted screenshots from old chats. The text stays and chats still open.",
            risk: .caution, preselected: false, byProject: true, ageBased: true,
            items: images.sorted { $0.updatedAt > $1.updatedAt })
    }

    public func reviewCleanup(_ source: CleanupSource, _ items: [CleanupItem]) throws -> ConversationCleanupPlan {
        try ConversationCleanup(home: source.home, userHome: source.userHome).review(items)
    }

    public func cleanupTrash(_ source: CleanupSource) throws -> [ConversationCleanupBatch] {
        var batches = try ConversationCleanup(home: source.home, userHome: source.userHome).batches()
        if source.tool == .claude, !batches.isEmpty, let known = try? claudeProfiles.knownOrganizations() {
            for i in batches.indices {
                let ids = Set(batches[i].items.flatMap { $0.organizationIDs ?? [] })
                batches[i].unmatchedOrganizationIDs = ids.subtracting(known).sorted()
            }
        }
        return batches
    }

    public func moveToCleanupTrash(
        _ source: CleanupSource,
        _ plan: ConversationCleanupPlan,
        preserveActivity: @Sendable ([URL]) async throws -> Void
    ) async throws -> ConversationCleanupBatch {
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            try await ensureCleanupWritersInactive(source)
            let cleanup = ConversationCleanup(home: source.home, userHome: source.userHome)
            try cleanup.validate(plan)
            // Only Codex keeps a daily activity ledger; its transcripts are recorded before they move.
            if source.tool == .codex {
                let transcripts = plan.items.filter { $0.root == 0 && $0.path.hasSuffix(".jsonl") && !$0.isRewrite }
                try await preserveActivity(transcripts.map { plan.home.appending(path: $0.path) })
            }
            try await ensureCleanupWritersInactive(source)
            if source.tool == .claude, plan.items.contains(where: { $0.transcript == true || $0.isRewrite }) {
                let open = Set(RunningCLIs.find(claudeDefaultConfig: paths.userHome.appending(path: ".claude"),
                                                tool: .claude).map { $0.sessionID.lowercased() })
                guard !plan.items.contains(where: { open.contains(URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent.lowercased()) })
                else { throw AIManagerError.operationFailed("A selected chat is open in Claude Code. Close it before cleanup.") }
            }
            return try cleanup.moveToTrash(plan)
        }
    }

    public func restoreCleanupTrash(_ source: CleanupSource, _ id: UUID) async throws {
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            try await ensureCleanupWritersInactive(source)
            try ConversationCleanup(home: source.home, userHome: source.userHome).restore(id)
        }
    }

    public func restoreBackup(
        _ snapshot: BackupSnapshot,
        set: BackupSet,
        items: [String]? = nil,
        to destination: URL? = nil,
        progress: (@Sendable (BackupProgress) -> Void)? = nil
    ) async throws -> BackupRestoreResult {
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            guard let tool = CleanupTool(rawValue: set.source.service.rawValue) else {
                throw AIManagerError.invalidSource("Unsupported backup source.")
            }
            let homes = [set.source.home] + Array(set.profiles.values)
            let accounts = try status().accounts
            let liveSources = CleanupSources.make(paths: paths, accounts: accounts).flatMap(\.cleanupLocations)
            func overlaps(_ first: URL, _ second: URL) -> Bool {
                let first = CoreSupport.canonical(first).pathComponents
                let second = CoreSupport.canonical(second).pathComponents
                return first.starts(with: second) || second.starts(with: first)
            }
            if let destination {
                let live = liveSources
                    .flatMap { [$0.home] + $0.extraHomes }
                    + accounts.map(\.home)
                    + [paths.sharedRoot, paths.grokHome, paths.droidHome, paths.userHome.appending(path: ".claude")]
                guard !(homes + live).contains(where: { overlaps(destination, $0) }) else {
                    throw AIManagerError.unsafePath("restore destination overlaps a live tool home; use in-place restore instead")
                }
            } else {
                for home in homes {
                    let matching = liveSources.filter { source in
                        ([source.home] + source.extraHomes).contains { overlaps(home, $0) }
                    }
                    var checked = Set<String>()
                    for probe in [tool] + matching.map(\.tool) where checked.insert(probe.rawValue).inserted {
                        let source = CleanupSource(id: set.source.id, tool: probe, title: set.name,
                            detail: "Backup restore", providerID: ProviderID(rawValue: set.source.id), home: home, userHome: paths.userHome)
                        try await ensureCleanupWritersInactive(source)
                    }
                }
            }
            return try await BackupEngine(applicationSupport: paths.applicationSupport)
                .restore(snapshot, set: set, items: items, to: destination, progress: progress)
        }
    }

    public func permanentlyRemoveCleanupTrash(_ source: CleanupSource, _ id: UUID) throws {
        try lock.withLock {
            try ensureNoRecovery()
            try ConversationCleanup(home: source.home, userHome: source.userHome).permanentlyRemove(id)
        }
    }

    private func ensureCleanupWritersInactive(_ source: CleanupSource) async throws {
        if source.tool == .codex { return try await ensureWritersInactive([source.home]) }
        switch ToolWriterProbe.check(tool: source.tool, home: source.home) {
        case .active: throw AIManagerError.operationFailed("\(source.title) is writing to its folder. Close it and try again.")
        case .unknown: throw AIManagerError.writerStateUnknown
        case .inactive: break
        }
    }

    /// Deletes the account and remembers its identity so discovery never imports it again.
    public func deleteAccount(
        accountID: UUID,
        replacementDefaultAccountID: UUID? = nil
    ) async throws -> AccountDeletionResult {
        try await eventLog.transaction("delete") {
        try await retainUsageBeforeDeletion(accountID)
        let keys = try removalKeys(of: accountID)
        // Keys go first: a refresh that resumes mid-delete must not adopt the live login back.
        let added = forgetLogins(keys)
        let result: AccountDeletionResult
        do {
            result = try await removeAccount(accountID: accountID, replacementDefaultAccountID: replacementDefaultAccountID)
        } catch {
            // Once the record is gone, recovery finishes the delete, so discovery must still skip this login.
            if (try? removalKeys(of: accountID))?.isEmpty != true { unforgetLogins(added) }
            throw error
        }
        // The account is gone now; a name left behind is harmless, so it never fails the delete.
        forgetLabel(accountID)
        droidProbe = nil
        codexHistory[accountID] = nil
        nextSignInPurge = .distantPast
        purgeDeletedSignInsIfDue()
        return result
        }
    }

    private func removeAccount(
        accountID: UUID,
        replacementDefaultAccountID: UUID? = nil
    ) async throws -> AccountDeletionResult {
        if try providerStore.contains(accountID) {
            return try providerStore.delete(accountID, replacement: replacementDefaultAccountID)
        }
        if try claudeProfiles.accounts().contains(where: { $0.id == accountID }) {
            return try await claudeProfiles.delete(accountID, replacement: replacementDefaultAccountID)
        }
        let initial = try loadRegistry()
        guard let initialAccount = initial.accounts.first(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        let providerID = initialAccount.identity.providerID
        let initialDefaultAccountID = initial.defaultAccountID(for: providerID)
        if let replacementDefaultAccountID {
            guard replacementDefaultAccountID != accountID,
                  initial.accounts.contains(where: {
                      $0.id == replacementDefaultAccountID
                          && $0.identity.providerID == providerID
                  }) else {
                throw AIManagerError.invalidReplacementAccount
            }
        }
        // Without a replacement the default is only cleared: the tool's own live sign-in stays as it is.
        if initialDefaultAccountID == accountID, let replacementDefaultAccountID {
            _ = try await switchDefault(to: replacementDefaultAccountID)
        }

        return try await lock.withAsyncLock {
            try ensureNoRecovery()
            var registry = try loadRegistry()
            guard let index = registry.accounts.firstIndex(where: { $0.id == accountID }) else {
                throw AIManagerError.accountNotFound
            }
            let account = registry.accounts[index]
            let wasDefault = registry.defaultAccountID(for: account.identity.providerID) == accountID
            if wasDefault, replacementDefaultAccountID != nil { throw AIManagerError.sourceChanged }
            try validateDeleteTargets(account)

            let operationID = UUID()
            let backup = paths.applicationSupport.appending(
                path: "backups/\(operationID.uuidString)", directoryHint: .isDirectory)
            var operation = RecoveryOperation(
                id: operationID,
                kind: "delete-account",
                phase: .prepared,
                source: account.source,
                destination: account.home,
                backup: backup,
                touchedItems: [],
                registryAccountID: accountID,
                previousDefaultAccountID: registry.defaultAccountID(
                    for: account.identity.providerID),
                previousAccount: account
            )
            try saveOperation(operation)
            try CoreSupport.privateDirectory(backup, fileManager: fileManager)

            var ownedTargets = [
                (account.home, backup.appending(path: "account-home", directoryHint: .isDirectory)),
                (account.credentialFile, backup.appending(path: "auth.json")),
            ]
            if account.identity.providerID == .droid {
                ownedTargets.append((droidUsageKey(accountID), backup.appending(path: "usage-key.json")))
            }
            for (destination, protected) in ownedTargets where CoreSupport.entryExists(destination) {
                // Links in a home point at shared data (~/.codex/sessions); delete removes only the link, so back up the link.
                let digest = try treeDigest(destination, keepLinks: true)
                try copyPortable(destination, to: protected, keepLinks: true)
                guard try treeDigest(protected, keepLinks: true) == digest else {
                    throw AIManagerError.operationFailed("The account deletion backup did not verify.")
                }
                operation.touchedItems = (operation.touchedItems ?? []) + [
                    .init(
                        destination: destination,
                        backup: protected,
                        expectedDigest: digest,
                        previousDigest: digest
                    )
                ]
                try saveOperation(operation)
            }
            operation.phase = .backedUp
            try saveOperation(operation)
            for item in operation.touchedItems ?? [] {
                guard CoreSupport.entryExists(item.destination),
                      try treeDigest(item.destination, keepLinks: true) == item.expectedDigest else {
                    throw AIManagerError.sourceChanged
                }
            }

            registry.accounts.remove(at: index)
            if wasDefault { registry.setDefaultAccountID(nil, for: account.identity.providerID) }
            try saveRegistry(registry)
            operation.phase = .registryCommitted
            try saveOperation(operation)
            try faultInjector(.afterRegistryCommit)

            for item in operation.touchedItems ?? [] {
                let destinationUnchanged: Bool
                if CoreSupport.entryExists(item.destination) {
                    destinationUnchanged = try treeDigest(item.destination, keepLinks: true) == item.expectedDigest
                } else {
                    destinationUnchanged = true
                }
                guard destinationUnchanged else {
                    operation.phase = .conflicted
                    try saveOperation(operation)
                    throw AIManagerError.sourceChanged
                }
                if CoreSupport.entryExists(item.destination) {
                    try fileManager.removeItem(at: item.destination)
                }
            }
            try? fileManager.removeItem(at: backup)
            try finishOperation(&operation)
            return .init(
                accountID: accountID,
                replacementDefaultAccountID: initialDefaultAccountID == accountID
                    ? replacementDefaultAccountID : nil,
                removedManagedHome: !CoreSupport.entryExists(account.home),
                removedCredential: !CoreSupport.entryExists(account.credentialFile)
            )
        }
    }

    func validateDeleteTargets(_ account: AccountRecord) throws {
        let expectedHome = accountsRoot.appending(path: account.id.uuidString)
            .appending(path: "home", directoryHint: .isDirectory)
        guard CoreSupport.sameLocation(account.home, expectedHome),
              CoreSupport.isContained(account.home, by: accountsRoot) else {
            throw AIManagerError.unsafePath("managed account home is outside the private account root")
        }
        let credentialRoot = account.identity.providerID == .droid ? paths.droidCredentialStore
            : account.identity.providerID == .grokBuild ? paths.grokCredentialStore : paths.credentialStore
        let expectedCredential = credentialFile(
            for: account.id, providerID: account.identity.providerID)
        guard CoreSupport.sameLocation(account.credentialFile, expectedCredential),
              CoreSupport.isContained(account.credentialFile, by: credentialRoot) else {
            throw AIManagerError.unsafePath("saved credential is outside the private credential store")
        }
    }
}
