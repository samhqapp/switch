import CSQLite
import Foundation

public struct UsageAnalysisImport: Encodable, Sendable {
    public fileprivate(set) var projectMappings = 0
    public fileprivate(set) var zcodeRequests = 0
    public fileprivate(set) var continueEvents = 0
    public fileprivate(set) var duplicates = 0
    public fileprivate(set) var skipped = 0
}

extension CodexUsageStatisticsCache {
    // Project is part of the scanner's primary key. Changing it in place would break
    // replay, legacy subtraction and Codex's transcript consistency check.
    static func installUsageProjects(_ db: OpaquePointer) throws {
        try execute(db, """
            CREATE TABLE IF NOT EXISTS usage_projects(
                provider TEXT NOT NULL, session TEXT NOT NULL, original TEXT NOT NULL, mapped TEXT NOT NULL,
                PRIMARY KEY(provider,session,original)
            ) WITHOUT ROWID;
            CREATE VIEW IF NOT EXISTS usage_with_projects AS
                SELECT u.*,COALESCE(p.mapped,u.project) AS resolved_project
                FROM token_usage u LEFT JOIN usage_projects p
                ON u.lane='native' AND p.provider=u.provider AND p.session=u.session AND p.original=u.project;
            """)
    }

    /// Explicit local import. The analysis metrics are copies of ledger rows, never new usage.
    public func importUsageAnalysis(from file: URL, home: URL) throws -> UsageAnalysisImport {
        guard let activityDatabaseURL, file.isFileURL, file.standardizedFileURL != activityDatabaseURL.standardizedFileURL
        else { throw CodexUsageStatisticsCacheError.invalidLocation("Choose a local usage analysis database.") }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let source = handle else {
            throw CodexUsageStatisticsCacheError.invalidLocation("Cannot open the usage analysis database for reading.")
        }
        try Self.execute(source, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN")
        guard try Self.scalarInt(source, """
            SELECT count(*) FROM sqlite_schema WHERE type='table' AND sql LIKE 'CREATE TABLE %'
                AND name IN ('metrics','workspaces','zcode_requests','continue_usage')
            """) == 4 else {
            throw CodexUsageStatisticsCacheError.database("Expected a Switch usage analysis snapshot.")
        }
        let observed = Date()
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            try Self.stageProjects(source, db, home: home)
            return try Self.transaction(db) {
                var result = UsageAnalysisImport()
                try Self.importEvents(source, db, observed: observed, result: &result)
                result.projectMappings = try Self.matchProjects(db, home: home)
                return result
            }
        }
    }

    private static func stageProjects(_ source: OpaquePointer, _ db: OpaquePointer, home: URL) throws {
        try execute(db, """
            CREATE TEMP TABLE candidates(provider TEXT,session TEXT,mapped TEXT,
                PRIMARY KEY(provider,session,mapped)) WITHOUT ROWID
            """)
        let query = try prepare(source, """
            SELECT tool,session,project FROM workspaces
            UNION SELECT tool,session,project FROM metrics WHERE project IS NOT NULL
            UNION SELECT 'zcode',session,project FROM zcode_requests WHERE project IS NOT NULL
            """)
        defer { sqlite3_finalize(query) }
        let add = try prepare(db, "INSERT OR IGNORE INTO candidates VALUES(?,?,?)")
        defer { sqlite3_finalize(add) }
        try readRows(source, query) {
            guard let provider = optionalText(query, 0), UsageHistory.validService(provider),
                  let session = optionalText(query, 1), session.utf8.count <= 16_384,
                  let path = optionalText(query, 2), path.hasPrefix("/"), path.utf8.count <= 4_096,
                  path != home.path, path != home.appending(path: ".factory").path else { return }
            let ids = provider == "codex" ? [session, "codex:" + session] : [session]
            for id in ids {
                sqlite3_reset(add)
                bind(provider, to: add, at: 1)
                bind(id, to: add, at: 2)
                bind(path, to: add, at: 3)
                guard sqlite3_step(add) == SQLITE_DONE else { throw databaseError(db, "Cannot stage project names") }
            }
        }
    }

