import Foundation
import XCTest
@testable import AIManagerCore

final class ProviderTokenFeedTests: XCTestCase {
    private let day = "2026-07-11"
    private var now: Date { Fmt.iso("2026-07-12T12:00:00Z")! }

    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }

    /// Storing the same fetch again, later, replaces that day's rows and adds none.
    private func assertRefetchIsIdempotent(_ provider: String, _ rows: [TokenUsageRow], shared: Bool = false,
                                           file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertFalse(rows.isEmpty, file: file, line: line)
        let root = testTemporaryDirectory.appending(path: "ProviderTokenRefetch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CodexUsageStatisticsCache(databaseURL: root.appending(path: "account.sqlite"),
                                                  activityDatabaseURL: root.appending(path: "daily.sqlite"))
        let account = shared ? nil : UUID()
        func stored() async throws -> [UsageHistoryPoint] {
            try await store.historyRows(from: "2026-06-01", through: "2026-07-31").map(\.point)
                .sorted { ($0.day, $0.model ?? "", $0.project ?? "") < ($1.day, $1.model ?? "", $1.project ?? "") }
        }
        try await store.upsertTokenUsage(provider: provider, accountID: account, rows: rows, observedAt: now)
        let first = try await stored()
        XCTAssertEqual(first.count, rows.count, file: file, line: line)
        try await store.upsertTokenUsage(provider: provider, accountID: account, rows: rows, observedAt: now.addingTimeInterval(300))
        try await store.upsertTokenUsage(provider: provider, accountID: account, rows: rows, observedAt: now.addingTimeInterval(600))
        let again = try await stored()
        XCTAssertEqual(again.map(\.counts), first.map(\.counts), file: file, line: line)
        XCTAssertEqual(again.map(\.tokens), first.map(\.tokens), file: file, line: line)
    }

    func testCursorDeduplicatesAcrossPagesAndKeepsZeroWithoutAChart() async throws {
        let page = try json(#"""
        {"usageEventsDisplay":[
          {"usageEventId":"1","timestamp":"2026-07-11T10:00:00Z","model":"a","tokenUsage":{"inputTokens":1}},
          {"usageEventId":"1","timestamp":"2026-07-11T10:00:00Z","model":"a","tokenUsage":{"inputTokens":2,"outputTokens":3,"cacheReadTokens":4,"cacheWriteTokens":0}},
          {"usageEventId":"2","timestamp":"2026-07-11T11:00:00Z","model":"b","tokenUsage":{"outputTokens":0}}]}
        """#)
        let events = CursorUsage.parseEvents(page)
        let report = try XCTUnwrap(CursorUsage.eventReport(events + events, now: now, start: now.addingTimeInterval(-30 * 86_400),
                                                           completeFrom: events[0].date))
        let mapped = try CursorUsage.map(usage: json(#"{"planUsage":{"limit":100,"totalSpend":10}}"#),
                                         plan: nil, credits: nil, membership: "pro", email: nil, spend: report)
        XCTAssertEqual(mapped.tokenRows, [
            .init(day: day, model: "a", counts: .init(input: 2, output: 3, cacheRead: 4, cacheWrite: 0, total: 9), coverage: "partial-utc"),
            .init(day: day, model: "b", counts: .init(output: 0), coverage: "partial-utc")
        ])
        XCTAssertFalse(mapped.sharedTokenRows)
        try await assertRefetchIsIdempotent("cursor", mapped.tokenRows)
        let zero = try XCTUnwrap(CursorUsage.eventReport([events[2]], now: now, start: events[0].date, shared: true))
        XCTAssertNil(zero.chart)
        XCTAssertEqual(zero.tokenRows.first?.counts, .init(output: 0))
        XCTAssertTrue(zero.sharedTokenRows)
    }

    func testCursorRefreshFetchesOnlyEventsSinceTheLastFetch() async throws {
        let user = "fixture-\(UUID().uuidString)"
        let now = Date()
        func event(_ id: String, _ date: Date, input: Int) -> [String: Any] {
            ["usageEventId": id, "timestamp": String(Int(date.timeIntervalSince1970 * 1000)), "model": "m",
             "tokenUsage": ["inputTokens": input]]
        }
        final class Server: @unchecked Sendable {
            var events: [[String: Any]] = []
            var asked: [Date] = []
        }
        let server = Server()
        let page: CursorUsage.EventPage = { from, number in
            server.asked.append(from)
            let rows = number == 1 ? server.events : []
            return JSON(["usageEventsDisplay": rows, "totalUsageEventsCount": rows.count])
        }
        server.events = [event("a", now.addingTimeInterval(-2 * 86_400), input: 5), event("b", now.addingTimeInterval(-60), input: 7)]
        let first = await CursorUsage.spendSection(cookie: [:], user: user, now: now, page: page)
        XCTAssertEqual(first?.tokenRows.reduce(0) { $0 + ($1.counts.input ?? 0) }, 12)

        // The next refresh asks only from an hour before the last fetch; the server sends that hour again.
        let later = now.addingTimeInterval(600)
        server.events = [event("b", now.addingTimeInterval(-60), input: 7), event("c", later.addingTimeInterval(-30), input: 3)]
        let second = await CursorUsage.spendSection(cookie: [:], user: user, now: later, page: page)
        XCTAssertEqual(server.asked.last, now.addingTimeInterval(-3600))
        XCTAssertEqual(second?.tokenRows.reduce(0) { $0 + ($1.counts.input ?? 0) }, 15)
    }

    func testOllamaUsesOneGrainAndPreservesMissingCache() async throws {
        let history = try json(#"""
        {"granularity":"day","buckets":[
          {"from":"2026-07-11T00:00:00Z","until":"2026-07-12T00:00:00Z","request_count":2,"input_tokens":12,"output_tokens":3,
           "groups":[{"model":"a","input_tokens":10,"cached_input_tokens":3,"output_tokens":3},{"model":"b","input_tokens":2,"output_tokens":0}]},
          {"from":"2026-07-12T00:00:00Z","until":"2026-07-12T12:00:00Z","request_count":1,"input_tokens":4,"output_tokens":1,
           "groups":[{"model":"c","request_count":1}]}]}
        """#)
        let balance = try json(#"{"purchased":{"balance_usd":2}}"#)
        let usage = try OllamaUsage.map(balance: balance, usage: nil, account: nil, history: history, now: now)
        XCTAssertEqual(usage.tokenRows, [
            .init(day: day, model: "a", counts: .init(input: 7, output: 3, cacheRead: 3, total: 13, reportedInput: 10)),
            .init(day: day, model: "b", counts: .init(output: 0, total: 2, reportedInput: 2)),
            .init(day: "2026-07-12", counts: .init(output: 1, total: 5, reportedInput: 4), coverage: "partial-utc")
        ])
        XCTAssertEqual(usage.charts.first?.total, 20)
        try await assertRefetchIsIdempotent("ollama", usage.tokenRows)
        let fallback = try OllamaUsage.map(json(#"{"limits":{"session":{"usage":0}}}"#), account: nil, history: history, now: now)
        XCTAssertEqual(fallback.tokenRows, usage.tokenRows)
        let native = try json(#"""
        {"granularity":"day","buckets":[{"from":"2026-07-11T00:00:00+04:00","until":"2026-07-12T00:00:00+04:00","input_tokens":9}]}
        """#)
        let older = try XCTUnwrap(OllamaUsage.daily(native, now: now))
        XCTAssertTrue(older.charts.isEmpty)
        XCTAssertEqual(older.rows, [.init(day: day, counts: .init(reportedInput: 9), coverage: "partial-provider-day")])
    }

    func testPiCopiedMessagesKeepOneProjectAndReportedTotal() throws {
        let log = #"""
        {"type":"session","id":"s","cwd":"/example/project"}
        {"type":"message","id":"a","timestamp":"2026-07-11T10:00:00Z","message":{"role":"assistant","model":"m","usage":{"input":5,"output":2,"cacheRead":0,"cacheWrite":1,"totalTokens":11}}}
        {"type":"message","id":"b","timestamp":"2026-07-11T10:00:01Z","message":{"role":"assistant","model":"n","usage":{"output":0,"totalTokens":6}}}
        """#
        let entries = PiUsage.entries(in: Data(log.utf8))
        let mapped = PiUsage.map(entries + entries, now: now)
        XCTAssertTrue(mapped.sharedTokenRows)
        XCTAssertEqual(mapped.tokenRows, [
            .init(day: day, model: "m", project: "project", counts: .init(input: 5, output: 2, cacheRead: 0, cacheWrite: 1, total: 11)),
            .init(day: day, model: "n", project: "project", counts: .init(output: 0, total: 6))
        ])
    }

    func testAiandDeduplicatesPagesAndKeepsUnpricedRows() async throws {
        let page = try json(#"""
        {"has_more":true,"data":[
          {"id":"1","created_at":"2026-07-12 01:00:00.123456+05","input_tokens":3,"output_tokens":0,"cached_tokens":0,"model":"a","cost":"2","currency":"jpy"},
          {"id":"2","created_at":"2026-07-11T20:00:00Z","input_tokens":7,"output_tokens":2,"model":"a","cached_tokens":2},
          {"id":"3","created_at":"2026-07-11T20:00:00Z","input_tokens":5,"output_tokens":2,"model":"b"}]}
        """#)
        let usage = try AiandUsage.map([page, page], now: now)
        XCTAssertEqual(usage.tokenRows, [
            .init(day: day, model: "a", counts: .init(input: 8, output: 2, cacheRead: 2, total: 12, reportedInput: 10), coverage: "partial-utc"),
            .init(day: day, model: "b", counts: .init(output: 2, total: 7, reportedInput: 5), coverage: "partial-utc")
        ])
        XCTAssertEqual(usage.cost?.currency, "JPY")
        XCTAssertEqual(usage.cost?.used, 2)
        try await assertRefetchIsIdempotent("aiand", usage.tokenRows)
        XCTAssertTrue(usage.charts.isEmpty)
        let unpriced = try AiandUsage.map([json(#"{"data":[{"created_at":"2026-07-11T10:00:00Z","total_tokens":0}],"has_more":false}"#)], now: now)
        XCTAssertEqual(unpriced.tokenRows, [.init(day: day, counts: .init(total: 0))])
    }

    func testOpenAISeparatesCacheWritesAndSkipsRepeatedBuckets() async throws {
        let start = Int(Fmt.iso("2026-07-11T00:00:00Z")!.timeIntervalSince1970)
        let bucket = JSON(["start_time": start, "end_time": start + 86_400, "results": [
            ["model":"a", "input_tokens":20, "output_tokens":3, "input_cached_tokens":5, "input_cache_write_tokens":4,
             "input_audio_tokens":2, "output_audio_tokens":1],
            ["model":"b", "input_tokens":4, "output_tokens":0, "input_cached_tokens":0],
            ["model":"c", "input_uncached_tokens":2, "input_cache_write_12h_tokens":3, "input_cache_write_30m_tokens":4, "total_tokens":25]
        ]])
        let usage = try OpenAIUsage.map(costs: [], completions: [bucket, bucket], now: now, projectID: "p")
        XCTAssertEqual(usage.tokenRows, [
            .init(day: day, model: "a", project: "p", counts: .init(input: 11, output: 3, cacheRead: 5, cacheWrite: 4, total: 23, reportedInput: 20)),
            .init(day: day, model: "b", project: "p", counts: .init(output: 0, cacheRead: 0, total: 4, reportedInput: 4)),
            .init(day: day, model: "c", project: "p", counts: .init(input: 2, cacheWrite: 7, total: 25))
        ])
        XCTAssertEqual(usage.charts.first { $0.unit == "tokens" }?.total, 30)
        try await assertRefetchIsIdempotent("openai", usage.tokenRows)
    }

    func testOpenRouterAggregatesEndpointsOncePerCompletedDay() async throws {
        let rows = try json(#"""
        [{"date":"2026-07-11","model":"a","endpoint_id":"1","prompt_tokens":10,"completion_tokens":2,"cached_tokens":4,"usage":0.5},
         {"date":"2026-07-11","model":"a","endpoint_id":"2","prompt_tokens":4,"completion_tokens":0,"cached_tokens":0,"usage":1},
         {"date":"2026-07-11","model":"b","prompt_tokens":5,"completion_tokens":1},
         {"date":"2026-07-11","model":"replay","prompt_tokens":3,"completion_tokens":1,"cached_tokens":8},
         {"date":"2026-07-12","model":"a","prompt_tokens":100,"completion_tokens":100}]
        """#).array
        let activity = try XCTUnwrap(OpenRouterUsage.activitySection(rows: rows + rows, now: now))
        XCTAssertEqual(activity.rows, [
            .init(day: day, model: "a", counts: .init(input: 10, output: 2, cacheRead: 4, total: 16, reportedInput: 14)),
            .init(day: day, model: "b", counts: .init(output: 1, total: 6, reportedInput: 5)),
            .init(day: day, model: "replay", counts: .init(output: 1, cacheRead: 8, total: 4, reportedInput: 3))
        ])
        XCTAssertEqual(activity.chart?.total, 1.5)
        try await assertRefetchIsIdempotent("openrouter", activity.rows)
        let distinct = try json(#"[{"date":"2026-07-11","model":"a","workspace_id":"one","prompt_tokens":10,"completion_tokens":2},{"date":"2026-07-11","model":"a","workspace_id":"two","prompt_tokens":10,"completion_tokens":2}]"#).array
        let workspaces = try XCTUnwrap(OpenRouterUsage.activitySection(rows: distinct, now: now))
        XCTAssertEqual(workspaces.rows.map(\.project), ["one", "two"])
    }

    func testSub2ApiOnlyUsesDailyBucketsAndKeepsOlderCacheFieldsUnknown() async throws {
        let usage = try Sub2ApiUsage.map(json(#"""
        {"daily_usage":[
          {"date":"2026-07-11","input_tokens":10,"output_tokens":2,"cache_read_tokens":0,"cache_write_tokens":1,"total_tokens":20},
          {"date":"2026-07-11","total_tokens":20},
          {"date":"2026-07-12","total_tokens":7},
          {"date":"2026-02-31","total_tokens":8}],
         "usage":{"total":{"total_tokens":999}},"model_stats":[{"model":"m","total_tokens":999}]}
        """#), now: now)
        XCTAssertEqual(usage.tokenRows, [
            .init(day: day, counts: .init(input: 10, output: 2, cacheRead: 0, cacheWrite: 1, total: 20), coverage: "provider-day"),
            .init(day: "2026-07-12", counts: .init(total: 7), coverage: "partial-provider-day")
        ])
        try await assertRefetchIsIdempotent("sub2api", usage.tokenRows)
        XCTAssertTrue(try Sub2ApiUsage.map(json(#"{"usage":{"today":{"total_tokens":100}}}"#), now: now).tokenRows.isEmpty)
    }

    func testRetentionWritesChartlessRowsAndReturnsOnlyQuotaState() async throws {
        let root = testTemporaryDirectory.appending(path: "ProviderTokenFeed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "user")
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
                                 credentialStore: home.appending(path: ".switch/codex"),
                                 defaultHome: home.appending(path: ".codex"), sharedRoot: home.appending(path: ".codex"),
                                 orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let row = TokenUsageRow(day: day, model: "fixture-only-model", counts: .init(output: 0, total: 20))
        let fetched = ProviderUsage(plan: "quota", fetchedAt: now, tokenRows: [row])
        let spec = ProviderSpec(id: "cursor", name: "Cursor fixture", fields: [.apiKey("TEST_KEY")],
                                usage: { _ in fetched })
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, providerSpecs: [spec])
        let account = try await manager.addProviderAccount(providerID: spec.id, fields: ["apiKey": "fixture"])
        let quota = try await manager.readProviderUsage(accountID: account.id)
        XCTAssertTrue(quota.tokenRows.isEmpty)
        XCTAssertEqual(quota.plan, "quota")
        let encoded = try JSONEncoder().encode(fetched)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("fixture-only-model"))
        XCTAssertTrue(try JSONDecoder().decode(ProviderUsage.self, from: encoded).tokenRows.isEmpty)

        let cache = try await manager.usageHistoryCache()
        let initial = try await cache.historyRows(from: day, through: day).map(\.point)
        XCTAssertEqual(initial.map(\.counts), [row.counts])
        XCTAssertEqual(initial.first?.accountID, account.id.uuidString.lowercased())

        let usd = try XCTUnwrap(UsageChart.daily(id: "spend", title: "Spend", unit: "USD", values: [day: 1.5]))
        var corrected = fetched
        corrected.fetchedAt = now.addingTimeInterval(1)
        corrected.charts = [usd]
        corrected.tokenRows = [.init(day: day, counts: .init(total: 9))]
        try await manager.retainProviderUsage(accountID: account.id, usage: corrected)
        try await manager.retainProviderUsage(accountID: account.id, usage: corrected)
        let updated = try await cache.historyRows(from: day, through: day)
        XCTAssertEqual(updated.filter { $0.lane == "api" }.map { $0.point.tokens }, [9])
        XCTAssertEqual(updated.compactMap { $0.point.costUSD }, [1.5])

        let local = ProviderUsage(fetchedAt: now, tokenRows: [row], sharedTokenRows: true)
        try await manager.retainProviderUsage(accountID: account.id, usage: local)
        let withCache = try await cache.historyRows(from: day, through: day)
        XCTAssertEqual(withCache.filter { $0.point.accountID == "shared:cursor" }.map { $0.point.counts }, [row.counts])
    }
}
