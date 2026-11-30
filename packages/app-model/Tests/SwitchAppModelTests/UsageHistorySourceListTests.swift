import Foundation
import XCTest
import AIManagerCore
import SwitchAppModel

final class UsageHistorySourceListTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "UsageHistorySourceListTests-\(UUID())")

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func paths(isolated: Bool) -> ManagerPaths {
        .init(applicationSupport: root.appending(path: "support"), defaultHome: root.appending(path: "user/.codex"),
              sharedRoot: root.appending(path: "user/.codex"), orcaAccountsRoot: root.appending(path: "orca"),
              grokHome: root.appending(path: "user/.grok"), droidHome: root.appending(path: "user/.factory"),
              isolationRoot: isolated ? root : nil)
    }

    private func account(_ provider: ProviderID) -> AccountRecord {
        AccountRecord(id: UUID(), identity: .init(providerID: provider, authMode: .apiKey), home: root, source: root,
                      importedAt: Date(), verification: .init(state: .verifiedLocally, detail: ""), credentialDigest: "")
    }

    func testSourceListKeepsTestHomesOffRealLogsAndChartsOffScannedProviders() {
        let codex = account(.codex)
        let other = account(ProviderID(rawValue: "test-history"))
        let chart = UsageChart(id: "tokens", title: "Tokens", unit: "tokens",
                               points: [UsagePoint(label: "2026-11-14", value: 10)])
        let usage = [codex.id: ProviderUsage(charts: [chart]), other.id: ProviderUsage(charts: [chart])]
        let owners = [HistoricalUsageAccount(id: codex.id, providerID: .codex)]

        let isolated = UsageHistorySourceList.make(paths: paths(isolated: true), accounts: [codex, other],
                                                   historyAccounts: owners, ledger: nil, providerUsage: usage,
                                                   environment: [:])
        XCTAssertNil(isolated.claude)
        XCTAssertNil(isolated.pricing)
        XCTAssertEqual(isolated.grokSessions, root.appending(path: "user/.grok/sessions", directoryHint: .isDirectory))
        XCTAssertNotNil(isolated.droidSessions)
        let user = root.appending(path: "user")
        XCTAssertEqual(isolated.piSessions.map(\.path), [".pi/agent/sessions", ".omp/agent/sessions", ".local/share/omp/sessions"]
            .map { user.appending(path: $0).path })
        var outside = paths(isolated: true)
        outside.grokHome = URL(fileURLWithPath: "/real/.grok")
        outside.droidHome = URL(fileURLWithPath: "/real/.factory")
        let leaking = UsageHistorySourceList.make(paths: outside, accounts: [], historyAccounts: [], ledger: nil,
                                                  providerUsage: [:], environment: ["PI_CODING_AGENT_SESSION_DIR": "/real/.pi", "XDG_DATA_HOME": "/real/xdg"])
        XCTAssertNil(leaking.grokSessions, "A test home never reads a Grok folder outside itself")
        XCTAssertNil(leaking.droidSessions)
        XCTAssertEqual(leaking.piSessions.map(\.path), [user.appending(path: ".omp/agent/sessions").path])
        XCTAssertEqual(isolated.accounts, ["codex": [codex.id.uuidString.lowercased()]])
        XCTAssertEqual(isolated.charts.map(\.accountID), [other.id.uuidString.lowercased()], "Codex is scanned, not charted")

        let live = UsageHistorySourceList.make(paths: paths(isolated: false), accounts: [codex, other],
                                               historyAccounts: owners, ledger: nil, providerUsage: usage,
                                               environment: [:])
        XCTAssertNotNil(live.claude)
        XCTAssertNotNil(live.pricing)
        XCTAssertEqual(live.grokSessions, root.appending(path: "user/.grok/sessions", directoryHint: .isDirectory))

        var agy = account(.antigravityCLI)
        agy.identity.email = "Owner@Example.com"
        let named = UsageHistorySourceList.make(paths: paths(isolated: true), accounts: [agy, codex], historyAccounts: [],
                                                ledger: nil, providerUsage: [:], environment: [:])
        XCTAssertEqual(named.antigravityAccounts, ["owner@example.com": agy.id.uuidString.lowercased()],
                       "Antigravity logs name an email; only Antigravity accounts are matched")
    }
}
