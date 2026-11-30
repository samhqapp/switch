import Foundation
import XCTest
import AIManagerCore
@testable import SwitchAppModel

final class AccountPresentationTests: XCTestCase {
    func testCodexWindowsMergeBucketsAndPrefixDuplicateTitles() throws {
        let window = CodexRateLimitWindowSnapshot(usedPercent: 10, windowDurationMinutes: 300, resetsAt: nil)
        let bucket = { (id: String, name: String?) in
            CodexRateLimitBucketSnapshot(id: id, name: name, plan: nil, model: nil, primary: window, secondary: nil,
                                         credits: nil, spendControlReached: nil)
        }
        let limits = CodexRateLimitsSnapshot(accountID: nil, ordinaryUsageAllowed: nil, defaultBucket: bucket("codex", nil),
                                             buckets: ["codex": bucket("codex", nil), "b-other": bucket("b-other", "Other")])
        let snapshot = CodexAccountUsageSnapshot(account: nil, requiresOpenAIAuthentication: nil, rateLimits: limits,
                                                 usage: nil, dailyUsage: [], fetchedAt: Date())
        let root = FileManager.default.temporaryDirectory
        let account = AccountRecord(id: UUID(), identity: .init(email: "a@example.test", authMode: .chatGPT),
                                    home: root, source: root, importedAt: Date(),
                                    verification: .init(state: .verifiedWithCodex, detail: ""), credentialDigest: "")
        let windows = AccountPresentation.windows(account, codex: snapshot, provider: nil)
        XCTAssertEqual(windows.count, 2, "the default bucket shows once")
        XCTAssertEqual(Set(windows.map(\.title)).count, 2, "duplicate titles get the bucket name")
        XCTAssertTrue(windows[1].title.hasPrefix("Other · "))
        var signedOut = account
        signedOut.verification.state = .needsSignIn
        XCTAssertTrue(AccountPresentation.windows(signedOut, codex: snapshot, provider: nil).isEmpty)
    }

    func testProviderWindowsRespectHiddenRowsAndSignIn() {
        let root = FileManager.default.temporaryDirectory
        let account = AccountRecord(id: UUID(), identity: .init(providerID: .droid, authMode: .apiKey),
                                    home: root, source: root, importedAt: Date(),
                                    verification: .init(state: .verifiedLocally, detail: ""), credentialDigest: "")
        var provider = ProviderUsageState()
        provider.usage = ProviderUsage(windows: [
            UsageWindow(id: "session", title: "Session", usedPercent: 40),
            UsageWindow(id: "weekly", title: "Weekly", usedPercent: 10),
        ])
        let visible = AccountPresentation.windows(account, codex: nil, provider: provider, hidden: ["weekly"])
        XCTAssertEqual(visible.map(\.id), ["session"])
        provider.needsSignIn = true
        XCTAssertTrue(AccountPresentation.windows(account, codex: nil, provider: provider).isEmpty)
    }
}
