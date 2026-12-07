import Foundation

import CryptoKit

extension AccountManager {
    public func discover(explicit: URL? = nil) async -> [DiscoveredSource] {
        let candidates = provider.discoveryCandidates(paths: paths, explicit: explicit)

        var seen = Set<String>()
        return candidates.compactMap { candidate in
            let canonical = CoreSupport.canonical(candidate)
            guard seen.insert(canonical.path).inserted,
                  fileManager.fileExists(atPath: candidate.path) || candidate == CoreSupport.home(for: explicit ?? candidate) && explicit != nil else { return nil }
            return inspectSource(candidate)
        }
    }

    public func historySummary(for home: URL) -> HistorySummary {
        historySummary(in: CoreSupport.home(for: home))
    }

    public func planImport(source selected: URL, mode: ImportMode) async throws -> ImportPlan {
        try await makeImportPlan(
            source: selected, mode: mode, allowApplicationSupportSource: false)
    }

    func makeImportPlan(
        source selected: URL,
        mode: ImportMode,
        allowApplicationSupportSource: Bool
    ) async throws -> ImportPlan {
        try ensureNoRecovery()
        let source = CoreSupport.home(for: selected)
        let inspection = provider.inspect(home: selected)
        guard inspection.support == .supportedChatGPT else {
            throw AIManagerError.unsupportedSource(inspection.error ?? inspection.support.rawValue)
        }
        guard let identity = inspection.identity, identity.isResolved else { throw AIManagerError.unresolvedIdentity }
        let registry = try loadRegistry()
        let existing = registry.accounts.first { provider.sameIdentity($0.identity, identity) }
        let id = existing?.id ?? UUID()
        let operationID = UUID()
        let destination = existing?.home
            ?? paths.applicationSupport.appending(path: "accounts/\(id.uuidString)/home", directoryHint: .isDirectory)
        guard (allowApplicationSupportSource || !CoreSupport.isContained(source, by: paths.applicationSupport)),
              !CoreSupport.isContained(destination, by: source) else {
            throw AIManagerError.unsafePath("source and managed destination overlap")
        }
        let manifest = try buildManifest(source: source, mode: mode)
        var conflicts = try mode == .full ? settingConflicts(source: source) : []
        if let existing = registry.accounts.first(where: { provider.sameIdentity($0.identity, identity) }), existing.credentialDigest != inspection.digest {
            conflicts.append(.init(relativePath: "auth.json", importedDigest: inspection.digest, sharedDigest: existing.credentialDigest, affectsAllAccounts: false))
        }
        var warnings = manifest.compactMap { entry -> String? in
            guard !entry.selected,
                  entry.disposition.contains("requires explicit review")
                    || entry.disposition.contains("symbolic links are not imported")
            else { return nil }
            return "Excluded \(entry.relativePath): \(entry.disposition)"
        }
        if try sourceMayBeChanging(source) { warnings.append("The source appears active. Close Codex before a full import.") }
        var requiredBytes = manifest.filter(\.selected).reduce(Int64(0)) { partial, entry in
            let (sum, overflow) = partial.addingReportingOverflow(entry.byteCount)
            return overflow ? Int64.max : sum
        }
        let databaseBackupBytes = manifest.filter { $0.selected && $0.category == .database && !$0.relativePath.hasSuffix("-wal") && !$0.relativePath.hasSuffix("-shm") }
            .reduce(Int64(0)) { partial, entry in
                let (sum, overflow) = partial.addingReportingOverflow(entry.byteCount)
                return overflow ? Int64.max : sum
            }
        requiredBytes = requiredBytes.addingReportingOverflow(databaseBackupBytes).overflow ? Int64.max : requiredBytes + databaseBackupBytes
        for destination in [paths.applicationSupport, paths.sharedRoot] {
            if let available = capacityCheck(destination), available < requiredBytes {
                throw AIManagerError.operationFailed(
                    "The destination needs \(requiredBytes) bytes but only \(available) bytes are available.")
            }
        }
        return .init(
            id: id,
            operationID: operationID,
            source: source,
            destination: destination,
            backup: paths.applicationSupport.appending(
                path: "backups/\(operationID.uuidString)", directoryHint: .isDirectory),
            mode: mode,
            identity: identity,
            sourceAuthDigest: inspection.digest,
            reviewedDataDigest: try reviewedDataDigest(
                source: source, mode: mode, authDigest: inspection.digest, manifest: manifest),
            manifest: manifest,
            conflicts: conflicts,
            warnings: warnings,
            requiredBytes: requiredBytes,
            credentialDestination: credentialFile(for: id),
            sharedDestination: paths.sharedRoot
        )
    }

