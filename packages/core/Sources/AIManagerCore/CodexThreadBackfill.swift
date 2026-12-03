import CSQLite
import Foundation

/// Codex keeps a `threads` row in `state_5.sqlite` after its rollout file is deleted. Its `tokens_used`
/// is the thread's final cumulative total, so a thread whose rollout is gone and that the ledger never
/// counted gets one row on its last active UTC day, on the account whose `creator_account_id` matches.
/// Rows of a deleted rollout the ledger did count move to that account too. Read only; no message text is read.
enum CodexThreadBackfill {
    static let prefix = "codex-thread:"
    private static let version = 1

    struct Thread: Equatable {
        var id: String
        var rollout: String
        var updated: Date
        var tokens: Int64
        var userID: String?
        var accountID: String?
        var model: String?
        var cwd: String?
    }

    static func threads(in database: URL, since: Date) throws -> [Thread] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)
        var q: OpaquePointer?
        let sql = """
            SELECT id, rollout_path, updated_at, tokens_used, creator_user_id, creator_account_id, model, cwd
            FROM threads WHERE tokens_used > 0 AND updated_at >= ?
            """
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(q) }
        sqlite3_bind_int64(q, 1, Int64(since.timeIntervalSince1970))
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(q, column).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var result: [Thread] = []
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            guard let id = text(0) else { continue }
            result.append(Thread(id: id, rollout: text(1) ?? "", updated: Date(timeIntervalSince1970: Double(sqlite3_column_int64(q, 2))),
                                 tokens: sqlite3_column_int64(q, 3), userID: text(4), accountID: text(5), model: text(6), cwd: text(7)))
        }
    }

    /// The saved Codex account whose ChatGPT account id (and user id, when both are known) created the thread.
    static func owner(_ thread: Thread, accounts: [AccountRecord]) -> String? {
        guard let creator = thread.accountID else { return nil }
        let matches = accounts.filter {
            $0.identity.providerID == .codex && $0.identity.accountID == creator
                && (thread.userID == nil || $0.identity.userID == nil || $0.identity.userID == thread.userID)
        }
        return matches.count == 1 ? matches[0].id.uuidString.lowercased() : nil
    }

    static func ingest(home: URL, accounts: [AccountRecord], ledger: CodexUsageStatisticsCache, now: Date = Date()) async throws {
        let database = home.appending(path: "state_5.sqlite")
        guard FileManager.default.fileExists(atPath: database.path) else { return }
        let since = Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 86_400) - Double(UsageHistory.windowDays - 1)) * 86_400)
        let threads = try threads(in: database, since: since)
        let known = try await ledger.tokenCursors(provider: "codex", includingState: false)
        let counted = try await ledger.tokenSourceDays(provider: "codex")
        let splits = try await ledger.tokenSplits(provider: "codex")
        var updates: [TokenUsageSourceUpdate] = []
        var moved: [String: String] = [:]
        for thread in threads {
            let source = prefix + thread.id
            let logged = counted["codex:" + thread.id] != nil
            let present = !thread.rollout.isEmpty && FileManager.default.fileExists(atPath: thread.rollout)
            let previous = known[source]
            // Rows the log scanner wrote before the rollout was deleted move to the thread's creator.
            if logged, !present, let account = owner(thread, accounts: accounts) { moved["codex:" + thread.id] = account }
            if logged || present {
                // A rollout that came back, or rows the log scanner wrote, own the thread now.
                let cursor = TokenUsageCursor(size: 0, modified: thread.updated, offset: 0, version: version, boundary: "covered")
                if let previous, previous != cursor {
                    updates.append(.init(accountID: nil, source: source, rows: [], cursor: cursor, previous: previous))
                }
                continue
            }
            let account = owner(thread, accounts: accounts)
            let cursor = TokenUsageCursor(size: thread.tokens, modified: thread.updated, offset: 0, version: version,
                                          boundary: account ?? "shared")
            guard previous != cursor else { continue }
            let day = ClaudeCostScanner.utcDayName(Int(floor(thread.updated.timeIntervalSince1970 / 86_400)))
            let project = thread.cwd.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0).standardizedFileURL.path : nil }
            let counts = thread.model.flatMap { splits[$0] }.map { split(thread.tokens, by: $0) } ?? .init(total: thread.tokens)
            let row = TokenUsageRow(day: day, model: thread.model, project: project, counts: counts,
                                    coverage: counts.input == nil ? "partial-thread-total" : "estimated-thread-ratio",
                                    sessionID: "codex:" + thread.id)
            updates.append(.init(accountID: account, source: source, rows: [row], cursor: cursor, previous: previous))
        }
        guard try await ledger.replaceTokenUsage(provider: "codex", updates: updates, observedAt: now)
        else { throw AIManagerError.sourceChanged }
        try await ledger.assignTokenSources(provider: "codex", moved)
    }

    /// The thread keeps only its total, so its four types are estimated from the owner's own rollouts of
    /// the same model. The total stays exact; a model with no split rollout stays total only (gray).
    static func split(_ tokens: Int64, by ratio: TokenUsageCounts) -> TokenUsageCounts {
        guard let total = ratio.total, total > 0, let input = ratio.input, let read = ratio.cacheRead,
              let write = ratio.cacheWrite, [input, read, write].allSatisfy({ $0 >= 0 }), total - input - read - write >= 0,
              tokens >= 0 else { return .init(total: tokens) }
        // Exact 128-bit math: Double lost the low bits above 2^53 and pushed the output share negative.
        func share(_ part: Int64) -> Int64 { total.dividingFullWidth(tokens.multipliedFullWidth(by: part)).quotient }
        let (i, r, w) = (share(input), share(read), share(write))
        return .init(input: i, output: tokens - i - r - w, cacheRead: r, cacheWrite: w, total: tokens)
    }
}
