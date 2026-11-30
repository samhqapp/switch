import Foundation
import XCTest
@testable import AIManagerCore

/// A fresh install shows every live login on this Mac without an import step.
/// Synthetic temporary home only; the fake droid never calls Factory or the Keychain.
final class LiveLoginDiscoveryTests: XCTestCase {
    private var root: URL!
    private var paths: ManagerPaths!
    private let fm = FileManager.default
    private var user: URL { paths.userHome }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appending(path: "LiveLoginDiscoveryTests-\(UUID().uuidString)")
        try CoreSupport.privateDirectory(root, fileManager: fm)
        let fake = try TestCLI.write("#!/bin/sh\ncat \"$(dirname \"$0\")/doctor.json\"\n",
                                     to: root.appending(path: "fake-droid"), permissions: 0o700)
        paths = .init(applicationSupport: root.appending(path: "support"),
            credentialStore: root.appending(path: "user/.switch/codex"),
            defaultHome: root.appending(path: "user/.codex"), sharedRoot: root.appending(path: "user/.codex"),
            orcaAccountsRoot: root.appending(path: "orca"),
            grokHome: root.appending(path: "user/.grok"),
            grokCredentialStore: root.appending(path: "user/.switch/grok-build"),
            droidHome: root.appending(path: "user/.factory"),
            droidCredentialStore: root.appending(path: "user/.switch/droid"),
            droidExecutable: fake, isolationRoot: root)
        paths.claudeExecutable = TestCLI.trueExecutable
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func manager() throws -> AccountManager {
        try AccountManager(paths: paths, writerCheck: { _ in .inactive },
                           providerSpecs: [ProviderCatalog.antigravityCLI], droidProcessLister: { [] })
    }

    // MARK: Fixtures (synthetic values only)

