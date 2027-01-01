import AIManagerCore
import Combine
import XCTest
@testable import AIManagerMacGUI

final class AdaptiveRefreshCallerTests: XCTestCase {
    private func account(_ provider: ProviderID) -> AccountRecord {
        let home = URL(fileURLWithPath: "/synthetic")
        return AccountRecord(id: UUID(), identity: .init(providerID: provider, authMode: .chatGPT),
            home: home, source: home, importedAt: .distantPast,
            verification: .init(state: .imported, detail: ""), credentialDigest: "")
    }

    func testOffCycleDeadlineAndPause() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let first = account(.codex), second = account(.droid)
        var usage = [first.id: ProviderUsageState(), second.id: ProviderUsageState()]
        usage[first.id]?.pace.started(at: now.addingTimeInterval(-56))
        usage[second.id]?.pace.started(at: now.addingTimeInterval(-42))
        func next() -> Date {
            ProviderUsagePolicy.nextTick(accounts: [first, second], usage: usage, now: now)
        }
        XCTAssertEqual(next(), now.addingTimeInterval(4))
        let key = UsageRefreshPause.key(first.id)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        XCTAssertEqual(next(), now.addingTimeInterval(18))
    }

    func testBusyProviderRemainsUntilLastAccountFinishes() {
        let a = account(.codex), b = account(.codex), c = account(.claudeCode)
        var usage = [a.id: ProviderUsageState(isRefreshing: true), b.id: ProviderUsageState(isRefreshing: true),
                     c.id: ProviderUsageState(isRefreshing: true)]
        func busy(_ moving: Bool = false) -> Set<ProviderID> {
            ProviderUsagePolicy.refreshingProviderIDs(accounts: [a, b, c], usage: usage, movingDroidChats: moving)
        }
        XCTAssertEqual(busy(), [.codex, .claudeCode])
        usage[a.id]?.isRefreshing = false
        XCTAssertEqual(busy(true), [.codex, .claudeCode, .droid])
        usage[b.id]?.isRefreshing = false
        XCTAssertEqual(busy(), [.claudeCode])
        usage[c.id]?.isRefreshing = false
        XCTAssertTrue(busy().isEmpty)
    }

    @MainActor
    func testOnlyLaunchedReadsAreBusyAndManualRefreshBypassesRetryAfter() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "user/.codex")
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: home, sharedRoot: home, orcaAccountsRoot: root.appending(path: "orca"))
        let specs = (0...ProviderUsagePolicy.maxConcurrent).map { index in
            ProviderSpec(id: "fixture\(index)", name: "Fixture", fields: [.apiKey("TEST_KEY")],
                         usage: { _ in ProviderUsage(plan: "Synthetic") })
        }
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, providerSpecs: specs)
        var accounts = [AccountRecord]()
        for spec in specs {
            accounts.append(try await manager.addProviderAccount(providerID: spec.id, fields: ["apiKey": "fixture"]))
        }
        let model = AccountViewModel(paths: paths, manager: manager)
        model.isMainWindowOpen = false
        model.status = ManagerStatus(accounts: accounts, defaultAccountID: nil, sharedRoot: home, pendingRecovery: [])
        var peak = 0
        let observation = model.$providerUsage.sink { states in
            peak = max(peak, states.values.filter(\.isRefreshing).count)
        }
        defer { observation.cancel() }
        await model.refreshAutomaticUsage(onCadence: true, sources: [.provider])
        XCTAssertEqual(peak, ProviderUsagePolicy.maxConcurrent)
        XCTAssertTrue(model.queuedUsageIDs.isEmpty)
        XCTAssertTrue(accounts.allSatisfy { model.providerUsage[$0.id]?.usage?.plan == "Synthetic" })

        let id = accounts[0].id
        model.providerUsage[id] = ProviderUsageState(error: "Wait", providerError: .rateLimited("Wait", retryAfter: 900),
                                                    checkedAt: Date().addingTimeInterval(-600))
        await model.refreshAutomaticUsage(onCadence: true, sources: [.provider])
        await model.refreshAnyUsage(accountIDs: [id], automatic: true)
        XCTAssertEqual(model.providerUsage[id]?.error, "Wait")
        await model.refreshAnyUsage(accountID: id)
        XCTAssertNil(model.providerUsage[id]?.error)
        XCTAssertEqual(model.providerUsage[id]?.usage?.plan, "Synthetic")
    }
}
