import CSQLite
import Foundation

/// Daily detail. Some providers report totals independently from local session detail.
/// Sum tokensForTotal and costForTotalUSD, never the unfiltered detail columns.
public struct UsageRecord: Encodable, Sendable {
    public let day: String
    public let provider: String
    public let accountID: String?
    public let shared: Bool
    public let model: String?
    public let project: String?
    public let session: String?
    public let startedAt: TimeInterval?
    public let lane: String
    public let coverage: String?
    public let timeBasis: String
    public let counts: TokenUsageCounts?
    public let tokensForTotal: Int64
    public let costForTotalUSD: Double?
    public let tokens: Int64
    public let costUSD: Double?
    public let accountGroup: Bool
    public let modelGroup: Bool
    public let projectGroup: Bool

    init(_ row: StoredTokenUsage) {
        let p = row.point
        day = p.day
        provider = p.service
        accountID = p.accountID
        shared = row.shared
        model = p.model
        project = p.project
        session = row.session
        startedAt = row.start?.timeIntervalSince1970
        lane = row.lane
        coverage = p.coverage
        timeBasis = p.service == "droid" && row.lane == "native" ? "sessionLastActiveDay" : "day"
        counts = p.counts
        tokensForTotal = p.dayTotal == true ? p.tokens : 0
        costForTotalUSD = p.includeCost == true ? p.costUSD : nil
        tokens = p.tokens
        costUSD = p.costUSD
        accountGroup = p.accountGroup != false
        modelGroup = p.modelGroup != false
        projectGroup = p.projectGroup != false
    }
}

extension CodexUsageStatisticsCache {
    public func usageRecords(from start: String, through end: String, provider: String?) throws -> [UsageRecord] {
        guard activityDatabaseURL != nil, Self.validDay(start), Self.validDay(end), start <= end else {
            throw CocoaError(.fileReadUnknown)
        }
        let rows = try historyRows(from: start, through: end, provider: provider)
        var rates = ModelRateTable([:])
        let selected = UsageHistory.selectHistory(UsageHistory.price(rows, table: &rates))
        return selected.map(UsageRecord.init).sorted {
            ($0.day, $0.provider, $0.accountID ?? "", $0.session ?? "", $0.model ?? "", $0.project ?? "") <
            ($1.day, $1.provider, $1.accountID ?? "", $1.session ?? "", $1.model ?? "", $1.project ?? "")
        }
    }

    /// Only the CLI writes this receipt, after a successful scan of all configured sources.
    public func usageScanCompletedAt() throws -> Date? {
        guard let activityDatabaseURL else { throw CocoaError(.fileReadUnknown) }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(db, "SELECT key FROM activity_metadata WHERE key GLOB 'stats-v1:*'")
            defer { sqlite3_finalize(q) }
            var date: Date?
            try Self.readRows(db, q) {
                if let key = Self.text(q, column: 0), let stamp = Double(key.dropFirst("stats-v1:".count)) {
                    date = Date(timeIntervalSince1970: stamp)
                }
            }
            return date
        }
    }

    public func markUsageScanCompleted(at date: Date) throws {
        guard let activityDatabaseURL else { throw CocoaError(.fileWriteUnknown) }
        try Self.withDatabase(at: activityDatabaseURL) { db in
            try Self.transaction(db) {
                try Self.execute(db, "DELETE FROM activity_metadata WHERE key GLOB 'stats-v1:*'")
                let q = try Self.prepare(db, "INSERT INTO activity_metadata(key) VALUES(?)")
                defer { sqlite3_finalize(q) }
                Self.bind("stats-v1:\(date.timeIntervalSince1970)", to: q, at: 1)
                guard sqlite3_step(q) == SQLITE_DONE else { throw Self.databaseError(db, "Could not record scan") }
            }
        }
    }
}