    private static func matchProjects(_ db: OpaquePointer, home: URL) throws -> Int {
        // Include concrete ledger paths in the ambiguity check. A newer scan may know
        // about a second workspace that was absent when the snapshot was created.
        // CROSS JOIN keeps the ledger outermost. Its provider index alone would
        // otherwise scan a provider's entire history once per candidate session.
        let match = try prepare(db, """
            CREATE TEMP TABLE matches AS
            WITH unique_paths AS (
                SELECT provider,session,min(mapped) AS mapped FROM candidates
                GROUP BY provider,session HAVING count(*)=1
            ), compatible AS (
                SELECT c.provider,c.session,c.mapped FROM token_usage u CROSS JOIN unique_paths c USING(provider,session)
                LEFT JOIN usage_projects p ON p.provider=u.provider AND p.session=u.session AND p.original=u.project
                WHERE u.lane='native' GROUP BY c.provider,c.session,c.mapped
                HAVING max(COALESCE(p.mapped,u.project) NOT IN ('','Unknown project',?1,?2,c.mapped))=0
            )
            SELECT DISTINCT u.provider,u.session,u.project AS original,c.mapped,u.day
            FROM token_usage u CROSS JOIN compatible c USING(provider,session)
            LEFT JOIN usage_projects p ON p.provider=u.provider AND p.session=u.session AND p.original=u.project
            WHERE u.lane='native' AND u.project!=c.mapped AND p.mapped IS NULL
            """)
        defer { sqlite3_finalize(match) }
        bind(home.path, to: match, at: 1)
        bind(home.appending(path: ".factory").path, to: match, at: 2)
        guard sqlite3_step(match) == SQLITE_DONE else { throw databaseError(db, "Cannot match project names") }
        try execute(db, """
            UPDATE usage_day_revision SET revision=revision+1 WHERE (provider,day) IN (SELECT provider,day FROM matches);
            INSERT INTO usage_projects SELECT DISTINCT provider,session,original,mapped FROM matches;
            """)
        return Int(sqlite3_changes(db))
    }

    private static func importEvents(_ source: OpaquePointer, _ db: OpaquePointer, observed: Date,
                                     result: inout UsageAnalysisImport) throws {
        // Continue's prompt field is a count. Only accept numeric counters, never prompt text.
        // ZCode's computed total already accounts for reasoning.
        let q = try prepare(source, """
            SELECT 'zcode',id,session,model,started_ms,input,output,cache_read,cache_write,total FROM zcode_requests
            UNION ALL
            SELECT 'continue',id,NULL,model,
                CASE WHEN timestamp GLOB '????-??-?? *' THEN strftime('%s',timestamp) ELSE timestamp END,
                prompt,generated,NULL,NULL,NULL FROM continue_usage
            """)
        defer { sqlite3_finalize(q) }
        let exists = try prepare(db, """
            SELECT 1 FROM token_usage WHERE provider=? AND event=? AND event!='' AND lane='native' LIMIT 1
            """)
        defer { sqlite3_finalize(exists) }
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let sqliteUTC = DateFormatter()
        sqliteUTC.locale = Locale(identifier: "en_US_POSIX")
        sqliteUTC.timeZone = TimeZone(secondsFromGMT: 0)
        sqliteUTC.dateFormat = "yyyy-MM-dd HH:mm:ss"
        try readRows(source, q) {
            let provider = text(q, column: 0)!
            let zcode = provider == "zcode"
            guard let id = optionalText(q, 1), let stamp = optionalText(q, 4) else {
                result.skipped += 1
                return
            }
            let seconds: Double?
            if let value = Double(stamp) {
                seconds = zcode || value >= 100_000_000_000 ? value / 1_000 : value
            } else {
                seconds = (fractional.date(from: stamp) ?? iso.date(from: stamp)
                    ?? sqliteUTC.date(from: stamp))?.timeIntervalSince1970
            }
            func counter(_ i: Int32) -> Int64? {
                guard let value = optionalText(q, i), let count = Int64(value), count >= 0 else { return nil }
                return count
            }
            guard let seconds, (0..<253_402_300_800).contains(seconds),
                  (5...9).allSatisfy({ sqlite3_column_type(q, $0) == SQLITE_NULL || counter($0) != nil }),
                  zcode || (counter(5) != nil && counter(6) != nil) else {
                result.skipped += 1
                return
            }
            var counts = TokenUsageCounts(input: counter(5), output: counter(6), cacheRead: counter(7),
                                          cacheWrite: counter(8), total: counter(9))
            if counts.total == nil { counts.total = counts.displayedTotal }
            guard let total = counts.total, total > 0, total < Int64.max else {
                result.skipped += 1
                return
            }
            sqlite3_reset(exists)
            bind(provider, to: exists, at: 1)
            bind(id, to: exists, at: 2)
            let status = sqlite3_step(exists)
            if status == SQLITE_ROW {
                result.duplicates += 1
                return
            }
            guard status == SQLITE_DONE else { throw databaseError(db, "Cannot check imported event") }
            let row = TokenUsageRow(day: ClaudeCostScanner.utcDayName(Int(seconds / 86_400)),
                                    model: optionalText(q, 3), counts: counts, eventID: id,
                                    sessionID: optionalText(q, 2), start: Date(timeIntervalSince1970: seconds))
            try writeRow(db, provider: provider, account: "shared:" + provider, source: "usage-analysis",
                         lane: "native", row: row, observedAt: observed)
            if zcode { result.zcodeRequests += 1 } else { result.continueEvents += 1 }
        }
    }
}
