import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

/// Fixture timings for history loading. Skipped unless `SWITCH_HISTORY_BENCH=1`; run it in a
/// release build (`-c release -Xswiftc -enable-testing`). Everything is made up and temporary.
final class HistoryCacheBenchmark: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_773_144_000) // 2026-03-10T12:00:00Z
    private let rates = [
        "gpt-5.1-codex": ModelRate(input: 1, output: 10, cacheRead: 0.1),
        "claude-sonnet-4-5": ModelRate(input: 3, output: 15, cacheWrite: 3.75, cacheRead: 0.3),
    ]

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SWITCH_HISTORY_BENCH"] == "1")
        root = FileManager.default.temporaryDirectory.appending(path: "HistoryBench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func ledger() throws -> CodexUsageStatisticsCache {
        try CodexUsageStatisticsCache(databaseURL: root.appending(path: "cache/usage.sqlite"),
                                      activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
    }

    private func day(_ offset: Int) -> String {
        ClaudeCostScanner.utcDayName(Int(now.timeIntervalSince1970 / 86_400) - offset)
    }

    private func report(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        print(String(format: "BENCH %@ median %.1f ms (runs %d, %.1f to %.1f)", name,
                     sorted[sorted.count / 2], sorted.count, sorted[0], sorted[sorted.count - 1]))
    }

    private func time(_ body: () async throws -> Void) async rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try await body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }

    /// 20,000 sources over 365 days, four providers and eight accounts: about 180,000 day rows.
    func testOverviewRead() async throws {
        let store = try ledger()
        let accounts = (1...8).map { String(format: "aaaaaaaa-0000-0000-0000-%012d", $0) }
        func cursor(_ size: Int) -> TokenUsageCursor { .init(size: Int64(size), modified: now, offset: 0) }
        for (provider, events) in [("claude-code", 4), ("pi", 20), ("grok-build", 10)] {
            var updates: [TokenUsageSourceUpdate] = []
            for n in 0..<5_000 {
                let rows = (0..<events).map { e in
                    TokenUsageRow(day: day((n + e % 3) % 365), model: e % 2 == 0 ? "claude-sonnet-4-5" : "gpt-5.1-codex",
                                  project: "/Projects/p\(n % 40)",
                                  counts: .init(input: 100, output: 20, cacheRead: 300, cacheWrite: 10, total: 430),
                                  costUSD: 0.001, eventID: provider == "claude-code" ? "row-\(e)" : "\(provider)-\(n)-\(e)",
                                  sessionID: "s\(n)")
                }
                updates.append(.init(accountID: n % 4 == 0 ? accounts[n % 8] : nil, source: "native:file:\(n)", rows: rows,
                                     cursor: cursor(1), previous: nil))
                if updates.count == 500 {
                    _ = try await store.replaceTokenUsage(provider: provider, updates: updates, observedAt: now)
                    updates.removeAll()
                }
            }
        }
        for n in 0..<5_000 {
            let name = day(n % 365)
            var activity = CodexTranscriptActivity(
                threadID: "t\(n)", project: "/Projects/p\(n % 40)", firstEvent: "\(name)T01:00:00Z:100",
                eventCount: 2, totalTokens: 200, days: [name: 200], complete: true)
            for model in ["gpt-5.1-codex", "gpt-5-mini"] {
                activity.models[name + "\u{1F}" + model] = .init(tokens: 100, input: 80, cached: 40, output: 20)
            }
            activity.accountID = n % 4 == 0 ? accounts[n % 8] : nil
            _ = try await store.recordTranscriptActivity(activity, fallbackID: "t\(n)")
        }

        let table = rates
        let history = UsageHistory(sources: .init(ledger: store, pricing: { table }))
        var bytes = 0
        var first: [Double] = [], warm: [Double] = [], appended: [Double] = []
        first.append(try await time { bytes = try await overview(history) })
        for _ in 0..<7 { warm.append(try await time { bytes = try await overview(history) }) }
        for run in 0..<7 {
            let row = TokenUsageRow(day: day(0), model: "claude-sonnet-4-5", project: "/Projects/new",
                                    counts: .init(total: 7), eventID: "extra-\(run)", sessionID: "new")
            _ = try await store.replaceTokenUsage(provider: "pi", updates: [.init(
                accountID: nil, source: "native:file:new-\(run)", rows: [row], cursor: cursor(1), previous: nil)],
                                                  observedAt: now)
            appended.append(try await time { bytes = try await overview(history) })
        }
        report("overview first read", first)
        report("overview unchanged", warm)
        report("overview after one append", appended)
        print("BENCH overview response \(bytes) bytes")
    }

    private func overview(_ history: UsageHistory) async throws -> Int {
        try JSONEncoder().encode(await history.snapshot(now: now, ingest: false).forOverview()).count
    }

    /// One appended line, then a freshly started helper scans 2,000 logs of 100 records.
    func testClaudeScanAfterRestart() async throws {
        let store = try ledger()
        let projects = root.appending(path: "claude/projects/-proj")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        func line(_ file: Int, _ n: Int, _ age: Int) -> String {
            #"{"timestamp":"\#(day(age))T10:00:00Z","sessionId":"s\#(file)","cwd":"/Projects/p\#(file % 40)","requestId":"r\#(file)-\#(n)","message":{"id":"m\#(file)-\#(n)","model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":20}}}"#
        }
        for file in 0..<2_000 {
            let text = (0..<100).map { line(file, $0, file % 300) }.joined(separator: "\n") + "\n"
            try Data(text.utf8).write(to: projects.appending(path: "f\(file).jsonl"))
        }
        let table = rates
        func scanner() -> ClaudeCostScanner {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            return ClaudeCostScanner(roots: [root.appending(path: "claude/projects")],
                                     cacheURL: ClaudeCostScanner.cacheURL(in: root), pricing: { table }, calendar: utc)
        }
        let cold = try await time { try await scanner().ingest(into: store, homes: [:], now: now) }
        var appended: [Double] = [], quiet: [Double] = []
        for run in 0..<7 {
            let handle = try FileHandle(forWritingTo: projects.appending(path: "f\(run).jsonl"))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line(run, 1_000 + run, 0) + "\n").utf8))
            try handle.close()
            let fresh = scanner()
            appended.append(try await time { try await fresh.ingest(into: store, homes: [:], now: now) })
            let again = scanner()
            quiet.append(try await time { try await again.ingest(into: store, homes: [:], now: now) })
        }
        report("claude first scan", [cold])
        report("claude scan after one append, restarted", appended)
        report("claude quiet scan, restarted", quiet)
    }

    /// An unchanged Codex home with 3,000 rollouts and a matching thread database.
    func testQuietCodexScan() async throws {
        let store = try ledger()
        let home = root.appending(path: "codex")
        let sessions = home.appending(path: "sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appending(path: "state_5.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cwd TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '', creator_user_id TEXT, creator_account_id TEXT)
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "BEGIN", nil, nil, nil), SQLITE_OK)
        for n in 0..<3_000 {
            let name = day(n % 300), id = String(format: "t%05d", n)
            let file = sessions.appending(path: "\(id).jsonl")
            let text = """
                {"type":"session_meta","payload":{"id":"\(id)","cwd":"/Projects/p\(n % 40)"}}
                {"type":"turn_context","payload":{"model":"gpt-5.1-codex"}}
                {"timestamp":"\(name)T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":80,"cached_input_tokens":40,"output_tokens":20,"total_tokens":100}}}}

                """
            try Data(text.utf8).write(to: file)
            let updated = Int(now.timeIntervalSince1970) - (n % 300) * 86_400
            XCTAssertEqual(sqlite3_exec(db, """
                INSERT INTO threads(id,rollout_path,created_at,updated_at,tokens_used,model,cwd)
                VALUES('\(id)','\(file.path)',\(updated),\(updated),100,'gpt-5.1-codex','/Projects/p\(n % 40)')
                """, nil, nil, nil), SQLITE_OK)
        }
        XCTAssertEqual(sqlite3_exec(db, "COMMIT", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let paths = ManagerPaths(applicationSupport: root, defaultHome: home, sharedRoot: home,
                                 orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let cold = try await time { try await CodexTokenScanner.scan(paths: paths, accounts: [], ledger: store) }
        try await CodexTokenScanner.scan(paths: paths, accounts: [], ledger: store)
        var quiet: [Double] = []
        for _ in 0..<7 {
            quiet.append(try await time { try await CodexTokenScanner.scan(paths: paths, accounts: [], ledger: store) })
        }
        report("codex first scan", [cold])
        report("codex quiet scan", quiet)
    }
}
