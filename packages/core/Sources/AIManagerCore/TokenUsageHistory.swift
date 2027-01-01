import CSQLite
import Foundation

struct StoredTokenUsage {
    var point: UsageHistoryPoint
    let lane: String
    let quarter: Int64?
    let session: String?
    let start: Date?
    let billed: (input: Double, cached: Double, output: Double)?
    // Keep the original key (including the empty string) for legacy aggregate subtraction.
    var sourceProject: String? = nil

    var shared: Bool { point.accountID.map(UsageHistory.isShared) ?? false }
    var local: Bool { lane == "native" || lane == "legacy" }
    var report: Bool { lane == "api" || lane == "chart" }
}

extension CodexUsageStatisticsCache {
    /// One row per logged event of a local log provider over the last 32 UTC days; a copied event counts once.
    func nativeEvents(provider: String, now: Date) throws -> [StoredTokenUsage] {
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        return try historyRows(from: ClaudeCostScanner.utcDayName(today - 31), through: ClaudeCostScanner.utcDayName(today),
                               provider: provider).filter { $0.lane == "native" }
    }

    func historyRows(
        from start: String, through end: String, quarters: ClosedRange<Int64>? = nil,
        sessionsOnly: Bool = false, provider: String? = nil
    ) throws -> [StoredTokenUsage] {
        guard let activityDatabaseURL, Self.validDay(start), Self.validDay(end), start <= end else { return [] }
        let found = try Self.withDatabase(at: activityDatabaseURL) {
            try Self.historyRows($0, from: start, through: end, quarters: quarters, sessionsOnly: sessionsOnly,
                                 provider: provider)
        }
        historyRowsRead += found.count
        return found
    }

    /// On the caller's connection. `slotsOnly` leaves the day rows out of a `quarters` read.
    static func historyRows(
        _ db: OpaquePointer, from start: String, through end: String, quarters: ClosedRange<Int64>? = nil,
        slotsOnly: Bool = false, sessionsOnly: Bool = false, provider: String? = nil
    ) throws -> [StoredTokenUsage] {
        let slots = slotsOnly ? "u.quarter BETWEEN ?3 AND ?4" : "(u.quarter=-1 OR u.quarter BETWEEN ?3 AND ?4)"
        let grain = quarters == nil ? "u.quarter=-1" : slots
        // `+` keeps the day index: the primary key would walk the provider's whole history.
        let sessions = (sessionsOnly ? "AND u.session!=''" : "") + (provider == nil ? "" : " AND +u.provider=?5")
        // `d.event!=''` lets SQLite use the partial index token_usage_event. Without it the duplicate
        // check walks every earlier source of the provider for each row.
        let q = try prepare(
            db,
            """
            SELECT u.provider,u.account,u.day,u.model,u.resolved_project,u.input,u.output,u.cache_read,u.cache_write,
                   u.total,u.cost,u.coverage,u.lane,u.quarter,u.session,u.started,u.billed_input,u.billed_cached,
                   u.billed_output,t.first_event,u.reported_input,
                   CASE WHEN u.project!=u.resolved_project THEN u.project END
            FROM usage_with_projects u LEFT JOIN activity_threads t ON u.provider='codex' AND u.session=t.thread_id
            WHERE u.day BETWEEN ?1 AND ?2 AND \(grain) \(sessions)
              AND (u.provider NOT IN ('grok-build','pi','antigravity-cli') OR u.event='' OR NOT EXISTS(
                  SELECT 1 FROM token_usage d WHERE d.provider=u.provider AND d.event=u.event AND d.event!='' AND d.lane=u.lane
                    AND (d.quarter<0)=(u.quarter<0) AND d.source<u.source))
            """)
        defer { sqlite3_finalize(q) }
        bind(start, to: q, at: 1)
        bind(end, to: q, at: 2)
        if let provider { bind(provider, to: q, at: 5) }
        if let quarters {
            sqlite3_bind_int64(q, 3, quarters.lowerBound)
            sqlite3_bind_int64(q, 4, quarters.upperBound)
        }
        func count(_ i: Int32) -> Int64? {
            sqlite3_column_type(q, i) == SQLITE_NULL ? nil : sqlite3_column_int64(q, i)
        }
        func number(_ i: Int32) -> Double? {
            sqlite3_column_type(q, i) == SQLITE_NULL ? nil : sqlite3_column_double(q, i)
        }
        var rows: [StoredTokenUsage] = []
        try readRows(db, q) {
            let counts = TokenUsageCounts(
                input: count(5), output: count(6), cacheRead: count(7), cacheWrite: count(8), total: count(9),
                reportedInput: count(20))
            let point = UsageHistoryPoint(
                day: text(q, column: 2)!, service: text(q, column: 0)!,
                accountID: text(q, column: 1), model: optionalText(q, 3), project: optionalText(q, 4),
                tokens: counts.displayedTotal, costUSD: number(10), counts: counts, coverage: text(q, column: 11))
            let quarter = sqlite3_column_int64(q, 13)
            let billed = number(16).map { ($0, number(17) ?? 0, number(18) ?? 0) }
            let began =
                number(15).map(Date.init(timeIntervalSince1970:))
                ?? (sessionsOnly ? optionalText(q, 19).flatMap(UsageHistory.firstEventDate) : nil)
            rows.append(
                .init(
                    point: point, lane: text(q, column: 12)!, quarter: quarter >= 0 ? quarter : nil,
                    session: optionalText(q, 14), start: began, billed: billed, sourceProject: text(q, column: 21)))
        }
        return rows
    }
}

