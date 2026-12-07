import Foundation

import CryptoKit

import Darwin

extension AccountManager {
    public func launchSpec(accountID: UUID, arguments: [String] = [], workingDirectory: URL? = nil) throws -> LaunchSpec {
        try ensureNoRecovery()
        if try claudeProfiles.accounts().contains(where: { $0.id == accountID }) {
            return try claudeProfiles.launchSpec(accountID, arguments: arguments,
                                                  workingDirectory: workingDirectory)
        }
        let registry = try loadRegistry()
        guard let account = registry.accounts.first(where: { $0.id == accountID }) else { throw AIManagerError.accountNotFound }
        if account.identity.providerID == .droid {
            try validateDroidCredential(account)
            guard registry.defaultAccountID(for: .droid) == accountID else {
                throw AIManagerError.operationFailed("Switch to this account before opening Droid.")
            }
            guard let executable = resolveDroidExecutable() else { throw AIManagerError.cliNotFound }
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "FACTORY_API_KEY")
            environment["FACTORY_HOME_OVERRIDE"] = paths.droidHome.deletingLastPathComponent().path
            environment["FACTORY_DISABLE_KEYRING"] = try droidProvider.files(in: account.credentialFile)["auth.v2.loginkeychain"] == nil ? "1" : "0"
            if let root = paths.isolationRoot { environment["HOME"] = root.path }
            return .init(executable: executable, arguments: arguments, environment: environment, workingDirectory: workingDirectory)
        }
        if account.identity.providerID == .grokBuild {
            return try grokLaunchSpec(
                account: account,
                registry: registry,
                arguments: arguments,
                workingDirectory: workingDirectory)
        }
        try provider.validateManagedCredential(account)
        guard registry.defaultAccountID == accountID else {
            throw AIManagerError.operationFailed("Use this account before opening Codex.")
        }
        try provider.validatePrivateCredentialFile(
            paths.defaultHome.appending(path: "auth.json"))
        let live = provider.inspect(home: paths.defaultHome)
        guard live.support == .supportedChatGPT,
              let liveIdentity = live.identity,
              provider.sameIdentity(account.identity, liveIdentity) else {
            throw AIManagerError.credentialConflict
        }
        guard let executable = resolveExecutable() else { throw AIManagerError.cliNotFound }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "OPENAI_API_KEY")
        environment.removeValue(forKey: "CODEX_ACCESS_TOKEN")
        environment["CODEX_HOME"] = paths.defaultHome.path
        if let isolationRoot = paths.isolationRoot { environment["HOME"] = isolationRoot.path }
        return .init(
            executable: executable,
            arguments: ["-c", "cli_auth_credentials_store=\"file\""] + arguments,
            environment: environment,
            workingDirectory: workingDirectory
        )
    }

    private func grokLaunchSpec(
        account: AccountRecord,
        registry: Registry,
        arguments: [String],
        workingDirectory: URL?
    ) throws -> LaunchSpec {
        try grokProvider.validateManagedCredential(account)
        guard registry.defaultAccountID(for: .grokBuild) == account.id else {
            throw AIManagerError.operationFailed("Use this account before opening Grok Build.")
        }
        let liveAuth = paths.grokHome.appending(path: "auth.json")
        try grokProvider.validatePrivateCredentialFile(liveAuth)
        let live = grokProvider.inspect(home: paths.grokHome)
        guard live.support == .supportedOAuth,
              let liveIdentity = live.identity,
              grokProvider.sameIdentity(account.identity, liveIdentity) else {
            throw AIManagerError.credentialConflict
        }
        guard let executable = resolveGrokExecutable() else { throw AIManagerError.cliNotFound }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "XAI_API_KEY")
        environment["GROK_HOME"] = paths.grokHome.path
        if let isolationRoot = paths.isolationRoot { environment["HOME"] = isolationRoot.path }
        return .init(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory)
    }

    @discardableResult
    public func activateAndRun(
        accountID: UUID,
        arguments: [String] = [],
        workingDirectory: URL? = nil
    ) async throws -> Int32 {
        if try claudeProfiles.accounts().contains(where: { $0.id == accountID }) {
            _ = try claudeProfiles.makeDefault(accountID)
            let process = configuredProcess(try claudeProfiles.launchSpec(
                accountID, arguments: arguments, workingDirectory: workingDirectory))
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        var launched: Process?
        var launchedProviderName = "Provider"
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            let registry = try loadRegistry()
            guard let account = registry.accounts.first(where: { $0.id == accountID }) else {
                throw AIManagerError.accountNotFound
            }
            launchedProviderName = account.identity.providerID.displayName
            let alreadyActive: Bool
            if account.identity.providerID == .droid {
                let switched = try switchDroidAccount(to: accountID, allowRunning: false)
                let resumesSession = arguments.prefix(while: { $0 != "--" }).contains {
                    $0 == "--resume" || $0.hasPrefix("--resume=")
                }
                if resumesSession, let binding = switched.droidSessionBinding, binding.pending || binding.failedCount > 0 {
                    throw AIManagerError.operationFailed("The Droid account was switched, but its conversations could not be updated. Droid was not started. \(binding.warnings.joined(separator: " "))")
                }
                alreadyActive = true
            } else if account.identity.providerID == .grokBuild {
                try grokProvider.validateManagedCredential(account)
                let live = grokProvider.inspect(home: paths.grokHome)
                alreadyActive = registry.defaultAccountID(for: .grokBuild) == accountID
                    && live.identity.map { grokProvider.sameIdentity(account.identity, $0) } == true
                if !alreadyActive { _ = try performGrokSwitch(to: accountID) }
            } else {
                try provider.validateManagedCredential(account)
                let live = provider.inspect(home: paths.defaultHome)
                alreadyActive = registry.defaultAccountID == accountID
                    && live.identity.map { provider.sameIdentity(account.identity, $0) } == true
                if !alreadyActive { _ = try performSwitch(to: accountID) }
            }
            let process = configuredProcess(
                try launchSpec(
                    accountID: accountID,
                    arguments: arguments,
                    workingDirectory: workingDirectory
                )
            )
            try process.run()
            do {
                try faultInjector(.afterProcessStart)
            } catch {
                if process.isRunning {
                    process.terminate()
                }
                process.waitUntilExit()
                throw error
            }
            launched = process
        }
        guard let launched else {
            throw AIManagerError.operationFailed("\(launchedProviderName) did not start.")
        }
        launched.waitUntilExit()
        return launched.terminationStatus
    }

    public func repairLinkedSetting(accountID: UUID, relativePath: String, reviewedFingerprint: String) async throws -> LinkedSettingRepairResult {
        try await lock.withAsyncLock {
            try ensureNoRecovery()
            guard CoreSupport.settings.contains(relativePath) else { throw AIManagerError.unsafePath(relativePath) }
            let registry = try loadRegistry()
            guard let account = registry.accounts.first(where: { $0.id == accountID }) else { throw AIManagerError.accountNotFound }
            try provider.requireSupported(account.identity.providerID)
            try await ensureWritersInactive([account.home, paths.sharedRoot])
            guard let issue = try inspectLinkedSettings(accounts: [account]).first(where: { $0.relativePath == relativePath }) else {
                throw AIManagerError.operationFailed("The reviewed settings link is no longer divergent.")
            }
            guard issue.localFingerprint == reviewedFingerprint else { throw AIManagerError.sourceChanged }
            guard CoreSupport.entryExists(issue.intendedTarget) else {
                throw AIManagerError.operationFailed("The shared settings target is missing and cannot be linked.")
            }

            let operationID = UUID()
            let backupRoot = issue.backupRoot.appending(path: operationID.uuidString, directoryHint: .isDirectory)
            let backup = backupRoot.appending(path: accountID.uuidString).appending(path: relativePath)
            try CoreSupport.privateDirectory(backup.deletingLastPathComponent(), fileManager: fileManager)
            if CoreSupport.entryExists(issue.localPath) { try fileManager.copyItem(at: issue.localPath, to: backup) }

            let temporary = issue.localPath.deletingLastPathComponent().appending(path: ".\(issue.localPath.lastPathComponent).\(operationID.uuidString).link")
            if CoreSupport.entryExists(temporary) { try fileManager.removeItem(at: temporary) }
            try Links.create(at: temporary, to: issue.intendedTarget, fileManager: fileManager)
            guard try linkedSettingFingerprint(issue.localPath) == reviewedFingerprint else {
                try? fileManager.removeItem(at: temporary)
                throw AIManagerError.sourceChanged
            }
            let expectedDigest = try treeDigest(temporary)
            let previousDigest = CoreSupport.entryExists(issue.localPath) ? try? treeDigest(issue.localPath) : nil
            var operation = RecoveryOperation(
                id: operationID,
                kind: "settings-link-repair",
                phase: .prepared,
                source: issue.localPath,
                destination: issue.localPath,
                backup: backupRoot,
                expectedDigest: expectedDigest,
                touchedItems: [.init(destination: issue.localPath, backup: CoreSupport.entryExists(backup) ? backup : nil, expectedDigest: expectedDigest, previousDigest: previousDigest, temporary: temporary)],
                registryAccountID: accountID
            )
            try saveOperation(operation)
            guard try linkedSettingFingerprint(issue.localPath) == reviewedFingerprint else {
                try? fileManager.removeItem(at: temporary)
                try finishOperation(&operation)
                throw AIManagerError.sourceChanged
            }
            if CoreSupport.entryExists(issue.localPath) {
                let values = try issue.localPath.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true, values.isSymbolicLink != true {
                    try fileManager.removeItem(at: issue.localPath)
                }
            }
            let renamed = temporary.path.withCString { temporaryPath in
                issue.localPath.path.withCString { destinationPath in rename(temporaryPath, destinationPath) }
            }
            guard renamed == 0 else {
                throw AIManagerError.operationFailed("The repaired settings link could not be published (errno \(errno)).")
            }
            try faultInjector(.afterHomePublication)
            guard link(issue.localPath, pointsTo: issue.intendedTarget) else {
                throw AIManagerError.operationFailed("The repaired settings link could not be verified.")
            }
            operation.phase = .published
            try saveOperation(operation)
            try finishOperation(&operation)
            return .init(accountID: accountID, relativePath: relativePath, backup: backupRoot)
        }
    }

    @discardableResult
    public func run(_ spec: LaunchSpec) async throws -> Int32 {
        let process = configuredProcess(spec)
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func configuredProcess(_ spec: LaunchSpec) -> Process {
        let process = Process()
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.environment = spec.environment
        process.currentDirectoryURL = spec.workingDirectory
        return process
    }

    func resolveExecutable() -> URL? {
        if let explicit = paths.codexExecutable,
           let executable = validatedExecutable(explicit) {
            return executable
        }
        if paths.isolationRoot != nil { return nil }
        var candidates = executableCandidates(named: "codex", environment: ProcessInfo.processInfo.environment)
        let userHome = fileManager.homeDirectoryForCurrentUser
        candidates += [
            userHome.appending(path: ".local/bin/codex"),
            paths.defaultHome.appending(path: "packages/standalone/current/bin/codex"),
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex"),
            URL(fileURLWithPath: "/Applications/ChatGPT.app/Contents/Resources/codex"),
            userHome.appending(path: "Applications/ChatGPT.app/Contents/Resources/codex"),
        ]
        var seen = Set<String>()
        for candidate in candidates {
            let canonical = CoreSupport.canonical(candidate)
            guard seen.insert(canonical.path).inserted else { continue }
            if let executable = validatedExecutable(candidate) { return executable }
        }
        return nil
    }

    func resolveGrokExecutable() -> URL? {
        if let explicit = paths.grokExecutable,
           let executable = validatedExecutable(explicit) {
            return executable
        }
        if paths.isolationRoot != nil { return nil }
        var candidates = executableCandidates(named: "grok", environment: ProcessInfo.processInfo.environment)
        let userHome = fileManager.homeDirectoryForCurrentUser
        candidates += [
            userHome.appending(path: ".local/bin/grok"),
            paths.grokHome.appending(path: "bin/grok"),
            URL(fileURLWithPath: "/opt/homebrew/bin/grok"),
            URL(fileURLWithPath: "/usr/local/bin/grok"),
        ]
        var seen = Set<String>()
        for candidate in candidates {
            let canonical = CoreSupport.canonical(candidate)
            guard seen.insert(canonical.path).inserted else { continue }
            if let executable = validatedExecutable(candidate) { return executable }
        }
        return nil
    }

    func validatedExecutable(_ candidate: URL) -> URL? {
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard let values = try? resolved.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              fileManager.isExecutableFile(atPath: resolved.path) else {
            return nil
        }
        return resolved
    }

    func lexicalLinkTarget(_ link: URL) -> URL? {
        guard let raw = try? fileManager.destinationOfSymbolicLink(atPath: link.path) else { return nil }
        if isAbsolutePath(raw) { return URL(fileURLWithPath: raw).standardizedFileURL }
        return link.deletingLastPathComponent().appending(path: raw).standardizedFileURL
    }

    private func link(_ link: URL, pointsTo intendedTarget: URL) -> Bool {
        guard let target = lexicalLinkTarget(link) else { return false }
        return CoreSupport.canonical(target).pathComponents == CoreSupport.canonical(intendedTarget).pathComponents
    }

    func inspectLinkedSettings(accounts: [AccountRecord]) throws -> [LinkedSettingsDivergence] {
        var result: [LinkedSettingsDivergence] = []
        let backupRoot = paths.applicationSupport.appending(path: "backups/settings-link-repair", directoryHint: .isDirectory)
        for account in accounts {
            for relativePath in CoreSupport.settings {
                let intendedTarget = paths.sharedRoot.appending(path: relativePath).standardizedFileURL
                guard CoreSupport.entryExists(intendedTarget) else { continue }
                let localPath = account.home.appending(path: relativePath)
                if link(localPath, pointsTo: intendedTarget) { continue }
                result.append(.init(
                    accountID: account.id,
                    relativePath: relativePath,
                    localPath: localPath,
                    intendedTarget: intendedTarget,
                    localFingerprint: try linkedSettingFingerprint(localPath),
                    backupRoot: backupRoot
                ))
            }
        }
        return result
    }

    private func linkedSettingFingerprint(_ url: URL) throws -> String {
        var hasher = SHA256()
        guard CoreSupport.entryExists(url) else {
            hasher.update(data: Data("missing".utf8))
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            guard let raw = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else {
                throw AIManagerError.unsafePath("unreadable settings link \(url.lastPathComponent)")
            }
            hasher.update(data: Data("link:\(raw)".utf8))
        } else {
            try updateSourceDigest(url, relative: url.lastPathComponent, hasher: &hasher, depth: 0)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func firstExternalLink(_ root: URL, sourceRoot: URL) throws -> URL? {
        guard CoreSupport.entryExists(root) else { return nil }
        let rootValues = try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if rootValues.isSymbolicLink == true {
            guard let target = lexicalLinkTarget(root) else { throw AIManagerError.unsafePath("broken symbolic link") }
            return CoreSupport.isContained(target, by: sourceRoot) ? nil : target
        }
        guard rootValues.isDirectory == true,
              let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) else { return nil }
        var count = 0
        while let url = enumerator.nextObject() as? URL {
            count += 1
            guard count <= 500_000 else { throw AIManagerError.invalidSource("A settings tree exceeds the inspection limit.") }
            if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                enumerator.skipLinkDescendants()
                guard let target = lexicalLinkTarget(url) else { throw AIManagerError.unsafePath("broken symbolic link") }
                if !CoreSupport.isContained(target, by: sourceRoot) { return target }
            }
        }
        return nil
    }

    /// `keepLinks` hashes a link's own target path instead of the data behind it.
    func treeDigest(_ root: URL, keepLinks: Bool = false) throws -> String {
        var hasher = SHA256()
        var visited = Set<String>()
        try updateDigest(root, relative: "", hasher: &hasher, visited: &visited, depth: 0, keepLinks: keepLinks)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func updateDigest(_ url: URL, relative: String, hasher: inout SHA256, visited: inout Set<String>, depth: Int, keepLinks: Bool = false) throws {
        guard depth < 64 else { throw AIManagerError.unsafePath("symbolic-link depth exceeds 64") }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        if values.isSymbolicLink == true, keepLinks {
            let raw = try fileManager.destinationOfSymbolicLink(atPath: url.path)
            hasher.update(data: Data("\(relative)\u{0}link\u{0}\(raw)".utf8))
            return
        }
        if values.isSymbolicLink == true {
            guard let target = lexicalLinkTarget(url) else { throw AIManagerError.unsafePath("broken symbolic link") }
            // Walk the fully resolved target: a chain of links (a -> b -> file) is not a loop.
            let resolved = CoreSupport.canonical(target)
            let key = resolved.path
            guard visited.insert(key).inserted else { throw AIManagerError.unsafePath("symbolic-link cycle") }
            try updateDigest(resolved, relative: relative, hasher: &hasher, visited: &visited, depth: depth + 1)
            visited.remove(key)
            return
        }
        hasher.update(data: Data(relative.utf8))
        if values.isDirectory == true {
            let children = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey], options: [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                let childRelative = relative.isEmpty ? child.lastPathComponent : "\(relative)/\(child.lastPathComponent)"
                try updateDigest(child, relative: childRelative, hasher: &hasher, visited: &visited, depth: depth + 1, keepLinks: keepLinks)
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
            throw AIManagerError.unsafePath("special file in selected data")
        }
    }

    /// `keepLinks` copies a link as a link, so shared data behind it is never copied.
    func copyPortable(_ source: URL, to destination: URL, visited: Set<String> = [], depth: Int = 0, keepLinks: Bool = false) throws {
        guard depth < 64 else { throw AIManagerError.unsafePath("symbolic-link depth exceeds 64") }
        let values = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        if values.isSymbolicLink == true, keepLinks {
            let raw = try fileManager.destinationOfSymbolicLink(atPath: source.path)
            try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: fileManager)
            try fileManager.createSymbolicLink(atPath: destination.path, withDestinationPath: raw)
        } else if values.isSymbolicLink == true {
            guard let target = lexicalLinkTarget(source) else { throw AIManagerError.unsafePath("broken symbolic link") }
            let resolved = CoreSupport.canonical(target)
            let key = resolved.path
            guard !visited.contains(key) else { throw AIManagerError.unsafePath("symbolic-link cycle") }
            var next = visited
            next.insert(key)
            try copyPortable(resolved, to: destination, visited: next, depth: depth + 1)
        } else if values.isDirectory == true {
            try CoreSupport.privateDirectory(destination, fileManager: fileManager)
            for child in try fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: []) {
                try copyPortable(child, to: destination.appending(path: child.lastPathComponent), visited: visited, depth: depth + 1, keepLinks: keepLinks)
            }
        } else if values.isRegularFile == true {
            try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: fileManager)
            try fileManager.copyItem(at: source, to: destination)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } else {
            throw AIManagerError.unsafePath("special file cannot be copied")
        }
    }

    func portableLogicalSize(_ root: URL) throws -> Int64 {
        var count = 0
        var visited = Set<String>()
        return try portableLogicalSize(root, count: &count, visited: &visited, depth: 0)
    }

    private func portableLogicalSize(_ url: URL, count: inout Int, visited: inout Set<String>, depth: Int) throws -> Int64 {
        guard depth < 64 else { throw AIManagerError.unsafePath("symbolic-link depth exceeds 64") }
        count += 1
        guard count <= 500_000 else { throw AIManagerError.invalidSource("Linked data exceeds the 500,000-entry review limit.") }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey])
        if values.isSymbolicLink == true {
            guard let target = lexicalLinkTarget(url) else { throw AIManagerError.unsafePath("broken symbolic link") }
            let resolved = CoreSupport.canonical(target)
            let key = resolved.path
            guard visited.insert(key).inserted else { throw AIManagerError.unsafePath("symbolic-link cycle") }
            defer { visited.remove(key) }
            return try portableLogicalSize(resolved, count: &count, visited: &visited, depth: depth + 1)
        }
        if values.isDirectory == true {
            return try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: []).reduce(Int64(0)) { total, child in
                let size = try portableLogicalSize(child, count: &count, visited: &visited, depth: depth + 1)
                let (sum, overflow) = total.addingReportingOverflow(size)
                guard !overflow else { throw AIManagerError.invalidSource("Linked data size overflowed.") }
                return sum
            }
        }
        guard values.isRegularFile == true else { throw AIManagerError.unsafePath("special file in linked data") }
        return Int64(values.fileSize ?? 0)
    }

    func replaceRecoverably(source: URL, destination: URL, operation: inout RecoveryOperation, backupName: String) throws {
        let backup = operation.backup.appending(path: backupName)
        let hadDestination = CoreSupport.entryExists(destination)
        if hadDestination {
            try CoreSupport.privateDirectory(backup.deletingLastPathComponent(), fileManager: fileManager)
            try copyPortable(destination, to: backup)
        }
        let temporary = destination.deletingLastPathComponent().appending(path: ".\(destination.lastPathComponent).\(operation.id.uuidString).stage")
        if fileManager.fileExists(atPath: temporary.path) { try fileManager.removeItem(at: temporary) }
        let previous = hadDestination ? try treeDigest(destination) : nil
        if operation.touchedItems == nil { operation.touchedItems = [] }
        operation.touchedItems!.append(.init(destination: destination, backup: hadDestination ? backup : nil, expectedDigest: "", previousDigest: previous, temporary: temporary))
        try saveOperation(operation)
        try copyPortable(source, to: temporary)
        try faultInjector(.afterTemporaryCopy)
        let expected = try treeDigest(temporary)
        operation.touchedItems![operation.touchedItems!.count - 1].expectedDigest = expected
        try saveOperation(operation)
        try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: fileManager)
        try CoreSupport.publish(temporary, replacing: destination, fileManager: fileManager)
    }

    func mergeSetting(
        source: URL,
        destination: URL,
        relative: String,
        rootChoice: ConflictChoice?,
        decisions: [String: ConflictChoice],
        operation: inout RecoveryOperation
    ) throws -> Int {
        guard CoreSupport.entryExists(destination) else {
            try replaceRecoverably(source: source, destination: destination, operation: &operation, backupName: "shared-created/\(relative)")
            return 1
        }
        let sourceValues = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let destinationValues = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if sourceValues.isDirectory == true, sourceValues.isSymbolicLink != true,
           destinationValues.isDirectory == true, destinationValues.isSymbolicLink != true {
            var imported = 0
            for child in try fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: []).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                imported += try mergeSetting(
                    source: child,
                    destination: destination.appending(path: child.lastPathComponent),
                    relative: "\(relative)/\(child.lastPathComponent)",
                    rootChoice: rootChoice,
                    decisions: decisions,
                    operation: &operation
                )
            }
            return imported
        }
        guard try treeDigest(source) != treeDigest(destination) else { return 0 }
        switch decisions[relative] ?? rootChoice {
        case .keepShared: return 0
        case .useImported:
            try replaceRecoverably(source: source, destination: destination, operation: &operation, backupName: "shared/\(relative)")
            return 1
        case nil:
            throw AIManagerError.missingConflictDecisions([relative])
        }
    }
}
