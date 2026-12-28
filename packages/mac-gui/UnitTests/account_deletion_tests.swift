import AIManagerCore
import Combine
import XCTest
@testable import AIManagerMacGUI

final class AccountDeletionViewModelTests: XCTestCase {
    @MainActor func testDeleteDuringAnotherActionThenRetryAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "live"), sharedRoot: root.appending(path: "live"),
            orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let provider = ProviderID(rawValue: "openrouter")
        let account = try await manager.addProviderAccount(providerID: provider, fields: ["apiKey": "sk-or-synthetic-0001"])
        let other = try await manager.addProviderAccount(providerID: provider, fields: ["apiKey": "sk-or-synthetic-0002"])
        let model = AccountViewModel(paths: paths, manager: manager)
        await model.load()
        model.selectedAccountID = account.id
        model.accountHistory[account.id] = HistorySummary()
        let window = UsageWindow(id: "week", title: "Weekly", usedPercent: 37, resetsAt: .distantPast)
        model.providerUsage[account.id] = ProviderUsageState(usage: ProviderUsage(windows: [window]))
        let shown = try XCTUnwrap(model.accountWindows[account.id]?.first)
        let reset = try XCTUnwrap(shown.resetsAt)
        XCTAssertEqual(ResetDisplay.exactText(reset, usedPercent: shown.usedPercent), "Resetting…")

        // Another action starts between opening the confirmation sheet and confirming.
        await model.perform {
            await model.deleteAccount(account.id)
            XCTAssertTrue(model.isBusy)
        }
        XCTAssertTrue(model.displayedErrorMessage?.contains("try again") == true)
        XCTAssertTrue(model.canDeleteAccount(account.id))

        // A second writer removed the proposed replacement while the sheet was open.
        _ = try await manager.deleteAccount(accountID: other.id)
        await model.deleteAccount(account.id)
        XCTAssertTrue(model.displayedErrorMessage?.contains("Refresh accounts, then try again") == true)
        XCTAssertFalse(model.isBusy)
        XCTAssertTrue(model.canDeleteAccount(account.id))

        let history = model.$isUsageHistoryLoading.filter { $0 }.sink { _ in
            XCTAssertFalse(model.isBusy, "Rebuilding charts kept account actions blocked after deletion")
        }
        await model.deleteAccount(account.id)
        history.cancel()
        XCTAssertGreaterThan(model.usageHistoryVersion, 0)
        XCTAssertNil(model.displayedErrorMessage)
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.selectedAccountID)
        XCTAssertNil(model.accountHistory[account.id])
        XCTAssertNil(model.providerUsage[account.id])
        XCTAssertNil(model.accountWindows[account.id])
        XCTAssertEqual(model.status?.accounts.count, 0)

        let reopened = AccountViewModel(paths: paths)
        await reopened.load()
        XCTAssertNil(reopened.displayedErrorMessage)
        XCTAssertEqual(reopened.status?.accounts.count, 0)
        XCTAssertNil(reopened.providerUsage[account.id])
        XCTAssertFalse(reopened.isBusy)
    }
}
