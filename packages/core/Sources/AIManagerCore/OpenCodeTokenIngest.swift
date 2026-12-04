import CSQLite
import Foundation

/// OpenCode keeps every assistant message, with its token counts, in `opencode*.db` (OpenCode 1 in `message`,
/// OpenCode 2 also in `session_message` under the same id). Each message is counted once, on its UTC day,
/// shared: OpenCode records no account. Read only; only the counts and model id are kept.
public enum OpenCodeTokenIngest {
    static let provider = "opencode"
    private static let version = 2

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

    /// Assistant messages whose row changed at or after `updatedSince` (ms), and the newest `time_updated` seen.
    static func messages(in database: URL, updatedSince: Int64 = 0) throws -> (messages: [Message], newest: Int64) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)
        var found: [String: Message] = [:]
        var newest: Int64 = 0
        // OpenCode 2 assistant rows hold the whole reply (up to megabytes), with `model` near the start and
        // `tokens` near the end. Reading 1 KB from each end, instead of parsing the row, keeps memory low.
        for (table, assistant, head, tail) in [
            ("message", "json_extract(data,'$.role') = 'assistant'", "data", "data"),
            ("session_message", "type = 'assistant'", "substr(data,1,1024)", "substr(data,-1024)"),
        ] {
            var q: OpaquePointer?
            // The time test comes first, so rows that did not change never load their large `data`.
            let sql = """
                SELECT id, session_id, time_created, \(head), \(tail), time_updated FROM \(table)
                WHERE time_updated >= ?1 AND \(assistant)
                """
            // OpenCode 1 has no session_message table.
            guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { sqlite3_finalize(q); continue }
            defer { sqlite3_finalize(q) }
            sqlite3_bind_int64(q, 1, updatedSince)
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
                newest = max(newest, sqlite3_column_int64(q, 5))
                guard let id = sqlite3_column_text(q, 0).map({ String(cString: $0) }), found[id] == nil else { continue }
                let ms = sqlite3_column_double(q, 2)
                guard ms > 0, let start = sqlite3_column_text(q, 3).map({ String(cString: $0) }),
                      let end = sqlite3_column_text(q, 4).map({ String(cString: $0) }),
                      let tokens = object("tokens", in: end, last: true) else { continue }
                func count(_ value: Any?) -> Int64? {
                    (value as? NSNumber).flatMap { JSON.isBoolean($0) ? nil : max(0, $0.int64Value) }
                }
                let cache = tokens["cache"] as? [String: Any]
                let output = count(tokens["output"]).map { $0 + (count(tokens["reasoning"]) ?? 0) }
                let parts = [count(tokens["input"]), output, count(cache?["read"]), count(cache?["write"])]
                guard parts.contains(where: { ($0 ?? 0) > 0 }) else { continue }
                // OpenCode 2: `"model":{"id":…}`; OpenCode 1: `"modelID":…`.
                let model = object("model", in: start, last: false)?["id"] as? String ?? text("modelID", in: start)
                let counts = TokenUsageCounts(input: parts[0], output: parts[1], cacheRead: parts[2], cacheWrite: parts[3],
                                              total: parts.reduce(0) { $0 + ($1 ?? 0) })
                found[id] = Message(id: id, date: Date(timeIntervalSince1970: ms / 1000),
                                    session: sqlite3_column_text(q, 1).map { String(cString: $0) },
                                    model: model, counts: counts)
            }
        }
        return (found.values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }, newest)
    }

    /// The JSON object under `"key":{` in a slice of a row, found by matching braces outside strings.
    static func object(_ key: String, in text: String, last: Bool) -> [String: Any]? {
        guard let found = text.range(of: "\"\(key)\":{", options: last ? .backwards : []) else { return nil }
        let utf8 = text.utf8
        var depth = 0, quoted = false, escaped = false
        var index = utf8.index(before: found.upperBound)
        while index < utf8.endIndex {
            let byte = utf8[index]
            if quoted {
                if escaped { escaped = false } else if byte == 0x5C { escaped = true } else if byte == 0x22 { quoted = false }
            } else if byte == 0x22 {
                quoted = true
            } else if byte == 0x7B {
                depth += 1
            } else if byte == 0x7D {
                depth -= 1
                if depth == 0 {
                    let slice = utf8[utf8.index(before: found.upperBound)...index]
                    return (try? JSONSerialization.jsonObject(with: Data(slice))) as? [String: Any]
                }
            }
            index = utf8.index(after: index)
        }
        return nil
    }

    /// The string under `"key":"` in a slice of a row (OpenCode 1 `modelID`).
    private static func text(_ key: String, in text: String) -> String? {
        guard let start = text.range(of: "\"\(key)\":\"")?.upperBound,
              let end = text[start...].firstIndex(of: "\"") else { return nil }
        return String(text[start..<end])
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
                let modified = max(main.1, wal?.1 ?? main.1)
                // Boundary: "<wal size> <file number> <newest time_updated read, ms>".
                let walSize = "\(wal?.0 ?? -1)"
                let file = "\((try? FileManager.default.attributesOfItem(atPath: database.path))?[.systemFileNumber] ?? 0)"
                let old = known[source]
                let saved = old?.version == version ? old?.boundary?.split(separator: " ").map(String.init) ?? [] : []
                let sameFile = saved.count == 3 && saved[1] == file && main.0 >= (old?.size ?? 0)
                if sameFile, old?.size == main.0, old?.modified == modified, saved[0] == walSize { continue }
                // Tokens grow while a reply runs, so rows are found by `time_updated`. The 5-minute overlap catches a
                // row stamped just before a slower write committed. A replaced or shrunk file is read in full.
                let resume = sameFile ? Int64(saved[2]) : nil
                let read = try messages(in: database, updatedSince: resume.map { max(0, $0 - 300_000) } ?? 0)
                let cursor = TokenUsageCursor(size: main.0, modified: modified, offset: 0, version: version,
                                              boundary: "\(walSize) \(file) \(max(read.newest, resume ?? 0))")
                var rows: [TokenUsageRow] = []
                for message in read.messages where message.date.timeIntervalSince1970 >= since {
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
                    // Always merge by event: a session removed from the database (a deleted chat) keeps its saved stats.
                    rows: rows, cursor: cursor, previous: old, append: true, replaceEvents: true)], observedAt: now)
                else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }
}
