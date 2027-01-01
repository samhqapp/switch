import CSQLite
import Foundation

// Saved Overview sums per provider and UTC day, so only days whose ledger rows changed are built again.
// The sums are disposable. Triggers count a day's revision inside the same transaction as each write,
// and a day whose revision, app version or prices differ is rebuilt from its ledger rows.

/// One UTC day of one provider.
private struct DayKey: Hashable {
    let provider: String
    let day: String
}

/// What `summarize` can tell apart within one day. Points that agree on all of it add up exactly.
private struct DayGroup: Hashable {
    let key: DayKey
    let account: String?
    let model: String?
    let project: String?
    let flags: Int64
}

struct DaySummaryRead {
    var points: [UsageHistoryPoint] = []
    /// Ledger points behind `points`, before they were added up.
    var count = 0
    var slots: [UsageSlotPoint] = []
}

extension CodexUsageStatisticsCache {
    /// Outside the activity schema version on purpose: an older app must still open this ledger.
    static func installDaySummaries(_ db: OpaquePointer) throws {
        let installed = "SELECT count(*) FROM activity_metadata WHERE key='day_summaries_1'"
        guard try scalarInt(db, installed) == 0 else { return }
        func bump(_ row: String) -> String {
            """
            INSERT INTO usage_day_revision VALUES(\(row).provider,\(row).day,1)
                ON CONFLICT DO UPDATE SET revision=revision+1;
            """
        }
        // A changed event can change which of its copies counts, on any day that holds one. Separate
        // triggers, so writes of the other providers never look for copies.
        func copies(_ row: String) -> String {
            """
            INSERT INTO usage_day_revision SELECT provider,day,1 FROM token_usage
                WHERE provider=\(row).provider AND event=\(row).event AND event!='' AND quarter<0
                ON CONFLICT DO UPDATE SET revision=revision+1;
            """
        }
        let shared = "IN ('grok-build','pi','antigravity-cli')"
        // Columns a day's sums depend on. `observed`, `session` and `started` are not among them.
        let changed = ["provider", "account", "source", "lane", "day", "model", "project", "event", "quarter",
                       "input", "output", "cache_read", "cache_write", "total", "cost", "coverage",
                       "billed_input", "billed_cached", "billed_output", "reported_input"]
            .map { "OLD.\($0) IS NOT NEW.\($0)" }.joined(separator: " OR ")
        try transaction(db) {
            guard try scalarInt(db, installed) == 0 else { return }
            try execute(db, """
                CREATE TABLE IF NOT EXISTS usage_day_revision(
                    provider TEXT NOT NULL, day TEXT NOT NULL, revision INTEGER NOT NULL,
                    PRIMARY KEY(provider,day)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS usage_day_summary(
                    provider TEXT NOT NULL, day TEXT NOT NULL, revision INTEGER NOT NULL, version TEXT NOT NULL,
                    rates TEXT NOT NULL, points INTEGER NOT NULL, PRIMARY KEY(provider,day)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS usage_day_point(
                    provider TEXT NOT NULL, day TEXT NOT NULL, account TEXT, model TEXT, project TEXT,
                    flags INTEGER NOT NULL, tokens INTEGER NOT NULL, cost REAL, input INTEGER, output INTEGER,
                    cache_read INTEGER, cache_write INTEGER, total INTEGER, reported_input INTEGER
                );
                CREATE INDEX IF NOT EXISTS usage_day_point_day ON usage_day_point(day,provider);
                CREATE TRIGGER IF NOT EXISTS usage_day_insert AFTER INSERT ON token_usage WHEN NEW.quarter<0
                BEGIN \(bump("NEW")) END;
                CREATE TRIGGER IF NOT EXISTS usage_day_delete AFTER DELETE ON token_usage WHEN OLD.quarter<0
                BEGIN \(bump("OLD")) END;
                CREATE TRIGGER IF NOT EXISTS usage_day_update AFTER UPDATE ON token_usage
                WHEN (OLD.quarter<0 OR NEW.quarter<0) AND (\(changed))
                BEGIN \(bump("OLD")) \(bump("NEW")) END;
                CREATE TRIGGER IF NOT EXISTS usage_day_copy_insert AFTER INSERT ON token_usage
                WHEN NEW.quarter<0 AND NEW.event!='' AND NEW.provider \(shared)
                BEGIN \(copies("NEW")) END;
                CREATE TRIGGER IF NOT EXISTS usage_day_copy_delete AFTER DELETE ON token_usage
                WHEN OLD.quarter<0 AND OLD.event!='' AND OLD.provider \(shared)
                BEGIN \(copies("OLD")) END;
                CREATE TRIGGER IF NOT EXISTS usage_day_copy_update AFTER UPDATE ON token_usage
                WHEN (OLD.quarter<0 OR NEW.quarter<0) AND NEW.provider \(shared) AND (\(changed))
                BEGIN \(copies("OLD")) \(copies("NEW")) END;
                INSERT OR IGNORE INTO usage_day_revision SELECT DISTINCT provider,day,1 FROM token_usage WHERE quarter<0;
                INSERT INTO activity_metadata VALUES('day_summaries_1');
                """)
        }
    }

