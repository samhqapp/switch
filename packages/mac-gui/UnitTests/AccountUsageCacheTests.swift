import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class AccountUsageCacheTests: XCTestCase {
    @MainActor func testBothCacheFormatsPopulateTheSameModelAndKeepDailyHistoryAfterPurge() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "home/.codex"), sharedRoot: root.appending(path: "home/.codex"),
            orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        func account(_ provider: ProviderID) -> AccountRecord {
            AccountRecord(id: UUID(), identity: .init(providerID: provider, authMode: .chatGPT),
                home: root, source: root, importedAt: .distantPast,
                verification: .init(state: .imported, detail: ""), credentialDigest: "")
        }
        let codex = account(.codex)
        let other = account(.init(rawValue: "openrouter"))
        let ledger = try await manager.usageHistoryCache()
        let daily = [CodexDailyUsageSnapshot(startDate: "2026-09-04", tokens: 42)]
        let reset = Date(timeIntervalSince1970: 1_900_000_000)
        let bucket = CodexRateLimitBucketSnapshot(id: "codex", name: nil, plan: nil, model: nil,
            primary: .init(usedPercent: 21, windowDurationMinutes: 300, resetsAt: reset),
            secondary: nil, credits: nil, spendControlReached: nil)
        let snapshot = CodexAccountUsageSnapshot(account: nil, requiresOpenAIAuthentication: nil,
            rateLimits: .init(accountID: nil, ordinaryUsageAllowed: true, defaultBucket: bucket,
                buckets: ["extra": bucket]), usage: nil, dailyUsage: daily, fetchedAt: Date())
        try await ledger.upsertSuccess(accountID: codex.id, snapshot: snapshot)
        let json = paths.applicationSupport.appending(path: "provider-usage-cache.json")
        let otherUsage = ProviderUsage(windows: [.init(id: "week", title: "Weekly", usedPercent: 37)])
        try ProviderUsageCache.save([other.id: otherUsage], to: json)

        let model = AccountViewModel(paths: paths, manager: manager)
        model.status = ManagerStatus(accounts: [codex, other], defaultAccountID: codex.id,
            sharedRoot: paths.sharedRoot, pendingRecovery: [])
        await model.loadCachedUsage()
        await model.loadProviderUsageCache()
        await model.loadCachedUsage()
        XCTAssertEqual(model.providerUsage[codex.id]?.codexSnapshot?.dailyUsage, daily)
        XCTAssertEqual(model.providerUsage[other.id]?.usage?.windows, otherUsage.windows)

        let notifier = QuotaNotifier(model: model, openApp: {})
        let inputs = notifier.inputs()
        XCTAssertEqual(inputs.map(\.signIn), [.ok, .ok])
        XCTAssertEqual(inputs.first?.windows, [.init(id: "session", title: "Session", usedPercent: 21,
            resetsAt: reset, windowMinutes: 300)])
        XCTAssertEqual(inputs.last?.windows, otherUsage.windows)
        try await ledger.recordFailure(accountID: codex.id, failure: .authenticationRequired)
        await model.loadCachedUsage()
        XCTAssertEqual(notifier.inputs().first?.signIn, .needsSignIn)
        XCTAssertEqual(notifier.inputs().first?.windows, [])

        await model.clearUsageCache()
        await model.loadCachedUsage()
        XCTAssertNil(model.providerUsage[codex.id]?.codexSnapshot)
        XCTAssertEqual(model.dailyUsage(for: codex.id), daily)
        XCTAssertEqual(model.providerUsage[other.id]?.usage?.windows, otherUsage.windows)
        XCTAssertEqual(ProviderUsageCache.load(from: json)[other.id]?.windows, otherUsage.windows)
    }
}
