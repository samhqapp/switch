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

        enum Rollout { case plain, compressed, missing }

        var onDisk: Rollout {
            guard !rollout.isEmpty else { return .missing }
            let file = URL(fileURLWithPath: rollout)
            let zstd = file.pathExtension.lowercased() == "zst"
            if FileManager.default.fileExists(atPath: rollout) { return zstd ? .compressed : .plain }
            guard !zstd else { return .missing }
            // SQLite can keep the original path after Codex compresses the file.
            if FileManager.default.fileExists(atPath: rollout + ".zst")
                || FileManager.default.fileExists(atPath: file.deletingPathExtension().appendingPathExtension("zst").path) {
                return .compressed
            }
            return .missing
        }
    }

    static func threads(in database: URL, since: Date, after: String) throws -> [Thread] {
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
            FROM threads WHERE tokens_used > 0 AND updated_at >= ? AND id > ? ORDER BY id LIMIT 256
            """
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(q) }
        sqlite3_bind_int64(q, 1, Int64(since.timeIntervalSince1970))
        sqlite3_bind_text(q, 2, after, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(q, column).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var result: [Thread] = []
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            guard let id = text(0), id.utf8.count == sqlite3_column_bytes(q, 0) else { throw CocoaError(.fileReadCorruptFile) }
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

    /// `rollouts` are the files under this home. With them, a pass whose inputs all match the last
    /// finished one is skipped.
    static func ingest(home: URL, accounts: [AccountRecord], ledger: CodexUsageStatisticsCache,
                       rollouts: [String]? = nil, now: Date = Date()) async throws {
        let database = home.appending(path: "state_5.sqlite")
        guard FileManager.default.fileExists(atPath: database.path) else { return }
        let source = "backfill-stamp:" + CoreSupport.digest(Data(home.path.utf8))
        var stamp: String?, previous: TokenUsageCursor?
        if let rollouts {
            // Taken before the pass, so a change made while it runs brings the next one.
            stamp = try await inputs(database, accounts: accounts, rollouts: rollouts, ledger: ledger, now: now)
            previous = try await ledger.tokenCursor(provider: "codex", source: source)
            if previous?.boundary == stamp { return }
        }
        let since = Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 86_400) - Double(UsageHistory.windowDays - 1)) * 86_400)
        let splits = try await ledger.tokenSplits(provider: "codex")
        guard let url = ledger.activityDatabaseURL else {
            throw CodexUsageStatisticsCacheError.invalidLocation("Token history is unavailable.")
        }
        try Store.withDatabase(at: url) { db in
            // Read each cursor under the same write lock. A failed page rolls back the entire pass.
            try Store.transaction(db) {
                let counted = try Store.prepare(db, "SELECT 1 FROM token_usage WHERE provider='codex' AND source=? AND quarter=-1 LIMIT 1")
                defer { sqlite3_finalize(counted) }
                var after = ""
                while true {
                    try Task.checkCancellation()
                    let page = try threads(in: database, since: since, after: after)
                    guard let last = page.last else { break }
                    try apply(page, accounts: accounts, splits: splits, now: now, db: db, counted: counted)
                    if page.count < 256 { break }
                    after = last.id
                }
            }
        }
        await ledger.noteBackfillPass()
        if let stamp {
            _ = try await ledger.replaceTokenUsage(
                provider: "codex", accountID: nil, source: source, rows: [],
                cursor: .init(size: 0, modified: now, offset: 0, boundary: stamp), replacing: previous, observedAt: now)
        }
    }

    /// A digest of what a pass reads: the app version, the window, the thread database and its log, the
    /// saved Codex accounts, the rollouts on disk and the revisions of the Codex ledger rows.
    private static func inputs(_ database: URL, accounts: [AccountRecord], rollouts: [String],
                               ledger: CodexUsageStatisticsCache, now: Date) async throws -> String {
        var parts = [AIManagerBuildInfo.version, String(Int(floor(now.timeIntervalSince1970 / 86_400)))]
        for path in [database.path, database.path + "-wal"] {
            var info = stat()
            parts.append(stat(path, &info) == 0
                ? "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
                : "absent")
        }
        parts += accounts.filter { $0.identity.providerID == .codex }
            .map { "\($0.id.uuidString):\($0.identity.accountID ?? ""):\($0.identity.userID ?? "")" }.sorted()
        parts.append(try await ledger.revisions(provider: "codex"))
        parts += rollouts
        return CoreSupport.digest(Data(parts.joined(separator: "\u{0}").utf8))
    }

    private typealias Store = CodexUsageStatisticsCache

    private static func apply(_ threads: [Thread], accounts: [AccountRecord], splits: [String: TokenUsageCounts],
                              now: Date, db: OpaquePointer, counted: OpaquePointer) throws {
        var moved: [String: String] = [:]
        for thread in threads {
            let source = prefix + thread.id
            sqlite3_reset(counted)
            Store.bind("codex:" + thread.id, to: counted, at: 1)
            var logged = false
            try Store.readRows(db, counted) { logged = true }
            let rollout = thread.onDisk
            // A corrupt frame must not evict a prior estimate before exact rows exist.
            if !logged && rollout == .compressed { continue }
            let previous = try Store.readCursor(db, provider: "codex", source: source)
            // Rows the log scanner wrote before the rollout was deleted move to the thread's creator.
            if logged, rollout == .missing, let account = owner(thread, accounts: accounts) { moved["codex:" + thread.id] = account }
            if logged || rollout == .plain {
                // A rollout that came back, or rows the log scanner wrote, own the thread now.
                let cursor = TokenUsageCursor(size: 0, modified: thread.updated, offset: 0, version: version, boundary: "covered")
                if let previous, previous != cursor {
                    try Store.deleteSource(db, provider: "codex", source: source)
                    try Store.saveCursor(db, provider: "codex", source: source, cursor: cursor)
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
            try Store.deleteSource(db, provider: "codex", source: source)
            try Store.writeRow(db, provider: "codex", account: Store.accountKey(account, provider: "codex"),
                               source: source, lane: "native", row: row, observedAt: now)
            try Store.saveCursor(db, provider: "codex", source: source, cursor: cursor)
        }
        try Store.assignTokenSources(db, provider: "codex", moved)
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
