import CSQLite
import Foundation

extension CodexUsageStatisticsCache {
    /// Called under the activity database's BEGIN IMMEDIATE. A decode or insert failure rolls
    /// back the entire migration including the schema version, leaving the old rows readable.
    static func installTokenLedger(_ db: OpaquePointer, decoder: JSONDecoder) throws {
        try execute(
            db,
            """
            CREATE TABLE IF NOT EXISTS token_usage(
                provider TEXT NOT NULL, account TEXT NOT NULL, source TEXT NOT NULL, lane TEXT NOT NULL,
                day TEXT NOT NULL, model TEXT NOT NULL DEFAULT '', project TEXT NOT NULL DEFAULT '',
                event TEXT NOT NULL DEFAULT '', quarter INTEGER NOT NULL DEFAULT -1, session TEXT NOT NULL DEFAULT '',
                input INTEGER CHECK(input>=0), output INTEGER CHECK(output>=0), cache_read INTEGER CHECK(cache_read>=0),
                cache_write INTEGER CHECK(cache_write>=0), total INTEGER CHECK(total>=0), cost REAL, started REAL,
                coverage TEXT NOT NULL, observed REAL NOT NULL,
                billed_input REAL, billed_cached REAL, billed_output REAL, reported_input INTEGER CHECK(reported_input>=0),
                PRIMARY KEY(provider,account,source,day,model,project,event,quarter,session)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS token_usage_day ON token_usage(day,quarter);
            CREATE INDEX IF NOT EXISTS token_usage_quarter ON token_usage(quarter) WHERE quarter>=0;
            CREATE INDEX IF NOT EXISTS token_usage_source ON token_usage(provider,source);
            CREATE INDEX IF NOT EXISTS token_usage_event ON token_usage(provider,event,source) WHERE event!='';
            CREATE TABLE IF NOT EXISTS token_ingest(
                provider TEXT NOT NULL, source TEXT NOT NULL, size INTEGER NOT NULL, modified REAL NOT NULL,
                offset INTEGER NOT NULL, version INTEGER NOT NULL, boundary TEXT, state BLOB,
                PRIMARY KEY(provider,source)
            ) WITHOUT ROWID;
            """)
        guard try scalarInt(db, "SELECT count(*) FROM activity_metadata WHERE key='token_usage_migrated'") == 0 else {
            return
        }
        try execute(
            db,
            """
            INSERT INTO token_usage(provider,account,source,lane,day,total,coverage,observed)
                SELECT 'codex',lower(account_id),'api','api',day,tokens,'provider-day',fetched_at FROM account_days;
            INSERT INTO token_usage(provider,account,source,lane,day,model,project,session,total,
                                    billed_input,billed_cached,billed_output,coverage,observed,reported_input)
                SELECT 'codex','shared:codex',m.thread_id,'native',m.day,
                       CASE m.model WHEN 'unknown' THEN '' ELSE m.model END,t.project,m.thread_id,m.tokens,
                       COALESCE(b.billed_input,MAX(0,m.input-m.cached)),COALESCE(b.billed_cached,m.cached),
                       COALESCE(b.billed_output,m.output),'legacy',0,NULLIF(m.input,0)
                FROM model_days m JOIN activity_threads t USING(thread_id)
                LEFT JOIN model_days_billed b ON b.thread_id=m.thread_id AND b.slot=m.day AND b.model=m.model AND b.tokens=m.tokens;
            INSERT INTO token_usage(provider,account,source,lane,day,project,session,event,total,coverage,observed)
                SELECT 'codex','shared:codex',d.thread_id,'native',d.day,t.project,d.thread_id,'legacy-remainder',
                       d.tokens-COALESCE(SUM(m.tokens),0),'legacy',0
                FROM project_days d JOIN activity_threads t USING(thread_id)
                LEFT JOIN model_days m ON m.thread_id=d.thread_id AND m.day=d.day
                GROUP BY d.thread_id,d.day HAVING d.tokens>COALESCE(SUM(m.tokens),0) OR COUNT(m.model)=0;
            INSERT INTO token_usage(provider,account,source,lane,day,model,project,session,quarter,total,
                                    billed_input,billed_cached,billed_output,coverage,observed,reported_input)
                SELECT 'codex','shared:codex',q.thread_id,'native',strftime('%Y-%m-%d',q.quarter*900,'unixepoch'),
                       CASE q.model WHEN 'unknown' THEN '' ELSE q.model END,t.project,q.thread_id,q.quarter,q.tokens,
                       COALESCE(b.billed_input,MAX(0,q.input-q.cached)),COALESCE(b.billed_cached,q.cached),
                       COALESCE(b.billed_output,q.output),'legacy',0,NULLIF(q.input,0)
                FROM thread_quarters q JOIN activity_threads t USING(thread_id)
                LEFT JOIN thread_quarters_billed b ON b.thread_id=q.thread_id AND b.slot=q.quarter AND b.model=q.model AND b.tokens=q.tokens;
            """)
        let old = try prepare(db, "SELECT payload FROM historical_usage")
        defer { sqlite3_finalize(old) }
        try readRows(db, old) {
            let n = Int(sqlite3_column_bytes(old, 0))
            guard (1...32768).contains(n), let ptr = sqlite3_column_blob(old, 0) else {
                throw CodexUsageStatisticsCacheError.invalidSnapshot
            }
            let item = try decoder.decode(RetainedHistoryPoint.self, from: Data(bytes: ptr, count: n))
            try saveRetained(db, item: item)
        }
        try execute(db, "INSERT INTO activity_metadata VALUES('token_usage_migrated')")
    }

