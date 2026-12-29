import Foundation

extension AccountManager {
    private struct RecoveryTarget {
        var destination: URL
        var backup: URL?
        var previousDigest: String?
        /// An imported Codex home: its digest hashes links to the shared folder as links.
        var keepLinks = false
    }

    public func recover(allowRunningDroid: Bool = false) async throws -> [RecoveryResult] {
        defer { purgeDeletedSignInsIfDue() }
        return try await eventLog.transaction("rollback") {
        try await lock.withAsyncLock {
            let reviewed = try pendingOperations()
            if reviewed.contains(where: touchesDroidLive) {
                try guardDroidProcesses(allowRunning: allowRunningDroid)
            }
            let reviewedHomes = try Dictionary(uniqueKeysWithValues: reviewed.map { operation in
                (operation.id, Set(try affectedRecoveryHomes(operation).map { CoreSupport.canonical($0).path }))
            })
            try await ensureWritersInactive(reviewed.flatMap { try affectedRecoveryHomes($0) })
            let current = try pendingOperations()
            guard Set(current.map(\.id)) == Set(reviewed.map(\.id)) else {
                throw AIManagerError.sourceChanged
            }
            for operation in current {
                let homes = Set(try affectedRecoveryHomes(operation).map { CoreSupport.canonical($0).path })
                guard homes == reviewedHomes[operation.id] else { throw AIManagerError.sourceChanged }
            }
            return try current.map { operation in
                if touchesDroidLive(operation) {
                    return try droidProvider.withWriteLock(home: paths.droidHome) { try recoverOperation(operation) }
                }
                return try recoverOperation(operation)
            }
        }
        }
    }

    public func resolveRecoveryConflict(
        operationID: UUID,
        choice: RecoveryConflictChoice,
        allowRunningDroid: Bool = false
    ) async throws -> RecoveryResult {
        defer { purgeDeletedSignInsIfDue() }
        return try await lock.withAsyncLock {
            guard let operation = try pendingOperations().first(where: { $0.id == operationID }) else {
                throw AIManagerError.operationFailed("Recovery operation not found.")
            }
            guard operation.phase == .conflicted else {
                throw AIManagerError.operationFailed("Recovery operation is not conflicted.")
            }
            let affectedHomes = try affectedRecoveryHomes(operation)
            try await ensureWritersInactive(affectedHomes)
            guard let current = try pendingOperations().first(where: { $0.id == operationID }) else {
                throw AIManagerError.operationFailed("Recovery operation not found.")
            }
            guard current.phase == .conflicted else {
                throw AIManagerError.operationFailed("Recovery operation is not conflicted.")
            }
            let reviewedHomes = Set(affectedHomes.map { CoreSupport.canonical($0).path })
            let currentHomes = Set(try affectedRecoveryHomes(current).map { CoreSupport.canonical($0).path })
            guard currentHomes == reviewedHomes else { throw AIManagerError.sourceChanged }
            if touchesDroidLive(current) {
                try guardDroidProcesses(allowRunning: allowRunningDroid)
                return try droidProvider.withWriteLock(home: paths.droidHome) {
                    try resolveRecoveryConflict(current, choice: choice)
                }
            }
            return try resolveRecoveryConflict(current, choice: choice)
        }
    }

    private var transactionsURL: URL { paths.applicationSupport.appending(path: "transactions", directoryHint: .isDirectory) }

    private func operationItemsURL(_ id: UUID) -> URL {
        transactionsURL.appending(path: "\(id.uuidString).items", directoryHint: .isDirectory)
    }

