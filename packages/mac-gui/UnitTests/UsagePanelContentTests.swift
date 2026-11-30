import AIManagerCore
import XCTest
@testable import AIManagerMacGUI

final class UsagePanelContentTests: XCTestCase {
  @MainActor func testCodexAndGrokBuildUseTheSameWeeklyMeterRow() throws {
    let fetched = Date(timeIntervalSince1970: 100)
    let reset = fetched.addingTimeInterval(86400)
    let bucket = CodexRateLimitBucketSnapshot(
      id: "codex", name: nil, plan: "plus", model: nil, primary: nil,
      secondary: .init(usedPercent: 42, windowDurationMinutes: 10080, resetsAt: reset),
      credits: nil, spendControlReached: nil)
    let codex = ProviderUsageState(codexSnapshot: .init(account: nil, requiresOpenAIAuthentication: nil,
      rateLimits: .init(accountID: nil, ordinaryUsageAllowed: true, defaultBucket: bucket, buckets: [:]),
      usage: nil, dailyUsage: [], fetchedAt: fetched))
    let grok = ProviderUsageState(usage: .init(windows: [
      .init(id: "weekly", title: "Weekly", usedPercent: 42, resetsAt: reset, windowMinutes: 10080)
    ], fetchedAt: fetched))

    for state in [codex, grok] {
      let panel = UsagePanelContent(state: state, needsSignIn: false)
      XCTAssertEqual(panel.fetchedAt, fetched)
      XCTAssertEqual(panel.groups.count, 1)
      let group = try XCTUnwrap(panel.groups.first)
      XCTAssertEqual(group.rows.count, 1)
      let row = try XCTUnwrap(group.rows.first)
      XCTAssertEqual(row.dragKey, "Weekly")
      XCTAssertEqual(row.window, UsageWindow(id: row.id, title: "Weekly", usedPercent: 42,
        resetsAt: reset, windowMinutes: 10080))
      XCTAssertTrue(panel.hiddenRowIDs.contains(row.id))

      let signedOut = UsagePanelContent(state: state, needsSignIn: true)
      XCTAssertFalse(signedOut.hasUsage)
      XCTAssertTrue(signedOut.groups.isEmpty)
      XCTAssertTrue(signedOut.facts.isEmpty)
    }

    let codexPanel = UsagePanelContent(state: codex, needsSignIn: false)
    XCTAssertEqual(codexPanel.groups.first?.title, "Codex")
    XCTAssertEqual(codexPanel.groups.first?.plan, "Plus")
    XCTAssertEqual(codexPanel.groups.first?.rows.first?.id, "codex/primary")
    XCTAssertEqual(codexPanel.hiddenRowIDs, ["codex/primary", "codex/secondary"])
    XCTAssertEqual(codexPanel.facts.map(\.value), ["Available"])
    let grokPanel = UsagePanelContent(state: grok, needsSignIn: false)
    XCTAssertNil(grokPanel.groups.first?.title)
    XCTAssertEqual(grokPanel.hiddenRowIDs, ["weekly"])
  }
}