    static func saveRetained(_ db: OpaquePointer, item: RetainedHistoryPoint) throws {
        guard item.isValid else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        let p = item.point
        let native = p.model != nil || p.project != nil
        let costOnly = !native && p.costUSD != nil && p.tokens == 0
        let lane = native ? "legacy" : (costOnly ? "cost" : "chart")
        let row = TokenUsageRow(
            day: p.day, model: p.model, project: p.project,
            counts: .init(total: costOnly ? nil : p.tokens), costUSD: p.costUSD,
            coverage: native ? "legacy" : "provider-day")
        let sharedLog = native && ["droid", "grok-build", "pi", "codex"].contains(p.service)
        try writeRow(
            db, provider: p.service, account: try accountKey(sharedLog ? nil : p.accountID, provider: p.service),
            source: "history:" + item.key, lane: lane, row: row, observedAt: item.observedAt)
    }

    static func optionalText(_ q: OpaquePointer, _ i: Int32) -> String? {
        text(q, column: i).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func readRows(_ db: OpaquePointer, _ statement: OpaquePointer, each: () throws -> Void) throws {
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            try each()
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw databaseError(db, "Could not read token usage") }
    }

    static func accountKey(_ id: String?, provider: String) throws -> String {
        guard UsageHistory.validService(provider) else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        guard let id, id != "shared:" + provider else { return "shared:" + provider }
        guard let uuid = UUID(uuidString: id) else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        return uuid.uuidString.lowercased()
    }

