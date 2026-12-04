import CSQLite
import Foundation

/// GitHub Copilot CLI keeps one row per model call in `~/.copilot/session-store.db`, table `assistant_usage_events`
/// (since CLI 1.0, July 2026). `input_tokens` already holds the cache read and cache write tokens, so the fresh input
/// is the rest. `output_tokens` is what Copilot bills: Claude and GPT count reasoning inside it, Gemini's separate
/// `reasoning_tokens` are not billed, so reasoning is not added again. Read in place and read-only; no message text.
public enum CopilotTokenIngest {
    static let provider = "copilot"
    private static let version = 1

    public static func database(home: URL) -> URL { home.appending(path: ".copilot/session-store.db") }
    public static func logsFolder(home: URL) -> URL { home.appending(path: ".copilot/logs", directoryHint: .isDirectory) }

    struct Call: Equatable {
        var id: String
        var date: Date
        var model: String?
        var counts: TokenUsageCounts
    }

    static func calls(in database: URL) throws -> [Call] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)
        // `created_at` is ISO 8601 UTC ("...T09:05:46.028Z") or SQLite's own "YYYY-MM-DD HH:MM:SS"; julianday reads both.
        let sql = """
            SELECT id, session_id, event_id, model, (julianday(created_at) - 2440587.5) * 86400.0,
                   input_tokens, output_tokens, cache_read_tokens, cache_write_tokens
            FROM assistant_usage_events ORDER BY id
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        func count(_ column: Int32) -> Int64 { max(0, sqlite3_column_int64(statement, column)) }
        var calls: [Call] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return calls }
            guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            guard sqlite3_column_type(statement, 4) != SQLITE_NULL else { continue }
            // julianday is a double in days; round back to the millisecond the row was written with.
            let seconds = (sqlite3_column_double(statement, 4) * 1_000).rounded() / 1_000
            guard seconds.isFinite else { continue }
            let cacheRead = count(7), cacheWrite = count(8), output = count(6)
            let input = max(0, count(5) - cacheRead - cacheWrite)
            let counts = TokenUsageCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                                          total: input + output + cacheRead + cacheWrite)
            let event = text(2) ?? "row:\(sqlite3_column_int64(statement, 0))"
            calls.append(Call(id: (text(1) ?? "") + "#" + event, date: Date(timeIntervalSince1970: seconds),
                              model: text(3), counts: counts))
        }
    }

    /// GitHub logins the CLI signed in as, from its process logs ("Signed in to https://github.com as <login>.").
    static func signedInLogins(logs: URL) -> Set<String> {
        let marker = "Signed in to https://github.com as "
        let files = (try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? []
        var logins = Set<String>()
        for file in files where file.pathExtension == "log" {
            // The sign-in line comes early; the first 256 KB of each log is enough and keeps the read small.
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            let data = (try? handle.read(upToCount: 262_144)) ?? nil
            try? handle.close()
            guard let data else { continue }
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                guard let range = line.range(of: marker) else { continue }
                let login = line[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" }
                if !login.isEmpty { logins.insert(login.lowercased()) }
            }
        }
        return logins
    }

    /// The saved Copilot account the CLI history belongs to, as a lowercase id. The CLI logs name its login; with no
    /// log line, the only saved github.com Copilot account. Nil (shared) when the evidence names zero or several logins.
    public static func owner(logs: URL, accounts: [AccountRecord]) -> String? {
        let saved = accounts.filter { $0.identity.providerID.rawValue == provider }
        let fromLogs = signedInLogins(logs: logs)
        let login: String
        if fromLogs.count == 1, let only = fromLogs.first {
            login = only
        } else if fromLogs.isEmpty, saved.count == 1, let key = saved[0].identity.userID, key.hasPrefix("github:"),
                  !key.dropFirst("github:".count).contains(":") {
            login = String(key.dropFirst("github:".count))
        } else {
            return nil
        }
        return saved.first { $0.identity.userID == "github:" + login }?.id.uuidString.lowercased()
    }

    private static func stamp(_ db: URL) -> (size: Int, modified: Date, wal: String)? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let values = try? db.resourceValues(forKeys: keys), values.isRegularFile == true,
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let wal = try? URL(fileURLWithPath: db.path + "-wal").resourceValues(forKeys: keys)
        return (size, modified, "wal:\(wal?.fileSize ?? -1):\(wal?.contentModificationDate?.timeIntervalSince1970 ?? -1)")
    }

    /// Re-reads the database only when it, its WAL, or the owning account changed.
    static func ingest(_ database: URL, accountID: String?, into ledger: CodexUsageStatisticsCache, now: Date) async throws {
        let url = database.resolvingSymlinksInPath()
        guard let before = stamp(url) else { return }
        let source = "native:file:" + url.path
        let cursor = TokenUsageCursor(size: Int64(before.size), modified: before.modified, offset: 0, version: version,
                                      boundary: before.wal + "|account:" + (accountID ?? ""))
        let previous = try await ledger.tokenCursor(provider: provider, source: source)
        guard previous != cursor else { return }
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        let since = Date(timeIntervalSince1970: Double(today - UsageHistory.windowDays + 1) * 86_400)
        var rows: [TokenUsageRow] = []
        for call in try calls(in: url) where call.date >= since {
            let seconds = call.date.timeIntervalSince1970
            let day = Int(floor(seconds / 86_400))
            var row = TokenUsageRow(
                day: ClaudeCostScanner.utcDayName(day), model: call.model, counts: call.counts,
                coverage: NativeTokenIngest.coverage(call.counts),
                eventID: CoreSupport.digest(Data(("copilot\u{0}" + call.id).utf8)),
                sessionID: call.id.components(separatedBy: "#").first, start: call.date)
            rows.append(row)
            if day >= today - 1 {
                row.quarter = Int64(floor(seconds / 900))
                rows.append(row)
            }
        }
        guard let after = stamp(url), after.size == before.size, after.modified == before.modified,
              after.wal == before.wal else { throw AIManagerError.sourceChanged }
        // Merge by event: a call removed from the database (a deleted chat) keeps its saved stats.
        let update = TokenUsageSourceUpdate(accountID: accountID, source: source, rows: rows, cursor: cursor,
                                            previous: previous, append: true, replaceEvents: true)
        guard try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now)
        else { throw AIManagerError.sourceChanged }
    }
}