    func pendingOperations() throws -> [RecoveryOperation] {
        guard CoreSupport.entryExists(transactionsURL) else { return [] }
        try requireRecoveryDirectory(paths.applicationSupport)
        try requireRecoveryDirectory(transactionsURL)
        return try fileManager.contentsOfDirectory(at: transactionsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard var operation = try readJournal(at: url) else { return nil }
                if operation.phase == .completed || operation.phase == .rolledBack {
                    retireJournal(at: url)
                    return nil
                }
                let itemRoot = operationItemsURL(operation.id)
                if fileManager.fileExists(atPath: itemRoot.path) {
                    do {
                        let items = try fileManager.contentsOfDirectory(at: itemRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                            .filter { $0.pathExtension == "json" }
                            .sorted { $0.lastPathComponent < $1.lastPathComponent }
                            .map { try decoder.decode(RecoveryItem.self, from: Data(contentsOf: $0)) }
                        operation.touchedItems = (operation.touchedItems ?? []) + items
                    } catch {
                        guard let current = try readJournal(at: url),
                              current.phase != .completed, current.phase != .rolledBack else { return nil }
                        throw error
                    }
                }
                return operation
            }
    }

    private var retainedJournals: URL { transactionsURL.appending(path: "retained-backups", directoryHint: .isDirectory) }

    private func readJournal(at url: URL) throws -> RecoveryOperation? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil } // A writer retired this header after the directory was listed.
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw AIManagerError.unsafePath(url.path) }
        let operation = try decoder.decode(RecoveryOperation.self, from: file.readToEnd() ?? Data())
        guard url.lastPathComponent == "\(operation.id.uuidString).json" else { throw AIManagerError.unsafePath(url.path) }
        return operation
    }

    private func requireRecoveryDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw AIManagerError.unsafePath(url.path) }
    }

    private func backupDirectoryID(_ id: UUID) -> String? {
        let root = paths.applicationSupport.appending(path: "backups")
        guard (try? requireRecoveryDirectory(root)) != nil else { return nil }
        let backup = root.appending(path: id.uuidString)
        var info = stat()
        guard lstat(backup.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              !CoreSupport.entryExists(backup.appending(path: "recovery-conflict")),
              !CoreSupport.entryExists(backup.appending(path: "interrupted-staging")) else { return nil }
        return "\(info.st_dev)-\(info.st_ino)-\(info.st_birthtimespec.tv_sec)-\(info.st_birthtimespec.tv_nsec)"
    }

    private func retireJournal(at header: URL) {
        do {
            try lock.withLock {
                try requireRecoveryDirectory(paths.applicationSupport)
                try requireRecoveryDirectory(transactionsURL)
                guard let operation = try readJournal(at: header),
                      operation.phase == .completed || operation.phase == .rolledBack else { return }
                let items = operationItemsURL(operation.id)
                if CoreSupport.entryExists(items) { try fileManager.removeItem(at: items) }
                if operation.phase == .completed, operation.retainedBackupDirectoryID != nil {
                    try CoreSupport.privateDirectory(retainedJournals, fileManager: fileManager)
                    try fileManager.moveItem(at: header, to: retainedJournals.appending(path: header.lastPathComponent))
                } else {
                    // Older terminal journals do not distinguish conflict copies explicitly kept by the user.
                    try fileManager.removeItem(at: header)
                }
            }
        } catch {
            eventLog.record(.warn, area: "recovery", event: "journal_retirement_deferred", message: EventLog.errorName(error), dedupe: true)
        }
    }

    func pruneRecoveryBackupsIfDue() {
        guard nextRecoveryBackupPrune <= Date(), CoreSupport.entryExists(retainedJournals) else { return }
        do {
            try lock.withLock {
                try requireRecoveryDirectory(paths.applicationSupport)
                try requireRecoveryDirectory(transactionsURL)
                // A pending journal can refer to another operation's files. Defer the entire pass.
                guard try !fileManager.contentsOfDirectory(atPath: transactionsURL.path).contains(where: { $0.hasSuffix(".json") }) else { return }
                nextRecoveryBackupPrune = Date().addingTimeInterval(24 * 60 * 60)
                try pruneRecoveryBackups()
            }
        } catch {
            eventLog.record(.warn, area: "recovery", event: "backup_prune_failed", message: EventLog.errorName(error))
        }
    }

    private func pruneRecoveryBackups() throws {
        try requireRecoveryDirectory(retainedJournals)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let receipts = try fileManager.contentsOfDirectory(at: retainedJournals, includingPropertiesForKeys: Array(keys))
        var candidates: [(receipt: URL, operation: RecoveryOperation, identity: String, date: Date)] = []
        for receipt in receipts {
            let values = try receipt.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let date = values.contentModificationDate, receipt.pathExtension == "json" else { continue }
            guard let operation = try readJournal(at: receipt),
                  operation.phase == .completed, isInternalBackup(operation),
                  let identity = operation.retainedBackupDirectoryID else { continue }
            if identity == backupDirectoryID(operation.id) {
                candidates.append((receipt, operation, identity, date))
            } else if !CoreSupport.entryExists(operation.backup) {
                try fileManager.removeItem(at: receipt)
            }
        }
        let cutoff = Date().addingTimeInterval(-14 * 24 * 60 * 60)
        for candidate in candidates.sorted(by: { ($0.date, $0.receipt.path) > ($1.date, $1.receipt.path) }).dropFirst(5)
            where candidate.date < cutoff {
            guard candidate.identity == backupDirectoryID(candidate.operation.id) else { continue }
            try fileManager.removeItem(at: candidate.operation.backup)
            try fileManager.removeItem(at: candidate.receipt)
        }
    }

    /// Once a day (delete runs it at once): drops every saved copy of a deleted account's sign-in. Usage stats stay.
    func purgeDeletedSignInsIfDue() {
        // The purge does nothing while a recovery is pending, so it stays due until then.
        guard nextSignInPurge <= Date(), (try? pendingOperations().isEmpty) == true else { return }
        nextSignInPurge = Date().addingTimeInterval(24 * 60 * 60)
        do { _ = try purgeDeletedSignIns() } catch {
            nextSignInPurge = .distantPast
            eventLog.record(.warn, area: "delete", event: "sign_in_purge_failed", message: EventLog.errorName(error))
        }
    }

    /// Deleting an account removes all of its sign-in material: the saved credential, recovery backups of
    /// switches that touched it, and import backups that hold its login. Only Switch's own credential and
    /// backup folders are read, and nothing runs while a recovery is pending. Returns the removed names.
    @discardableResult
    func purgeDeletedSignIns() throws -> [String] {
        try lock.withLock {
            guard try pendingOperations().isEmpty else { return [] }
            let registry = try loadRegistry()
            let live = Set(registry.accounts.map(\.id) + (try claudeProfiles.accounts()).map(\.id)
                + (try providerStore.accounts()).map(\.id))
            var removed: [String] = []
            func remove(_ url: URL) throws {
                try fileManager.removeItem(at: url)
                removed.append(url.lastPathComponent)
            }
            // A saved credential whose account is gone.
            for providerID in [ProviderID.codex, .grokBuild, .droid] {
                let store = credentialFile(for: UUID(), providerID: providerID).deletingLastPathComponent()
                for name in (try? fileManager.contentsOfDirectory(atPath: store.path)) ?? [] {
                    let stem = providerID == .droid ? name : (name as NSString).deletingPathExtension
                    guard let id = UUID(uuidString: stem), !live.contains(id),
                          credentialFile(for: id, providerID: providerID).lastPathComponent == name else { continue }
                    try remove(credentialFile(for: id, providerID: providerID))
                }
            }
            // A kept switch or refresh backup that holds the live bytes of an account that is gone.
            let backups = paths.applicationSupport.appending(path: "backups", directoryHint: .isDirectory)
            if CoreSupport.entryExists(backups) { try requireRecoveryDirectory(backups) }
            var tracked = Set<String>()
            if CoreSupport.entryExists(retainedJournals) {
                try requireRecoveryDirectory(retainedJournals)
                for receipt in try fileManager.contentsOfDirectory(at: retainedJournals, includingPropertiesForKeys: nil)
                where receipt.pathExtension == "json" {
                    guard let operation = try readJournal(at: receipt) else { continue }
                    tracked.insert(operation.id.uuidString)
                    let owners: [UUID?]
                    switch operation.kind {
                    case "switch-droid": owners = [operation.previousDefaultAccountID]
                    case "import-droid": owners = [operation.registryAccountID]
                    default: owners = [operation.registryAccountID, operation.previousDefaultAccountID, operation.previousAccount?.id]
                    }
                    guard owners.contains(where: { $0.map { !live.contains($0) } ?? false }) else { continue }
                    let backup = backups.appending(path: operation.id.uuidString, directoryHint: .isDirectory)
                    if CoreSupport.sameLocation(operation.backup, backup), CoreSupport.entryExists(backup) { try remove(backup) }
                    try fileManager.removeItem(at: receipt)
                }
            }
            // An import or delete backup (no receipt) that holds a deleted login.
            let deleted = Set(removedLogins())
            let droidKeychainName = "auth.v2.loginkeychain"
            var liveDroidHomes = registry.accounts.filter { $0.identity.providerID == .droid }.map(\.credentialFile)
            if registry.defaultAccountID(for: .droid) != nil { liveDroidHomes.append(paths.droidHome) }
            func isDeletedLogin(_ file: URL) -> Bool {
                for inspection in [provider.inspect(credentialFile: file), grokProvider.inspect(credentialFile: file)] {
                    guard let identity = inspection.identity, identity.isResolved else { continue }
                    let same = identity.providerID == .grokBuild ? grokProvider.sameIdentity : provider.sameIdentity
                    return deleted.contains(Self.registryRemovalKey(identity))
                        && !registry.accounts.contains { same($0.identity, identity) }
                }
                return false
            }
            for name in (try? fileManager.contentsOfDirectory(atPath: backups.path)) ?? []
            where UUID(uuidString: name) != nil && !tracked.contains(name) {
                let backup = backups.appending(path: name, directoryHint: .isDirectory)
                guard (try? requireRecoveryDirectory(backup)) != nil else { continue }
                // Sign-in files sit at the top or one folder down (account-home/auth.json); links are never followed.
                let children = (try? fileManager.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)) ?? []
                let folders = [backup] + children.filter { (try? requireRecoveryDirectory($0)) != nil }
                let logins = folders.flatMap { folder in
                    ((try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                        .filter { $0.pathExtension == "json" && ($0.lastPathComponent.contains("auth") || $0.lastPathComponent.contains("credential")) }
                }
                if logins.contains(where: isDeletedLogin) {
                    try remove(backup)
                    continue
                }
                for folder in folders {
                    let keychainBackup = folder.appending(path: droidKeychainName)
                    guard CoreSupport.entryExists(keychainBackup),
                          let files = try? droidProvider.files(in: folder),
                          let encrypted = files[droidKeychainName],
                          deleted.contains(Self.droidKey(Self.loginDigest(files))),
                          liveDroidHomes.allSatisfy({ home in
                              guard let saved = try? droidProvider.files(in: home) else { return false }
                              return saved[droidKeychainName] != encrypted
                          }) else { continue }
                    try remove(keychainBackup)
                }
            }
            if !removed.isEmpty {
                eventLog.record(.info, area: "delete", event: "sign_ins_purged", message: "\(removed.count) removed")
            }
            return removed
        }
    }

    func ensureNoRecovery() throws {
        if try !pendingOperations().isEmpty { throw AIManagerError.recoveryRequired }
    }

    func ensureWritersInactive(_ homes: [URL]) async throws {
        var checked = Set<String>()
        for home in homes {
            let canonical = CoreSupport.canonical(home).path
            guard checked.insert(canonical).inserted else { continue }
            switch await writerCheck(home) {
            case .active:
                if CoreSupport.sameLocation(home, paths.grokHome) {
                    throw AIManagerError.operationFailed("Grok is writing to its folder. Close it and try again.")
                }
                throw AIManagerError.activeCodexProcesses
            case .unknown: throw AIManagerError.writerStateUnknown
            case .inactive: break
            }
        }
    }

    func saveOperation(_ operation: RecoveryOperation) throws {
        if let items = operation.touchedItems, let last = items.last {
            let itemRoot = operationItemsURL(operation.id)
            try CoreSupport.privateDirectory(itemRoot, fileManager: fileManager)
            let name = String(format: "%09d.json", items.count - 1)
            try CoreSupport.atomicWrite(try encoder.encode(last), to: itemRoot.appending(path: name), fileManager: fileManager)
        }
        var header = operation
        header.touchedItems = nil
        let url = transactionsURL.appending(path: "\(operation.id.uuidString).json")
        try CoreSupport.atomicWrite(try encoder.encode(header), to: url, fileManager: fileManager)
        if operation.phase == .completed || operation.phase == .rolledBack {
            retireJournal(at: url)
        }
    }

    private func isInternalBackup(_ operation: RecoveryOperation) -> Bool {
        let internalKinds = ["switch", "switch-droid", "switch-grok", "import-droid", "account-login-refresh", "usage-credential-refresh"]
        let expected = paths.applicationSupport.appending(path: "backups/\(operation.id.uuidString)")
        return internalKinds.contains(operation.kind) && operation.backup.isFileURL && operation.backup.path == expected.path
    }

    func finishOperation(_ operation: inout RecoveryOperation) throws {
        if operation.phase != .conflicted, isInternalBackup(operation) {
            operation.retainedBackupDirectoryID = backupDirectoryID(operation.id)
        } else {
            operation.retainedBackupDirectoryID = nil
        }
        operation.phase = .completed
        try saveOperation(operation)
        pruneRecoveryBackupsIfDue()
    }

    private func affectedRecoveryHomes(_ operation: RecoveryOperation) throws -> [URL] {
        guard ["import", "import-grok", "import-droid", "switch", "switch-grok", "switch-droid", "settings-link-repair", "usage-credential-refresh", "delete-account", "account-login-refresh"].contains(operation.kind),
              CoreSupport.isContained(operation.backup, by: paths.applicationSupport) else {
            throw AIManagerError.invalidSource("Unknown or unsafe recovery operation.")
        }
        let registry = try loadRegistry()
        var candidates = [
            paths.defaultHome, paths.sharedRoot, paths.credentialStore,
            paths.grokHome, paths.grokCredentialStore,
            paths.droidHome, paths.droidCredentialStore, paths.applicationSupport.appending(path: "droid-usage"),
        ]
            + registry.accounts.map(\.home)
        if let previous = operation.previousAccount { candidates.append(previous.home) }
        var homes: [URL] = []
        switch operation.kind {
        case "import-droid":
            guard let id = operation.registryAccountID,
                  CoreSupport.sameLocation(operation.destination, credentialFile(for: id, providerID: .droid)) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
        case "switch-droid":
            guard DroidProviderAdapter.authNames.contains(operation.destination.lastPathComponent),
                  CoreSupport.sameLocation(operation.destination.deletingLastPathComponent(), paths.droidHome) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            // The Droid writer lock, rather than Codex writer detection, protects these files.
        case "account-login-refresh":
            guard let account = operation.previousAccount, operation.registryAccountID == account.id,
                  CoreSupport.sameLocation(operation.destination, account.credentialFile) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            try validateDeleteTargets(account)
        case "import", "import-grok":
            let accountsRoot = paths.applicationSupport.appending(path: "accounts", directoryHint: .isDirectory)
            guard CoreSupport.isContained(operation.destination, by: accountsRoot) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            candidates.append(operation.destination)
            homes.append(operation.destination)
        case "switch":
            guard CoreSupport.isContained(operation.destination, by: paths.defaultHome) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            homes.append(paths.defaultHome)
            if let accountID = operation.registryAccountID,
               let selected = registry.accounts.first(where: { $0.id == accountID }) {
                homes.append(selected.home)
            }
        case "switch-grok":
            guard CoreSupport.isContained(operation.destination, by: paths.grokHome) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            homes.append(paths.grokHome)
            if let accountID = operation.registryAccountID,
               let selected = registry.accounts.first(where: { $0.id == accountID }) {
                homes.append(selected.home)
            }
        case "settings-link-repair":
            guard let accountID = operation.registryAccountID,
                  let account = registry.accounts.first(where: { $0.id == accountID }) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            let accountParts = account.home.standardizedFileURL.pathComponents
            let destinationParts = operation.destination.standardizedFileURL.pathComponents
            let isLocalSetting = destinationParts.count > accountParts.count
                && Array(destinationParts.prefix(accountParts.count)) == accountParts
                && CoreSupport.settings.contains(destinationParts.dropFirst(accountParts.count).joined(separator: "/"))
            guard isLocalSetting else { throw AIManagerError.unsafePath(operation.destination.path) }
            homes += [account.home, paths.sharedRoot]
        case "usage-credential-refresh":
            guard let accountID = operation.registryAccountID,
                  let account = registry.accounts.first(where: { $0.id == accountID }),
                  registry.defaultAccountID == accountID,
                  CoreSupport.sameLocation(operation.destination, account.credentialFile),
                  CoreSupport.isContained(operation.destination, by: paths.credentialStore),
                  CoreSupport.sameLocation(
                    operation.source, paths.defaultHome.appending(path: "auth.json")) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
            homes.append(paths.defaultHome)
        case "delete-account":
            guard let account = operation.previousAccount,
                  operation.registryAccountID == account.id else {
                throw AIManagerError.invalidSource("Account deletion recovery is missing its account record.")
            }
            try validateDeleteTargets(account)
            guard CoreSupport.sameLocation(operation.destination, account.home) else {
                throw AIManagerError.unsafePath(operation.destination.path)
            }
        default:
            throw AIManagerError.invalidSource("Unknown recovery operation kind.")
        }

        for target in try recoveryTargets(operation) {
            if operation.kind == "settings-link-repair",
               !CoreSupport.sameLocation(target.destination, operation.destination) {
                throw AIManagerError.unsafePath(target.destination.path)
            }
            if let backup = target.backup {
                let backupRootParts = operation.backup.standardizedFileURL.pathComponents
                let backupParts = backup.standardizedFileURL.pathComponents
                let isBackupEntry = backupParts.count > backupRootParts.count
                    && Array(backupParts.prefix(backupRootParts.count)) == backupRootParts
                    && CoreSupport.isContained(backup.deletingLastPathComponent(), by: operation.backup)
                guard isBackupEntry else { throw AIManagerError.unsafePath(backup.path) }
            }
            if ["import-droid", "switch-droid"].contains(operation.kind),
               try isDroidBindingRecoveryTarget(target.destination) { continue }
            let matches = candidates.filter { CoreSupport.isContained(target.destination, by: $0) }
            guard !matches.isEmpty else { throw AIManagerError.unsafePath(target.destination.path) }
            if operation.kind != "delete-account" {
                homes += matches
            }
        }
        var seen = Set<String>()
        return homes.filter {
            if operation.kind.contains("droid") { return false }
            return seen.insert(CoreSupport.canonical($0).path).inserted
        }
    }

    private func recoveryTargets(_ operation: RecoveryOperation) throws -> [RecoveryTarget] {
        var result: [RecoveryTarget] = []
        var seen = Set<String>()
        for item in (operation.touchedItems ?? []).reversed() {
            let path = item.destination.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            result.append(.init(
                destination: item.destination,
                backup: item.backup,
                previousDigest: item.previousDigest
            ))
        }
        if operation.expectedDigest != nil && operation.kind != "usage-credential-refresh" {
            let path = operation.destination.standardizedFileURL.path
            if seen.insert(path).inserted {
                let prior: URL
                switch operation.kind {
                case "import", "import-grok", "import-droid":
                    prior = operation.backup.appending(path: "account-home", directoryHint: .isDirectory)
                case "switch", "switch-grok", "switch-droid", "account-login-refresh":
                    prior = operation.backup.appending(path: "auth.json")
                case "settings-link-repair":
                    throw AIManagerError.invalidSource("Settings-link recovery is missing its recorded item.")
                default: throw AIManagerError.invalidSource("Unknown recovery operation kind.")
                }
                let backup = operation.previousDigest != nil || CoreSupport.entryExists(prior) ? prior : nil
                result.append(.init(
                    destination: operation.destination,
                    backup: backup,
                    previousDigest: operation.previousDigest,
                    keepLinks: operation.kind == "import"
                ))
            }
        }
        return result
    }

    private func resolveRecoveryConflict(
        _ operation: RecoveryOperation,
        choice: RecoveryConflictChoice
    ) throws -> RecoveryResult {
        if operation.kind == "delete-account" {
            return try resolveDeleteAccountConflict(operation, choice: choice)
        }
        var operation = operation
        switch choice {
        case .preserveCurrent:
            try reconcileRegistryKeepingCurrent(operation)
            try finishOperation(&operation)
            return .init(
                operationID: operation.id,
                outcome: .completed,
                message: "Current files were kept. The protected backup remains at \(operation.backup.path)."
            )
        case .restoreBackup:
            let targets = try recoveryTargets(operation)
            try validateRecoveryBackups(targets)
            try preserveRecoveryTargets(targets, under: operation.backup)
            for target in targets {
                if let backup = target.backup {
                    try CoreSupport.privateDirectory(
                        target.destination.deletingLastPathComponent(), fileManager: fileManager)
                    let staged = target.destination.deletingLastPathComponent()
                        .appending(path: ".\(target.destination.lastPathComponent).\(operation.id.uuidString).recovery")
                    if CoreSupport.entryExists(staged) { try fileManager.removeItem(at: staged) }
                    try fileManager.copyItem(at: backup, to: staged)
                    try CoreSupport.publish(staged, replacing: target.destination, fileManager: fileManager)
                } else if CoreSupport.entryExists(target.destination) {
                    try fileManager.removeItem(at: target.destination)
                }
            }
            try faultInjector(.afterRecoveryConflictRestore)
            var registry = try loadRegistry()
            if registryCommitted(operation, registry: registry) {
                restoreRegistry(operation, registry: &registry)
                try saveRegistry(registry)
            }
            let staging = paths.applicationSupport.appending(path: "staging/\(operation.id.uuidString)")
            if CoreSupport.entryExists(staging) { try fileManager.removeItem(at: staging) }
            operation.phase = .rolledBack
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .rolledBack,
                message: "The protected backup was restored. Replaced files remain under \(operation.backup.path)/recovery-conflict."
            )
        }
    }

    private func validateRecoveryBackups(_ targets: [RecoveryTarget], keepLinks: Bool = false) throws {
        for target in targets {
            switch (target.previousDigest, target.backup) {
            case (nil, nil):
                continue
            case let (expected?, backup?):
                guard CoreSupport.entryExists(backup) else {
                    throw AIManagerError.operationFailed("A protected recovery backup is missing.")
                }
                guard try treeDigest(backup, keepLinks: keepLinks || target.keepLinks) == expected else {
                    throw AIManagerError.operationFailed("A protected recovery backup changed after it was recorded.")
                }
            default:
                throw AIManagerError.operationFailed(
                    "A protected recovery backup is missing its recorded fingerprint.")
            }
        }
    }

    private func reconcileRegistryKeepingCurrent(_ operation: RecoveryOperation) throws {
        switch operation.kind {
        case "import-droid", "switch-droid":
            var registry = try loadRegistry()
            for index in registry.accounts.indices where registry.accounts[index].identity.providerID == .droid {
                try droidProvider.requireLogin(droidProvider.files(in: registry.accounts[index].credentialFile))
                registry.accounts[index].credentialDigest = try treeDigest(registry.accounts[index].credentialFile)
            }
            if touchesDroidLive(operation) {
                let live = try droidProvider.files(in: paths.droidHome)
                guard let matching = try registry.accounts.first(where: {
                    guard $0.identity.providerID == .droid else { return false }
                    return try droidProvider.files(in: $0.credentialFile) == live
                }) else { throw AIManagerError.credentialConflict }
                registry.setDefaultAccountID(matching.id, for: .droid)
            }
            try saveRegistry(registry)
        case "account-login-refresh":
            var registry = try loadRegistry()
            if operation.previousAccount?.identity.providerID == .grokBuild {
                try refreshManagedGrokCredentialsTouched(by: operation, registry: &registry)
            } else {
                try refreshManagedCredentialsTouched(by: operation, registry: &registry)
            }
            try saveRegistry(registry)
        case "import":
            try reconcileImportRegistryKeepingCurrent(operation)
        case "import-grok":
            try reconcileGrokImportRegistryKeepingCurrent(operation)
        case "switch":
            try reconcileSwitchRegistryKeepingCurrent(operation)
        case "switch-grok":
            try reconcileGrokSwitchRegistryKeepingCurrent(operation)
        case "settings-link-repair":
            break
        default:
            throw AIManagerError.invalidSource("Unknown recovery operation kind.")
        }
    }

    private func reconcileImportRegistryKeepingCurrent(_ operation: RecoveryOperation) throws {
        guard let accountID = operation.registryAccountID else {
            throw AIManagerError.invalidSource("Import recovery is missing its account identifier.")
        }
        let inspection = provider.inspect(home: operation.destination)
        guard inspection.support == .supportedChatGPT,
              let identity = inspection.identity, identity.isResolved else {
            throw AIManagerError.credentialConflict
        }
        var registry = try loadRegistry()
        let verification = VerificationResult(
            state: .imported,
            checkedAt: Date(),
            detail: "The current credential was retained during recovery and passed the offline check."
        )
        let savedCredential = credentialFile(for: accountID)
        if CoreSupport.entryExists(savedCredential) {
            let saved = provider.inspect(credentialFile: savedCredential)
            guard saved.support == .supportedChatGPT,
                  let savedIdentity = saved.identity,
                  provider.sameIdentity(identity, savedIdentity) else {
                throw AIManagerError.credentialConflict
            }
            if saved.digest != inspection.digest {
                let preserved = operation.backup.appending(path: "recovery-conflict/saved-credential-before-reconcile.json")
                if !CoreSupport.entryExists(preserved) { try copyPortable(savedCredential, to: preserved) }
                try CoreSupport.atomicWrite(inspection.data, to: savedCredential, fileManager: fileManager)
            }
        } else {
            try CoreSupport.atomicWrite(inspection.data, to: savedCredential, fileManager: fileManager)
        }
        if let index = registry.accounts.firstIndex(where: { $0.id == accountID }) {
            let expectedHome = accountsRoot.appending(path: accountID.uuidString)
                .appending(path: "home", directoryHint: .isDirectory)
            guard CoreSupport.sameLocation(registry.accounts[index].home, expectedHome),
                  CoreSupport.sameLocation(operation.destination, expectedHome) else {
                throw AIManagerError.unsafePath("managed account home is outside the private account root")
            }
            guard provider.sameIdentity(registry.accounts[index].identity, identity) else {
                throw AIManagerError.credentialConflict
            }
            registry.accounts[index].identity = identity
            registry.accounts[index].credentialFile = savedCredential
            registry.accounts[index].source = operation.source
            registry.accounts[index].verification = verification
            registry.accounts[index].credentialDigest = inspection.digest
        } else {
            guard !registry.accounts.contains(where: { provider.sameIdentity($0.identity, identity) }) else {
                throw AIManagerError.credentialConflict
            }
            let expectedHome = accountsRoot.appending(path: accountID.uuidString)
                .appending(path: "home", directoryHint: .isDirectory)
            guard CoreSupport.sameLocation(operation.destination, expectedHome) else {
                throw AIManagerError.unsafePath("managed account home is outside the private account root")
            }
            registry.accounts.append(.init(
                id: accountID,
                identity: identity,
                credentialFile: savedCredential,
                home: operation.destination,
                source: operation.source,
                importedAt: Date(),
                verification: verification,
                credentialDigest: inspection.digest
            ))
        }
        if operation.setsDefaultAccount == true {
            let live = provider.inspect(home: paths.defaultHome)
            guard live.support == .supportedChatGPT,
                  let liveIdentity = live.identity,
                  provider.sameIdentity(identity, liveIdentity),
                  live.digest == inspection.digest else {
                throw AIManagerError.credentialConflict
            }
            registry.defaultAccountID = accountID
        }
        try saveRegistry(registry)
    }

    private func reconcileGrokImportRegistryKeepingCurrent(
        _ operation: RecoveryOperation
    ) throws {
        guard let accountID = operation.registryAccountID else {
            throw AIManagerError.invalidSource(
                "Grok import recovery is missing its account identifier.")
        }
        let inspection = grokProvider.inspect(home: operation.destination)
        guard inspection.support == .supportedOAuth,
              let identity = inspection.identity, identity.isResolved else {
            throw AIManagerError.credentialConflict
        }
        var registry = try loadRegistry()
        let savedCredential = credentialFile(for: accountID, providerID: .grokBuild)
        if CoreSupport.entryExists(savedCredential) {
            let saved = grokProvider.inspect(credentialFile: savedCredential)
            if saved.digest != inspection.digest {
                let preserved = operation.backup.appending(
                    path: "recovery-conflict/saved-credential-before-reconcile.json")
                if !CoreSupport.entryExists(preserved) {
                    try copyPortable(savedCredential, to: preserved)
                }
                try CoreSupport.atomicWrite(
                    inspection.data, to: savedCredential, fileManager: fileManager)
            }
        } else {
            try CoreSupport.atomicWrite(
                inspection.data, to: savedCredential, fileManager: fileManager)
        }
        let verification = VerificationResult(
            state: .imported,
            checkedAt: Date(),
            detail: "The current Grok credential was retained during recovery and passed the offline check.")
        if let index = registry.accounts.firstIndex(where: { $0.id == accountID }) {
            guard registry.accounts[index].identity.providerID == .grokBuild,
                  grokProvider.sameIdentity(registry.accounts[index].identity, identity) else {
                throw AIManagerError.credentialConflict
            }
            registry.accounts[index].identity = identity
            registry.accounts[index].credentialFile = savedCredential
            registry.accounts[index].source = operation.source
            registry.accounts[index].verification = verification
            registry.accounts[index].credentialDigest = inspection.digest
        } else {
            registry.accounts.append(.init(
                id: accountID,
                identity: identity,
                credentialFile: savedCredential,
                home: operation.destination,
                source: operation.source,
                importedAt: Date(),
                verification: verification,
                credentialDigest: inspection.digest))
        }
        try saveRegistry(registry)
    }

    private func reconcileSwitchRegistryKeepingCurrent(_ operation: RecoveryOperation) throws {
        guard let accountID = operation.registryAccountID else {
            throw AIManagerError.invalidSource("Switch recovery is missing its account identifier.")
        }
        let currentDefault = provider.inspect(home: paths.defaultHome)
        guard currentDefault.support == .supportedChatGPT,
              let currentIdentity = currentDefault.identity, currentIdentity.isResolved else {
            throw AIManagerError.credentialConflict
        }
        var registry = try loadRegistry()
        try refreshManagedCredentialsTouched(by: operation, registry: &registry)
        guard let selectedIndex = registry.accounts.firstIndex(where: { $0.id == accountID }),
              provider.sameIdentity(registry.accounts[selectedIndex].identity, currentIdentity) else {
            throw AIManagerError.credentialConflict
        }
        if currentDefault.digest != registry.accounts[selectedIndex].credentialDigest {
            try CoreSupport.atomicWrite(
                currentDefault.data,
                to: registry.accounts[selectedIndex].credentialFile,
                fileManager: fileManager
            )
            registry.accounts[selectedIndex].credentialDigest = currentDefault.digest
        }
        try provider.validateManagedCredential(registry.accounts[selectedIndex])
        registry.setDefaultAccountID(accountID, for: .codex)
        registry.accounts[selectedIndex].lastUsedAt = Date()
        try saveRegistry(registry)
    }

    private func reconcileGrokSwitchRegistryKeepingCurrent(
        _ operation: RecoveryOperation
    ) throws {
        guard let accountID = operation.registryAccountID else {
            throw AIManagerError.invalidSource(
                "Grok switch recovery is missing its account identifier.")
        }
        let current = grokProvider.inspect(home: paths.grokHome)
        guard current.support == .supportedOAuth,
              let currentIdentity = current.identity, currentIdentity.isResolved else {
            throw AIManagerError.credentialConflict
        }
        var registry = try loadRegistry()
        try refreshManagedGrokCredentialsTouched(by: operation, registry: &registry)
        guard let selectedIndex = registry.accounts.firstIndex(where: { $0.id == accountID }),
              grokProvider.sameIdentity(
                registry.accounts[selectedIndex].identity, currentIdentity) else {
            throw AIManagerError.credentialConflict
        }
        if current.digest != registry.accounts[selectedIndex].credentialDigest {
            try CoreSupport.atomicWrite(
                current.data,
                to: registry.accounts[selectedIndex].credentialFile,
                fileManager: fileManager)
            registry.accounts[selectedIndex].credentialDigest = current.digest
        }
        try grokProvider.validateManagedCredential(registry.accounts[selectedIndex])
        registry.setDefaultAccountID(accountID, for: .grokBuild)
        registry.accounts[selectedIndex].lastUsedAt = Date()
        try saveRegistry(registry)
    }

    private func refreshManagedCredentialsTouched(
        by operation: RecoveryOperation,
        registry: inout Registry
    ) throws {
        let verification = VerificationResult(
            state: .imported,
            checkedAt: Date(),
            detail: "The current credential was retained during recovery and passed the offline check."
        )
        for target in try recoveryTargets(operation) {
            guard let index = registry.accounts.firstIndex(where: {
                CoreSupport.sameLocation($0.credentialFile, target.destination)
            }) else { continue }
            let inspection = provider.inspect(credentialFile: registry.accounts[index].credentialFile)
            guard inspection.support == .supportedChatGPT,
                  let identity = inspection.identity, identity.isResolved,
                  provider.sameIdentity(registry.accounts[index].identity, identity) else {
                throw AIManagerError.credentialConflict
            }
            registry.accounts[index].identity = identity
            registry.accounts[index].verification = verification
            registry.accounts[index].credentialDigest = inspection.digest
        }
    }

    private func refreshManagedGrokCredentialsTouched(
        by operation: RecoveryOperation,
        registry: inout Registry
    ) throws {
        let verification = VerificationResult(
            state: .imported,
            checkedAt: Date(),
            detail: "The current Grok credential was retained during recovery and passed the offline check.")
        for target in try recoveryTargets(operation) {
            guard let index = registry.accounts.firstIndex(where: {
                $0.identity.providerID == .grokBuild
                    && CoreSupport.sameLocation($0.credentialFile, target.destination)
            }) else { continue }
            let inspection = grokProvider.inspect(
                credentialFile: registry.accounts[index].credentialFile)
            guard inspection.support == .supportedOAuth,
                  let identity = inspection.identity, identity.isResolved,
                  grokProvider.sameIdentity(registry.accounts[index].identity, identity) else {
                throw AIManagerError.credentialConflict
            }
            registry.accounts[index].identity = identity
            registry.accounts[index].verification = verification
            registry.accounts[index].credentialDigest = inspection.digest
        }
    }

    private func preserveRecoveryTargets(_ targets: [RecoveryTarget], under backup: URL) throws {
        let root = backup.appending(path: "recovery-conflict/current", directoryHint: .isDirectory)
        for (index, target) in targets.enumerated() where CoreSupport.entryExists(target.destination) {
            try CoreSupport.privateDirectory(root, fileManager: fileManager)
            let staged = root.appending(path: ".\(UUID().uuidString).recovery")
            let preserved = root.appending(path: "\(index)-\(UUID().uuidString)")
            try fileManager.copyItem(at: target.destination, to: staged)
            try CoreSupport.publish(staged, replacing: preserved, fileManager: fileManager)
        }
    }

    func registryCommitted(_ operation: RecoveryOperation, registry: Registry) -> Bool {
        if ["switch", "switch-grok", "switch-droid"].contains(operation.kind) {
            let providerID: ProviderID = operation.kind == "switch-droid" ? .droid : operation.kind == "switch-grok" ? .grokBuild : .codex
            return registry.defaultAccountID(for: providerID) == operation.registryAccountID
        }
        guard let accountID = operation.registryAccountID,
              let expectedCredential = operation.registryCredentialDigest else { return false }
        let accountMatches = registry.accounts.first(where: { $0.id == accountID })?.credentialDigest
            == expectedCredential
        let defaultMatches = operation.setsDefaultAccount != true
            || registry.defaultAccountID(for: operation.kind == "import-droid" ? .droid : .codex) == accountID
        return accountMatches && defaultMatches
    }

    private func publishedRecoveryTargetsMatch(_ operation: RecoveryOperation) throws -> Bool {
        for item in operation.touchedItems ?? [] {
            if item.expectedDigest == "absent" {
                guard !CoreSupport.entryExists(item.destination) else { return false }
                continue
            }
            if let temporary = item.temporary, CoreSupport.entryExists(temporary) { return false }
            guard !item.expectedDigest.isEmpty,
                  CoreSupport.entryExists(item.destination),
                  try treeDigest(item.destination) == item.expectedDigest else { return false }
        }
        return true
    }

    private func restoreRegistry(_ operation: RecoveryOperation, registry: inout Registry) {
        if ["switch", "switch-grok", "switch-droid"].contains(operation.kind) {
            let providerID: ProviderID = operation.kind == "switch-droid" ? .droid : operation.kind == "switch-grok" ? .grokBuild : .codex
            registry.setDefaultAccountID(operation.previousDefaultAccountID, for: providerID)
            if let previous = operation.previousAccount,
               let index = registry.accounts.firstIndex(where: { $0.id == previous.id }) {
                registry.accounts[index] = previous
            }
        } else if let accountID = operation.registryAccountID {
            if operation.setsDefaultAccount == true {
                registry.setDefaultAccountID(operation.previousDefaultAccountID, for: operation.kind == "import-droid" ? .droid : .codex)
            }
            if let previous = operation.previousAccount,
               let index = registry.accounts.firstIndex(where: { $0.id == accountID }) {
                registry.accounts[index] = previous
            } else {
                registry.accounts.removeAll { $0.id == accountID }
            }
        }
    }


    func recoverOperation(_ operation: RecoveryOperation) throws -> RecoveryResult {
        if operation.kind == "usage-credential-refresh" {
            return try recoverUsageCredentialRefresh(operation)
        }
        if operation.kind == "delete-account" {
            return try recoverDeleteAccount(operation)
        }
        var operation = operation
        var registry = try loadRegistry()
        let registryCommitted = registryCommitted(operation, registry: registry)
        let currentDigest = fileManager.fileExists(atPath: operation.destination.path)
            ? try? treeDigest(operation.destination, keepLinks: operation.kind == "import") : nil
        if registryCommitted, currentDigest == operation.expectedDigest {
            if try publishedRecoveryTargetsMatch(operation) {
                try finishOperation(&operation)
                return .init(operationID: operation.id, outcome: .completed, message: "The published files and registry agree; recovery finalized the operation.")
            }
            operation.phase = .conflicted
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .conflict,
                message: "A published file changed after the registry commit; the current and protected versions were preserved."
            )
        }

        try validateRecoveryBackups(recoveryTargets(operation))

        if let expected = operation.expectedDigest {
            if currentDigest == expected {
                if fileManager.fileExists(atPath: operation.destination.path) { try fileManager.removeItem(at: operation.destination) }
            } else if currentDigest != nil, currentDigest != operation.previousDigest {
                operation.phase = .conflicted
                try saveOperation(operation)
                return .init(operationID: operation.id, outcome: .conflict, message: "Later edits were preserved; choose a recovery version.")
            }
        }

        var conflict = false
        for item in (operation.touchedItems ?? []).reversed() {
            if let temporary = item.temporary, fileManager.fileExists(atPath: temporary.path) {
                let preserved = operation.backup.appending(path: "interrupted-staging/\(UUID().uuidString)-\(temporary.lastPathComponent)")
                try CoreSupport.privateDirectory(preserved.deletingLastPathComponent(), fileManager: fileManager)
                do { try fileManager.moveItem(at: temporary, to: preserved) }
                catch { try copyPortable(temporary, to: preserved); try fileManager.removeItem(at: temporary) }
            }
            if fileManager.fileExists(atPath: item.destination.path) {
                let current = try? treeDigest(item.destination)
                if current == item.expectedDigest { try fileManager.removeItem(at: item.destination) }
                else if current == item.previousDigest { continue }
                else { conflict = true; continue }
            }
            if let backup = item.backup, fileManager.fileExists(atPath: backup.path) {
                try copyPortable(backup, to: item.destination)
            }
        }
        if operation.expectedDigest != nil {
            if !conflict, !fileManager.fileExists(atPath: operation.destination.path) {
                let prior = operation.backup.appending(
                    path: ["switch", "switch-grok"].contains(operation.kind)
                        ? "auth.json" : "account-home")
                if fileManager.fileExists(atPath: prior.path) {
                    if ["import", "import-grok"].contains(operation.kind) {
                        try fileManager.copyItem(at: prior, to: operation.destination)
                    }
                    else { try copyPortable(prior, to: operation.destination) }
                }
            }
        }
        guard !conflict else {
            operation.phase = .conflicted; try saveOperation(operation)
            return .init(operationID: operation.id, outcome: .conflict, message: "Later edits were preserved; choose a recovery version.")
        }
        if registryCommitted {
            restoreRegistry(operation, registry: &registry)
            try saveRegistry(registry)
        }
        let staging = paths.applicationSupport.appending(path: "staging/\(operation.id.uuidString)")
        if fileManager.fileExists(atPath: staging.path) { try fileManager.removeItem(at: staging) }
        operation.phase = .rolledBack
        try saveOperation(operation)
        return .init(operationID: operation.id, outcome: .rolledBack, message: "The incomplete operation was rolled back.")
    }

    private func recoverUsageCredentialRefresh(
        _ pending: RecoveryOperation
    ) throws -> RecoveryResult {
        var operation = pending
        guard let accountID = operation.registryAccountID,
              let expectedDigest = operation.expectedDigest,
              let previousDigest = operation.previousDigest else {
            throw AIManagerError.invalidSource("Usage credential recovery is incomplete.")
        }
        var registry = try loadRegistry()
        guard registry.defaultAccountID == accountID,
              let index = registry.accounts.firstIndex(where: { $0.id == accountID }),
              [previousDigest, expectedDigest].contains(registry.accounts[index].credentialDigest) else {
            throw AIManagerError.credentialConflict
        }
        let account = registry.accounts[index]
        let liveAuth = paths.defaultHome.appending(path: "auth.json")
        try provider.validatePrivateCredentialFile(liveAuth)
        let live = provider.inspect(home: paths.defaultHome)
        guard live.support == .supportedChatGPT,
              let liveIdentity = live.identity,
              provider.sameIdentity(account.identity, liveIdentity),
              live.digest == expectedDigest else {
            operation.phase = .conflicted
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .conflict,
                message: "The live credential changed again; recovery preserved every version."
            )
        }

        let saved = provider.inspect(credentialFile: account.credentialFile)
        guard saved.support == .supportedChatGPT,
              let savedIdentity = saved.identity,
              provider.sameIdentity(account.identity, savedIdentity),
              [previousDigest, expectedDigest].contains(saved.digest) else {
            operation.phase = .conflicted
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .conflict,
                message: "The saved credential changed; recovery preserved every version."
            )
        }
        if saved.digest != expectedDigest {
            try CoreSupport.atomicWrite(
                live.data, to: account.credentialFile, fileManager: fileManager)
        }
        try provider.validatePrivateCredentialFile(account.credentialFile)
        guard provider.inspect(credentialFile: account.credentialFile).digest == expectedDigest else {
            throw AIManagerError.credentialConflict
        }
        registry.accounts[index].credentialDigest = expectedDigest
        try saveRegistry(registry)
        for item in operation.touchedItems ?? [] {
            if let temporary = item.temporary, CoreSupport.entryExists(temporary) {
                try? fileManager.removeItem(at: temporary)
            }
        }
        try finishOperation(&operation)
        return .init(
            operationID: operation.id,
            outcome: .completed,
            message: "Recovery saved the refreshed live credential."
        )
    }

    /// The files an interrupted deletion owns. Anything outside the account's own files is refused.
    private func deletionTargets(_ operation: RecoveryOperation, account: AccountRecord) throws -> [RecoveryTarget] {
        try validateDeleteTargets(account)
        let targets = try recoveryTargets(operation)
        var expected = [account.home, account.credentialFile]
        if account.identity.providerID == .droid { expected.append(droidUsageKey(account.id)) }
        guard Set(targets.map { $0.destination.standardizedFileURL.path })
            .isSubset(of: Set(expected.map { $0.standardizedFileURL.path })) else {
            throw AIManagerError.unsafePath("Account deletion recovery contains an unmanaged target.")
        }
        return targets
    }

    private func recoverDeleteAccount(
        _ pending: RecoveryOperation
    ) throws -> RecoveryResult {
        var operation = pending
        guard let account = operation.previousAccount,
              operation.registryAccountID == account.id else {
            throw AIManagerError.invalidSource("Account deletion recovery is incomplete.")
        }
        let targets = try deletionTargets(operation, account: account)

        let registry = try loadRegistry()
        if registry.accounts.contains(where: { $0.id == account.id }) {
            for target in targets {
                if CoreSupport.entryExists(target.destination) {
                    guard try treeDigest(target.destination, keepLinks: true) == target.previousDigest else {
                        operation.phase = .conflicted
                        try saveOperation(operation)
                        return .init(
                            operationID: operation.id,
                            outcome: .conflict,
                            message: "A managed account file changed during deletion recovery."
                        )
                    }
                } else if let backup = target.backup,
                          let digest = target.previousDigest,
                          CoreSupport.entryExists(backup),
                          try treeDigest(backup, keepLinks: true) == digest {
                    try copyPortable(backup, to: target.destination, keepLinks: true)
                } else {
                    throw AIManagerError.operationFailed("A protected account deletion backup is missing.")
                }
            }
            try? fileManager.removeItem(at: operation.backup)
            operation.phase = .rolledBack
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .rolledBack,
                message: "The incomplete account deletion was rolled back."
            )
        }

        // Deleting the default account without a replacement leaves no default.
        let expectedDefault = operation.previousDefaultAccountID == account.id ? nil : operation.previousDefaultAccountID
        guard registry.defaultAccountID(for: account.identity.providerID) == expectedDefault else {
            operation.phase = .conflicted
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .conflict,
                message: "The account registry changed during deletion recovery."
            )
        }
        for target in targets where CoreSupport.entryExists(target.destination) {
            guard try treeDigest(target.destination, keepLinks: true) == target.previousDigest else {
                operation.phase = .conflicted
                try saveOperation(operation)
                return .init(
                    operationID: operation.id,
                    outcome: .conflict,
                    message: "A managed account file changed after its registry record was removed."
                )
            }
            try fileManager.removeItem(at: target.destination)
        }
        return try finishDeletedAccount(&operation, accountID: account.id)
    }

    private func finishDeletedAccount(_ operation: inout RecoveryOperation, accountID: UUID) throws -> RecoveryResult {
        try? fileManager.removeItem(at: operation.backup)
        try finishOperation(&operation)
        forgetLabel(accountID)
        nextSignInPurge = .distantPast
        return .init(
            operationID: operation.id,
            outcome: .completed,
            message: "Recovery finished deleting the managed account files."
        )
    }

    private func resolveDeleteAccountConflict(
        _ pending: RecoveryOperation,
        choice: RecoveryConflictChoice
    ) throws -> RecoveryResult {
        var operation = pending
        guard let account = operation.previousAccount,
              operation.registryAccountID == account.id else {
            throw AIManagerError.invalidSource("Account deletion recovery is incomplete.")
        }
        let targets = try deletionTargets(operation, account: account)
        var registry = try loadRegistry()
        let isDeleted = !registry.accounts.contains { $0.id == account.id }
        if choice == .preserveCurrent {
            if isDeleted {
                for target in targets where CoreSupport.entryExists(target.destination) {
                    try fileManager.removeItem(at: target.destination)
                }
                return try finishDeletedAccount(&operation, accountID: account.id)
            }
            // The registry still has the account, so its current files stay and only the deletion is dropped.
            guard targets.allSatisfy({ CoreSupport.entryExists($0.destination) }) else {
                throw AIManagerError.operationFailed("A managed account file is missing. Restore the protected backup instead.")
            }
            switch account.identity.providerID {
            case .droid:
                for index in registry.accounts.indices where registry.accounts[index].id == account.id {
                    try droidProvider.requireLogin(droidProvider.files(in: account.credentialFile))
                    registry.accounts[index].credentialDigest = try treeDigest(account.credentialFile)
                }
            case .grokBuild: try refreshManagedGrokCredentialsTouched(by: operation, registry: &registry)
            default: try refreshManagedCredentialsTouched(by: operation, registry: &registry)
            }
            try saveRegistry(registry)
            try? fileManager.removeItem(at: operation.backup)
            operation.phase = .rolledBack
            try saveOperation(operation)
            return .init(
                operationID: operation.id,
                outcome: .rolledBack,
                message: "The account deletion was cancelled and its current files were kept."
            )
        }
        try validateRecoveryBackups(targets, keepLinks: true)
        try preserveRecoveryTargets(targets, under: operation.backup)
        for target in targets {
            guard let backup = target.backup else {
                throw AIManagerError.operationFailed("A protected account deletion backup is missing.")
            }
            if CoreSupport.entryExists(target.destination) {
                try fileManager.removeItem(at: target.destination)
            }
            try copyPortable(backup, to: target.destination, keepLinks: true)
        }
        if isDeleted {
            registry.accounts.append(account)
            let providerID = account.identity.providerID
            if operation.previousDefaultAccountID == account.id, registry.defaultAccountID(for: providerID) == nil {
                registry.setDefaultAccountID(account.id, for: providerID)
            }
            try saveRegistry(registry)
            unforgetLogins(try removalKeys(of: account.id))
        }
        operation.phase = .rolledBack
        try saveOperation(operation)
        return .init(
            operationID: operation.id,
            outcome: .rolledBack,
            message: "The account deletion was cancelled and its managed files were restored."
        )
    }
}
