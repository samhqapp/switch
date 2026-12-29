import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class ExpiredAPIKeySignInTests: XCTestCase {
    @MainActor func testExpiredAPIKeyAccountHidesSignInAndShowsKeyGuidance() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ManagerPaths(
            applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "live"),
            sharedRoot: root.appending(path: "live"),
            orcaAccountsRoot: root.appending(path: "orca"),
            isolationRoot: root
        )
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let provider = ProviderID(rawValue: "openrouter")
        let primary = try await manager.addProviderAccount(
            providerID: provider,
            fields: ["apiKey": "sk-or-synthetic-expired-183a"]
        )
        let secondary = try await manager.addProviderAccount(
            providerID: provider,
            fields: ["apiKey": "sk-or-synthetic-expired-183b"]
        )

        let model = AccountViewModel(paths: paths, manager: manager)
        await model.load()

        var rejected = ProviderUsageState()
        rejected.error = "The provider rejected this credential."
        rejected.needsSignIn = true
        model.providerUsage[primary.id] = rejected
        model.providerUsage[secondary.id] = rejected

        XCTAssertFalse(ProviderChoices.canSignInAgain(provider))
        XCTAssertFalse(AccountMenuItems.canSignInAgain(provider))
        XCTAssertTrue(ProviderChoices.isAPIKeyProvider(provider))

        // Non-default expired API key row must not offer a broken Sign in button.
        XCTAssertEqual(OverviewFormat.rowAction(for: secondary, model: model), .none)
        XCTAssertEqual(OverviewFormat.rowAction(for: primary, model: model), .isDefault)

        // AccountsPage usage summary gives clear key-update guidance instead of "Sign in to see usage".
        let reason = AccountUsageSummary.reason(for: primary, model: model)
        XCTAssertEqual(reason.short, "Replace API key")
        XCTAssertTrue(reason.full.contains("Add Account"))
        XCTAssertEqual(reason.help, reason.full)

        // Menu bar popover hides the Sign in button and shows key-update guidance.
        let status = try XCTUnwrap(model.status)
        let popoverRow = MenuBarAccountBuilder.account(
            primary,
            status: status,
            usageState: rejected,
            apiPrice: nil
        )
        XCTAssertTrue(popoverRow.showsPrompt)
        XCTAssertFalse(popoverRow.showsPromptButton)
        XCTAssertEqual(MenuBarPresentation.promptSubtitle(for: popoverRow), MenuBarPresentation.apiKeySubtitle)
        XCTAssertTrue(MenuBarPresentation.promptHelp(for: popoverRow).contains("Add Account"))
        XCTAssertEqual(MenuBarPresentation.actionHeight(popoverRow, hasOpenTool: true), 0)

        // Calling beginSignIn directly never opens the sign-in sheet or claims the tool is missing.
        await model.beginSignIn(for: primary.id)
        XCTAssertFalse(model.showImport)
        let message = try XCTUnwrap(model.displayedErrorMessage)
        XCTAssertTrue(message.contains("API key"), "Unexpected message: \(message)")
        XCTAssertFalse(message.contains("installed"), "Misleading install message: \(message)")
    }

    func testMenuBarPromptDifferentiatesCLIAndNonCLIProviders() {
        let cursor = MenuBarAccountSnapshot(
            id: UUID(),
            identity: "Cursor personal",
            detail: "Cursor",
            isVerified: false,
            isActive: true,
            providerID: ProviderID(rawValue: "cursor")
        )
        XCTAssertTrue(cursor.showsPrompt)
        XCTAssertFalse(cursor.showsPromptButton)
        XCTAssertFalse(ProviderChoices.isAPIKeyProvider(cursor.providerID))
        XCTAssertEqual(MenuBarPresentation.promptSubtitle(for: cursor), "Sign in in Cursor, then import")
        XCTAssertEqual(MenuBarPresentation.actionHeight(cursor, hasOpenTool: true), 0)

        let codex = MenuBarAccountSnapshot(
            id: UUID(),
            identity: "Codex personal",
            detail: "Codex CLI",
            isVerified: false,
            isActive: true,
            providerID: .codex
        )
        XCTAssertTrue(codex.showsPrompt)
        XCTAssertTrue(codex.showsPromptButton)
        XCTAssertEqual(MenuBarPresentation.promptSubtitle(for: codex), MenuBarPresentation.signInSubtitle)
        XCTAssertEqual(MenuBarPresentation.actionHeight(codex, hasOpenTool: true), MenuBarPresentation.expandedHeight)
    }
}
