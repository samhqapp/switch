import CSQLite
import Foundation

/// OpenCode keeps every assistant message, with its token counts, in `opencode*.db` (OpenCode 1 in `message`,
/// OpenCode 2 also in `session_message` under the same id). Each message is counted once, on its UTC day,
/// shared: OpenCode records no account. Read only; no message text is read.
public enum OpenCodeTokenIngest {
    static let provider = "opencode"
    private static let version = 1

    public static func dataFolder(home: URL, environment: [String: String]) -> URL {
        ProviderPaths(home: home, env: environment).root(.openCode)
    }

    struct Message: Equatable {
        var id: String
        var date: Date
        var session: String?
        var model: String?
        var counts: TokenUsageCounts
    }

    static func messages(in database: URL) throws -> [Message] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)
        var found: [String: Message] = [:]
        for (table, assistant) in [("message", "json_extract(data,'$.role') = 'assistant'"), ("session_message", "type = 'assistant'")] {
            var q: OpaquePointer?
            let sql = """
                SELECT id, session_id, time_created, COALESCE(json_extract(data,'$.modelID'), json_extract(data,'$.model.modelID')),
                       json_extract(data,'$.tokens.input'), json_extract(data,'$.tokens.output'),
                       json_extract(data,'$.tokens.reasoning'), json_extract(data,'$.tokens.cache.read'),
                       json_extract(data,'$.tokens.cache.write')
                FROM \(table) WHERE json_valid(data) AND \(assistant)
                """
            // OpenCode 1 has no session_message table.
            guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { sqlite3_finalize(q); continue }
            defer { sqlite3_finalize(q) }
            func count(_ column: Int32) -> Int64? {
                sqlite3_column_type(q, column) == SQLITE_NULL ? nil : max(0, sqlite3_column_int64(q, column))
            }
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
                guard let id = sqlite3_column_text(q, 0).map({ String(cString: $0) }), found[id] == nil else { continue }
                let ms = sqlite3_column_double(q, 2)
                guard ms > 0 else { continue }
                let output = count(5).map { $0 + (count(6) ?? 0) }
                let parts = [count(4), output, count(7), count(8)]
                guard parts.contains(where: { ($0 ?? 0) > 0 }) else { continue }
                let counts = TokenUsageCounts(input: parts[0], output: parts[1], cacheRead: parts[2], cacheWrite: parts[3],
                                              total: parts.reduce(0) { $0 + ($1 ?? 0) })
                found[id] = Message(id: id, date: Date(timeIntervalSince1970: ms / 1000),
                                    session: sqlite3_column_text(q, 1).map { String(cString: $0) },
                                    model: sqlite3_column_text(q, 3).map { String(cString: $0) }, counts: counts)
            }
        }
        return found.values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    /// One source per database. It is reread only when the database or its write-ahead log changes.
    public static func ingest(_ folder: URL, into ledger: CodexUsageStatisticsCache, now: Date) async throws {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let known = try await ledger.tokenCursors(provider: provider, includingState: false)
        let since = (floor(now.timeIntervalSince1970 / 86_400) - Double(UsageHistory.windowDays - 1)) * 86_400
        let firstQuarter = Int64(floor(now.timeIntervalSince1970 / 86_400) - 1) * 96
        var failure: Error?
        for name in names.sorted() where name.hasPrefix("opencode") && name.hasSuffix(".db") {
            do {
                let database = folder.appending(path: name)
                func stamp(_ url: URL) -> (Int64, Date)? {
                    guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                          let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
                    return (Int64(size), modified)
                }
                guard let main = stamp(database) else { continue }
                let wal = stamp(URL(fileURLWithPath: database.path + "-wal"))
                let source = "native:db:" + database.path
                let cursor = TokenUsageCursor(size: main.0, modified: max(main.1, wal?.1 ?? main.1), offset: 0, version: version,
                                              boundary: "\(wal?.0 ?? -1)")
                guard known[source] != cursor else { continue }
                var rows: [TokenUsageRow] = []
                for message in try messages(in: database) where message.date.timeIntervalSince1970 >= since {
                    let day = ClaudeCostScanner.utcDayName(Int(floor(message.date.timeIntervalSince1970 / 86_400)))
                    var row = TokenUsageRow(day: day, model: message.model, counts: message.counts,
                        coverage: NativeTokenIngest.coverage(message.counts), eventID: message.id,
                        sessionID: message.session, start: message.date)
                    rows.append(row)
                    // Today and Yesterday also keep 15-minute slots, like the other native logs.
                    let quarter = Int64(floor(message.date.timeIntervalSince1970 / 900))
                    if quarter >= firstQuarter {
                        row.quarter = quarter
                        rows.append(row)
                    }
                }
                guard try await ledger.replaceTokenUsage(provider: provider, updates: [.init(accountID: nil, source: source,
                    rows: rows, cursor: cursor, previous: known[source])], observedAt: now)
                else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }
}