    static func writeRow(
        _ db: OpaquePointer, provider: String, account: String, source: String,
        lane: String, row: TokenUsageRow, observedAt: Date,
        billed: (input: Double, cached: Double, output: Double)? = nil
    ) throws {
        let counts = row.counts
        guard validDay(row.day), observedAt.timeIntervalSince1970.isFinite,
            [counts.input, counts.output, counts.cacheRead, counts.cacheWrite, counts.total, counts.reportedInput].allSatisfy({ ($0 ?? 0) >= 0 }),
            row.costUSD.map({ $0.isFinite && $0 >= 0 }) ?? true,
            row.start?.timeIntervalSince1970.isFinite ?? true,
            row.quarter.map({ $0 >= 0 && $0 / 96 == Int64(UsageHistory.epochDay(row.day) ?? Int.min) }) ?? true,
            !row.coverage.isEmpty,
            [row.model, row.project, row.sessionID, row.eventID, row.coverage, source].allSatisfy({
                ($0?.utf8.count ?? 0) <= 16_384
            })
        else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        let q = try prepare(
            db,
            """
            INSERT INTO token_usage(provider,account,source,lane,day,model,project,event,quarter,session,
                                    input,output,cache_read,cache_write,total,cost,started,coverage,observed,
                                    billed_input,billed_cached,billed_output,reported_input)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT DO UPDATE SET lane=excluded.lane,input=excluded.input,output=excluded.output,
                  cache_read=excluded.cache_read,cache_write=excluded.cache_write,total=excluded.total,reported_input=excluded.reported_input,
                  cost=CASE WHEN excluded.lane='legacy' AND excluded.total=token_usage.total THEN COALESCE(excluded.cost,token_usage.cost)
                            ELSE excluded.cost END,started=excluded.started,coverage=excluded.coverage,observed=excluded.observed,
                  billed_input=excluded.billed_input,billed_cached=excluded.billed_cached,billed_output=excluded.billed_output
                WHERE excluded.observed>=token_usage.observed
            """)
        defer { sqlite3_finalize(q) }
        for (i, s) in [provider, account, source, lane, row.day, row.model ?? "", row.project ?? "", row.eventID ?? ""]
            .enumerated()
        {
            sqlite3_bind_text(q, Int32(i + 1), s, Int32(s.utf8.count), transient)
        }
        sqlite3_bind_int64(q, 9, row.quarter ?? -1)
        bind(row.sessionID ?? "", to: q, at: 10)
        for (i, v) in [counts.input, counts.output, counts.cacheRead, counts.cacheWrite, counts.total].enumerated() {
            if let v { sqlite3_bind_int64(q, Int32(i + 11), v) }
        }
        if let cost = row.costUSD { sqlite3_bind_double(q, 16, cost) }
        if let started = row.start { sqlite3_bind_double(q, 17, started.timeIntervalSince1970) }
        bind(row.coverage, to: q, at: 18)
        sqlite3_bind_double(q, 19, observedAt.timeIntervalSince1970)
        if let reportedInput = counts.reportedInput { sqlite3_bind_int64(q, 23, reportedInput) }
        if let billed {
            sqlite3_bind_double(q, 20, billed.input)
            sqlite3_bind_double(q, 21, billed.cached)
            sqlite3_bind_double(q, 22, billed.output)
        }
        guard sqlite3_step(q) == SQLITE_DONE else { throw databaseError(db, "Could not save token usage") }
    }

