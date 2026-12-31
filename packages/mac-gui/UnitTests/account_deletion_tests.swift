import AIManagerCore
import Combine
import XCTest
@testable import AIManagerMacGUI

final class AccountDeletionViewModelTests: XCTestCase {
    func testConfirmationRequiresFiveFullSecondsOnEveryPresentation() {
        let start = ContinuousClock.now
        let delay = AccountDeletionDelay(start: start)
        XCTAssertEqual(delay.remaining(at: start), 5)
        XCTAssertEqual(delay.remaining(at: start.advanced(by: .milliseconds(4999))), 1)
        let ready = start.advanced(by: .seconds(5))
        XCTAssertEqual(delay.remaining(at: ready), 0)
        XCTAssertEqual(delay.remaining(at: ready.advanced(by: .seconds(1))), 0)
        XCTAssertEqual(AccountDeletionDelay(start: ready).remaining(at: ready), 5)
    }

    private final class FailingStatusRead: FileManager, @unchecked Sendable {
        var removedFile: URL?

        override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                                          options mask: DirectoryEnumerationOptions = []) throws -> [URL] {
            if url.lastPathComponent == "transactions", let removedFile, !fileExists(atPath: removedFile.path) {
                throw CocoaError(.fileReadUnknown)
            }
            return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        }
    }

    @MainActor func testStatusFailureAfterCommittedDeletion() async throws {
        let files = FailingStatusRead()
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "live"), sharedRoot: root.appending(path: "live"),
            orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let manager = try AccountManager(paths: paths, fileManager: files, writerCheck: { _ in .inactive })
        try files.createDirectory(at: paths.applicationSupport.appending(path: "transactions"),
                                  withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let provider = ProviderID(rawValue: "openrouter")
        let account = try await manager.addProviderAccount(providerID: provider, fields: ["apiKey": "sk-or-synthetic-0011"])
        let other = try await manager.addProviderAccount(providerID: provider, fields: ["apiKey": "sk-or-synthetic-0012"])
        let model = AccountViewModel(paths: paths, manager: manager)
        await model.load()
        XCTAssertEqual(model.status?.defaultAccountID(for: provider), account.id)
        model.selectedAccountID = account.id
        model.accountHistory[account.id] = HistorySummary()
        model.accountHistory[other.id] = HistorySummary()
        let window = UsageWindow(id: "week", title: "Weekly", usedPercent: 37, resetsAt: .distantPast)
        let day = String(Date().ISO8601Format().prefix(10))
        model.providerUsage[account.id] = ProviderUsageState(usage: ProviderUsage(
            windows: [window], tokenRows: [.init(day: day, counts: .init(total: 123))]))
        model.providerUsage[other.id] = ProviderUsageState(usage: ProviderUsage(windows: [window]))
        let version = model.usageHistoryVersion
        files.removedFile = account.credentialFile
        await model.deleteAccount(account.id)

        files.removedFile = nil
        let saved = try await manager.status()
        XCTAssertEqual(saved.accounts.map(\.id), [other.id])
        XCTAssertEqual(model.status?.defaultAccountIDs, saved.defaultAccountIDs)
        XCTAssertFalse(model.canDeleteAccount(account.id))
        XCTAssertTrue(model.canDeleteAccount(other.id))
        XCTAssertEqual(model.selectedAccountID, other.id)
        XCTAssertNil(model.accountHistory[account.id])
        XCTAssertNotNil(model.accountHistory[other.id])
        XCTAssertNil(model.providerUsage[account.id])
        XCTAssertNil(model.accountWindows[account.id]?.first?.usedPercent)
        XCTAssertEqual(model.accountWindows[other.id]?.first?.usedPercent, 37)
        XCTAssertGreaterThan(model.usageHistoryVersion, version)
        XCTAssertTrue(model.usageHistory?.points.contains { $0.tokens == 123 } == true)
        XCTAssertEqual(model.displayedErrorMessage, "Account deleted. Couldn’t reload the account list. Refresh accounts.")
        XCTAssertFalse(model.isBusy)
    }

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
