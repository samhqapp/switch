import AIManagerCore
import Combine
import XCTest
@testable import AIManagerMacGUI

final class ShellObservationTests: XCTestCase {
    private final class Inputs {
        @Published var status: ManagerStatus?
        @Published var usage: [UUID: CodexAccountUsageSnapshot] = [:]
        @Published var daily: [UUID: [CodexDailyUsageSnapshot]] = [:]
        @Published var providers: [UUID: ProviderUsageState] = [:]
        @Published var price: CodexAPIPrice?
    }

    @MainActor
    func testMenuRebuildsOncePerRefreshAndOnlyForItsDefaults() async throws {
        let suite = "switch-observation-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = Inputs()
        var renders: [Int64?] = []
        let id = UUID()
        let observation = MenuBarChanges.publisher(status: model.$status, usage: model.$usage, daily: model.$daily,
            providers: model.$providers, price: model.$price, defaults: defaults)
            .sink { renders.append(model.daily[id]?.first?.tokens) }
        defer { observation.cancel() }

        for i in 0..<25 { defaults.set(i, forKey: "unrelated") }
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(renders.count, 0)

        let root = URL(fileURLWithPath: "/synthetic")
        let account = AccountRecord(id: id, identity: .init(authMode: .chatGPT), home: root, source: root,
            importedAt: .distantPast, verification: .init(state: .imported, detail: ""), credentialDigest: "")
        model.status = ManagerStatus(accounts: [account], defaultAccountID: id, sharedRoot: root, pendingRecovery: [])
        model.usage[id] = .init(account: nil, requiresOpenAIAuthentication: nil, rateLimits: nil, usage: nil,
            dailyUsage: [], fetchedAt: .distantPast)
        model.providers[id] = .init(isRefreshing: true)
        model.daily[id] = [.init(startDate: nil, tokens: 17)]
        model.price = .init(model: "synthetic", inputPerMillion: 1, cachedInputPerMillion: nil, outputPerMillion: 2)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(renders, [17])

        defaults.set("weekly", forKey: HiddenUsageRows.key(for: UUID()))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(renders.count, 1)
        defaults.set("weekly", forKey: HiddenUsageRows.key(for: id))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(renders.count, 2)
        defaults.set("weekly", forKey: HiddenUsageRows.key(for: id))
        let previousPrice = model.price
        model.price = previousPrice
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(renders.count, 2)

        let clear: [() -> Void] = [
            { model.usage.removeAll() }, { model.daily.removeAll() }, { model.providers.removeAll() },
            { model.price = nil }, { model.status = nil }
        ]
        for (index, change) in clear.enumerated() {
            change()
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(renders.count, 3 + index)
        }
        defaults.removeObject(forKey: HiddenUsageRows.key(for: id))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(renders.count, 7)
    }
}
