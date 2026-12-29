import AppKit
import Foundation
import AIManagerCore

extension AccountViewModel {
    func beginAddAccount() async {
        guard !isUnavailable else { reportUnavailable(); return }
        guard !isBusy else { return }
        resetAccountModal()
        accountModalMode = .add
        showImport = true
        if let pending = pendingLoginSessions.first {
            accountLoginSession = pending
            selectedProviderID = pending.providerID
            accountLoginState = .waitingForLogin
            accountLoginMessage = "Finish the existing sign-in, then check it here."
        }
    }

    /// An account whose saved sign-in no longer works: verification says so, or its usage request did.
    func needsSignIn(_ account: AccountRecord) -> Bool {
        account.verification.state == .needsSignIn || providerUsage[account.id]?.needsSignIn == true
    }

    /// A Droid account whose usage check waits for the owner to allow Switch to read Droid's login.
    func needsDroidAccess(_ account: AccountRecord) -> Bool {
        account.identity.providerID == .droid && providerUsage[account.id]?.needsKeychainAccess == true
    }

    /// Provider-scoped sign-in is reserved for adding an account.
    func beginSignIn(for providerID: ProviderID) async {
        await beginAddAccount()
        guard showImport, accountLoginSession == nil else { return }
        selectedProviderID = providerID
        if ProviderChoices.builtIn.contains(providerID) { await startAccountLogin() }
    }

    func beginSignIn(for accountID: UUID) async {
        guard !isUnavailable else { reportUnavailable(); return }
        guard !isBusy, let account = status?.accounts.first(where: { $0.id == accountID }) else { return }
        let providerID = account.identity.providerID
        guard ProviderChoices.canSignInAgain(providerID) else {
            errorMessage = ProviderChoices.recoveryGuidance(for: providerID)
            return
        }
        resetAccountModal()
        accountModalMode = .add
        showImport = true
        signInAccountID = accountID
        selectedProviderID = providerID
        // The locked Name field shows the name the account is shown under; core keeps the saved Droid name.
        if selectedProviderID == .droid { droidAccountName = account.identity.label ?? account.identity.accountID ?? "Droid 1" }
        if let pending = pendingLoginSessions.first(where: { $0.accountID == accountID }) {
            accountLoginSession = pending
            accountLoginState = .waitingForLogin
            accountLoginMessage = "Finish signing in to this account, then choose Check Now."
        } else {
            await startAccountLogin()
        }
    }

    /// Empty-state copy: live logins show by themselves, so there is nothing to import.
    static let noLiveLoginText =
        "Switch shows every account that is signed in on this Mac, such as Codex or Claude Code. None was found. Sign in with the app or CLI, or add an account here."

    func beginAdvancedImport() async {
        guard !isUnavailable else { reportUnavailable(); return }
        guard !isBusy else { return }
        resetAccountModal()
        accountModalMode = .advancedImport
        showImport = true
        resetImport()
        await discover()
    }

    func beginImport() async {
        await beginAdvancedImport()
    }

