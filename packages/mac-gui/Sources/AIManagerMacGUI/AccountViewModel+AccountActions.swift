import AppKit
import Foundation
import AIManagerCore

extension AccountViewModel {
    func discover(explicit: URL? = nil) async {
        if let manager {
            await perform(
                failure: "Couldn’t find Codex accounts.",
                recovery: "Choose another folder or check its permissions."
            ) {
                discoveries = await manager.discover(explicit: explicit)
                let selectedPath = explicit.map {
                    $0.lastPathComponent == "auth.json" ? $0.deletingLastPathComponent() : $0
                }
                if let selectedPath,
                   let source = discoveries.first(where: {
                       $0.path.standardizedFileURL.path == selectedPath.standardizedFileURL.path
                   }) {
                    selectedSourceID = source.id
                } else if !discoveries.contains(where: { $0.id == selectedSourceID }) {
                    selectedSourceID = discoveries.first(where: { $0.support == .supportedChatGPT })?.id
                }
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            discoveries = DemoData.discoveries
            if !discoveries.contains(where: { $0.id == selectedSourceID }) {
                selectedSourceID = discoveries.first(where: { $0.support == .supportedChatGPT })?.id
            }
            notice = "Demo sources refreshed. No files were inspected."
        }
        #else
        reportUnavailable()
        #endif
    }

    func chooseSource() async {
        if manager != nil {
            let panel = NSOpenPanel()
            panel.title = "Choose Codex Data"
            panel.message = "Select a Codex home folder or its auth.json file."
            panel.prompt = "Choose"
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = false
            panel.showsHiddenFiles = true
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            guard panel.runModal() == .OK, let url = panel.url else { return }
            await discover(explicit: url)
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            selectedSourceID = DemoData.manualSource.id
            if !discoveries.contains(where: { $0.id == DemoData.manualSource.id }) {
                discoveries.append(DemoData.manualSource)
            }
            notice = "Demo source selected. No file picker was opened."
        }
        #else
        reportUnavailable()
        #endif
    }

    func reviewImport() async {
        if let manager {
            guard let source = discoveries.first(where: { $0.id == selectedSourceID }) else {
                errorMessage = "Choose a supported source."
                return
            }
            await perform(
                failure: "Couldn’t prepare the import.",
                recovery: "Choose the source again and review its files."
            ) {
                importPlan = try await manager.planImport(source: source.path, mode: importMode)
                conflictChoices = [:]
                importResult = nil
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        guard let source = discoveries.first(where: { $0.id == selectedSourceID }),
              source.support == .supportedChatGPT,
              let identity = source.identity else {
            errorMessage = "Choose a supported source."
            return
        }
        await perform {
            importPlan = DemoData.importPlan(source: source, identity: identity, mode: importMode, paths: paths)
            conflictChoices = [:]
            importResult = nil
        }
        #else
        reportUnavailable()
        #endif
    }

    func commitImport() async {
        guard let plan = importPlan else {
            if isUnavailable { reportUnavailable() }
            return
        }
        if let manager {
            await perform(
                failure: "Couldn’t import the account.",
                recovery: "Open Backup before retrying if an interrupted operation is listed."
            ) {
                importResult = try await manager.importAccount(plan: plan, decisions: conflictChoices)
                addedAccountID = importResult?.account.id
                try await reloadStatus(using: manager)
                selectedAccountID = importResult?.account.id
            }
            if let accountID = importResult?.account.id {
                Task { await self.refreshAnyUsage(accountID: accountID) }
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        let missing = plan.conflicts.filter { conflictChoices[$0.relativePath] == nil }.map(\.relativePath)
        guard missing.isEmpty else {
            errorMessage = "Choose how to resolve: \(missing.joined(separator: ", "))"
            return
        }
        await perform {
            var result = DemoData.importResult(plan: plan)
            if var current = status {
                if let index = current.accounts.firstIndex(where: { $0.identity.login == result.account.identity.login }) {
                    result.account.id = current.accounts[index].id
                    current.accounts[index] = result.account
                } else {
                    current.accounts.append(result.account)
                }
                status = current
            }
            importResult = result
            addedAccountID = result.account.id
            selectedAccountID = result.account.id
            notice = "Demo import completed in memory."
        }
        #else
        reportUnavailable()
        #endif
    }

    func reviewExternalSetting(_ relativePath: String) async {
        if let manager {
            guard let plan = importPlan else {
                errorMessage = "Review an import plan before reviewing linked data."
                return
            }
            await perform(
                failure: "Couldn’t review the linked data.",
                recovery: "Check that the linked folder is connected, then review it again."
            ) {
                importPlan = try await manager.reviewExternalSetting(
                    plan: plan, relativePath: relativePath)
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            guard var plan = importPlan,
                  let index = plan.conflicts.firstIndex(where: { $0.relativePath == relativePath }) else { return }
            plan.conflicts[index].externalTargetBytes = 12_480
            importPlan = plan
            notice = "Demo linked data reviewed. No file was opened."
        }
        #else
        reportUnavailable()
        #endif
    }

    /// `announce: false` skips the "New sessions will use this account" notification; Auto switch
    /// sends its own.
    func switchDefault(to requestedID: UUID? = nil, announce: Bool = true) async {
        if let manager {
            guard let id = requestedID ?? selectedAccountID,
                  let providerID = status?.accounts.first(where: { $0.id == id })?
                    .identity.providerID else { return }
            let providerName = providerID.guiName
            await perform(
                failure: "Couldn’t change the default account.",
                recovery: "Resolve any item in Backup, then try again."
            ) {
                guard let result = try await switchWithDroidConfirmation(manager, to: id) else { return }
                try await reloadStatus(using: manager)
                selectedAccountID = id
                let count = result.droidSessionBinding.map { $0.updatedCount + $0.unchangedCount } ?? 0
                let updated = "\(count) \(count == 1 ? "chat" : "chats") moved to this account."
                if let binding = result.droidSessionBinding, binding.pending {
                    lastDroidBindingReport = binding
                    notice = "Account switched. Droid chats move to it later, on their own."
                } else if let binding = result.droidSessionBinding, !binding.warnings.isEmpty {
                    notice = "Account switched. \(updated)"
                } else if announce {
                    if ProviderCatalog.spec(providerID)?.style == .secret {
                        notice = "\(providerName) usage checks will use this account."
                    } else if ![ProviderID.codex, .grokBuild, .droid, .claudeCode].contains(providerID) {
                        notice = "\(providerName) sign-in files updated. Reopen the tool to load this account."
                    } else {
                        notice = count > 0
                            ? "New \(providerName) sessions will use this account. \(updated)"
                            : "New \(providerName) sessions will use this account."
                    }
                }
            }
            if status?.defaultAccountID(for: providerID) == id {
                await loadCachedUsage()
                if shouldRefreshDefaultUsage, let defaultID = status?.defaultAccountID {
                    Task { await self.refreshAnyUsage(accountIDs: [defaultID], automatic: true) }
                }
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        guard let id = requestedID ?? selectedAccountID, var current = status,
              let account = current.accounts.first(where: { $0.id == id }) else { return }
        await perform {
            current.setDefaultAccountID(id, for: account.identity.providerID)
            status = current
            selectedAccountID = id
            notice = "Future demo sessions will use this account. Existing sessions are unchanged."
        }
        #else
        reportUnavailable()
        #endif
    }

    func checkAccount(_ requestedID: UUID? = nil) async {
        if let manager {
            guard let id = requestedID ?? selectedAccountID else { return }
            await perform(failure: "Couldn’t check the account files.", recovery: "Try the check again.") {
                let result = await manager.checkAccount(accountID: id)
                try await reloadStatus(using: manager)
                selectedAccountID = id
                // A failed check needs action, so it goes to the red bar, not a passing message.
                switch result.verification.state {
                case .verifiedLocally, .verifiedWithCodex: notice = "Account checked."
                default: errorMessage = result.verification.detail
                }
                if let usage = result.usage {
                    providerUsage[id, default: ProviderUsageState()].codexSnapshot = usage
                    await prepareUsageCache()
                    try await usageCache?.upsertSuccess(accountID: id, snapshot: usage)
                    await loadCachedUsage()
                }
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        guard let id = requestedID ?? selectedAccountID, var current = status,
              let index = current.accounts.firstIndex(where: { $0.id == id }) else { return }
        await perform {
            current.accounts[index].verification = VerificationResult(
                state: .verifiedWithCodex,
                checkedAt: DemoData.now,
                detail: "Demo account check passed without a network request."
            )
            status = current
            selectedAccountID = id
            notice = current.accounts[index].verification.detail
        }
        #else
        reportUnavailable()
        #endif
    }

    func verify() async {
        await checkAccount()
    }

    func openAccount(_ requestedID: UUID? = nil) async {
        if let manager {
            guard let id = requestedID ?? selectedAccountID,
                  let providerID = status?.accounts.first(where: { $0.id == id })?
                    .identity.providerID else { return }
            let providerName = providerID.guiName
            await perform(
                failure: "Couldn’t open \(providerName).",
                recovery: "Check the saved account, then try again."
            ) {
                if status?.defaultAccountID(for: providerID) != id {
                    guard try await switchWithDroidConfirmation(manager, to: id) != nil else { return }
                    try await reloadStatus(using: manager)
                    selectedAccountID = id
                }
                try openInTerminal(try await manager.launchSpec(accountID: id), tool: providerName)
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            guard let id = requestedID ?? selectedAccountID,
                  var current = status,
                  let account = current.accounts.first(where: { $0.id == id }) else { return }
            current.setDefaultAccountID(id, for: account.identity.providerID)
            status = current
            selectedAccountID = id
            notice = "Demo account opened. No Terminal process was started."
        }
        #else
        reportUnavailable()
        #endif
    }

    /// Auto switch: opens a stopped Codex or Claude Code session again in a new Terminal window on
    /// the current default account. Terminal opens behind the front app. False when it could not.
    func openResume(_ resume: CLIResume) async -> Bool {
        guard let manager, paths.isolationRoot == nil else { return false }
        let providerID: ProviderID = resume.tool == .codex ? .codex : .claudeCode
        guard let id = status?.defaultAccountID(for: providerID) else { return false }
        do {
            let spec = try await manager.launchSpec(
                accountID: id, arguments: resume.arguments,
                workingDirectory: URL(fileURLWithPath: resume.cwd, isDirectory: true))
            let script = try makeLaunchArtifact(
                spec, name: "Resume \(resume.tool.rawValue) \(resume.sessionID.prefix(8)).command")
            guard let terminal = NSWorkspace.shared.urlForApplication(toOpen: script) else { return false }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: configuration)
            return true
        } catch {
            return false
        }
    }

    func moveAccount(_ accountID: UUID, to targetID: UUID) async {
        guard let accounts = status?.accounts,
              let source = accounts.firstIndex(where: { $0.id == accountID }),
              let target = accounts.firstIndex(where: { $0.id == targetID }),
              source != target else { return }
        var ids = accounts.map(\.id)
        ids.insert(ids.remove(at: source), at: target)
        await perform(
            failure: "Couldn’t save the account order.",
            recovery: "Refresh accounts, then try again."
        ) {
            if let manager {
                status = try await manager.reorderAccounts(ids)
                return
            }
            #if AI_MANAGER_PREVIEW
            guard isDemo, var current = status else { return }
            let records = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
            current.accounts = ids.compactMap { records[$0] }
            status = current
            #endif
        }
    }

    /// Privacy mode shows a made-up name, so the dialog would reveal the real one.
    func canRename(_ account: AccountRecord) -> Bool {
        !EmailPrivacy.isPrivacyMode()
    }

    /// Saves the owner's name for any account. An empty name goes back to the automatic name.
    func renameAccount(_ accountID: UUID, to name: String) async {
        await perform(failure: "Couldn’t rename the account.") {
            if let manager {
                status = try await manager.renameAccount(accountID, to: name)
                return
            }
            #if AI_MANAGER_PREVIEW
            guard isDemo, var current = status,
                  let index = current.accounts.firstIndex(where: { $0.id == accountID }) else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            current.accounts[index].identity.label = trimmed.isEmpty ? nil : try AccountManager.accountName(trimmed)
            status = current
            #endif
        }
    }

    func adjacentAccountID(to accountID: UUID, offset: Int) -> UUID? {
        guard let accounts = status?.accounts,
              let index = accounts.firstIndex(where: { $0.id == accountID }),
              accounts.indices.contains(index + offset) else { return nil }
        return accounts[index + offset].id
    }

    func repairLinkedSetting(_ issue: LinkedSettingsDivergence) async {
        if let manager {
            await perform(
                failure: "Couldn’t repair the account data.",
                recovery: "Refresh the account and review the changed entry again."
            ) {
                _ = try await manager.repairLinkedSetting(
                    accountID: issue.accountID,
                    relativePath: issue.relativePath,
                    reviewedFingerprint: issue.localFingerprint
                )
                try await reloadStatus(using: manager)
                notice = "Account data restored."
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            guard var current = status else { return }
            current.linkedSettingsDivergences.removeAll { $0.id == issue.id }
            status = current
            notice = "Demo account data repaired in memory."
        }
        #else
        reportUnavailable()
        #endif
    }

    func canDeleteAccount(_ accountID: UUID) -> Bool {
        // A default with no replacement is still removable; the core then only clears the default.
        status?.accounts.contains { $0.id == accountID } == true
    }

    func deletionReplacement(for accountID: UUID) -> AccountRecord? {
        guard let providerID = status?.accounts.first(where: { $0.id == accountID })?
            .identity.providerID else { return nil }
        let candidates = status?.accounts.filter {
            $0.id != accountID && $0.identity.providerID == providerID
                && $0.verification.state != .needsSignIn
                && $0.verification.state != .unsupported
        } ?? []
        for preferred in [selectedAccountID, previousSelectedAccountID] {
            if let account = candidates.first(where: { $0.id == preferred }) { return account }
        }
        return candidates.filter { $0.lastUsedAt != nil }.max {
            ($0.lastUsedAt ?? .distantPast) < ($1.lastUsedAt ?? .distantPast)
        } ?? candidates.first
    }

    private func removeFromStatus(_ account: AccountRecord, replacement: UUID?) {
        guard var current = status else { return }
        current.accounts.removeAll { $0.id == account.id }
        if current.isDefault(account) {
            current.setDefaultAccountID(replacement, for: account.identity.providerID)
        }
        current.linkedSettingsDivergences.removeAll { $0.accountID == account.id }
        status = current
    }

    func deleteAccount(_ accountID: UUID) async {
        guard let account = status?.accounts.first(where: { $0.id == accountID }) else { return }
        guard !isBusy else {
            errorMessage = "Couldn’t delete the account. Wait for the current action to finish, then try again."
            return
        }
        let replacement = status?.defaultAccountID(for: account.identity.providerID) == accountID
            ? deletionReplacement(for: accountID)?.id : nil
        if let manager {
            var deleted = false
            await perform(
                failure: "Couldn’t delete the account.",
                recovery: "Refresh accounts, then try again."
            ) {
                let result: AccountDeletionResult
                do {
                    if let usage = providerUsage[accountID]?.usage {
                        try await manager.retainProviderUsage(accountID: accountID, usage: usage)
                    }
                    result = try await manager.deleteAccount(
                        accountID: accountID,
                        replacementDefaultAccountID: replacement)
                    UserDefaults.standard.removeObject(forKey: UsageRefreshPause.key(accountID))
                } catch {
                    try? await reloadStatus(using: manager, refreshHistory: false)
                    throw error
                }
                do {
                    try await reloadStatus(using: manager, refreshHistory: false)
                } catch {
                    removeFromStatus(account, replacement: result.replacementDefaultAccountID)
                    errorMessage = "Account deleted. Couldn’t reload the account list. Refresh accounts."
                }
                accountHistory[accountID] = nil
                providerUsage[accountID] = nil
                persistProviderUsage()
                if usageErrorAccountID == accountID {
                    usageError = nil
                    usageErrorAccountID = nil
                }
                if selectedAccountID == accountID {
                    selectedAccountID = status?.firstDefaultAccountID ?? status?.accounts.first?.id
                }
                let accountName = account.identity.accountLabel
                notice = "\(accountName) deleted."
                deleted = true
            }
            if deleted { await loadUsageHistory(maxAge: 0) }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            removeFromStatus(account, replacement: replacement)
            accountHistory[accountID] = nil
            providerUsage[accountID] = nil
            if selectedAccountID == accountID {
                selectedAccountID = status?.firstDefaultAccountID ?? status?.accounts.first?.id
            }
            let accountName = account.identity.accountLabel
            notice = "\(accountName) was deleted from the demo."
        }
        #else
        reportUnavailable()
        #endif
    }

    func copyPath(_ path: String) -> Bool {
        guard !isUnavailable, !path.isEmpty else { return false }
        #if AI_MANAGER_PREVIEW
        if isDemo { return true }
        #endif
        if paths.isolationRoot != nil { return true }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(path, forType: .string)
    }

    func copySavedAuthPath(for requestedID: UUID? = nil) {
        guard !isUnavailable else { reportUnavailable(); return }
        let account = status?.accounts.first { $0.id == (requestedID ?? selectedAccountID) }
        guard let credential = account?.credentialFile.path else { return }
        let pathName = account?.identity.providerID == .claudeCode ? "Profile config path" : "Sign-in file path"
        #if AI_MANAGER_PREVIEW
        if isDemo {
            notice = "Demo \(pathName.lowercased()) ready. The clipboard was not changed."
            return
        }
        #endif
        if paths.isolationRoot != nil {
            notice = "\(pathName) validated in isolation. The clipboard was not changed."
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(credential, forType: .string)
            notice = "\(pathName) copied."
        }
    }

    func copyWarnings(_ warnings: [String]) {
        let warnings = warnings
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !warnings.isEmpty else { return }
        let text = warnings.count == 1
            ? warnings[0]
            : warnings.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n\n")
        let noun = warnings.count == 1 ? "Warning" : "\(warnings.count) warnings"
        #if AI_MANAGER_PREVIEW
        if isDemo {
            notice = "\(noun) ready to copy in the production app."
            return
        }
        #endif
        if paths.isolationRoot != nil {
            notice = "\(noun) validated in isolation. The clipboard was not changed."
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            notice = "\(noun) copied."
        }
    }

    func showDataLocation(_ location: URL, name: String) {
        guard !isUnavailable else { reportUnavailable(); return }
        #if AI_MANAGER_PREVIEW
        if isDemo {
            notice = "\(name) is available in production. Finder was not opened from Preview."
            return
        }
        #endif
        if paths.isolationRoot != nil {
            notice = "\(name) was validated in isolation. Finder was not opened."
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([location])
        }
    }

    func recover() async {
        if let manager {
            await perform(
                failure: "Couldn’t finish the interrupted operation.",
                recovery: "Review the pending item and its protected backup before retrying."
            ) {
                let results: [RecoveryResult]
                do { results = try await manager.recover() }
                catch let error as DroidAccountError {
                    guard case .running = error else { throw error }
                    guard await confirmDroidAction(error.localizedDescription, action: "Recover") else { return }
                    results = try await manager.recover(allowRunningDroid: true)
                }
                notice = results.isEmpty ? "No backup work was needed."
                    : results.contains { $0.outcome == .conflict } ? "Backup work needs your choice."
                    : "Backup work finished."
                try await reloadStatus(using: manager)
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            guard var current = status else { return }
            let count = current.pendingRecovery.count
            current.pendingRecovery = []
            status = current
            notice = count == 0 ? "No backup work was needed." : "Demo backup work completed in memory."
        }
        #else
        reportUnavailable()
        #endif
    }

    func resolveRecoveryConflict(_ operation: RecoveryOperation, choice: RecoveryConflictChoice) async {
        if let manager {
            await perform(
                failure: "Couldn’t resolve the backup conflict.",
                recovery: "Confirm that Codex is closed, then review the protected backup and retry."
            ) {
                let result: RecoveryResult
                do {
                    result = try await manager.resolveRecoveryConflict(operationID: operation.id, choice: choice)
                } catch let error as DroidAccountError {
                    guard case .running = error else { throw error }
                    guard await confirmDroidAction(error.localizedDescription, action: "Recover") else { return }
                    result = try await manager.resolveRecoveryConflict(operationID: operation.id, choice: choice, allowRunningDroid: true)
                }
                notice = operation.kind == "delete-account" ? result.message
                    : choice == .preserveCurrent ? "Current files kept." : "Protected backup restored."
                try await reloadStatus(using: manager)
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            guard var current = status else { return }
            current.pendingRecovery.removeAll { $0.id == operation.id }
            status = current
            notice = choice == .preserveCurrent
                ? "Current demo files kept; the protected backup remains available."
                : "Protected demo backup restored; the replaced files remain preserved."
        }
        #else
        reportUnavailable()
        #endif
    }

    #if AI_MANAGER_PREVIEW
    /// Adds (or reuses) a synthetic saved account for a generic provider.
    func addDemoProviderAccount(_ providerID: ProviderID) -> AccountRecord {
        guard var current = status else { preconditionFailure("Demo status is missing") }
        if let existing = current.accounts.first(where: { $0.identity.providerID == providerID }) {
            return existing
        }
        let record = DemoData.genericAccount(providerID)
        current.accounts.append(record)
        if current.defaultAccountID(for: providerID) == nil {
            current.setDefaultAccountID(record.id, for: providerID)
        }
        status = current
        providerUsage[record.id] = ProviderUsageState(
            usage: DemoData.providerUsage(for: providerID, offset: 0), checkedAt: DemoData.now)
        if providerID == .claudeCode { claudeActivity = DemoData.claudeActivity }
        if providerID == .droid { droidActivity = DemoData.droidActivity }
        return record
    }

    func showDemoError() {
        guard isDemo else { return }
        errorMessage = "The selected account needs sign-in before it can be opened."
    }
    #endif

    /// Opens the launch file in Terminal. An isolated validation run only writes it.
    func openInTerminal(_ spec: LaunchSpec, tool: String, name: String = "Open Switch Account.command") throws {
        let script = try makeLaunchArtifact(spec, name: name)
        if paths.isolationRoot != nil {
            notice = "Account launch file prepared for isolated validation. Terminal was not opened."
            return
        }
        guard NSWorkspace.shared.open(script) else {
            throw AIManagerError.operationFailed("Terminal could not open the \(tool) launch file.")
        }
        notice = "\(tool) opened in Terminal."
    }

    func makeLaunchArtifact(
        _ spec: LaunchSpec, name: String = "Open Switch Account.command", exportKeys: [String]? = nil
    ) throws -> URL {
        let directory = paths.applicationSupport.appending(path: "Launch", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let url = directory.appending(path: name)
        var exports = (exportKeys ?? ["CODEX_HOME", "GROK_HOME", "CLAUDE_CONFIG_DIR", "FACTORY_HOME_OVERRIDE", "FACTORY_DISABLE_KEYRING"]).compactMap { key in
            spec.environment[key].map { "export \(key)=\(shellQuote($0))" }
        }
        if exportKeys == nil, spec.arguments.contains("--resume"), spec.executable.path.contains("claude") {
            exports.append("unset CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG")
            if spec.environment[ClaudeResume.dialog] == "1" {
                exports.append("export CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1")
            }
        }
        if exportKeys == nil, paths.isolationRoot != nil, let home = spec.environment["HOME"] {
            exports.append("export HOME=\(shellQuote(home))")
        }
        let command = ([spec.executable.path] + spec.arguments).map(shellQuote).joined(separator: " ")
        let workingDirectory = spec.workingDirectory.map { "cd \(shellQuote($0.path))\n" } ?? ""
        let contents = (
            ["#!/bin/zsh", "set -e", "unset FACTORY_API_KEY OPENAI_API_KEY CODEX_ACCESS_TOKEN XAI_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_AWS_API_KEY ANTHROPIC_BASE_URL CLAUDE_CODE_OAUTH_TOKEN CLAUDE_SECURESTORAGE_CONFIG_DIR CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_ANTHROPIC_AWS"]
                + exports + [workingDirectory + "exec \(command)"]
        ).joined(separator: "\n") + "\n"
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