    /// Changes when any day row of the provider is added, changed or removed.
    func revisions(provider: String) throws -> String {
        guard let activityDatabaseURL else { return "" }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(db, "SELECT count(*), total(revision) FROM usage_day_revision WHERE provider=?")
            defer { sqlite3_finalize(q) }
            Self.bind(provider, to: q, at: 1)
            var result = ""
            try Self.readRows(db, q) { result = "\(sqlite3_column_int64(q, 0)):\(sqlite3_column_int64(q, 1))" }
            return result
        }
    }

    func noteBackfillPass() {
        backfillPasses += 1
    }

    /// The Overview's points for `days` UTC days ending today, plus quarter slots since yesterday.
    /// Unchanged days come from their saved sums; the others are rebuilt from ledger rows and saved.
    func daySummaries(days: Int, now: Date, pricing: ClaudeCostScanner.Pricing?,
                      range: ClosedRange<String>? = nil) async throws -> DaySummaryRead {
        guard let activityDatabaseURL else { throw CocoaError(.fileReadUnknown) }
        let today = Int((now.timeIntervalSince1970 / 86_400).rounded(.down))
        let expiry = ClaudeCostScanner.utcDayName(today - days + 1)
        let first = range?.lowerBound ?? expiry, last = range?.upperBound ?? ClaudeCostScanner.utcDayName(today)
        // Only Codex rows are priced on read, so a ledger without them never asks for prices.
        var unasked = pricing
        var table = ModelRateTable([:])
        // Rebuild days saved before attributed Droid usage offset its legacy balance.
        let version = "2:" + AIManagerBuildInfo.version
        var result = DaySummaryRead()
        var rebuilt: [DayKey: (revision: Int64, rates: [String: [Double]], count: Int, points: [UsageHistoryPoint])] = [:]
        var rowsRead = 0

        // True asks for one more pass, with prices.
        while try Self.withDatabase(at: activityDatabaseURL, { db -> Bool in
            // One read transaction, so sums, revisions and rows all show the same ledger.
            try Self.execute(db, "BEGIN")
            defer { _ = sqlite3_exec(db, "COMMIT", nil, nil, nil) }
            // Asked inside it, so Codex rows committed just now are never read without prices.
            if unasked != nil,
               try Self.scalarInt(db, "SELECT EXISTS(SELECT 1 FROM usage_day_revision WHERE provider='codex')") != 0 {
                return true
            }
            var fresh = Set<DayKey>(), stale: [DayKey: Int64] = [:]
            let state = try Self.prepare(db, """
                SELECT r.provider,r.day,r.revision,s.revision,s.version,s.rates,s.points
                FROM usage_day_revision r LEFT JOIN usage_day_summary s ON s.provider=r.provider AND s.day=r.day
                WHERE r.day BETWEEN ?1 AND ?2
                """)
            defer { sqlite3_finalize(state) }
            Self.bind(first, to: state, at: 1)
            Self.bind(last, to: state, at: 2)
            try Self.readRows(db, state) {
                guard let provider = Self.text(state, column: 0), let day = Self.text(state, column: 1) else { return }
                let key = DayKey(provider: provider, day: day), revision = sqlite3_column_int64(state, 2)
                if sqlite3_column_type(state, 3) != SQLITE_NULL, sqlite3_column_int64(state, 3) == revision,
                   Self.text(state, column: 4) == version, let json = Self.text(state, column: 5),
                   let rates = try? JSONDecoder().decode([String: [Double]].self, from: Data(json.utf8)),
                   rates.allSatisfy({ (UsageHistory.codexRate($0.key, table: &table) ?? []) == $0.value }) {
                    fresh.insert(key)
                    result.count += Int(sqlite3_column_int64(state, 6))
                } else {
                    stale[key] = revision
                }
            }

            let saved = try Self.prepare(db, """
                SELECT provider,day,account,model,project,flags,tokens,cost,input,output,cache_read,cache_write,
                       total,reported_input
                FROM usage_day_point WHERE day BETWEEN ?1 AND ?2
                """)
            defer { sqlite3_finalize(saved) }
            Self.bind(first, to: saved, at: 1)
            Self.bind(last, to: saved, at: 2)
            try Self.readRows(db, saved) {
                guard let provider = Self.text(saved, column: 0), let day = Self.text(saved, column: 1),
                      fresh.contains(.init(provider: provider, day: day)) else { return }
                result.points.append(Self.savedPoint(saved, provider: provider, day: day))
            }

            // Rebuild in ranges of at most a fortnight, so only that many raw rows are held at once.
            var pending = Set(stale.keys.compactMap { UsageHistory.epochDay($0.day) }).sorted()[...]
            while let start = pending.first {
                try Task.checkCancellation()
                let range = pending.prefix { $0 < start + 14 }
                pending = pending.dropFirst(range.count)
                let from = ClaudeCostScanner.utcDayName(start), through = ClaudeCostScanner.utcDayName(range.last ?? start)
                let providers = Set(stale.keys.filter { $0.day >= from && $0.day <= through }.map(\.provider))
                var rows = try Self.historyRows(db, from: from, through: through,
                                                provider: providers.count == 1 ? providers.first : nil)
                rowsRead += rows.count
                rows.removeAll { stale[.init(provider: $0.point.service, day: $0.point.day)] == nil }
                var rates: [DayKey: [String: [Double]]] = [:]
                for row in rows where row.billed != nil {
                    guard let model = row.point.model else { continue }
                    rates[.init(provider: row.point.service, day: row.point.day), default: [:]][model] =
                        UsageHistory.codexRate(model, table: &table) ?? []
                }
                var sums: [DayGroup: UsageHistoryPoint] = [:], counts: [DayKey: Int] = [:]
                for row in UsageHistory.selectHistory(UsageHistory.price(rows, table: &table)) {
                    let point = row.point, key = DayKey(provider: point.service, day: point.day)
                    counts[key, default: 0] += 1
                    let group = DayGroup(key: key, account: point.accountID, model: point.model,
                                         project: point.project, flags: Self.flags(point))
                    guard var sum = sums[group] else {
                        sums[group] = point
                        continue
                    }
                    sum.tokens += point.tokens
                    if let cost = point.costUSD { sum.costUSD = (sum.costUSD ?? 0) + cost }
                    if let more = point.counts { sum.counts = sum.counts?.combined(with: more) }
                    sum.coverage = nil
                    sums[group] = sum
                }
                var byDay: [DayKey: [UsageHistoryPoint]] = [:]
                for (group, sum) in sums { byDay[group.key, default: []].append(sum) }
                for (key, revision) in stale where key.day >= from && key.day <= through {
                    let points = byDay[key] ?? []
                    rebuilt[key] = (revision, rates[key] ?? [:], counts[key] ?? 0, points)
                    result.points += points
                    result.count += counts[key] ?? 0
                }
            }

            guard range == nil else { return false }
            let firstQuarter = Int64(today - 1) * 96, lastQuarter = Int64(now.timeIntervalSince1970 / 900)
            let slots = try Self.historyRows(
                db, from: ClaudeCostScanner.utcDayName(today - 1), through: last,
                quarters: min(firstQuarter, lastQuarter)...lastQuarter, slotsOnly: true)
            rowsRead += slots.count
            for row in UsageHistory.selectHistory(UsageHistory.price(slots, table: &table)) {
                if let quarter = row.quarter { result.slots.append(.init(quarter: quarter, point: row.point)) }
            }
            return false
        }) {
            table = ModelRateTable(await unasked?() ?? [:])
            unasked = nil
        }
        historyRowsRead += rowsRead
        summaryDaysRebuilt += rebuilt.count

        // Saving is only a shortcut for next time: a busy ledger must not fail this read. A write that
        // changed a day meanwhile raised its revision, so the sums saved here will not match it.
        if !rebuilt.isEmpty {
            try? Self.withDatabase(at: activityDatabaseURL) { db in
                try Self.transaction(db) { try Self.save(db, rebuilt, version: version, expiring: min(first, expiry)) }
            }
        }
        return result
    }

    private static func save(
        _ db: OpaquePointer,
        _ days: [DayKey: (revision: Int64, rates: [String: [Double]], count: Int, points: [UsageHistoryPoint])],
        version: String, expiring first: String
    ) throws {
        for table in ["usage_day_summary", "usage_day_point"] {
            let expire = try prepare(db, "DELETE FROM \(table) WHERE day<?")
            defer { sqlite3_finalize(expire) }
            bind(first, to: expire, at: 1)
            guard sqlite3_step(expire) == SQLITE_DONE else { throw databaseError(db, "Could not expire day sums") }
        }
        let remove = try prepare(db, "DELETE FROM usage_day_point WHERE day=? AND provider=?")
        defer { sqlite3_finalize(remove) }
        let mark = try prepare(db, "INSERT OR REPLACE INTO usage_day_summary VALUES(?,?,?,?,?,?)")
        defer { sqlite3_finalize(mark) }
        let add = try prepare(db, "INSERT INTO usage_day_point VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)")
        defer { sqlite3_finalize(add) }
        for (key, value) in days {
            sqlite3_reset(remove)
            bind(key.day, to: remove, at: 1)
            bind(key.provider, to: remove, at: 2)
            guard sqlite3_step(remove) == SQLITE_DONE else { throw databaseError(db, "Could not replace day sums") }
            for point in value.points {
                sqlite3_reset(add)
                sqlite3_clear_bindings(add)
                bind(key.provider, to: add, at: 1)
                bind(key.day, to: add, at: 2)
                for (index, text) in [(3, point.accountID), (4, point.model), (5, point.project)] {
                    if let text { bind(text, to: add, at: Int32(index)) }
                }
                sqlite3_bind_int64(add, 6, flags(point))
                sqlite3_bind_int64(add, 7, point.tokens)
                if let cost = point.costUSD { sqlite3_bind_double(add, 8, cost) }
                let c = point.counts
                for (index, count) in [c?.input, c?.output, c?.cacheRead, c?.cacheWrite, c?.total, c?.reportedInput].enumerated() {
                    if let count { sqlite3_bind_int64(add, Int32(index + 9), count) }
                }
                guard sqlite3_step(add) == SQLITE_DONE else { throw databaseError(db, "Could not save day sums") }
            }
            sqlite3_reset(mark)
            bind(key.provider, to: mark, at: 1)
            bind(key.day, to: mark, at: 2)
            sqlite3_bind_int64(mark, 3, value.revision)
            bind(version, to: mark, at: 4)
            bind(String(decoding: try JSONEncoder().encode(value.rates), as: UTF8.self), to: mark, at: 5)
            sqlite3_bind_int64(mark, 6, Int64(value.count))
            guard sqlite3_step(mark) == SQLITE_DONE else { throw databaseError(db, "Could not save day sums") }
        }
    }

    /// The selection flags in two bits each, then which counters are known. Zero means no counters.
    private static func flags(_ point: UsageHistoryPoint) -> Int64 {
        var result: Int64 = 0
        for (index, flag) in [point.dayTotal, point.accountGroup, point.modelGroup, point.projectGroup,
                              point.includeCost].enumerated() {
            if let flag { result |= (flag ? 2 : 1) << (index * 2) }
        }
        guard let c = point.counts else { return result }
        var mask: Int64 = 1 << 10
        for (index, count) in [c.input, c.output, c.cacheRead, c.cacheWrite, c.total, c.reportedInput].enumerated() {
            if count != nil { mask |= 1 << (11 + index) }
        }
        return result | mask
    }

    private static func savedPoint(_ q: OpaquePointer, provider: String, day: String) -> UsageHistoryPoint {
        func count(_ i: Int32) -> Int64? {
            sqlite3_column_type(q, i) == SQLITE_NULL ? nil : sqlite3_column_int64(q, i)
        }
        let flags = sqlite3_column_int64(q, 5)
        func flag(_ index: Int) -> Bool? {
            let bits = (flags >> (index * 2)) & 3
            return bits == 0 ? nil : bits == 2
        }
        var point = UsageHistoryPoint(
            day: day, service: provider, accountID: text(q, column: 2), model: text(q, column: 3),
            project: text(q, column: 4), tokens: sqlite3_column_int64(q, 6),
            costUSD: sqlite3_column_type(q, 7) == SQLITE_NULL ? nil : sqlite3_column_double(q, 7),
            counts: flags & (1 << 10) == 0 ? nil : .init(
                input: count(8), output: count(9), cacheRead: count(10), cacheWrite: count(11), total: count(12),
                reportedInput: count(13)))
        point.dayTotal = flag(0)
        point.accountGroup = flag(1)
        point.modelGroup = flag(2)
        point.projectGroup = flag(3)
        point.includeCost = flag(4)
        return point
    }
}