    func startAccountLogin() async {
        if let manager {
            let providerID = selectedProviderID
            let providerName = providerID.guiName
            guard ProviderChoices.canSignInAgain(providerID) else {
                errorMessage = ProviderChoices.recoveryGuidance(for: providerID)
                return
            }
            await perform(
                failure: "Couldn’t start sign-in.",
                recovery: "Confirm that \(providerName) is installed, then try again."
            ) {
                let start: AccountLoginStart
                if let accountID = signInAccountID {
                    var confirmed = false
                    if providerID == .droid {
                        let identity = status?.accounts.first { $0.id == accountID }?.identity
                        let name = identity?.label ?? identity?.accountID ?? "Droid"
                        guard await confirmDroidAction(DroidAccountError.confirmSignIn(name).privacyDescription, action: "Sign in") else { return }
                        confirmed = true
                    }
                    start = try await manager.startAccountLogin(accountID: accountID, confirmDroidAccount: confirmed)
                } else {
                    start = try await manager.startAccountLogin(providerID: providerID)
                }
                accountLoginSession = start.session
                accountLoginState = .waitingForLogin
                accountLoginMessage = "Finish signing in to \(providerName), then return here and choose Check Now."
                if !pendingLoginSessions.contains(where: { $0.id == start.session.id }) {
                    pendingLoginSessions.append(start.session)
                }
                if start.opensInTerminal {
                    // Switch never launches a generic sign-in itself: Terminal runs the saved command.
                    let keys = TerminalLaunch.signInExportKeys(for: providerID)
                    let script = try makeLaunchArtifact(
                        start.launchSpec, name: "Sign In to Switch Account.command", exportKeys: keys)
                    if paths.isolationRoot != nil {
                        accountLoginMessage = "Sign-in file prepared for isolated validation. Terminal was not opened."
                    } else {
                        guard NSWorkspace.shared.open(script) else {
                            throw AIManagerError.operationFailed(
                                "Terminal could not open the \(providerName) sign-in file.")
                        }
                        accountLoginMessage = "Terminal opened. Finish signing in to \(providerName) there, then return here and choose Check Now."
                        if providerID == .droid { accountLoginMessage = "Terminal opened. Type /login, finish signing in, then exit Droid. Switch checks this temporary login automatically." }
                    }
                }
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            guard selectedProviderID == .codex || ProviderCatalog.spec(selectedProviderID) != nil else {
                throw AIManagerError.unsupportedSource("This provider is not available yet.")
            }
            let session = AccountLoginSession(
                id: UUID(uuidString: "45A9767B-D942-41B6-88D8-2410E367B815")!,
                providerID: selectedProviderID,
                createdAt: DemoData.now,
                accountID: signInAccountID
            )
            accountLoginSession = session
            pendingLoginSessions = [session]
            accountLoginState = .waitingForLogin
            accountLoginMessage = "Demo sign-in is ready to check. No browser or process was opened."
        }
        #else
        reportUnavailable()
        #endif
    }

    func checkAccountLogin(credentialChoice: ConflictChoice? = nil) async {
        guard let session = accountLoginSession else { return }
        if let manager {
            let providerName = session.providerID.guiName
            await perform(
                failure: "Couldn’t complete sign-in.",
                recovery: "Finish the \(providerName) sign-in and choose Check Now again."
            ) {
                let check: AccountLoginCheck
                do {
                    var allowRunning = false, allowDuplicate = false
                    while true {
                        do {
                            check = try await manager.checkAccountLogin(id: session.id, credentialChoice: credentialChoice,
                                droidName: droidAccountName, allowRunningDroid: allowRunning, allowDuplicateDroid: allowDuplicate)
                            break
                        } catch let error as DroidAccountError {
                            switch error {
                            case .running where !allowRunning:
                                guard await confirmDroidAction(error.localizedDescription, action: "Switch") else { return }
                                allowRunning = true
                            case .duplicateIdentity where !allowDuplicate:
                                guard await confirmDroidAction(error.privacyDescription, action: "Add anyway") else { return }
                                allowDuplicate = true
                            default: throw error
                            }
                        }
                    }
                } catch let error as AIManagerError {
                    if case .signInIdentityMismatch = error {
                        pendingLoginSessions.removeAll { $0.id == session.id }
                        accountLoginSession = nil
                        accountLoginState = .needsAttention
                        signInIdentityError = error
                        accountLoginMessage = error.localizedDescription
                    }
                    throw error
                }
                accountLoginState = check.state
                accountLoginMessage = check.message
                if let account = check.account {
                    addedAccountID = account.id
                    try await reloadStatus(using: manager)
                    selectedAccountID = account.id
                    pendingLoginSessions.removeAll { $0.id == session.id }
                    // After the account is saved and selected, so a refused key leaves Ready on this account.
                    if session.providerID == .droid, !droidAPIKey.isEmpty {
                        try await manager.setDroidUsageAPIKey(accountID: account.id, apiKey: droidAPIKey)
                        droidAPIKey = ""
                    }
                    // The saved record carries the owner's name; the sign-in result does not.
                    let name = (status?.accounts.first { $0.id == account.id } ?? account).identity.accountLabel
                    let providerName = account.identity.providerID.guiName
                    if status?.isDefault(account) != true {
                        notice = "\(name) saved."
                    } else if ProviderCatalog.spec(account.identity.providerID)?.style == .secret {
                        notice = "\(providerName) usage checks will use \(name)."
                    } else if ![ProviderID.codex, .grokBuild, .droid, .claudeCode].contains(account.identity.providerID) {
                        notice = "\(providerName) sign-in files updated for \(name). Reopen the tool to load this account."
                    } else {
                        notice = "New \(providerName) sessions will use \(name)."
                    }
                    await loadCachedUsage()
                    Task { await self.refreshAnyUsage(accountID: account.id) }
                }
            }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            accountLoginState = .completed
            accountLoginMessage = "Demo account access was saved in memory."
            pendingLoginSessions.removeAll { $0.id == session.id }
            if let accountID = session.accountID {
                selectedAccountID = accountID
            } else if session.providerID != .codex {
                selectedAccountID = addDemoProviderAccount(session.providerID).id
            } else if let account = status?.accounts.first {
                selectedAccountID = account.id
            }
            addedAccountID = selectedAccountID
        }
        #else
        reportUnavailable()
        #endif
    }

    func submitGrokAuthorizationCode(_ input: String) async -> Bool {
        guard let session = accountLoginSession, session.providerID == .grokBuild else { return false }
        var submitted = false
        if let manager {
            await perform(
                failure: "Couldn’t submit the Grok authorization code.",
                recovery: "Start Grok sign-in again if the code expired."
            ) {
                try await manager.submitAccountLoginCode(id: session.id, input: input)
                accountLoginMessage = "Authorization code submitted. Waiting for Grok to finish signing in."
                submitted = true
            }
        }
        return submitted
    }

    func cancelAccountLogin() async {
        guard let session = accountLoginSession else {
            resetAccountLogin()
            return
        }
        if let manager {
            await perform(
                failure: "Couldn’t cancel sign-in.",
                recovery: "Refresh and retry from the pending sign-in."
            ) {
                try await manager.cancelAccountLogin(id: session.id)
                pendingLoginSessions.removeAll { $0.id == session.id }
                resetAccountLogin()
            }
            // A failed cancel must never trap the user in the sheet: close it, the error stays on the window.
            if accountLoginSession?.id == session.id { closeAccountModal() }
            return
        }
        #if AI_MANAGER_PREVIEW
        guard isDemo else { reportUnavailable(); return }
        await perform {
            pendingLoginSessions.removeAll { $0.id == session.id }
            resetAccountLogin()
        }
        #else
        reportUnavailable()
        #endif
    }

    func importDroidAccount() async {
        guard let manager else { reportUnavailable(); return }
        await perform(failure: "Could not import Droid.", recovery: "Enter a name and check that Factory is signed in.") {
            let account: AccountRecord
            do {
                account = try await manager.importDroidAccount(name: droidAccountName,
                    apiKey: droidAPIKey.isEmpty ? nil : droidAPIKey)
            } catch let error as DroidAccountError {
                guard case .duplicateIdentity = error else { throw error }
                guard await confirmDroidAction(error.privacyDescription, action: "Add anyway") else { return }
                account = try await manager.importDroidAccount(name: droidAccountName,
                    apiKey: droidAPIKey.isEmpty ? nil : droidAPIKey, allowDuplicate: true)
            }
            droidAPIKey = ""
            try await reloadStatus(using: manager)
            finishProviderAccount(account)
            notice = "Droid account saved."
        }
    }

    func saveDroidUsageKey(accountID: UUID, key: String) async {
        guard let manager else { reportUnavailable(); return }
        await perform {
            try await manager.setDroidUsageAPIKey(accountID: accountID, apiKey: key)
        }
        await loadDroidUsageKeyState(accountID: accountID)
        await refreshAnyUsage(accountID: accountID)
    }

    /// Reads whether a usage key file exists for the account; the key itself is never loaded.
    func loadDroidUsageKeyState(accountID: UUID) async {
        guard let manager else { return }
        if await manager.hasDroidUsageAPIKey(accountID: accountID) {
            droidUsageKeySaved.insert(accountID)
        } else {
            droidUsageKeySaved.remove(accountID)
        }
    }

    func confirmDroidAction(_ message: String, action: String) async -> Bool {
        if let droidConfirmation { return droidConfirmation(message, action) }
        guard paths.isolationRoot == nil else { return false }
        if let presentDroidConfirm, let answer = await presentDroidConfirm(message, action) { return answer }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action)
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.last?.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    func switchWithDroidConfirmation(_ manager: AccountManager, to id: UUID) async throws -> SwitchResult? {
        let result: SwitchResult?
        do { result = try await manager.switchDefault(to: id) }
        catch let error as DroidAccountError {
            guard case .running = error else { throw error }
            guard await confirmDroidAction(error.localizedDescription, action: "Switch") else { return nil }
            result = try await manager.switchDefault(to: id, allowRunningDroid: true)
        }
        if let result, status?.accounts.first(where: { $0.id == id })?.identity.providerID == .droid {
            await announceUnfinishedMissions(after: result, manager)
        }
        return result
    }

    /// Leaving an account that owns unfinished missions: one notice. The missions stay with it.
    private func announceUnfinishedMissions(after result: SwitchResult, _ manager: AccountManager) async {
        defer { Task { await self.refreshDroidMissions() } }
        guard let previous = status?.accounts.first(where: { $0.id == result.previousAccountID }),
              let count = try? await manager.unfinishedDroidMissions(after: result), count > 0 else { return }
        postMessage(DroidMissionReader.unfinishedNotice(count: count, owner: previous.identity.accountLabel))
    }

    func refreshDroidMissions() async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        guard let manager else { return }
        let hasDroid = status?.accounts.contains { $0.identity.providerID == .droid } == true
        let missions = hasDroid ? ((try? await manager.droidMissions()) ?? []) : []
        if missions != droidMissions { droidMissions = missions }
    }