    public func importAccount(plan: ImportPlan, decisions: [String: ConflictChoice] = [:]) async throws -> ImportResult {
        try ensureNoRecovery()
        let missing = plan.conflicts.map(\.relativePath).filter { decisions[$0] == nil }
        guard missing.isEmpty else { throw AIManagerError.missingConflictDecisions(missing) }
        var requiredBytes = plan.requiredBytes
        for conflict in plan.conflicts where conflict.externalTarget != nil && decisions[conflict.relativePath] == .useImported {
            guard conflict.externalTargetBytes != nil, conflict.importedDigest != "external-link-requires-review" else {
                throw AIManagerError.invalidSource("Review the linked target for \(conflict.relativePath) before importing it.")
            }
            let source = plan.source.appending(path: conflict.relativePath)
            guard try firstExternalLink(source, sourceRoot: plan.source) == conflict.externalTarget,
                  try portableLogicalSize(source) == conflict.externalTargetBytes,
                  try treeDigest(source) == conflict.importedDigest else {
                throw AIManagerError.sourceChanged
            }
            let (sum, overflow) = requiredBytes.addingReportingOverflow(conflict.externalTargetBytes ?? 0)
            requiredBytes = overflow ? Int64.max : sum
        }
        for destination in [paths.applicationSupport, paths.sharedRoot] {
            if let available = capacityCheck(destination), available < requiredBytes {
                throw AIManagerError.operationFailed(
                    "The destination needs \(requiredBytes) bytes but only \(available) bytes are available.")
            }
        }
        let current = provider.inspect(home: plan.source)
        guard current.digest == plan.sourceAuthDigest else { throw AIManagerError.sourceChanged }
        guard try reviewedDataDigest(
            source: plan.source, mode: plan.mode, authDigest: current.digest,
            manifest: plan.manifest) == plan.reviewedDataDigest else { throw AIManagerError.sourceChanged }
        var result = try await eventLog.transaction("import") {
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            if plan.mode == .full {
                try await ensureWritersInactive([plan.source, paths.sharedRoot])
            }
            return try performImport(
                plan: plan, auth: current.data, decisions: decisions, setsDefaultAccount: false)
        }
        }
        // Importing an account again keeps its saved name, so the result shows it.
        result.account = named(result.account)
        return result
    }

    public func reviewExternalSetting(plan: ImportPlan, relativePath: String) throws -> ImportPlan {
        guard CoreSupport.settings.contains(relativePath),
              let index = plan.conflicts.firstIndex(where: { $0.relativePath == relativePath && $0.externalTarget != nil }) else {
            throw AIManagerError.invalidSource("No reviewed external setting exists at \(relativePath).")
        }
        let source = plan.source.appending(path: relativePath)
        let values = try source.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink == true else {
            throw AIManagerError.invalidSource(
                "Nested external links are not imported. Keep the shared \(relativePath) entry instead.")
        }
        let currentTarget = lexicalLinkTarget(source)
        guard currentTarget == plan.conflicts[index].externalTarget else { throw AIManagerError.sourceChanged }
        var reviewed = plan
        reviewed.conflicts[index].externalTargetBytes = try portableLogicalSize(source)
        reviewed.conflicts[index].importedDigest = try treeDigest(source)
        return reviewed
    }

    public func switchDefault(to accountID: UUID, allowRunningDroid: Bool = false) async throws -> SwitchResult {
        try await eventLog.transaction("switch") {
        if try providerStore.contains(accountID) { return try providerStore.makeDefault(accountID) }
        if try claudeProfiles.accounts().contains(where: { $0.id == accountID }) {
            return try claudeProfiles.makeDefault(accountID)
        }
        return try await lock.withAsyncLock {
            try ensureNoRecovery()
            let registry = try loadRegistry()
            guard let selected = registry.accounts.first(where: { $0.id == accountID }) else {
                throw AIManagerError.accountNotFound
            }
            if selected.identity.providerID == .droid {
                return try switchDroidAccount(to: accountID, allowRunning: allowRunningDroid)
            }
            if selected.identity.providerID == .grokBuild {
                try grokProvider.validateManagedCredential(selected)
                return try performGrokSwitch(to: accountID)
            }
            try provider.validateManagedCredential(selected)
            return try performSwitch(to: accountID)
        }
        }
    }

    func adoptLiveAccount() async throws -> ImportResult {
        let plan = try await makeImportPlan(
            source: paths.defaultHome, mode: .authOnly, allowApplicationSupportSource: false)
        guard plan.conflicts.isEmpty else { throw AIManagerError.credentialConflict }
        let current = provider.inspect(home: paths.defaultHome)
        guard current.support == .supportedChatGPT,
              current.digest == plan.sourceAuthDigest else { throw AIManagerError.sourceChanged }
        return try await lock.withAsyncLock {
            try ensureNoRecovery()
            // Re-read the removed list here: a delete can land while the import plan was awaited.
            guard let identity = current.identity, !isRemoved(identity),
                  try !loadRegistry().accounts.contains(where: { provider.sameIdentity($0.identity, identity) }) else {
                throw AIManagerError.operationFailed("The account registry changed during live account adoption.")
            }
            return try performImport(
                plan: plan, auth: current.data, decisions: [:], setsDefaultAccount: true)
        }
    }

    private func inspectSource(_ selected: URL) -> DiscoveredSource {
        let home = CoreSupport.home(for: selected)
        let inspection = provider.inspect(home: selected)
        let settings = CoreSupport.settings.filter { CoreSupport.entryExists(home.appending(path: $0)) }
        let history = historySummary(in: home)
        return .init(
            id: CoreSupport.canonical(home).path,
            providerID: provider.id,
            path: home,
            identity: inspection.identity,
            support: inspection.support,
            settings: settings,
            history: history,
            inspectionError: inspection.error
        )
    }

    private func buildManifest(source: URL, mode: ImportMode) throws -> [ManifestEntry] {
        var result: [ManifestEntry] = []
        var count = 0
        let topLevel = try fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey], options: [])
        for url in topLevel.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let relative = url.lastPathComponent
            let category = classify(relative)
            let categorySelected = category == .credential || (mode == .full && [.setting, .transcript, .database].contains(category))
            if categorySelected {
                try appendManifest(url: url, relative: relative, source: source, category: category, count: &count, result: &result)
            } else {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                let disposition = values.isSymbolicLink == true && [.transcript, .historyIndex].contains(category)
                    ? "history symbolic links are not imported"
                    : category == .historyIndex
                        ? "Codex rebuilds this local projection from shared transcripts"
                        : "excluded top-level \(category.rawValue) data; descendants were not inspected"
                result.append(.init(relativePath: relative, category: category, byteCount: Int64(values.fileSize ?? 0), selected: false, disposition: disposition))
            }
        }
        if !result.contains(where: { $0.relativePath == "auth.json" }) { throw AIManagerError.invalidSource("auth.json is missing") }
        return result.sorted { $0.relativePath < $1.relativePath }
    }

    private func appendManifest(url: URL, relative: String, source: URL, category: DataCategory, count: inout Int, result: inout [ManifestEntry]) throws {
        count += 1
        guard count <= 500_000 else { throw AIManagerError.invalidSource("Selected data exceeds the 500,000-entry inspection limit.") }
        guard CoreSupport.safeRelativePath(relative) else { throw AIManagerError.unsafePath(relative) }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
        if values.isSymbolicLink == true {
            if category == .transcript {
                result.append(.init(
                    relativePath: relative, category: category,
                    byteCount: Int64(values.fileSize ?? 0), selected: false,
                    disposition: "history symbolic links are not imported"))
                return
            }
            guard let target = lexicalLinkTarget(url) else { throw AIManagerError.unsafePath("unreadable symbolic link \(relative)") }
            let external = !CoreSupport.isContained(target, by: source)
            result.append(.init(relativePath: relative, category: category, byteCount: Int64(values.fileSize ?? 0), selected: !external, disposition: external ? "external symbolic-link target requires explicit review" : "copy target content"))
            return
        }
        if values.isDirectory == true {
            let children = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey], options: [])
            if children.isEmpty { result.append(.init(relativePath: relative, category: category, byteCount: 0, selected: true, disposition: "import empty directory")) }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try appendManifest(url: child, relative: "\(relative)/\(child.lastPathComponent)", source: source, category: category, count: &count, result: &result)
            }
            return
        }
        guard values.isRegularFile == true else { throw AIManagerError.unsafePath("special file \(relative)") }
        let isSQLiteSidecar = category == .database && (relative.hasSuffix("-wal") || relative.hasSuffix("-shm"))
        result.append(.init(relativePath: relative, category: category, byteCount: Int64(values.fileSize ?? 0), selected: !isSQLiteSidecar, disposition: isSQLiteSidecar ? "included by the SQLite snapshot" : "import"))
    }

    private func classify(_ relativePath: String) -> DataCategory {
        let first = relativePath.split(separator: "/").first.map(String.init) ?? relativePath
        if first == "auth.json" { return .credential }
        if CoreSupport.settings.contains(first) { return .setting }
        if CoreSupport.historyDirectories.contains(first) { return .transcript }
        if CoreSupport.historyIndexes.contains(first) { return .historyIndex }
        if first.hasPrefix("goals") || first.hasPrefix("memories") { return .durableAuxiliary }
        if first.hasPrefix("logs_") || first.hasPrefix("queue_") || ["locks", "tmp", "queue", "runtime", "shell_snapshots"].contains(first) || first.hasSuffix(".sock") || first.hasSuffix(".pid") { return .runtime }
        if first.hasPrefix("state_") && (first.hasSuffix(".sqlite") || first.contains(".sqlite-")) || first.hasPrefix("thread_history_") && first.hasSuffix(".sqlite") { return .database }
        if ["packages", "logs", "cache", "models"].contains(first) { return .installation }
        if first.hasPrefix(".orca") { return .hostOwned }
        return .unknown
    }

    private func settingConflicts(source: URL) throws -> [SettingConflict] {
        var result: [SettingConflict] = []
        for relative in CoreSupport.settings {
            let imported = source.appending(path: relative)
            let shared = paths.sharedRoot.appending(path: relative)
            if let externalTarget = try firstExternalLink(imported, sourceRoot: source) {
                result.append(.init(relativePath: relative, importedDigest: "external-link-requires-review", sharedDigest: CoreSupport.entryExists(shared) ? "existing-shared-content" : "missing", externalTarget: externalTarget))
                continue
            }
            guard CoreSupport.entryExists(imported), CoreSupport.entryExists(shared) else { continue }
            try collectSettingConflicts(imported: imported, shared: shared, relative: relative, result: &result)
        }
        return result
    }

    private func collectSettingConflicts(imported: URL, shared: URL, relative: String, result: inout [SettingConflict]) throws {
        let importedValues = try imported.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let sharedValues = try shared.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if importedValues.isDirectory == true, importedValues.isSymbolicLink != true,
           sharedValues.isDirectory == true, sharedValues.isSymbolicLink != true {
            for child in try fileManager.contentsOfDirectory(at: imported, includingPropertiesForKeys: nil, options: []).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let sharedChild = shared.appending(path: child.lastPathComponent)
                guard CoreSupport.entryExists(sharedChild) else { continue }
                try collectSettingConflicts(imported: child, shared: sharedChild, relative: "\(relative)/\(child.lastPathComponent)", result: &result)
            }
            return
        }
        let importedDigest = try treeDigest(imported)
        let sharedDigest = try treeDigest(shared)
        if importedDigest != sharedDigest {
            result.append(.init(relativePath: relative, importedDigest: importedDigest, sharedDigest: sharedDigest))
        }
    }

    private func sourceMayBeChanging(_ source: URL) throws -> Bool {
        let lockNames = [".codex.lock", "codex.lock", "app-server.lock"]
        return lockNames.contains { fileManager.fileExists(atPath: source.appending(path: $0).path) }
    }

    private func reviewedDataDigest(
        source: URL, mode: ImportMode, authDigest: String, manifest: [ManifestEntry]
    ) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data(authDigest.utf8))
        guard mode == .full else { return hasher.finalize().map { String(format: "%02x", $0) }.joined() }
        for name in CoreSupport.settings {
            let entry = source.appending(path: name)
            if CoreSupport.entryExists(entry) { try updateSourceDigest(entry, relative: name, hasher: &hasher, depth: 0) }
        }
        hasher.update(data: Data(try transcriptFingerprint(source).utf8))
        for entry in manifest where entry.category == .database {
            let sourceEntry = source.appending(path: entry.relativePath)
            guard CoreSupport.entryExists(sourceEntry) else { throw AIManagerError.sourceChanged }
            hasher.update(data: Data(entry.relativePath.utf8))
            hasher.update(data: Data(try treeDigest(sourceEntry).utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func updateSourceDigest(_ url: URL, relative: String, hasher: inout SHA256, depth: Int) throws {
        guard depth < 64 else { throw AIManagerError.unsafePath("source tree depth exceeds 64") }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        hasher.update(data: Data(relative.utf8))
        if values.isSymbolicLink == true {
            guard let target = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else { throw AIManagerError.unsafePath("broken symbolic link \(relative)") }
            hasher.update(data: Data(target.utf8))
        } else if values.isDirectory == true {
            for child in try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: []).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try updateSourceDigest(child, relative: "\(relative)/\(child.lastPathComponent)", hasher: &hasher, depth: depth + 1)
            }
        } else if values.isRegularFile == true {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            while true {
                var ended = false
                try withAutoreleasePool {
                    guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { ended = true; return }
                    hasher.update(data: data)
                }
                if ended { break }
            }
        } else {
            throw AIManagerError.unsafePath("special file in reviewed settings")
        }
    }

    func performGrokImport(
        inspection: AuthInspection,
        source: URL,
        keepExistingCredential: Bool
    ) throws -> AccountRecord {
        guard inspection.support == .supportedOAuth,
              let identity = inspection.identity, identity.isResolved else {
            throw AIManagerError.invalidSource("Grok auth.json does not contain a supported OAuth session.")
        }
        var registry = try loadRegistry()
        let matching = registry.accounts.firstIndex {
            $0.identity.providerID == .grokBuild
                && grokProvider.sameIdentity($0.identity, identity)
        }
        let accountID = matching.map { registry.accounts[$0].id } ?? UUID()
        let destination = accountsRoot.appending(path: accountID.uuidString)
            .appending(path: "home", directoryHint: .isDirectory)
        let savedCredential = credentialFile(for: accountID, providerID: .grokBuild)
        let selectedInspection: AuthInspection
        if keepExistingCredential, let matching {
            selectedInspection = grokProvider.inspect(
                credentialFile: registry.accounts[matching].credentialFile)
            try grokProvider.validateManagedCredential(registry.accounts[matching])
        } else {
            selectedInspection = inspection
        }

        let operationID = UUID()
        let backup = paths.applicationSupport.appending(
            path: "backups/\(operationID.uuidString)", directoryHint: .isDirectory)
        let staging = paths.applicationSupport.appending(
            path: "staging/\(operationID.uuidString)/home", directoryHint: .isDirectory)
        var operation = RecoveryOperation(
            id: operationID,
            kind: "import-grok",
            phase: .prepared,
            source: source,
            destination: destination,
            backup: backup,
            touchedItems: [],
            registryAccountID: accountID,
            previousDefaultAccountID: registry.defaultAccountID(for: .grokBuild),
            registryCredentialDigest: selectedInspection.digest,
            previousAccount: matching.map { registry.accounts[$0] },
            setsDefaultAccount: false
        )
        try saveOperation(operation)
        try CoreSupport.privateDirectory(backup, fileManager: fileManager)
        if CoreSupport.entryExists(destination) {
            try copyPortable(
                destination,
                to: backup.appending(path: "account-home", directoryHint: .isDirectory))
        }
        operation.phase = .backedUp
        try saveOperation(operation)

        try CoreSupport.privateDirectory(staging, fileManager: fileManager)
        try CoreSupport.atomicWrite(
            selectedInspection.data,
            to: staging.appending(path: "auth.json"),
            fileManager: fileManager)
        operation.expectedDigest = try treeDigest(staging)
        operation.previousDigest = CoreSupport.entryExists(destination)
            ? try treeDigest(destination) : nil
        operation.phase = .staged
        try saveOperation(operation)
        try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: fileManager)
        try CoreSupport.publish(staging, replacing: destination, fileManager: fileManager)
        try faultInjector(.afterHomePublication)
        operation.phase = .published
        try saveOperation(operation)

        try replaceRecoverably(
            source: destination.appending(path: "auth.json"),
            destination: savedCredential,
            operation: &operation,
            backupName: "saved-credential.json")
        let saved = grokProvider.inspect(credentialFile: savedCredential)
        guard saved.support == .supportedOAuth,
              let savedIdentity = saved.identity,
              grokProvider.sameIdentity(identity, savedIdentity),
              saved.digest == selectedInspection.digest else {
            throw AIManagerError.credentialConflict
        }
        let verification = VerificationResult(
            state: .imported,
            checkedAt: Date(),
            detail: "Grok subscription OAuth and private destination passed the offline check.")
        let account = AccountRecord(
            id: accountID,
            identity: identity,
            credentialFile: savedCredential,
            home: destination,
            source: source,
            importedAt: matching.map { registry.accounts[$0].importedAt } ?? Date(),
            verification: verification,
            credentialDigest: saved.digest)
        if let matching { registry.accounts[matching] = account }
        else { registry.accounts.append(account) }
        try saveRegistry(registry)
        try faultInjector(.afterRegistryCommit)
        operation.phase = .registryCommitted
        try saveOperation(operation)
        try finishOperation(&operation)
        return account
    }

    private func performImport(
        plan: ImportPlan,
        auth: Data,
        decisions: [String: ConflictChoice],
        setsDefaultAccount: Bool
    ) throws -> ImportResult {
        var registry = try loadRegistry()
        let matching = registry.accounts.firstIndex { provider.sameIdentity($0.identity, plan.identity) }
        let keepExistingCredential = matching != nil && registry.accounts[matching!].credentialDigest != plan.sourceAuthDigest && decisions["auth.json"] == .keepShared
        if let matching, registry.accounts[matching].credentialDigest != plan.sourceAuthDigest,
           decisions["auth.json"] != .useImported, !keepExistingCredential { throw AIManagerError.credentialConflict }
        let accountID = matching.map { registry.accounts[$0].id } ?? plan.id
        let expectedDestination = matching.map { registry.accounts[$0].home }
            ?? accountsRoot.appending(path: accountID.uuidString)
                .appending(path: "home", directoryHint: .isDirectory)
        let expectedBackup = paths.applicationSupport
            .appending(path: "backups/\(plan.operationID.uuidString)", directoryHint: .isDirectory)
        guard accountID == plan.id,
              CoreSupport.sameLocation(plan.destination, expectedDestination),
              CoreSupport.sameLocation(plan.backup, expectedBackup),
              CoreSupport.sameLocation(plan.sharedDestination, paths.sharedRoot),
              plan.credentialDestination.standardizedFileURL.path
                == credentialFile(for: accountID).standardizedFileURL.path else {
            throw AIManagerError.unsafePath("an import destination changed after review")
        }
        let destination = expectedDestination
        let staging = paths.applicationSupport.appending(
            path: "staging/\(plan.operationID.uuidString)/home", directoryHint: .isDirectory)
        var operation = RecoveryOperation(id: plan.operationID, kind: "import", phase: .prepared, source: plan.source, destination: destination, backup: plan.backup, touchedItems: [], registryAccountID: matching.map { registry.accounts[$0].id } ?? plan.id, previousDefaultAccountID: registry.defaultAccountID, registryCredentialDigest: keepExistingCredential ? registry.accounts[matching!].credentialDigest : plan.sourceAuthDigest, previousAccount: matching.map { registry.accounts[$0] }, setsDefaultAccount: setsDefaultAccount)
        try saveOperation(operation)
        try CoreSupport.privateDirectory(plan.backup, fileManager: fileManager)
        _ = try fileManager.contentsOfDirectory(atPath: plan.backup.path)

        if fileManager.fileExists(atPath: destination.path) {
            let saved = plan.backup.appending(path: "account-home", directoryHint: .isDirectory)
            try fileManager.copyItem(at: destination, to: saved)
        }
        operation.phase = .backedUp
        try saveOperation(operation)

        if fileManager.fileExists(atPath: staging.deletingLastPathComponent().path) {
            try fileManager.removeItem(at: staging.deletingLastPathComponent())
        }
        if matching != nil, fileManager.fileExists(atPath: destination.path) {
            try CoreSupport.privateDirectory(staging.deletingLastPathComponent(), fileManager: fileManager)
            try fileManager.copyItem(at: destination, to: staging)
        } else {
            try CoreSupport.privateDirectory(staging, fileManager: fileManager)
        }
        let selectedAuth = keepExistingCredential
            ? try Data(contentsOf: registry.accounts[matching!].credentialFile)
            : auth
        try CoreSupport.atomicWrite(selectedAuth, to: staging.appending(path: "auth.json"), fileManager: fileManager)

        for entry in CoreSupport.settings + CoreSupport.sharedHistoryEntries {
            let target = paths.sharedRoot.appending(path: entry)
            if !fileManager.fileExists(atPath: target.path), CoreSupport.historyDirectories.contains(entry) {
                try CoreSupport.privateDirectory(target, fileManager: fileManager)
            }
            if fileManager.fileExists(atPath: target.path) {
                let link = staging.appending(path: entry)
                if !CoreSupport.entryExists(link) { try Links.create(at: link, to: target, fileManager: fileManager) }
            }
        }
        operation.phase = .staged
        try saveOperation(operation)

        var importedFiles = 1
        var importedChats = 0
        let reviewedExternal = plan.conflicts.filter { $0.externalTargetBytes != nil && decisions[$0.relativePath] == .useImported }.map(\.relativePath)
        var unresolved = plan.mode == .full ? plan.manifest.filter { entry in
            !entry.selected && !reviewedExternal.contains { entry.relativePath == $0 || entry.relativePath.hasPrefix($0 + "/") }
        }.map { "\($0.relativePath): \($0.disposition)" } : []
        if plan.mode == .full {
            for setting in CoreSupport.settings where CoreSupport.entryExists(plan.source.appending(path: setting)) {
                let source = plan.source.appending(path: setting)
                let destination = paths.sharedRoot.appending(path: setting)
                let externalConflict = plan.conflicts.first { $0.relativePath == setting && $0.externalTarget != nil }
                if externalConflict != nil, decisions[setting] == .keepShared {
                    if !CoreSupport.entryExists(destination) { unresolved.append("\(setting): kept shared choice, but the shared entry is missing") }
                    continue
                }
                let linkedDigest: String?
                if externalConflict != nil {
                    linkedDigest = try treeDigest(source)
                    try copyPortable(source, to: operation.backup.appending(path: "linked-source/\(setting)"))
                } else { linkedDigest = nil }
                importedFiles += try mergeSetting(
                    source: source,
                    destination: destination,
                    relative: setting,
                    rootChoice: externalConflict.flatMap { _ in decisions[setting] },
                    decisions: decisions,
                    operation: &operation
                )
                if let linkedDigest, try treeDigest(source) != linkedDigest { throw AIManagerError.sourceChanged }
                if !CoreSupport.entryExists(staging.appending(path: setting)) {
                    try Links.create(at: staging.appending(path: setting), to: destination, fileManager: fileManager)
                }
            }
            try faultInjector(.duringHistoryCopy)
            let merge = try mergeHistory(from: plan.source, operation: &operation)
            importedChats = merge.imported
            importedFiles += merge.imported
            unresolved += merge.unresolved
            let databases = plan.manifest.filter { $0.category == .database && $0.selected && !$0.relativePath.contains("-wal") && !$0.relativePath.contains("-shm") }
            var databaseOutputs: [String: URL] = [:]
            for database in databases {
                let source = plan.source.appending(path: database.relativePath)
                let output = staging.appending(path: URL(fileURLWithPath: database.relativePath).lastPathComponent)
                do {
                    try SQLiteSupport.snapshot(source: source, destination: output)
                    try copyPortable(output, to: operation.backup.appending(path: "databases/\(database.relativePath)"))
                    databaseOutputs[database.relativePath] = output
                } catch {
                    if CoreSupport.entryExists(output) { try? fileManager.removeItem(at: output) }
                    unresolved.append("\(database.relativePath): database snapshot failed (\(error.localizedDescription))")
                }
            }
            let projectionDatabase = databaseOutputs
                .filter { $0.key.hasPrefix("thread_history_") && $0.key.hasSuffix(".sqlite") }
                .sorted { $0.key < $1.key }
                .first?.value
            for database in databases {
                guard let output = databaseOutputs[database.relativePath] else { continue }
                do {
                    let summary = try SQLiteSupport.rebaseRecognizedRolloutPaths(
                        database: output,
                        sourceHome: plan.source,
                        destinationHome: destination,
                        transcriptDestinations: merge.destinations,
                        projectionDatabase: projectionDatabase
                    )
                    if summary.excludedThreadCount > 0 {
                        unresolved.append("\(database.relativePath): excluded \(summary.excludedThreadCount) index rows without a retained transcript or complete projection")
                    }
                    if summary.unresolvedDatabaseOnlyThreadCount > 0 {
                        let backup = operation.backup.appending(path: "databases/\(database.relativePath)")
                        unresolved.append(
                            "\(database.relativePath): \(summary.unresolvedDatabaseOnlyThreadCount) database-only paginated histories "
                            + "were preserved at \(backup.path) but omitted from the active index because Codex requires rollout files"
                        )
                    }
                    importedFiles += 1
                } catch {
                    if CoreSupport.entryExists(output) { try? fileManager.removeItem(at: output) }
                    unresolved.append("\(database.relativePath): unsupported or busy database (\(error.localizedDescription))")
                }
            }
            guard try reviewedDataDigest(
                source: plan.source, mode: plan.mode, authDigest: plan.sourceAuthDigest,
                manifest: plan.manifest) == plan.reviewedDataDigest else {
                throw AIManagerError.sourceChanged
            }
        }

        // The home links to the shared Codex folder; hash the links, never the shared data behind them.
        operation.expectedDigest = try treeDigest(staging, keepLinks: true)
        operation.previousDigest = fileManager.fileExists(atPath: destination.path) ? try treeDigest(destination, keepLinks: true) : nil
        try saveOperation(operation)
        try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: fileManager)
        try CoreSupport.publish(staging, replacing: destination, fileManager: fileManager)
        try faultInjector(.afterHomePublication)
        operation.phase = .published
        try saveOperation(operation)

        let savedCredential = plan.credentialDestination
        try replaceRecoverably(
            source: destination.appending(path: "auth.json"),
            destination: savedCredential,
            operation: &operation,
            backupName: "saved-credential.json"
        )
        let savedInspection = provider.inspect(credentialFile: savedCredential)
        guard savedInspection.support == .supportedChatGPT,
              let savedIdentity = savedInspection.identity,
              provider.sameIdentity(plan.identity, savedIdentity),
              savedInspection.digest == (keepExistingCredential
                ? registry.accounts[matching!].credentialDigest : plan.sourceAuthDigest) else {
            throw AIManagerError.credentialConflict
        }

        let verification = VerificationResult(state: .imported, checkedAt: Date(), detail: "Credential format and private destination passed the offline check.")
        let account = AccountRecord(
            id: accountID,
            identity: plan.identity,
            credentialFile: savedCredential,
            home: destination,
            source: plan.source,
            importedAt: matching.map { registry.accounts[$0].importedAt } ?? Date(),
            verification: verification,
            credentialDigest: keepExistingCredential ? registry.accounts[matching!].credentialDigest : plan.sourceAuthDigest
        )
        if let matching { registry.accounts[matching] = account } else { registry.accounts.append(account) }
        if setsDefaultAccount {
            guard CoreSupport.sameLocation(plan.source, paths.defaultHome) else {
                throw AIManagerError.unsafePath("Only the live Codex home can be adopted as default.")
            }
            let live = provider.inspect(home: paths.defaultHome)
            guard live.support == .supportedChatGPT,
                  let liveIdentity = live.identity,
                  provider.sameIdentity(account.identity, liveIdentity),
                  live.digest == account.credentialDigest else {
                throw AIManagerError.sourceChanged
            }
            registry.defaultAccountID = accountID
        }
        try saveRegistry(registry)
        try faultInjector(.afterRegistryCommit)
        operation.phase = .registryCommitted
        try saveOperation(operation)
        try finishOperation(&operation)
        return .init(account: account, backup: plan.backup, importedFiles: importedFiles, importedChats: importedChats, unresolved: unresolved, verification: verification)
    }

    func performSwitch(
        to accountID: UUID,
        captureOutgoingCredential: Bool = true,
        refreshOnly: Bool = false
    ) throws -> SwitchResult {
        var registry = try loadRegistry()
        guard let requested = registry.accounts.first(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        try provider.validateManagedCredential(requested)

        let defaultAuth = paths.defaultHome.appending(path: "auth.json")
        let outgoingFileDigest = try credentialFingerprintIfPresent(defaultAuth)
        let outgoingInspection = provider.inspect(home: paths.defaultHome)
        if refreshOnly {
            guard registry.defaultAccountID == accountID,
                  outgoingInspection.support == .missingAuth || outgoingInspection.identity.map({
                      provider.sameIdentity(requested.identity, $0)
                  }) == true else { throw AIManagerError.credentialConflict }
        }
        var registeredOutgoingIndex: Int?
        var registeredOutgoingInspection: AuthInspection?
        if captureOutgoingCredential,
           outgoingInspection.support == .supportedChatGPT,
           let identity = outgoingInspection.identity, identity.isResolved {
            if let currentID = registry.defaultAccountID(for: .codex),
               let index = registry.accounts.firstIndex(where: {
                   $0.id == currentID && $0.identity.providerID == .codex
               }) {
                guard provider.sameIdentity(registry.accounts[index].identity, identity) else {
                    throw AIManagerError.credentialConflict
                }
                registeredOutgoingIndex = index
            } else {
                registeredOutgoingIndex = registry.accounts.firstIndex(where: { provider.sameIdentity($0.identity, identity) })
            }
            if let index = registeredOutgoingIndex {
                let saved = provider.inspect(credentialFile: registry.accounts[index].credentialFile)
                guard saved.support == .supportedChatGPT, let savedIdentity = saved.identity,
                      provider.sameIdentity(registry.accounts[index].identity, savedIdentity) else { throw AIManagerError.credentialConflict }
                let baseline = registry.accounts[index].credentialDigest
                let savedChanged = saved.digest != baseline
                if savedChanged, outgoingInspection.digest != saved.digest {
                    throw AIManagerError.credentialConflict
                }
                registeredOutgoingInspection = saved
            }
        }
        let id = UUID()
        let backup = paths.applicationSupport.appending(path: "backups/\(id.uuidString)", directoryHint: .isDirectory)
        let originallySelected = requested
        var operation = RecoveryOperation(id: id, kind: "switch", phase: .prepared, source: originallySelected.credentialFile, destination: defaultAuth, backup: backup, touchedItems: [], previousDigest: outgoingFileDigest, registryAccountID: accountID, previousDefaultAccountID: registry.defaultAccountID ?? registeredOutgoingIndex.map { registry.accounts[$0].id })
        try saveOperation(operation)
        try CoreSupport.privateDirectory(backup, fileManager: fileManager)
        if fileManager.fileExists(atPath: defaultAuth.path) {
            let saved = backup.appending(path: "auth.json")
            try copyPortable(defaultAuth, to: saved)
        }
        operation.phase = .backedUp
        try saveOperation(operation)
        if let outgoingIndex = registeredOutgoingIndex, let saved = registeredOutgoingInspection {
            let baseline = registry.accounts[outgoingIndex].credentialDigest
            let defaultChanged = outgoingInspection.digest != baseline
            let savedChanged = saved.digest != baseline
            if defaultChanged, !savedChanged {
                operation.previousAccount = registry.accounts[outgoingIndex]
                try replaceRecoverably(source: defaultAuth, destination: registry.accounts[outgoingIndex].credentialFile, operation: &operation, backupName: "outgoing-saved-auth.json")
                registry.accounts[outgoingIndex].credentialDigest = outgoingInspection.digest
            } else if savedChanged {
                registry.accounts[outgoingIndex].credentialDigest = saved.digest
            }
            registry.defaultAccountID = registry.accounts[outgoingIndex].id
            try saveOperation(operation)
        } else if captureOutgoingCredential,
                  outgoingInspection.support == .supportedChatGPT,
                  let identity = outgoingInspection.identity, identity.isResolved {
                let outgoingID = UUID()
                let outgoingHome = paths.applicationSupport.appending(path: "accounts/\(outgoingID.uuidString)/home")
                try createManagedHome(auth: outgoingInspection.data, at: outgoingHome)
                let outgoingCredential = credentialFile(for: outgoingID)
                try replaceRecoverably(source: defaultAuth, destination: outgoingCredential, operation: &operation, backupName: "captured-outgoing-auth.json")
                registry.accounts.append(.init(id: outgoingID, identity: identity, credentialFile: outgoingCredential, home: outgoingHome, source: paths.defaultHome, importedAt: Date(), verification: .init(state: .imported, checkedAt: Date(), detail: "Captured before changing the default account."), credentialDigest: outgoingInspection.digest))
                registry.defaultAccountID = outgoingID
                operation.previousDefaultAccountID = outgoingID
            try saveOperation(operation)
        }

        guard let incomingIndex = registry.accounts.firstIndex(where: { $0.id == accountID }) else { throw AIManagerError.accountNotFound }
        let incoming = registry.accounts[incomingIndex]
        let incomingInspection = provider.inspect(credentialFile: incoming.credentialFile)
        guard incomingInspection.support == .supportedChatGPT, let incomingIdentity = incomingInspection.identity,
              provider.sameIdentity(incoming.identity, incomingIdentity) else { throw AIManagerError.credentialConflict }
        if registry.defaultAccountID == accountID, outgoingInspection.digest == incomingInspection.digest {
            try saveRegistry(registry)
            try finishOperation(&operation)
            return .init(accountID: accountID, backup: backup, previousAccountID: accountID)
        }
        operation.expectedDigest = incomingInspection.digest
        try saveOperation(operation)
        try CoreSupport.atomicWrite(incomingInspection.data, to: defaultAuth, fileManager: fileManager) {
            guard try credentialFingerprintIfPresent(defaultAuth) == outgoingFileDigest else { throw AIManagerError.sourceChanged }
        }
        try faultInjector(.afterDefaultCredentialPublication)
        operation.phase = .published
        try saveOperation(operation)
        guard provider.inspect(home: paths.defaultHome).digest == incomingInspection.digest else {
            throw AIManagerError.operationFailed("The committed default credential did not verify.")
        }
        let previous = registry.defaultAccountID
        registry.defaultAccountID = accountID
        registry.accounts[incomingIndex].lastUsedAt = Date()
        try saveRegistry(registry)
        try faultInjector(.afterRegistryCommit)
        operation.phase = .registryCommitted
        try saveOperation(operation)
        try finishOperation(&operation)
        return .init(accountID: accountID, backup: backup, previousAccountID: previous)
    }

    func performGrokSwitch(
        to accountID: UUID,
        captureOutgoingCredential: Bool = true,
        refreshOnly: Bool = false
    ) throws -> SwitchResult {
        var registry = try loadRegistry()
        guard let requested = registry.accounts.first(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        try grokProvider.validateManagedCredential(requested)

        let liveAuth = paths.grokHome.appending(path: "auth.json")
        let outgoingFileDigest = try credentialFingerprintIfPresent(liveAuth)
        let outgoingInspection = grokProvider.inspect(home: paths.grokHome)
        if refreshOnly {
            guard registry.defaultAccountID(for: .grokBuild) == accountID,
                  outgoingInspection.support == .missingAuth || outgoingInspection.identity.map({
                      grokProvider.sameIdentity(requested.identity, $0)
                  }) == true else { throw AIManagerError.credentialConflict }
        }
        var registeredOutgoingIndex: Int?
        var registeredOutgoingInspection: AuthInspection?
        if captureOutgoingCredential,
           outgoingInspection.support == .supportedOAuth,
           let identity = outgoingInspection.identity, identity.isResolved {
            if let currentID = registry.defaultAccountID(for: .grokBuild),
               let index = registry.accounts.firstIndex(where: {
                   $0.id == currentID && $0.identity.providerID == .grokBuild
               }) {
                guard grokProvider.sameIdentity(registry.accounts[index].identity, identity) else {
                    throw AIManagerError.credentialConflict
                }
                registeredOutgoingIndex = index
            } else {
                registeredOutgoingIndex = registry.accounts.firstIndex {
                    $0.identity.providerID == .grokBuild
                        && grokProvider.sameIdentity($0.identity, identity)
                }
            }
            if let index = registeredOutgoingIndex {
                let saved = grokProvider.inspect(
                    credentialFile: registry.accounts[index].credentialFile)
                guard saved.support == .supportedOAuth,
                      let savedIdentity = saved.identity,
                      grokProvider.sameIdentity(registry.accounts[index].identity, savedIdentity) else {
                    throw AIManagerError.credentialConflict
                }
                let baseline = registry.accounts[index].credentialDigest
                if saved.digest != baseline, outgoingInspection.digest != saved.digest {
                    throw AIManagerError.credentialConflict
                }
                registeredOutgoingInspection = saved
            }
        }

        let operationID = UUID()
        let backup = paths.applicationSupport.appending(
            path: "backups/\(operationID.uuidString)", directoryHint: .isDirectory)
        let previousDefault = registry.defaultAccountID(for: .grokBuild)
        var operation = RecoveryOperation(
            id: operationID,
            kind: "switch-grok",
            phase: .prepared,
            source: requested.credentialFile,
            destination: liveAuth,
            backup: backup,
            touchedItems: [],
            previousDigest: outgoingFileDigest,
            registryAccountID: accountID,
            previousDefaultAccountID: previousDefault)
        try saveOperation(operation)
        try CoreSupport.privateDirectory(backup, fileManager: fileManager)
        if CoreSupport.entryExists(liveAuth) {
            try copyPortable(liveAuth, to: backup.appending(path: "auth.json"))
        }
        operation.phase = .backedUp
        try saveOperation(operation)

        if let outgoingIndex = registeredOutgoingIndex,
           let saved = registeredOutgoingInspection {
            let baseline = registry.accounts[outgoingIndex].credentialDigest
            let liveChanged = outgoingInspection.digest != baseline
            let savedChanged = saved.digest != baseline
            if liveChanged, !savedChanged {
                operation.previousAccount = registry.accounts[outgoingIndex]
                try replaceRecoverably(
                    source: liveAuth,
                    destination: registry.accounts[outgoingIndex].credentialFile,
                    operation: &operation,
                    backupName: "outgoing-saved-auth.json")
                registry.accounts[outgoingIndex].credentialDigest = outgoingInspection.digest
            } else if savedChanged {
                registry.accounts[outgoingIndex].credentialDigest = saved.digest
            }
            try saveOperation(operation)
            try saveRegistry(registry)
        } else if captureOutgoingCredential,
                  outgoingInspection.support == .supportedOAuth,
                  let identity = outgoingInspection.identity, identity.isResolved {
            let outgoingID = UUID()
            let outgoingHome = accountsRoot.appending(path: outgoingID.uuidString)
                .appending(path: "home", directoryHint: .isDirectory)
            try createManagedGrokHome(auth: outgoingInspection.data, at: outgoingHome)
            let outgoingCredential = credentialFile(for: outgoingID, providerID: .grokBuild)
            try replaceRecoverably(
                source: liveAuth,
                destination: outgoingCredential,
                operation: &operation,
                backupName: "captured-outgoing-auth.json")
            registry.accounts.append(.init(
                id: outgoingID,
                identity: identity,
                credentialFile: outgoingCredential,
                home: outgoingHome,
                source: paths.grokHome,
                importedAt: Date(),
                verification: .init(
                    state: .imported,
                    checkedAt: Date(),
                    detail: "Captured before changing the selected Grok account."),
                credentialDigest: outgoingInspection.digest))
            try saveRegistry(registry)
        }

        guard let incomingIndex = registry.accounts.firstIndex(where: { $0.id == accountID }) else {
            throw AIManagerError.accountNotFound
        }
        let incoming = registry.accounts[incomingIndex]
        let incomingInspection = grokProvider.inspect(credentialFile: incoming.credentialFile)
        guard incomingInspection.support == .supportedOAuth,
              let incomingIdentity = incomingInspection.identity,
              grokProvider.sameIdentity(incoming.identity, incomingIdentity) else {
            throw AIManagerError.credentialConflict
        }
        if registry.defaultAccountID(for: .grokBuild) == accountID,
           outgoingInspection.digest == incomingInspection.digest {
            try finishOperation(&operation)
            return .init(
                accountID: accountID,
                backup: backup,
                previousAccountID: accountID)
        }
        operation.expectedDigest = incomingInspection.digest
        try saveOperation(operation)
        try CoreSupport.atomicWrite(incomingInspection.data, to: liveAuth, fileManager: fileManager) {
            guard try credentialFingerprintIfPresent(liveAuth) == outgoingFileDigest else { throw AIManagerError.sourceChanged }
        }
        try faultInjector(.afterDefaultCredentialPublication)
        operation.phase = .published
        try saveOperation(operation)
        guard grokProvider.inspect(home: paths.grokHome).digest == incomingInspection.digest else {
            throw AIManagerError.operationFailed("The committed Grok credential did not verify.")
        }
        registry.setDefaultAccountID(accountID, for: .grokBuild)
        registry.accounts[incomingIndex].lastUsedAt = Date()
        try saveRegistry(registry)
        try faultInjector(.afterRegistryCommit)
        operation.phase = .registryCommitted
        try saveOperation(operation)
        try finishOperation(&operation)
        return .init(
            accountID: accountID,
            backup: backup,
            previousAccountID: previousDefault)
    }

    private func createManagedHome(auth: Data, at home: URL) throws {
        try CoreSupport.privateDirectory(home, fileManager: fileManager)
        try CoreSupport.atomicWrite(auth, to: home.appending(path: "auth.json"), fileManager: fileManager)
        for entry in CoreSupport.settings + CoreSupport.sharedHistoryEntries {
            let target = paths.sharedRoot.appending(path: entry)
            guard fileManager.fileExists(atPath: target.path) else { continue }
            try Links.create(at: home.appending(path: entry), to: target, fileManager: fileManager)
        }
    }

    private func createManagedGrokHome(auth: Data, at home: URL) throws {
        try CoreSupport.privateDirectory(home, fileManager: fileManager)
        try CoreSupport.atomicWrite(
            auth, to: home.appending(path: "auth.json"), fileManager: fileManager)
    }
}