extension UsageHistory {
    private struct Scope: Hashable {
        let service: String
        let day: String
        let quarter: Int64?
    }

    private struct Detail: Hashable {
        let account: String?
        let model: String?
        let project: String?

        init(_ row: StoredTokenUsage) {
            let p = row.point
            // Droid's migrated totals combine all sessions in a project. Assigning a
            // session to a known organization must still offset that shared total.
            account = p.service == "droid" ? nil : p.accountID
            model = p.model
            let original = row.sourceProject ?? p.project
            project = original == "" ? nil : original
        }
    }

    /// A shared transcript can overlap several API accounts. Use the larger of the two views for
    /// that day, preserving the original account grid, local drill-down and model pricing.
    static func selectHistory(_ rows: [StoredTokenUsage]) -> [StoredTokenUsage] {
        var result: [StoredTokenUsage] = []
        result.reserveCapacity(rows.count)
        let groups = Dictionary(grouping: rows) { Scope(service: $0.point.service, day: $0.point.day, quarter: $0.quarter) }
        for (_, members) in groups {
            let api = Set(members.filter { $0.lane == "api" }.compactMap { $0.point.accountID })
            let accounts = Set(members.filter { $0.lane == "api" || $0.lane == "chart" }.compactMap { $0.point.accountID })
            let apiModels = Set(
                members.filter { $0.lane == "api" && $0.point.model != nil }.compactMap { $0.point.accountID })
            let native = members.filter { $0.lane == "native" }
            let nativeTotals = Dictionary(grouping: native) { Detail($0) }.mapValues { matches in
                (
                    all: matches.reduce(Int64(0)) { $0 + $1.point.tokens },
                    priced: matches.reduce(Int64(0)) { $0 + ($1.point.costUSD != nil ? $1.point.tokens : 0) },
                    cost: matches.reduce(0.0) { $0 + ($1.point.costUSD ?? 0) }
                )
            }
            let costAccounts = Set(
                members.filter { $0.lane == "api" && $0.point.costUSD != nil }.compactMap { $0.point.accountID })
            var selected: [StoredTokenUsage] = []
            for var row in members {
                let account = row.point.accountID ?? ""
                let scoped = accounts.contains(account)
                let shared = row.shared
                let local = row.local
                if row.lane == "chart" && api.contains(account) { continue }
                if row.lane == "cost" && costAccounts.contains(account) { continue }
                if row.lane == "legacy", let observed = nativeTotals[Detail(row)] {
                    // The old store aggregated whole projects and cannot tell which archived file
                    // contributed. Preserve its uncovered balance while live files enrich the split.
                    let old = row.point.tokens
                    row.point.tokens = max(0, old - observed.all)
                    row.point.counts = row.point.tokens == 0 ? nil : .init(total: row.point.tokens)
                    row.point.costUSD =
                        old > observed.priced && old > 0
                        ? row.point.costUSD.map { max(0, $0 - observed.cost) } : nil
                    if row.point.tokens == 0 && row.point.costUSD == nil { continue }
                }
                row.point.dayTotal = row.point.counts != nil && row.lane != "cost" && (!local || !scoped)
                row.point.accountGroup = row.lane == "cost" || !local || (!scoped && !shared)
                if local && shared && row.point.service != "codex" && accounts.isEmpty { row.point.accountGroup = true }
                row.point.modelGroup = !local || !apiModels.contains(account)
                row.point.includeCost = !local || !costAccounts.contains(account)
                selected.append(row)
            }
            // Native rows from exclusive homes without a matching account report are disjoint.
            let shared = selected.filter { $0.shared && $0.point.dayTotal == true }
            let scoped = selected.filter { !$0.shared && $0.report && $0.point.dayTotal == true }
            let sharedWins =
                shared.reduce(Int64(0)) { $0 + $1.point.tokens } > scoped.reduce(Int64(0)) { $0 + $1.point.tokens }
            let scopedModels = scoped.contains { $0.point.model != nil }
            let sharedModels = shared.contains { $0.point.model != nil }
            let scopedProjects = scoped.contains { $0.point.project != nil }
            let sharedProjects = shared.contains { $0.point.project != nil }
            let scopedCosts = scoped.contains { $0.point.costUSD != nil }
            let sharedCosts = shared.contains { $0.point.costUSD != nil }
            for var row in selected {
                if row.shared {
                    if !scoped.isEmpty {
                        row.point.accountGroup = false
                        if !sharedWins { row.point.dayTotal = false }
                        if scopedModels && !sharedWins { row.point.modelGroup = false }
                        if scopedProjects && !sharedWins { row.point.projectGroup = false }
                        if scopedCosts && !sharedWins { row.point.includeCost = false }
                    }
                } else if row.report && sharedWins {
                    row.point.dayTotal = false
                    if sharedModels { row.point.modelGroup = false }
                    if sharedProjects { row.point.projectGroup = false }
                    if sharedCosts { row.point.includeCost = false }
                }
                result.append(row)
            }
        }
        return result
    }
}