    func setDroidMissionOwner(_ mission: DroidMission, to accountID: UUID) async {
        #if AI_MANAGER_PREVIEW
        if isDemo {
            if let index = droidMissions.firstIndex(where: { $0.id == mission.id }) { droidMissions[index].owner = accountID }
            return
        }
        #endif
        guard let manager else { return }
        await perform(failure: "Couldn’t save the mission owner.", recovery: "Try again.") {
            try await manager.setDroidMissionOwner(folder: mission.id, accountID: accountID)
            await refreshDroidMissions()
        }
    }

    /// Opens `droid --resume <id>` in Terminal, in the mission's folder. A different known owner
    /// first gets a confirmed, guarded switch of the Droid default.
    func resumeDroidMission(_ mission: DroidMission) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { notice = "Demo mission. No Terminal process was started."; return }
        #endif
        guard let manager else { return }
        await perform(failure: "Couldn’t resume the mission.", recovery: "Check the mission folder, then try again.") {
            if let owner = mission.owner, owner != status?.defaultAccountID(for: .droid),
               let account = status?.accounts.first(where: { $0.id == owner }) {
                guard await confirmDroidAction("Switch Droid to \(account.identity.accountLabel) and resume this mission?", action: "Switch and Resume"),
                      try await switchWithDroidConfirmation(manager, to: owner) != nil else { return }
                try await reloadStatus(using: manager)
            }
            try await openDroidMission(mission, arguments: ["--resume", mission.id], name: "Resume Droid mission")
        }
    }

    /// Starts a new mission on the default account from the plan of done and left features.
    func startDroidMissionHere(_ mission: DroidMission) async {
        #if AI_MANAGER_PREVIEW
        if isDemo { notice = "Demo mission. No Terminal process was started."; return }
        #endif
        guard let manager else { return }
        await perform(failure: "Couldn’t start the mission.", recovery: "Check the mission folder, then try again.") {
            guard let id = status?.defaultAccountID(for: .droid),
                  let account = status?.accounts.first(where: { $0.id == id }) else { throw AIManagerError.accountNotFound }
            let name = account.identity.accountLabel
            guard await confirmDroidAction(
                "Start a new mission on \(name) from this plan? It skips \(mission.completed) done \(mission.completed == 1 ? "feature" : "features") and uses \(name)’s credit.",
                action: "Start") else { return }
            let plan = try await manager.writeDroidMissionPlan(folder: mission.id)
            try await openDroidMission(
                mission, arguments: ["exec", "--mission", "-f", plan.path, "--auto", "high"], name: "Start Droid mission")
        }
    }

    private func openDroidMission(_ mission: DroidMission, arguments: [String], name: String) async throws {
        var isDirectory: ObjCBool = false
        guard let manager, let id = status?.defaultAccountID(for: .droid) else { throw AIManagerError.accountNotFound }
        guard FileManager.default.fileExists(atPath: mission.workingDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AIManagerError.operationFailed("The mission’s folder is gone: \(mission.workingDirectory)")
        }
        let spec = try await manager.launchSpec(
            accountID: id, arguments: arguments,
            workingDirectory: URL(fileURLWithPath: mission.workingDirectory, isDirectory: true))
        try openInTerminal(spec, tool: "Droid mission", name: "\(name) \(mission.id.prefix(8)).command")
    }

    /// Environment variable that may prefill a credential field. Never read in Preview or in an
    /// isolated validation run.
    func environmentPrefill(for field: CredentialField) -> String? {
        #if AI_MANAGER_PREVIEW
        if isDemo { return nil }
        #endif
        guard paths.isolationRoot == nil else { return nil }
        let environment = ProcessInfo.processInfo.environment
        return field.env.lazy.compactMap { environment[$0] }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Saves typed credentials for a `.secret` provider. Returns true when the account was saved.
    func addProviderAccount(providerID: ProviderID, fields: [String: String]) async -> Bool {
        var saved = false
        if let manager {
            await perform(
                failure: "Couldn’t save the account.",
                recovery: "Check the credentials and try again."
            ) {
                let record = try await manager.addProviderAccount(providerID: providerID, fields: fields)
                try await reloadStatus(using: manager)
                finishProviderAccount(record)
                saved = true
            }
        } else {
            #if AI_MANAGER_PREVIEW
            guard isDemo else { reportUnavailable(); return false }
            await perform {
                finishProviderAccount(addDemoProviderAccount(providerID))
                saved = true
            }
            #else
            reportUnavailable()
            #endif
        }
        if saved, let id = selectedAccountID { Task { await self.refreshAnyUsage(accountID: id) } }
        return saved
    }

    /// Saves the sign-in that the provider's own app or CLI currently holds.
    func importLiveProviderAccount(providerID: ProviderID) async -> Bool {
        var saved = false
        if let manager {
            await perform(
                failure: "Couldn’t import the current sign-in.",
                recovery: "Sign in with the official app or CLI, then try again."
            ) {
                let record = try await manager.importLiveProviderAccount(providerID: providerID)
                try await reloadStatus(using: manager)
                finishProviderAccount(record)
                saved = true
            }
        } else {
            #if AI_MANAGER_PREVIEW
            guard isDemo else { reportUnavailable(); return false }
            await perform {
                finishProviderAccount(addDemoProviderAccount(providerID))
                saved = true
            }
            #else
            reportUnavailable()
            #endif
        }
        if saved, let id = selectedAccountID { Task { await self.refreshAnyUsage(accountID: id) } }
        return saved
    }

    /// Identity of the sign-in that the provider currently holds, read without changing anything.
    func liveProviderIdentity(_ providerID: ProviderID) async -> CredentialIdentity? {
        if let manager { return await manager.liveProviderIdentity(providerID: providerID) }
        #if AI_MANAGER_PREVIEW
        if isDemo { return DemoData.liveIdentity(providerID) }
        #endif
        return nil
    }

    /// Marks every file-based provider whose real login exists on this Mac. Each read runs on the
    /// account manager's actor, not on the main actor, and changes nothing.
    func detectSignedInProviders() async {
        // A spec whose files are all optional (Muse) reads as signed in on an empty home, so it
        // cannot be detected from files alone.
        let specs = ProviderCatalog.addable.filter { $0.style == .files && $0.files.contains { !$0.optional } }
        var found: Set<ProviderID> = []
        #if AI_MANAGER_PREVIEW
        if isDemo {
            found = Set(specs.map(\.id).filter { DemoData.signedInOnThisMac.contains($0.rawValue) })
        } else {
            for spec in specs where await liveProviderIdentity(spec.id) != nil { found.insert(spec.id) }
        }
        #else
        for spec in specs where await liveProviderIdentity(spec.id) != nil { found.insert(spec.id) }
        #endif
        if found != signedInProviderIDs { signedInProviderIDs = found }
    }

    func openDashboard(_ url: URL) {
        #if AI_MANAGER_PREVIEW
        if isDemo {
            notice = "The dashboard opens in production. The browser was not opened from Preview."
            return
        }
        #endif
        if paths.isolationRoot != nil {
            notice = "Dashboard link validated in isolation. The browser was not opened."
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func finishProviderAccount(_ record: AccountRecord) {
        selectedAccountID = record.id
        addedAccountID = record.id
        accountLoginState = .completed
        accountLoginMessage = "\(record.identity.providerID.guiName) account was saved."
        notice = nil
    }

    func resetImport() {
        actionGeneration += 1
        importPlan = nil
        importResult = nil
        conflictChoices = [:]
    }

    /// Done on the last add or import step: saves a changed name first. A refused name keeps the sheet open
    /// with the error, so the typed name is not lost.
    /// Done on the last add or import step: names the account that step added, never the selected one.
    func finishAddedAccount(name: String, draft: String) async {
        // A second Done while the rename runs must not close the sheet before the rename answers.
        guard !isBusy else { return }
        if let accountID = addedAccountID, name.trimmingCharacters(in: .whitespacesAndNewlines) != draft {
            await renameAccount(accountID, to: name)
            guard errorMessage == nil else { return }
        }
        closeAccountModal()
    }

    func closeAccountModal() {
        actionGeneration += 1
        showImport = false
        resetImport()
        accountModalMode = .add
        resetAccountLogin()
    }

    func resetAccountModal() {
        actionGeneration += 1
        errorMessage = nil
        notice = nil
        resetImport()
        resetAccountLogin()
        droidAPIKey = ""
        // With Privacy mode on, the new Droid name field starts empty and takes the typed real name.
        droidAccountName = EmailPrivacy.isPrivacyMode()
            ? "" : "Droid \((status?.accounts.filter { $0.identity.providerID == .droid }.count ?? 0) + 1)"
    }

    func resetAccountLogin() {
        signInAccountID = nil
        addedAccountID = nil
        accountLoginSession = nil
        accountLoginState = nil
        accountLoginMessage = nil
        selectedProviderID = .codex
    }
}
