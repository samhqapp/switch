import CSQLite
import Foundation

public struct AccountLimitSample: Sendable {
    public let date: Date
    public let window: UsageWindow
    public var remaining: Double { max(0, 100 - (window.usedPercent ?? 100)) }
    public var seriesID: String { AccountLimitHistory.seriesID(window) }
}

public enum AccountLimitHistory {
    public static func duration(_ window: UsageWindow) -> Int {
        if let minutes = window.windowMinutes, minutes > 0 { return minutes }
        let text = (window.title + " " + window.id).lowercased()
        if text.contains("month") || text.contains("30d") { return 43_200 }
        if text.contains("week") || text.contains("7d") || text.contains("seven_day") { return 10_080 }
        if text.contains("daily") || text.contains("24h") { return 1_440 }
        if text.contains("session") || text.contains("5h") || text.contains("five_hour") { return 300 }
        return 0
    }

    public static func seriesID(_ window: UsageWindow) -> String {
        "\(window.id.utf8.count):\(window.id):\(duration(window))"
    }

    public static func load(accountID: UUID, cache: CodexUsageStatisticsCache?) async -> [AccountLimitSample] {
        (try? await cache?.limitHistory(accountID: accountID)) ?? []
    }
}

extension CodexRateLimitsSnapshot {
    var historyWindows: [UsageWindow] {
        var seen = Set<String>()
        var rows = [UsageWindow]()
        func append(_ bucket: CodexRateLimitBucketSnapshot, key: String) {
            guard seen.insert(bucket.id ?? key).inserted else { return }
            rows += bucket.windowRows(idPrefix: key + "/").map(\.usage)
        }
        if let bucket = defaultBucket { append(bucket, key: bucket.id ?? "default") }
        for key in buckets.keys.sorted() {
            if let bucket = buckets[key] { append(bucket, key: key) }
        }
        return rows
    }
}

extension CodexUsageStatisticsCache {
    static let limitHistoryBudget = 192 * 1024 * 1024
    static let limitHistoryAge: TimeInterval = 366 * 86400

    // Copy retained readings once, before another refresh can prune the oldest full snapshot.
    static func installLimitHistory(_ db: OpaquePointer) throws {
        try transaction(db) {
            guard try scalarInt(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='limit_history'") == 0 else { return }
            try execute(db, """
                CREATE TABLE IF NOT EXISTS limit_history(
                  account_id TEXT NOT NULL, stamp REAL NOT NULL, windows TEXT NOT NULL,
                  PRIMARY KEY(account_id,stamp)
                ) WITHOUT ROWID
                """)
            // Track payload bytes incrementally, including purges. Only walk old rows at the cap.
            try execute(db, """
                CREATE INDEX limit_age ON limit_history(stamp);
                CREATE TABLE IF NOT EXISTS limit_storage(bytes INTEGER NOT NULL);
                DELETE FROM limit_storage;
                INSERT INTO limit_storage VALUES(0);
                CREATE TRIGGER limit_insert AFTER INSERT ON limit_history BEGIN
                    UPDATE limit_storage SET bytes=bytes+length(CAST(new.windows AS BLOB))+64;
                END;
                CREATE TRIGGER limit_delete AFTER DELETE ON limit_history BEGIN
                    UPDATE limit_storage SET bytes=bytes-length(CAST(old.windows AS BLOB))-64;
                END;
                """)
            let rows = try prepare(db, "SELECT account_id,snapshot FROM usage_samples ORDER BY id")
            defer { sqlite3_finalize(rows) }
            let decoder = JSONDecoder()
            while sqlite3_step(rows) == SQLITE_ROW {
                guard let id = text(rows, column: 0),
                      let snapshot = try? decodeSnapshot(rows, column: 1, decoder: decoder) else { continue }
                try saveLimits(db, id: id, at: snapshot.fetchedAt, windows: snapshot.rateLimits?.historyWindows ?? [])
            }
            guard sqlite3_errcode(db) == SQLITE_DONE || sqlite3_errcode(db) == SQLITE_OK else {
                throw databaseError(db, "Could not import limit history")
            }
        }
    }

    static func saveLimits(_ db: OpaquePointer, id: String, at date: Date, windows: [UsageWindow]) throws {
        let valid = windows.compactMap { value -> UsageWindow? in
            guard value.usedPercent?.isFinite == true else { return nil }
            var window = value
            window.detail = nil
            return window
        }
        guard !valid.isEmpty, date.timeIntervalSince1970.isFinite else { return }
        let insert = try prepare(db, "INSERT OR IGNORE INTO limit_history VALUES(?1,?2,?3)")
        defer { sqlite3_finalize(insert) }
        bind(id, to: insert, at: 1)
        sqlite3_bind_double(insert, 2, date.timeIntervalSince1970)
        bind(String(decoding: try JSONEncoder().encode(valid), as: UTF8.self), to: insert, at: 3)
        guard sqlite3_step(insert) == SQLITE_DONE else { throw databaseError(db, "Could not save limits") }
        guard sqlite3_changes(db) > 0 else { return }
        let trim = try prepare(db, "DELETE FROM limit_history WHERE stamp < (SELECT max(stamp) FROM limit_history) - ?1")
        defer { sqlite3_finalize(trim) }
        sqlite3_bind_double(trim, 1, limitHistoryAge)
        guard sqlite3_step(trim) == SQLITE_DONE else { throw databaseError(db, "Could not trim limits") }
        try trimLimitBytes(db)
    }

    static func trimLimitBytes(_ db: OpaquePointer, budget: Int = limitHistoryBudget) throws {
        while try scalarInt(db, "SELECT bytes FROM limit_storage") > budget {
            try execute(db, """
                DELETE FROM limit_history WHERE (account_id,stamp) IN
                    (SELECT account_id,stamp FROM limit_history ORDER BY stamp LIMIT 256)
                """)
            guard sqlite3_changes(db) > 0 else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        }
    }

    public func recordLimits(accountID: UUID, at date: Date, windows: [UsageWindow]) throws {
        try Self.withDatabase(at: databaseURL) { db in
            try Self.transaction(db) {
                try Self.saveLimits(db, id: accountID.uuidString.lowercased(), at: date, windows: windows)
            }
        }
    }

    public func limitHistory(accountID: UUID) throws -> [AccountLimitSample] {
        try Self.withDatabase(at: databaseURL) { db in
            let rows = try Self.prepare(db, """
                SELECT stamp,windows FROM limit_history WHERE account_id=?1 ORDER BY stamp DESC LIMIT 32768
                """)
            defer { sqlite3_finalize(rows) }
            Self.bind(accountID.uuidString.lowercased(), to: rows, at: 1)
            let decoder = JSONDecoder()
            var samples = [AccountLimitSample]()
            while sqlite3_step(rows) == SQLITE_ROW {
                try Task.checkCancellation()
                let date = Date(timeIntervalSince1970: sqlite3_column_double(rows, 0))
                guard let json = Self.text(rows, column: 1) else { continue }
                for window in try decoder.decode([UsageWindow].self, from: Data(json.utf8)) {
                    samples.append(.init(date: date, window: window))
                }
            }
            guard sqlite3_errcode(db) == SQLITE_DONE || sqlite3_errcode(db) == SQLITE_OK else {
                throw Self.databaseError(db, "Could not read limits")
            }
            return samples.reversed()
        }
    }
}