    private static func cursor(_ q: OpaquePointer, at i: Int32) -> TokenUsageCursor {
        let state =
            sqlite3_column_blob(q, i + 5).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(q, i + 5))) }
            ?? (sqlite3_column_type(q, i + 5) == SQLITE_BLOB ? Data() : nil)
        // Store reference-date seconds to round-trip the Date when comparing concurrent cursor updates.
        return .init(
            size: sqlite3_column_int64(q, i),
            modified: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(q, i + 1)),
            offset: sqlite3_column_int64(q, i + 2), version: Int(sqlite3_column_int(q, i + 3)),
            boundary: text(q, column: i + 4), state: state)
    }

    static func readCursor(_ db: OpaquePointer, provider: String, source: String) throws -> TokenUsageCursor? {
        let q = try prepare(
            db, "SELECT size,modified,offset,version,boundary,state FROM token_ingest WHERE provider=? AND source=?")
        defer { sqlite3_finalize(q) }
        bind(provider, to: q, at: 1)
        bind(source, to: q, at: 2)
        var result: TokenUsageCursor?
        try readRows(db, q) { result = cursor(q, at: 0) }
        return result
    }

    public func pruneTokenSlots(before quarter: Int64) throws {
        guard let activityDatabaseURL, quarter > 0 else { return }
        try Self.withDatabase(at: activityDatabaseURL) { db in
            let statement = try Self.prepare(db, "DELETE FROM token_usage WHERE quarter>=0 AND quarter<?")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, quarter)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(db, "Could not expire hourly usage") }
        }
    }

    public func tokenCursor(provider: String, source: String) throws -> TokenUsageCursor? {
        guard let activityDatabaseURL else { return nil }
        return try Self.withDatabase(at: activityDatabaseURL) { try Self.readCursor($0, provider: provider, source: source) }
    }

    public func tokenCursors(provider: String, includingState: Bool = true) throws -> [String: TokenUsageCursor] {
        guard let activityDatabaseURL else { return [:] }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let state = includingState ? "state" : "NULL"
            let q = try Self.prepare(
                db, "SELECT source,size,modified,offset,version,boundary,\(state) FROM token_ingest WHERE provider=?")
            defer { sqlite3_finalize(q) }
            Self.bind(provider, to: q, at: 1)
            var result: [String: TokenUsageCursor] = [:]
            try Self.readRows(db, q) {
                if let source = Self.text(q, column: 0) { result[source] = Self.cursor(q, at: 1) }
            }
            return result
        }
    }

    /// Source -> the UTC days it holds day rows for. Backfills use it to skip what a log already counted.
    public func tokenSourceDays(provider: String) throws -> [String: Set<String>] {
        guard let activityDatabaseURL else { return [:] }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(db, "SELECT DISTINCT source,day FROM token_usage WHERE provider=? AND quarter=-1")
            defer { sqlite3_finalize(q) }
            Self.bind(provider, to: q, at: 1)
            var result: [String: Set<String>] = [:]
            try Self.readRows(db, q) {
                if let source = Self.text(q, column: 0), let day = Self.text(q, column: 1) { result[source, default: []].insert(day) }
            }
            return result
        }
    }

    /// Model ("" when unknown) -> summed day rows of the native sources that report all four token types.
    public func tokenSplits(provider: String) throws -> [String: TokenUsageCounts] {
        guard let activityDatabaseURL else { return [:] }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(db, """
                SELECT model, sum(input), sum(output), sum(cache_read), sum(cache_write) FROM token_usage
                WHERE provider=? AND quarter=-1 AND lane='native' AND input IS NOT NULL AND output IS NOT NULL
                  AND cache_read IS NOT NULL AND cache_write IS NOT NULL AND coverage NOT LIKE 'estimated%' GROUP BY model
                """)
            defer { sqlite3_finalize(q) }
            Self.bind(provider, to: q, at: 1)
            var result: [String: TokenUsageCounts] = [:]
            try Self.readRows(db, q) {
                let parts = (1...4).map { sqlite3_column_int64(q, Int32($0)) }
                result[Self.text(q, column: 0) ?? ""] = .init(input: parts[0], output: parts[1], cacheRead: parts[2],
                                                              cacheWrite: parts[3], total: parts.reduce(0, +))
            }
            return result
        }
    }

    /// Moves shared native sources (source -> account id) to their account. Rows already on an account stay.
    public func assignTokenSources(provider: String, _ owners: [String: String]) throws {
        guard let activityDatabaseURL, !owners.isEmpty else { return }
        try Self.withDatabase(at: activityDatabaseURL) { db in
            try Self.transaction(db) { try Self.assignTokenSources(db, provider: provider, owners) }
        }
    }

    static func assignTokenSources(_ db: OpaquePointer, provider: String, _ owners: [String: String]) throws {
        guard !owners.isEmpty else { return }
        let shared = try accountKey(nil, provider: provider)
        let q = try prepare(db, "UPDATE token_usage SET account=? WHERE provider=? AND source=? AND lane='native' AND account=?")
        defer { sqlite3_finalize(q) }
        for (source, account) in owners {
            sqlite3_reset(q)
            bind(try accountKey(account, provider: provider), to: q, at: 1)
            bind(provider, to: q, at: 2)
            bind(source, to: q, at: 3)
            bind(shared, to: q, at: 4)
            guard sqlite3_step(q) == SQLITE_DONE else { throw databaseError(db, "Could not assign token source") }
        }
    }

    static func saveCursor(_ db: OpaquePointer, provider: String, source: String, cursor: TokenUsageCursor) throws {
        guard !source.isEmpty, !source.utf8.contains(0), source.utf8.count <= 16_384, cursor.size >= 0,
            (0...cursor.size).contains(cursor.offset), cursor.version > 0, cursor.version <= Int32.max,
            cursor.modified.timeIntervalSinceReferenceDate.isFinite, (cursor.state?.count ?? 0) <= 32_000_000
        else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        let q = try prepare(db, "INSERT OR REPLACE INTO token_ingest VALUES(?,?,?,?,?,?,?,?)")
        defer { sqlite3_finalize(q) }
        bind(provider, to: q, at: 1)
        bind(source, to: q, at: 2)
        sqlite3_bind_int64(q, 3, cursor.size)
        sqlite3_bind_double(q, 4, cursor.modified.timeIntervalSinceReferenceDate)
        sqlite3_bind_int64(q, 5, cursor.offset)
        sqlite3_bind_int64(q, 6, Int64(cursor.version))
        if let boundary = cursor.boundary { bind(boundary, to: q, at: 7) }
        if let state = cursor.state {
            if state.isEmpty {
                sqlite3_bind_zeroblob(q, 8, 0)
            } else {
                _ = state.withUnsafeBytes { sqlite3_bind_blob(q, 8, $0.baseAddress, Int32($0.count), transient) }
            }
        }
        guard sqlite3_step(q) == SQLITE_DONE else { throw databaseError(db, "Could not commit token cursor") }
    }

    @discardableResult
    public func replaceTokenUsage(
        provider: String, accountID: String?, source: String, rows: [TokenUsageRow],
        cursor: TokenUsageCursor, replacing previous: TokenUsageCursor?, observedAt: Date
    ) throws -> Bool {
        try replaceTokenUsage(
            provider: provider,
            updates: [
                .init(
                    accountID: accountID, source: source, rows: rows,
                    cursor: cursor, previous: previous)
            ], observedAt: observedAt)
    }

    @discardableResult
    public func replaceTokenUsage(provider: String, updates: [TokenUsageSourceUpdate], observedAt: Date) throws -> Bool {
        guard let activityDatabaseURL else {
            throw CodexUsageStatisticsCacheError.invalidLocation("Token history is unavailable.")
        }
        if updates.isEmpty { return true }
        guard Set(updates.map(\.source)).count == updates.count else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            try Self.transaction(db) {
                for u in updates where try Self.readCursor(db, provider: provider, source: u.source) != u.previous {
                    return false
                }
                for u in updates {
                    let account = try Self.accountKey(u.accountID, provider: provider)
                    if !u.append { try Self.deleteSource(db, provider: provider, source: u.source) }
                    if u.append, u.replaceEvents {
                        for event in Set(u.rows.compactMap(\.eventID)) {
                            try Self.deleteSource(db, provider: provider, source: u.source, event: event)
                        }
                    }
                    for row in u.rows {
                        if u.append, !u.replaceEvents, let event = row.eventID,
                            try Self.containsEvent(
                                db, provider: provider, source: u.source, event: event, slot: row.quarter != nil)
                        {
                            continue
                        }
                        try Self.writeRow(
                            db, provider: provider, account: account, source: u.source, lane: "native", row: row,
                            observedAt: observedAt)
                    }
                    try Self.saveCursor(db, provider: provider, source: u.source, cursor: u.cursor)
                }
                return true
            }
        }
    }

    /// The `event!=''` term lets SQLite use the partial index token_usage_event; a bound value alone does not.
    private static func eventMatch(_ event: String) -> String {
        event.isEmpty ? " AND event=?" : " AND event=? AND event!=''"
    }

    static func deleteSource(_ db: OpaquePointer, provider: String, source: String, event: String? = nil) throws {
        let q = try prepare(
            db, "DELETE FROM token_usage WHERE provider=? AND source=? AND lane='native'" + (event.map(eventMatch) ?? ""))
        defer { sqlite3_finalize(q) }
        bind(provider, to: q, at: 1)
        bind(source, to: q, at: 2)
        if let event { bind(event, to: q, at: 3) }
        guard sqlite3_step(q) == SQLITE_DONE else { throw databaseError(db, "Could not replace source contributions") }
    }

    private static func containsEvent(_ db: OpaquePointer, provider: String, source: String, event: String, slot: Bool)
        throws -> Bool
    {
        let q = try prepare(
            db, "SELECT 1 FROM token_usage WHERE provider=? AND source=?" + eventMatch(event) + " AND (quarter>=0)=? LIMIT 1")
        defer { sqlite3_finalize(q) }
        bind(provider, to: q, at: 1)
        bind(source, to: q, at: 2)
        sqlite3_bind_text(q, 3, event, Int32(event.utf8.count), transient)
        sqlite3_bind_int(q, 4, slot ? 1 : 0)
        let result = sqlite3_step(q)
        guard result == SQLITE_ROW || result == SQLITE_DONE else {
            throw databaseError(db, "Could not check replayed token event")
        }
        return result == SQLITE_ROW
    }

    public func upsertTokenUsage(
        provider: String, accountID: UUID?, rows: [TokenUsageRow], observedAt: Date,
        scope: String? = nil
    ) throws {
        guard let activityDatabaseURL, !rows.isEmpty else { return }
        let account = try Self.accountKey(accountID?.uuidString, provider: provider)
        try Self.withDatabase(at: activityDatabaseURL) { db in
            try Self.transaction(db) {
                try Self.saveAPI(db, provider: provider, account: account, rows: rows, observedAt: observedAt, scope: scope)
            }
        }
    }

    static func saveAPI(
        _ db: OpaquePointer, provider: String, account: String, rows: [TokenUsageRow], observedAt: Date,
        scope: String? = nil
    ) throws {
        let source = scope.map { "api:" + CoreSupport.digest(Data($0.utf8)) } ?? "api"
        // Prepared once for the whole batch, reset for each day.
        let q = try prepare(
            db,
            """
            SELECT MAX(observed), MAX(coverage LIKE '%partial%') FROM token_usage
            WHERE provider=? AND account=? AND lane='api' AND day=? AND source=?
            """)
        defer { sqlite3_finalize(q) }
        let delete = try prepare(
            db, "DELETE FROM token_usage WHERE provider=? AND account=? AND lane='api' AND day=? AND source=?")
        defer { sqlite3_finalize(delete) }
        // An unchanged report only moves its observation time, so the day's saved sums stay valid.
        let saved = try prepare(
            db,
            """
            SELECT model,project,event,quarter,session,input,output,cache_read,cache_write,total,reported_input,
                   cost,coverage,started
            FROM token_usage WHERE provider=? AND account=? AND lane='api' AND day=? AND source=?
            """)
        defer { sqlite3_finalize(saved) }
        let touch = try prepare(
            db, "UPDATE token_usage SET observed=? WHERE provider=? AND account=? AND lane='api' AND day=? AND source=?")
        defer { sqlite3_finalize(touch) }
        for (day, dayRows) in Dictionary(grouping: rows, by: \.day) {
            sqlite3_reset(q)
            sqlite3_reset(delete)
            bind(provider, to: q, at: 1)
            bind(account, to: q, at: 2)
            bind(day, to: q, at: 3)
            bind(source, to: q, at: 4)
            guard sqlite3_step(q) == SQLITE_ROW else { throw databaseError(db, "Could not compare usage observations") }
            if sqlite3_column_type(q, 0) != SQLITE_NULL {
                let partial = dayRows.contains { $0.coverage.contains("partial") }
                if sqlite3_column_double(q, 0) > observedAt.timeIntervalSince1970
                    || (partial && sqlite3_column_int(q, 1) == 0)
                {
                    continue
                }
                sqlite3_reset(saved)
                for (i, value) in [provider, account, day, source].enumerated() {
                    bind(value, to: saved, at: Int32(i + 1))
                }
                var old: [[String?]] = []
                try readRows(db, saved) {
                    old.append((Int32(0)..<14).map { i in
                        // Numbers are compared as numbers: SQLite's text for a double drops digits.
                        sqlite3_column_type(saved, i) == SQLITE_FLOAT
                            ? String(sqlite3_column_double(saved, i)) : text(saved, column: i)
                    })
                }
                let new: [[String?]] = dayRows.map { row in
                    let c = row.counts
                    var values: [String?] = [row.model ?? "", row.project ?? "", row.eventID ?? "",
                                             String(row.quarter ?? -1), row.sessionID ?? ""]
                    for count in [c.input, c.output, c.cacheRead, c.cacheWrite, c.total, c.reportedInput] {
                        values.append(count.map { String($0) })
                    }
                    values.append(row.costUSD.map { String($0) })
                    values.append(row.coverage)
                    values.append(row.start.map { String($0.timeIntervalSince1970) })
                    return values
                }
                let ordered = { (a: [String?], b: [String?]) in a.lazy.map { $0 ?? "" }.lexicographicallyPrecedes(b.lazy.map { $0 ?? "" }) }
                if old.sorted(by: ordered) == new.sorted(by: ordered) {
                    sqlite3_reset(touch)
                    sqlite3_bind_double(touch, 1, observedAt.timeIntervalSince1970)
                    for (i, value) in [provider, account, day, source].enumerated() {
                        bind(value, to: touch, at: Int32(i + 2))
                    }
                    guard sqlite3_step(touch) == SQLITE_DONE else { throw databaseError(db, "Could not keep daily usage") }
                    continue
                }
            }
            bind(provider, to: delete, at: 1)
            bind(account, to: delete, at: 2)
            bind(day, to: delete, at: 3)
            bind(source, to: delete, at: 4)
            guard sqlite3_step(delete) == SQLITE_DONE else {
                throw databaseError(db, "Could not replace daily provider usage")
            }
            for row in dayRows {
                try writeRow(
                    db, provider: provider, account: account, source: source, lane: "api", row: row, observedAt: observedAt)
            }
        }
    }
}
