import XCTest
@testable import AIManagerCore

final class LimitsReportTests: XCTestCase {
    private let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "limits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func usage(_ used: Double, at date: Date, resetsIn: TimeInterval = 3 * 3600) -> ProviderUsage {
        ProviderUsage(windows: [UsageWindow(id: "session", title: "Session", usedPercent: used,
                                            resetsAt: start.addingTimeInterval(resetsIn), windowMinutes: 300)],
                      fetchedAt: date)
    }

    /// One report at `start + offset`. Returns it with the number of provider requests made.
    private func report(_ offset: TimeInterval, saved: ProviderUsage? = nil, paused: Bool = false,
                        answer: Result<ProviderUsage, Error> = .failure(ProviderError.network("offline")))
        async throws -> (account: LimitsReport.Account, requests: Int) {
        var requests = 0
        let now = start.addingTimeInterval(offset)
        let report = try await LimitsReader(applicationSupport: root).report(
            accounts: [.init(id: id, provider: "codex", providerName: "Codex", isDefault: true)], known: [id],
            saved: saved.map { [id: $0] } ?? [:], paused: paused ? [id] : [], now: { now }
        ) { ids in
            requests += ids.count
            return [self.id: answer]
        }
        return (report.accounts[0], requests)
    }

    func testNumberUnderOneMinuteOldIsUsedAndOlderOneIsReadAgain() async throws {
        let fresh = try await report(59, saved: usage(10, at: start))
        XCTAssertEqual(fresh.requests, 0)
        XCTAssertEqual(fresh.account.ageSeconds, 59)
        XCTAssertFalse(fresh.account.stale)

        let later = start.addingTimeInterval(61)
        let old = try await report(61, answer: .success(usage(12, at: later)))
        XCTAssertEqual(old.requests, 1)
        XCTAssertEqual(old.account.ageSeconds, 0)
        XCTAssertEqual(old.account.windows[0].remainingPercent, 88)
    }

    func testFailedReadKeepsTheOldNumberAsStaleAndWaitsAfterARateLimit() async throws {
        let limited = ProviderError.rateLimited("slow down", retryAfter: 600)
        let first = try await report(120, saved: usage(40, at: start), answer: .failure(limited))
        XCTAssertEqual(first.requests, 1)
        XCTAssertTrue(first.account.stale)
        XCTAssertEqual(first.account.ageSeconds, 120)
        XCTAssertEqual(first.account.problem, "rate_limited")
        XCTAssertEqual(first.account.windows[0].usedPercent, 40)

        let waiting = try await report(600, saved: usage(40, at: start))
        XCTAssertEqual(waiting.requests, 0)
        let due = try await report(721, saved: usage(40, at: start))
        XCTAssertEqual(due.requests, 1)
    }

    func testSignInRequestDropsOldNumbersForGood() async throws {
        let rejected = ProviderError.unauthorized("Sign in again.")
        let answer = try await report(120, saved: usage(40, at: start), answer: .failure(rejected))
        XCTAssertEqual(answer.account.problem, "sign_in_needed")
        XCTAssertTrue(answer.account.windows.isEmpty)
        let next = try await report(130, saved: usage(40, at: start))
        XCTAssertTrue(next.account.windows.isEmpty)
    }

    func testPausedAccountIsNotRead() async throws {
        let answer = try await report(3_600, saved: usage(40, at: start), paused: true)
        XCTAssertEqual(answer.requests, 0)
        XCTAssertTrue(answer.account.paused)
        XCTAssertTrue(answer.account.stale)
    }

    func testRateRunOutAndState() async throws {
        // Two hours into a five-hour window.
        let fast = try await report(0, saved: usage(80, at: start)).account.windows[0]
        XCTAssertEqual(fast.percentPerHour, 40)
        XCTAssertNil(fast.recentPercentPerHour)
        XCTAssertEqual(fast.runsOutInSeconds, 1_800)
        XCTAssertEqual(fast.resetsInSeconds, 10_800)
        XCTAssertEqual(fast.state, .runningOut)

        let later = try await report(600, saved: usage(85, at: start.addingTimeInterval(600))).account.windows[0]
        XCTAssertEqual(later.recentPercentPerHour, 30)

        let spent = try await report(700, saved: usage(100, at: start.addingTimeInterval(700))).account.windows[0]
        XCTAssertEqual(spent.state, .spent)
        let passed = try await report(11_000).account.windows[0]
        XCTAssertEqual(passed.state, .unknown)
    }

    func testNothingPersonalIsStoredOrPrinted() async throws {
        var full = usage(10, at: start)
        full.email = "person@example.com"
        full.organization = "person@example.com's Organization"
        full.plan = "Pro person@example.com"
        full.windows[0].detail = "key sk-secret-value"
        full.windows[0].title = "Session for person@example.com"
        full.sections = [UsageSection(nil, [UsageRow("Account", "sk-secret-value")])]

        var requests = 0
        let now = start
        let report = try await LimitsReader(applicationSupport: root).report(
            accounts: [.init(id: id, provider: "codex", providerName: "Codex", isDefault: true)], known: [id],
            saved: [id: full], now: { now }
        ) { ids in
            requests += ids.count
            return [:]
        }
        let printed = String(decoding: try LimitsReport.encoder(pretty: true).encode(report), as: UTF8.self)
        let stored = String(decoding: try Data(contentsOf: LimitsReader(applicationSupport: root).cacheURL),
                            as: UTF8.self)
        for text in [printed, stored] {
            XCTAssertFalse(text.contains("@"))
            XCTAssertFalse(text.contains("sk-secret-value"))
        }
        XCTAssertEqual(requests, 0)
        for key in ["\"schema\" : \"switch.agent_limits.v1\"", "\"default\" : true", "\"remainingPercent\" : 90",
                    "\"maxAgeSeconds\" : 60", "\"state\" : \"ok\""] {
            XCTAssertTrue(printed.contains(key), key)
        }
    }

    func testWatchReportsEachChangeOnce() async throws {
        var watch = LimitsWatch()
        func events(_ offset: TimeInterval, _ used: Double, resetsIn: TimeInterval = 3 * 3600) async throws -> [String] {
            let next = start.addingTimeInterval(offset)
            let answer = usage(used, at: next, resetsIn: resetsIn)
            let account = try await report(offset, saved: answer).account
            return watch.events(for: LimitsReport(generatedAt: next, maxAgeSeconds: 60, accounts: [account]))
                .map(\.event)
        }
        let quiet = try await events(0, 10)
        XCTAssertEqual(quiet, [])
        let spent = try await events(100, 100)
        XCTAssertEqual(spent, ["spent"])
        let same = try await events(200, 100)
        XCTAssertEqual(same, [])
        let renewed = try await events(11_000, 0, resetsIn: 29_000)
        XCTAssertEqual(renewed, ["reset"])
    }

    func testSkillIsWrittenUpdatedAndLeftAloneOnceEdited() throws {
        let claude = root.appending(path: ".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let file = root.appending(path: ".agents/skills/switch_limits/SKILL.md")

        try AgentSkill.install(cli: URL(fileURLWithPath: "/Old/ai-manager"), home: root)
        try AgentSkill.install(cli: URL(fileURLWithPath: "/New Apps/ai-manager"), home: root)
        let written = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(written.hasPrefix("---\nname: switch_limits\n"))
        XCTAssertTrue(written.contains("'/New Apps/ai-manager' limits"))
        XCTAssertEqual(try String(contentsOf: claude.appending(path: "skills/switch_limits/SKILL.md"),
                                  encoding: .utf8), written)

        try Data("mine".utf8).write(to: file)
        try AgentSkill.install(cli: URL(fileURLWithPath: "/New Apps/ai-manager"), home: root)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "mine")
    }
}