    private func b64(_ object: [String: Any]) throws -> String {
        try JSONSerialization.data(withJSONObject: object).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    private func write(_ data: Data, _ url: URL) throws {
        try CoreSupport.privateDirectory(url.deletingLastPathComponent(), fileManager: fm)
        try CoreSupport.atomicWrite(data, to: url, fileManager: fm)
    }

    private func codexAuth(email: String, marker: String = "2026-01-01T00:00:00Z") throws -> Data {
        let claims = try b64(["email": email, "chatgpt_user_id": "user-\(email)",
                              "chatgpt_account_id": "acct-\(email)", "workspace_id": "ws"])
        return try JSONSerialization.data(withJSONObject: [
            "last_refresh": marker,
            "tokens": ["access_token": "header.\(claims).signature", "account_id": "acct-\(email)",
                       "refresh_token": "synthetic"]], options: [.sortedKeys])
    }

    private func liveCodex(_ email: String, marker: String = "2026-01-01T00:00:00Z") throws {
        try write(try codexAuth(email: email, marker: marker), paths.defaultHome.appending(path: "auth.json"))
    }

    private var antigravityFile: URL { user.appending(path: ".gemini/antigravity-cli/antigravity-oauth-token") }

    private func antigravityToken(_ email: String, access: String) throws -> Data {
        let idToken = "h.\(try b64(["sub": "sub-\(email)", "email": email])).s"
        return try JSONSerialization.data(withJSONObject: [
            "id_token": idToken,
            "token": ["access_token": access, "refresh_token": "synthetic-refresh",
                      "expiry": "2099-01-01T00:00:00Z"]], options: [.sortedKeys])
    }

    private func liveAntigravity(_ email: String, access: String = "synthetic-access-1") throws {
        try write(try antigravityToken(email, access: access), antigravityFile)
    }

    /// Claude Code keeps the signed-in account in `~/.claude.json`; the token stays in Claude's own store.
    private func liveClaude(_ email: String) throws {
        try CoreSupport.privateDirectory(user.appending(path: ".claude"), fileManager: fm)
        try write(try JSONSerialization.data(withJSONObject: [
            "oauthAccount": ["emailAddress": email, "accountUuid": "uuid-\(email)"], "numStartups": 3]),
            user.appending(path: ".claude.json"))
    }

    private func liveDroid(_ value: String, mask: String) throws {
        try write(Data(value.utf8), paths.droidHome.appending(path: "auth.v2.loginkeychain"))
        try write(try JSONSerialization.data(withJSONObject: ["results": [
            ["id": "auth.verify", "status": "pass", "detail": "authenticated as \(mask) via stored login session"]]]),
            root.appending(path: "doctor.json"))
    }

    private func accounts(_ manager: AccountManager) async throws -> [AccountRecord] {
        try await manager.refreshAccounts(includeDiscoveries: false).status.accounts
    }

    private func providers(_ accounts: [AccountRecord]) -> Set<String> {
        Set(accounts.map(\.identity.providerID.rawValue))
    }

    // MARK: Tests

    func testFreshInstallShowsEveryLiveLoginWithoutImport() async throws {
        try liveCodex("codex@example.test")
        try liveClaude("claude@example.test")
        try liveAntigravity("agy@example.test")
        try liveDroid("synthetic-droid-A", mask: "d***@example.test")
        let snapshot = try await manager().refreshAccounts(includeDiscoveries: false)
        let accounts = snapshot.status.accounts
        XCTAssertEqual(providers(accounts), ["codex", "claude-code", "antigravity-cli", "droid"])
        for account in accounts {
            XCTAssertEqual(snapshot.status.defaultAccountID(for: account.identity.providerID), account.id,
                           "\(account.identity.providerID.rawValue) live login is its default")
        }
        // Claude Code is read in place: its home is the real ~/.claude and nothing is copied.
        let claude = try XCTUnwrap(accounts.first { $0.identity.providerID == .claudeCode })
        XCTAssertEqual(claude.identity.email, "claude@example.test")
        XCTAssertEqual(claude.home.standardizedFileURL.path, user.appending(path: ".claude").standardizedFileURL.path)
        XCTAssertTrue(claude.autoImported)
        // A second refresh adds nothing.
        let again = try await manager().refreshAccounts(includeDiscoveries: false)
        XCTAssertEqual(again.status.accounts.count, 4)
    }

    func testLiveCodexShowsEvenWhenOtherAccountsExist() async throws {
        try liveAntigravity("agy@example.test")
        let manager = try manager()
        _ = try await manager.refreshAccounts(includeDiscoveries: false)
        try liveCodex("codex@example.test")
        let snapshot = try await manager.refreshAccounts(includeDiscoveries: false)
        XCTAssertEqual(providers(snapshot.status.accounts), ["codex", "antigravity-cli"])
    }

    func testDeletedLiveAccountsNeverComeBack() async throws {
        try liveClaude("claude@example.test")
        try liveAntigravity("agy@example.test")
        let manager = try manager()
        let found = try await accounts(manager)
        XCTAssertEqual(found.count, 2)
        // Both are their provider's only (default) account; deleting just forgets them.
        for account in found {
            _ = try await manager.deleteAccount(accountID: account.id)
        }
        // The in-place Claude login is never signed out or removed.
        XCTAssertTrue(fm.fileExists(atPath: user.appending(path: ".claude").path))
        XCTAssertTrue(fm.fileExists(atPath: user.appending(path: ".claude.json").path))
        XCTAssertTrue(fm.fileExists(atPath: antigravityFile.path))
        let after = try await accounts(manager)
        XCTAssertTrue(after.isEmpty)
        let fresh = try await accounts(try self.manager())
        XCTAssertTrue(fresh.isEmpty)
    }

    func testDeletedCodexAccountNeverComesBack() async throws {
        try liveCodex("a@example.test")
        let manager = try manager()
        let found = try await accounts(manager)
        let accountA = try XCTUnwrap(found.first)
        // The CLI signs in as B (now the default), the owner deletes A, then the CLI signs in as A again.
        try liveCodex("b@example.test")
        let both = try await manager.refreshAccounts(includeDiscoveries: false).status
        XCTAssertEqual(both.accounts.count, 2)
        XCTAssertNotEqual(both.defaultAccountID(for: .codex), accountA.id)
        _ = try await manager.deleteAccount(accountID: accountA.id)
        try liveCodex("a@example.test")
        let after = try await self.manager().refreshAccounts(includeDiscoveries: false).status.accounts
        XCTAssertEqual(after.map(\.identity.email), ["b@example.test"])
    }

    /// Data-loss path: the CLI rotated the live login after Switch found it. Switching away saves the
    /// newer live bytes first, so switching back restores them, never the older copy.
    func testSwitchAwayFromLiveLoginSavesItFirst() async throws {
        try liveAntigravity("a@example.test", access: "access-A-1")
        let manager = try manager()
        let found = try await manager.refreshAccounts(includeDiscoveries: false).status.accounts
        let accountA = try XCTUnwrap(found.first)
        // agy refreshed its token in place.
        let rotated = try antigravityToken("a@example.test", access: "access-A-2-rotated")
        try write(rotated, antigravityFile)
        // A second account, signed in elsewhere and saved by Switch.
        let homeB = root.appending(path: "login-b")
        try write(try antigravityToken("b@example.test", access: "access-B-1"),
                  homeB.appending(path: ".gemini/antigravity-cli/antigravity-oauth-token"))
        let store = try ProviderAccountStore(paths: paths, specs: [ProviderCatalog.antigravityCLI])
        let accountB = try store.importLive(ProviderID(rawValue: "antigravity-cli"), from: homeB)
        _ = try await manager.switchDefault(to: accountB.id)
        XCTAssertNotEqual(try Data(contentsOf: antigravityFile), rotated)
        _ = try await manager.switchDefault(to: accountA.id)
        XCTAssertEqual(try Data(contentsOf: antigravityFile), rotated, "the rotated live login came back")
    }

    func testSwitchAwayFromLiveCodexSavesItFirst() async throws {
        try liveCodex("a@example.test")
        let manager = try manager()
        let found = try await accounts(manager)
        let accountA = try XCTUnwrap(found.first)
        // Codex refreshed A's token in place after Switch found it.
        try liveCodex("a@example.test", marker: "2026-06-01T00:00:00Z")
        let live = paths.defaultHome.appending(path: "auth.json")
        let rotated = try Data(contentsOf: live)
        // B was saved from another folder; the live login stays A.
        let homeB = root.appending(path: "login-b")
        try write(try codexAuth(email: "b@example.test"), homeB.appending(path: "auth.json"))
        let accountB = try await manager.importAccount(
            plan: try await manager.planImport(source: homeB, mode: .authOnly)).account
        _ = try await manager.switchDefault(to: accountB.id)
        XCTAssertNotEqual(try Data(contentsOf: live), rotated)
        _ = try await manager.switchDefault(to: accountA.id)
        XCTAssertEqual(try Data(contentsOf: live), rotated, "the rotated live login came back")
    }

    func testInPlaceClaudeAccountRunsPlainClaudeHome() async throws {
        try liveClaude("claude@example.test")
        let manager = try manager()
        let found = try await accounts(manager)
        let account = try XCTUnwrap(found.first)
        // Plain `claude` reads ~/.claude only when CLAUDE_CONFIG_DIR is unset; setting it would pick another login.
        let spec = try await manager.launchSpec(accountID: account.id)
        XCTAssertNil(spec.environment["CLAUDE_CONFIG_DIR"])
        // Switching to it never links ~/.claude at itself.
        _ = try await manager.switchDefault(to: account.id)
        let projects = user.appending(path: ".claude/projects")
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: projects.path))
    }
}
