import Foundation
import XCTest
@testable import AIManagerCore

final class AccountDeletionTests: XCTestCase {
    private var root: URL!
    private var paths: ManagerPaths!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        root = fileManager.temporaryDirectory.appending(
            path: "AccountDeletionTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        paths = .init(
            applicationSupport: root.appending(path: "support", directoryHint: .isDirectory),
            credentialStore: root.appending(path: "user/.switch/codex", directoryHint: .isDirectory),
            defaultHome: root.appending(path: "user/.codex", directoryHint: .isDirectory),
            sharedRoot: root.appending(path: "user/.codex", directoryHint: .isDirectory),
            orcaAccountsRoot: root.appending(path: "orca", directoryHint: .isDirectory),
            codexExecutable: TestCLI.trueExecutable,
            isolationRoot: root
        )
        try privateDirectory(paths.defaultHome)
    }

    override func tearDownWithError() throws {
        if let root { try? fileManager.removeItem(at: root) }
    }

    func testDeletesOnlyManagedHomeVaultAndRegistryRecord() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let source = root.appending(path: "source", directoryHint: .isDirectory)
        let shared = paths.sharedRoot.appending(path: "config.toml")
        try privateDirectory(source)
        try privateWrite(authData(account: "one"), to: source.appending(path: "auth.json"))
        try Data("shared".utf8).write(to: shared)
        let plan = try await manager.planImport(source: source, mode: .authOnly)
        let account = try await manager.importAccount(plan: plan).account

        let result = try await manager.deleteAccount(accountID: account.id)

        XCTAssertEqual(result.accountID, account.id)
        XCTAssertTrue(result.removedManagedHome)
        XCTAssertTrue(result.removedCredential)
        XCTAssertFalse(CoreSupport.entryExists(account.home))
        XCTAssertFalse(CoreSupport.entryExists(account.credentialFile))
        XCTAssertTrue(CoreSupport.entryExists(source))
        XCTAssertEqual(try Data(contentsOf: shared), Data("shared".utf8))
        let status = try await manager.status()
        XCTAssertTrue(status.accounts.isEmpty)
    }

    /// Owner rule: delete removes every copy of the sign-in (only usage stats stay), and the same login signs in again.
    func testDeleteRemovesEverySavedCopyOfTheSignInAndTheSameLoginSignsInAgain() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let first = try await importAccount("first", manager: manager)
        let second = try await importAccount("second", manager: manager)
        _ = try await manager.switchDefault(to: first.id)
        // Switching away keeps a recovery backup with first's live sign-in.
        _ = try await manager.switchDefault(to: second.id)
        // A sign-in again with new access keeps an import backup (no receipt) with the old one.
        let refresh = root.appending(path: "source-first-refresh", directoryHint: .isDirectory)
        try privateDirectory(refresh)
        try privateWrite(authData(account: "first", access: "refreshed"), to: refresh.appending(path: "auth.json"))
        let refreshPlan = try await manager.planImport(source: refresh, mode: .authOnly)
        _ = try await manager.importAccount(plan: refreshPlan, decisions: ["auth.json": .useImported])
        XCTAssertFalse(savedLogins(of: "first").isEmpty, "setup: a backup holds first's sign-in")

        _ = try await manager.deleteAccount(accountID: first.id)

        XCTAssertEqual(savedLogins(of: "first"), [], "a deleted account's sign-in must not survive in Switch's folders")
        XCTAssertFalse(CoreSupport.entryExists(first.credentialFile))
        XCTAssertFalse(savedLogins(of: "second").isEmpty, "the live account keeps its sign-in")

        let source = root.appending(path: "source-first-again", directoryHint: .isDirectory)
        try privateDirectory(source)
        try privateWrite(authData(account: "first", access: "new-access"), to: source.appending(path: "auth.json"))
        let plan = try await manager.planImport(source: source, mode: .authOnly)
        XCTAssertTrue(plan.conflicts.isEmpty, "signing in again must not say the account is already saved")
        let again = try await manager.importAccount(plan: plan).account
        XCTAssertNotEqual(again.id, first.id)
        let ids = try await manager.status().accounts.map(\.id)
        XCTAssertEqual(Set(ids), [second.id, again.id])
    }

    func testRefreshRemovesSavedCredentialWithNoAccount() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let kept = try await importAccount("kept", manager: manager)
        let orphan = paths.credentialStore.appending(path: "\(UUID().uuidString).json")
        let other = paths.credentialStore.appending(path: "notes.json")
        try privateWrite(authData(account: "ghost"), to: orphan)
        try privateWrite(Data("{}".utf8), to: other)

        _ = try await manager.refreshAccounts(includeDiscoveries: false) // the startup sweep

        XCTAssertFalse(CoreSupport.entryExists(orphan))
        XCTAssertTrue(CoreSupport.entryExists(other), "only <account-uuid>.json files are Switch's")
        XCTAssertTrue(CoreSupport.entryExists(kept.credentialFile))
    }

    func testDeleteRemovesOnlyDeletedDroidKeychainBackups() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
        let keychainName = "auth.v2.loginkeychain"
        let liveLogin = paths.droidHome.appending(path: keychainName)
        let deletedBytes = Data("synthetic deleted Droid login".utf8)
        let keptBytes = Data("synthetic kept Droid login".utf8)
        try privateDirectory(paths.droidHome)
        try privateWrite(deletedBytes, to: liveLogin)
        let deleted = try await manager.importDroidAccount(name: "Deleted", automatic: true)
        try privateWrite(keptBytes, to: liveLogin)
        let kept = try await manager.importDroidAccount(name: "Kept", automatic: true)

        let keptSwitch = try await manager.switchDefault(to: deleted.id)
        let deletedSwitch = try await manager.switchDefault(to: kept.id)
        let keptSwitchLogin = keptSwitch.backup.appending(path: "live/\(keychainName)")
        let deletedSwitchLogin = deletedSwitch.backup.appending(path: "live/\(keychainName)")
        XCTAssertEqual(try Data(contentsOf: keptSwitchLogin), keptBytes)
        XCTAssertEqual(try Data(contentsOf: deletedSwitchLogin), deletedBytes)

        let untracked = paths.applicationSupport.appending(path: "backups/\(UUID().uuidString)")
        let nested = untracked.appending(path: "account-home")
        try privateDirectory(nested)
        let deletedBackup = nested.appending(path: keychainName)
        let keptBackup = untracked.appending(path: keychainName)
        try privateWrite(deletedBytes, to: deletedBackup)
        try privateWrite(keptBytes, to: keptBackup)

        _ = try await manager.deleteAccount(accountID: deleted.id)

        XCTAssertFalse(CoreSupport.entryExists(deletedBackup))
        XCTAssertFalse(CoreSupport.entryExists(deletedSwitchLogin))
        XCTAssertEqual(try Data(contentsOf: keptBackup), keptBytes)
        XCTAssertEqual(try Data(contentsOf: keptSwitchLogin), keptBytes)
    }

    /// Every file under Switch's backups and credential store whose login belongs to `account`.
    private func savedLogins(of account: String) -> [String] {
        let roots = [paths.applicationSupport.appending(path: "backups"), paths.credentialStore]
        return roots.flatMap { root -> [String] in
            let files = fileManager.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            return files.compactMap { file in
                guard let data = try? Data(contentsOf: file),
                      String(decoding: data, as: UTF8.self).contains("synthetic-refresh") else { return nil }
                let identity = CodexProviderAdapter(fileManager: fileManager).inspect(credentialFile: file).identity
                return identity?.userID == "user-\(account)" ? file.path : nil
            }
        }
    }

    func testDeletesHomeWhoseLinkedSharedFolderHasALinkLoop() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let account = try await importAccount("one", manager: manager)
        let skills = paths.sharedRoot.appending(path: "skills", directoryHint: .isDirectory)
        try privateDirectory(skills)
        try fileManager.createSymbolicLink(at: skills.appending(path: "loop"), withDestinationURL: skills)
        try? fileManager.removeItem(at: account.home.appending(path: "skills"))
        try fileManager.createSymbolicLink(at: account.home.appending(path: "skills"), withDestinationURL: skills)

        _ = try await manager.deleteAccount(accountID: account.id)

        XCTAssertFalse(CoreSupport.entryExists(account.home))
        XCTAssertTrue(CoreSupport.entryExists(skills.appending(path: "loop")))
    }

    func testRepeatedCheckWithSameResultDoesNotRewriteRegistry() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let account = try await importAccount("one", manager: manager)
        let registry = paths.applicationSupport.appending(path: "accounts.json")
        let ok = VerificationResult(state: .verifiedWithCodex, checkedAt: Date(timeIntervalSince1970: 1), detail: "ok")
        try await manager.recordAccountCheck(ok, accountID: account.id, expected: nil)
        let written = try Data(contentsOf: registry)

        var later = ok
        later.checkedAt = Date(timeIntervalSince1970: 2)
        try await manager.recordAccountCheck(later, accountID: account.id, expected: nil)
        XCTAssertEqual(try Data(contentsOf: registry), written)

        let failed = VerificationResult(state: .needsSignIn, checkedAt: Date(timeIntervalSince1970: 3), detail: "expired")
        try await manager.recordAccountCheck(failed, accountID: account.id, expected: nil)
        let status = try await manager.status()
        XCTAssertEqual(status.accounts.first?.verification.state, .needsSignIn)
    }

    func testDefaultDeletionWithoutReplacementClearsDefaultAndKeepsLiveLogin() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let first = try await importAccount("first", manager: manager)
        let second = try await importAccount("second", manager: manager)
        _ = try await manager.switchDefault(to: first.id)
        let liveAuth = paths.defaultHome.appending(path: "auth.json")
        let live = try Data(contentsOf: liveAuth)

        let result = try await manager.deleteAccount(accountID: first.id)

        XCTAssertNil(result.replacementDefaultAccountID)
        let status = try await manager.status()
        XCTAssertNil(status.defaultAccountID)
        XCTAssertEqual(status.accounts.map(\.id), [second.id])
        XCTAssertFalse(CoreSupport.entryExists(first.home))
        XCTAssertFalse(CoreSupport.entryExists(first.credentialFile))
        XCTAssertEqual(try Data(contentsOf: liveAuth), live, "the tool's own sign-in stays")
        _ = try await manager.deleteAccount(accountID: second.id)
        let empty = try await manager.status()
        XCTAssertTrue(empty.accounts.isEmpty, "discovery must not adopt the deleted live login again")
    }

    func testDefaultDeletionActivatesExplicitReplacementThenDeletes() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let first = try await importAccount("first", manager: manager)
        let second = try await importAccount("second", manager: manager)
        _ = try await manager.switchDefault(to: first.id)

        let result = try await manager.deleteAccount(
            accountID: first.id,
            replacementDefaultAccountID: second.id
        )

        XCTAssertEqual(result.replacementDefaultAccountID, second.id)
        let status = try await manager.status()
        XCTAssertEqual(status.defaultAccountID, second.id)
        XCTAssertEqual(status.accounts.map(\.id), [second.id])
        XCTAssertEqual(
            try Data(contentsOf: paths.defaultHome.appending(path: "auth.json")),
            try Data(contentsOf: second.credentialFile)
        )
        XCTAssertFalse(CoreSupport.entryExists(first.home))
        XCTAssertFalse(CoreSupport.entryExists(first.credentialFile))
    }

    func testInterruptedDeletionFinishesAfterRegistryCommit() async throws {
        let setup = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let account = try await importAccount("delete", manager: setup)
        let crashing = try AccountManager(
            paths: paths,
            writerCheck: { _ in .inactive },
            faultInjector: { point in
                if point == .afterRegistryCommit {
                    throw AIManagerError.operationFailed("injected interruption")
                }
            }
        )

        await XCTAssertThrowsDeletionError(
            try await crashing.deleteAccount(accountID: account.id)
        )

        XCTAssertTrue(CoreSupport.entryExists(account.home))
        XCTAssertTrue(CoreSupport.entryExists(account.credentialFile))
        let recovering = try AccountManager(paths: paths, writerCheck: { _ in .unknown })
        let recovered = try await recovering.recover()
        XCTAssertEqual(recovered.first?.outcome, .completed)
        XCTAssertFalse(CoreSupport.entryExists(account.home))
        XCTAssertFalse(CoreSupport.entryExists(account.credentialFile))
        let status = try await recovering.status()
        XCTAssertTrue(status.accounts.isEmpty)
    }

    private func interrupting() throws -> AccountManager {
        try AccountManager(paths: paths, writerCheck: { _ in .inactive }, faultInjector: {
            if $0 == .afterRegistryCommit { throw AIManagerError.operationFailed("injected interruption") }
        }, droidProcessLister: { [] })
    }

    /// Two accounts. The first one is the default, and its deletion stopped right after the registry was saved.
    private func interruptedDefaultDeletion() async throws -> (AccountManager, AccountRecord) {
        let setup = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let first = try await importAccount("first", manager: setup)
        let second = try await importAccount("second", manager: setup)
        // Switching away keeps a backup of the first account's sign-in.
        for id in [first.id, second.id, first.id] { _ = try await setup.switchDefault(to: id) }
        let crashing = try interrupting()
        await XCTAssertThrowsDeletionError(try await crashing.deleteAccount(accountID: first.id))
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        // The app refreshes at start, which plans the next daily purge.
        _ = try await manager.refreshAccounts(includeDiscoveries: false)
        XCTAssertGreaterThan(savedLogins(of: "first").count, 1, "setup: an older backup holds the sign-in")
        return (manager, first)
    }

    func testInterruptedDefaultDeletionFinishesWithNoDefault() async throws {
        let (manager, first) = try await interruptedDefaultDeletion()
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.map(\.outcome), [.completed])
        XCTAssertFalse(CoreSupport.entryExists(first.home))
        XCTAssertFalse(CoreSupport.entryExists(first.credentialFile))
        XCTAssertEqual(savedLogins(of: "first"), [], "a deleted account's sign-in must not stay in a backup")
        let status = try await manager.status()
        XCTAssertNil(status.defaultAccountID)
        XCTAssertTrue(status.pendingRecovery.isEmpty)
    }

    func testInterruptedDroidDeletionWithAUsageKeyFinishes() async throws {
        try privateDirectory(paths.droidHome)
        try privateWrite(Data("synthetic Droid login".utf8), to: paths.droidHome.appending(path: "auth.v2.loginkeychain"))
        let setup = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
        let account = try await setup.importDroidAccount(name: "Work")
        try await setup.setDroidUsageAPIKey(accountID: account.id, apiKey: "synthetic-usage-key")
        let crashing = try interrupting()
        await XCTAssertThrowsDeletionError(try await crashing.deleteAccount(accountID: account.id))

        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.map(\.outcome), [.completed])
        XCTAssertFalse(CoreSupport.entryExists(account.credentialFile))
        XCTAssertFalse(manager.hasDroidUsageAPIKey(accountID: account.id))
        _ = try await manager.importDroidAccount(name: "Again")
    }

    /// The saved sign-in changed after the interruption, so recovery asks. Both answers must hold.
    private func resolveChangedDeletion(_ choice: RecoveryConflictChoice) async throws
        -> (manager: AccountManager, account: AccountRecord, saved: Data) {
        let (manager, first) = try await interruptedDefaultDeletion()
        let saved = try Data(contentsOf: first.credentialFile)
        try privateWrite(authData(account: "first", access: "changed"), to: first.credentialFile)
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.map(\.outcome), [.conflict])
        _ = try await manager.resolveRecoveryConflict(
            operationID: try XCTUnwrap(recovered.first).operationID, choice: choice)
        let status = try await manager.status()
        XCTAssertTrue(status.pendingRecovery.isEmpty)
        return (manager, first, saved)
    }

    func testKeepingCurrentStateFinishesTheInterruptedDeletion() async throws {
        let (manager, first, _) = try await resolveChangedDeletion(.preserveCurrent)
        let status = try await manager.status()
        XCTAssertFalse(status.accounts.contains { $0.id == first.id })
        XCTAssertNil(status.defaultAccountID)
        XCTAssertFalse(CoreSupport.entryExists(first.home))
        XCTAssertFalse(CoreSupport.entryExists(first.credentialFile))
        XCTAssertEqual(savedLogins(of: "first"), [], "a deleted account's sign-in must not stay in a backup")
        _ = try await manager.refreshAccounts(includeDiscoveries: false)
        let refreshed = try await manager.status()
        XCTAssertFalse(refreshed.accounts.contains { $0.identity.email == "first@example.test" },
                       "discovery must not bring the deleted login back")
    }

    /// Stopped before the registry was saved: the account still exists, so "keep current" keeps it and its new login.
    func testKeepingCurrentStateBeforeTheRecordIsGoneKeepsTheAccount() async throws {
        let setup = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let account = try await importAccount("first", manager: setup)
        let registry = paths.applicationSupport.appending(path: "accounts.json")
        let before = try Data(contentsOf: registry)
        let crashing = try interrupting()
        await XCTAssertThrowsDeletionError(try await crashing.deleteAccount(accountID: account.id))
        try privateWrite(before, to: registry)
        let changed = try authData(account: "first", access: "changed")
        try privateWrite(changed, to: account.credentialFile)

        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.map(\.outcome), [.conflict])
        _ = try await manager.resolveRecoveryConflict(
            operationID: try XCTUnwrap(recovered.first).operationID, choice: .preserveCurrent)

        let status = try await manager.status()
        XCTAssertTrue(status.pendingRecovery.isEmpty)
        XCTAssertEqual(status.accounts.map(\.id), [account.id])
        XCTAssertTrue(CoreSupport.entryExists(account.home))
        XCTAssertEqual(try Data(contentsOf: account.credentialFile), changed)
        _ = try await manager.switchDefault(to: account.id)
    }

    func testRestoringTheInterruptedDeletionBringsBackTheDefaultAccount() async throws {
        let (manager, first, saved) = try await resolveChangedDeletion(.restoreBackup)
        let status = try await manager.status()
        XCTAssertEqual(status.defaultAccountID, first.id)
        XCTAssertTrue(CoreSupport.entryExists(first.home))
        XCTAssertEqual(try Data(contentsOf: first.credentialFile), saved)
    }

    func testAccountOrderSurvivesReopenActivationAppendAndDeletion() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let first = try await importAccount("first", manager: manager)
        let second = try await importAccount("second", manager: manager)
        _ = try await manager.switchDefault(to: first.id)
        let auth = try Data(contentsOf: paths.defaultHome.appending(path: "auth.json"))
        let reordered = try await manager.reorderAccounts([second.id, first.id])
        XCTAssertEqual(reordered.accounts.map(\.id), [second.id, first.id])
        XCTAssertEqual(reordered.defaultAccountID, first.id)
        XCTAssertEqual(try Data(contentsOf: paths.defaultHome.appending(path: "auth.json")), auth)

        let registry = paths.applicationSupport.appending(path: "accounts.json")
        let inode = try fileManager.attributesOfItem(atPath: registry.path)[.systemFileNumber] as? NSNumber
        _ = try await manager.reorderAccounts([second.id, first.id])
        XCTAssertEqual(try fileManager.attributesOfItem(atPath: registry.path)[.systemFileNumber] as? NSNumber, inode)
        let reopened = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let saved = try await reopened.status()
        XCTAssertEqual(saved.accounts.map(\.id), [second.id, first.id])
        let third = try await importAccount("third", manager: reopened)
        _ = try await reopened.switchDefault(to: third.id)
        let appended = try await reopened.status()
        XCTAssertEqual(appended.accounts.map(\.id), [second.id, first.id, third.id])
        _ = try await reopened.deleteAccount(accountID: first.id)
        let remaining = try await reopened.status()
        XCTAssertEqual(remaining.accounts.map(\.id), [second.id, third.id])
    }

    func testAccountOrderRejectsStaleDuplicateAndForeignIDs() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let first = try await importAccount("first", manager: manager)
        let second = try await importAccount("second", manager: manager)
        for invalid in [[first.id], [first.id, first.id], [first.id, UUID()]] {
            await XCTAssertThrowsDeletionError(try await manager.reorderAccounts(invalid)) { error in
                XCTAssertEqual(error as? AIManagerError, .sourceChanged)
            }
        }
        let unchanged = try await manager.status()
        XCTAssertEqual(unchanged.accounts.map(\.id), [first.id, second.id])
    }

    private func importAccount(_ name: String, manager: AccountManager) async throws -> AccountRecord {
        let source = root.appending(path: "source-\(name)", directoryHint: .isDirectory)
        try privateDirectory(source)
        try privateWrite(authData(account: name), to: source.appending(path: "auth.json"))
        let plan = try await manager.planImport(source: source, mode: .authOnly)
        return try await manager.importAccount(plan: plan).account
    }

    private func authData(account: String, access: String = "synthetic-access") throws -> Data {
        let claims = try JSONSerialization.data(withJSONObject: [
            "email": "\(account)@example.test",
            "chatgpt_user_id": "user-\(account)",
            "chatgpt_account_id": "account-\(account)",
            "workspace_id": "workspace-\(account)",
        ])
        let payload = claims.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return try JSONSerialization.data(withJSONObject: [
            "tokens": [
                "id_token": "header.\(payload).signature",
                "access_token": access,
                "refresh_token": "synthetic-refresh",
                "account_id": "account-\(account)",
            ],
        ], options: [.sortedKeys])
    }

    private func privateDirectory(_ url: URL) throws {
        try fileManager.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func privateWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

private func XCTAssertThrowsDeletionError<T>(
    _ expression: @autoclosure () async throws -> T,
    _ handler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error.", file: file, line: line)
    } catch {
        handler(error)
    }
}
