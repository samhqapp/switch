import XCTest
@testable import AIManagerCore
@testable import AIManagerTUI

/// The default guard never turns a missing or used-up meter into "allow" for another quota.
final class GuardAnswerTests: XCTestCase {
    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }
    private func answer(_ usage: ProviderUsage, provider: ProviderID = .init(rawValue: "synthetic"), window: String? = nil)
        -> (decision: String, reason: String, window: String?, remaining: Double?) {
        LimitsCommands.guardAnswer(usage, provider: provider, windowID: window, threshold: 10)
    }
    private func decision(_ usage: ProviderUsage, window: String? = nil) -> String { answer(usage, window: window).decision }

    func testAntigravityNeedsBothGeminiLimits() {
        let session = UsageWindow(id: "session", title: "Session", usedPercent: 20)
        let weekly = UsageWindow(id: "weekly", title: "Weekly", usedPercent: 95)
        let other = UsageWindow(id: "other", title: "Other models", usedPercent: 0)
        XCTAssertEqual(answer(ProviderUsage(windows: [session, other]), provider: .antigravityCLI).decision, "unknown")
        XCTAssertEqual(answer(ProviderUsage(windows: [session, weekly]), provider: .antigravityCLI).decision, "block")
        XCTAssertEqual(answer(ProviderUsage(windows: [weekly, other]), provider: .antigravityCLI).window, "weekly")
    }

    func testSuppressedCopilotPremiumMeterIsUnknownBesideAnOpenSibling() throws {
        let usage = try CopilotUsage.map(json("""
        {"token_based_billing":true,"quota_snapshots":{
         "premium_interactions":{"entitlement":1500,"remaining":1500,"percent_remaining":100,"credits_used":0,"overage_count":100},
         "chat":{"entitlement":200,"remaining":150}}}
        """))
        let answer = self.answer(usage)
        XCTAssertEqual(answer.decision, "unknown")
        XCTAssertEqual(answer.window, "credits")
        XCTAssertNil(answer.remaining)
        XCTAssertEqual(decision(usage, window: "credits"), "unknown")
        XCTAssertEqual(decision(usage, window: "chat"), "allow")
    }

    func testUnreadableFirstMeterIsUnknown() throws {
        XCTAssertEqual(decision(try OpenCodeGoUsage.map(json(#"{"usage":{"weekly":{"percent":5}}}"#))), "unknown")
        XCTAssertEqual(decision(try NousUsage.map(json("""
        {"usage_window":{"gauges":[{"id":"day","scope":"all","used_bp":-1},{"id":"week","scope":"all","used_bp":500}]}}
        """))), "unknown")
        XCTAssertEqual(decision(try VercelUsage.map(json("""
        {"balance":"5","total_used":"1","token_pass":{"granted":"20","remaining":"19","window":{"limit":"private"}}}
        """))), "unknown")
    }

    func testUsedUpLongerWindowBlocksTheDefault() throws {
        let usage = try OpenCodeGoUsage.map(json("""
        {"usage":{"rolling":{"status":"ok","percent":10},"weekly":{"status":"rate-limited","percent":99},"monthly":{"status":"ok","percent":50}}}
        """))
        let answer = self.answer(usage)
        XCTAssertEqual(answer.decision, "block")
        XCTAssertEqual(answer.window, "weekly")
        XCTAssertEqual(decision(usage, window: "session"), "allow")
        // A cap on part of a plan, beside plan credits, does not block the plan.
        XCTAssertEqual(decision(ProviderUsage(windows: [
            UsageWindow(id: "credits", title: "Plan credits", usedPercent: 10),
            UsageWindow(id: "weekly", title: "Premium weekly", usedPercent: 100)])), "allow")
    }

    func testOpenFirstMeterAllowsAndMissingMetersAreUnknown() {
        XCTAssertEqual(decision(ProviderUsage(windows: [
            UsageWindow(id: "session", title: "Session", usedPercent: 10),
            UsageWindow(id: "weekly", title: "Weekly", usedPercent: 95)])), "allow")
        XCTAssertEqual(decision(ProviderUsage(plan: "No Go plan", availability: .noPlan)), "unknown")
        XCTAssertEqual(decision(ProviderUsage(windows: [
            UsageWindow(id: "session", title: "Session", usedPercent: 10)]), window: "weekly"), "unknown")
    }
}
