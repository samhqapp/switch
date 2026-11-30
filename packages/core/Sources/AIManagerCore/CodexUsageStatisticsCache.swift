import CSQLite
import Foundation

import Darwin

public struct CodexUsageStatisticsCachePolicy: Sendable, Equatable {
    public let retention: TimeInterval
    public let staleAfter: TimeInterval
    public let maximumSamplesPerAccount: Int
    public let maximumTotalSamples: Int
    public let maximumAccounts: Int
    public let maximumSnapshotBytes: Int

    public init(
        retention: TimeInterval = 30 * 24 * 60 * 60,
        staleAfter: TimeInterval = 15 * 60,
        maximumSamplesPerAccount: Int = 96,
        maximumTotalSamples: Int = 2_048,
        maximumAccounts: Int = 512,
        maximumSnapshotBytes: Int = 256 * 1_024
    ) {
        self.retention = retention
        self.staleAfter = staleAfter
        self.maximumSamplesPerAccount = maximumSamplesPerAccount
        self.maximumTotalSamples = maximumTotalSamples
        self.maximumAccounts = maximumAccounts
        self.maximumSnapshotBytes = maximumSnapshotBytes
    }
}

public enum CodexUsageStatisticsFailure: String, Codable, Sendable, CaseIterable {
    case unavailable
    case authenticationRequired
    case timedOut
    case invalidResponse
    case backendRejectedRequest
    case storageUnavailable

    public var message: String {
        switch self {
        case .unavailable: return "Usage refresh is unavailable."
        case .authenticationRequired: return "Sign in again to refresh usage."
        case .timedOut: return "Usage refresh timed out."
        case .invalidResponse: return "The usage service returned an invalid response."
        case .backendRejectedRequest: return "The usage service rejected the request."
        case .storageUnavailable: return "Usage could not be saved."
        }
    }
}

public struct CachedCodexAccountUsage: Sendable, Equatable {
    public let accountID: UUID
    public let snapshot: CodexAccountUsageSnapshot?
    public let fetchedAt: Date?
    public let lastAttemptAt: Date?
    public let failure: CodexUsageStatisticsFailure?
    public let failureMessage: String?
    public let failureAt: Date?
    public let isStale: Bool
}

public struct CleanupUsageSample: Identifiable, Sendable, Equatable {
    public let id: Int64
    public let accountID: UUID
    public let fetchedAt: Date
    public let bytes: Int64
    let digest: String
}

public enum CodexUsageStatisticsCacheError: Error, LocalizedError, Sendable, Equatable {
    case invalidPolicy
    case invalidLocation(String)
    case database(String)
    case corruptDatabase(String)
    case unsupportedSchema(Int32)
    case snapshotTooLarge(Int)
    case invalidSnapshot

    public var errorDescription: String? {
        switch self {
        case .invalidPolicy: return "The usage-cache limits are invalid."
        case .invalidLocation(let detail): return detail
        case .database(let detail): return detail
        case .corruptDatabase(let detail): return detail
        case .unsupportedSchema(let version):
            return "The usage cache has unsupported schema version \(version)."
        case .snapshotTooLarge(let bytes):
            return "The usage snapshot is too large to cache (\(bytes) bytes)."
        case .invalidSnapshot: return "The cached usage snapshot is invalid."
        }
    }
}

public struct CodexProjectDailyActivity: Sendable, Equatable {
    public let project: String
    public let day: String
    public let tokens: Int64
    public let isComplete: Bool
}

public struct CodexSharedDailyActivity: Sendable, Equatable {
    public let day: String
    public let tokens: Int64
    public let isComplete: Bool

    public init(day: String, tokens: Int64, isComplete: Bool) {
        self.day = day
        self.tokens = tokens
        self.isComplete = isComplete
    }
}

/// Tokens one thread spent with one model on one UTC day. Input includes cached input;
/// output includes reasoning, as in Codex token counters.
struct CodexModelUsage: Codable, Sendable, Equatable {
    var tokens: Int64 = 0
    var input: Int64 = 0
    var cached: Int64 = 0
    var output: Int64 = 0
    /// Uncached input, cached input and output scaled by each request's tier and long-context
    /// factors (`CodexRequestPricing.multipliers`). Nil in states saved before tiers were kept,
    /// which bill as standard.
    var billedInput: Double? = nil
    var billedCached: Double? = nil
    var billedOutput: Double? = nil
    var cacheWrite: Int64? = nil
    var reported: TokenUsageCounts? = nil

    var billed: (input: Double, cached: Double, output: Double) {
        (billedInput ?? Double(max(input - cached, 0)), billedCached ?? Double(cached), billedOutput ?? Double(output))
    }

    mutating func add(_ step: CodexModelUsage, factors: (input: Double, cached: Double, output: Double)) {
        let old = billed
        if let next = step.reported {
            reported = reported?.combined(with: next) ?? next
        }
        cacheWrite = reported?.cacheWrite
        tokens += step.tokens
        input += step.input
        cached += step.cached
        output += step.output
        billedInput = old.input + Double(max(step.input - step.cached, 0)) * factors.input
        billedCached = old.cached + Double(step.cached) * factors.cached
        billedOutput = old.output + Double(step.output) * factors.output
    }
}

struct CodexTranscriptActivity: Sendable {
    let threadID: String?
    let project: String?
    let firstEvent: String
    let eventCount: Int
    let totalTokens: Int64
    let days: [String: Int64]
    let complete: Bool
    /// Keyed by `day + "\u{1F}" + model`.
    var models: [String: CodexModelUsage] = [:]
    /// Recent tokens per 15-minute slot, keyed by `quarter + "\u{1F}" + model` (epoch seconds / 900).
    var quarters: [String: CodexModelUsage] = [:]
    var accountID: String? = nil
}

/// Transcript tokens with one model in one 15-minute slot, for the Today view. Quarter hours, not
/// hours, so every slot falls inside one local hour in any time zone (India +5:30, Nepal +5:45).
public struct CodexLedgerThreadQuarter: Sendable, Equatable {
    /// Seconds since 1970 divided by 900.
    public let quarter: Int64
    public let project: String
    public let model: String?
    public let tokens: Int64
    public let input: Int64
    public let cached: Int64
    public let output: Int64
    /// Uncached input, cached input and output scaled by tier and long context, ready for list
    /// rates. Rows saved before tiers were kept carry their plain tokens (standard).
    public var billedInput: Double = 0
    public var billedCached: Double = 0
    public var billedOutput: Double = 0
}

/// One local-transcript day of a thread: shared-home data, never attached to an account.
public struct CodexLedgerThreadDay: Sendable, Equatable {
    public let day: String
    public let project: String
    /// Nil when the day has tokens the ledger holds no model for (rows from before models were kept).
    public let model: String?
    public let tokens: Int64
    public let input: Int64
    public let cached: Int64
    public let output: Int64
    public var billedInput: Double = 0
    public var billedCached: Double = 0
    public var billedOutput: Double = 0
}

/// A thread's tokens with one model on one day. `threadID` carries the ledger's `codex:` prefix and
/// `firstEvent` is `<ISO timestamp>:<token total>` of the thread's first counted event.
public struct CodexLedgerSessionRow: Sendable, Equatable {
    public let threadID: String
    public let project: String
    public let firstEvent: String
    public let model: String?
    public let tokens: Int64
    public let input: Int64
    public let cached: Int64
    public let output: Int64
    public var billedInput: Double = 0
    public var billedCached: Double = 0
    public var billedOutput: Double = 0
}

public struct CodexLedgerAccountDay: Sendable, Equatable {
    public let accountID: String
    public let day: String
    public let tokens: Int64
}

public actor CodexUsageStatisticsCache {
    public static let schemaVersion: Int32 = 1
    /// Activity tables migrate in place and remain separate from expiring quota samples.
    /// Version four replaces the old per-provider facts with the common token ledger.
    static let activitySchemaVersion: Int32 = 4

    private let databaseURL: URL
    let activityDatabaseURL: URL?
    private let policy: CodexUsageStatisticsCachePolicy
    private let now: @Sendable () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        databaseURL: URL,
        policy: CodexUsageStatisticsCachePolicy = .init(),
        activityDatabaseURL: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        guard activityDatabaseURL?.standardizedFileURL != databaseURL.standardizedFileURL else {
            throw CodexUsageStatisticsCacheError.invalidLocation(
                "Daily activity must use a separate database from the rebuildable usage cache.")
        }
        guard policy.retention >= 0,
              policy.retention.isFinite,
              policy.staleAfter >= 0,
              policy.staleAfter.isFinite,
              policy.maximumSamplesPerAccount > 0,
              policy.maximumSamplesPerAccount <= Int(Int32.max),
              policy.maximumTotalSamples > 0,
              policy.maximumTotalSamples <= Int(Int32.max),
              policy.maximumAccounts > 0,
              policy.maximumAccounts <= Int(Int32.max),
              policy.maximumSnapshotBytes > 0,
              policy.maximumSnapshotBytes <= Int(Int32.max) else {
            throw CodexUsageStatisticsCacheError.invalidPolicy
        }
        self.databaseURL = databaseURL
        self.activityDatabaseURL = activityDatabaseURL
        self.policy = policy
        self.now = now
        encoder = JSONEncoder()
        decoder = JSONDecoder()
        try Self.prepareLocation(databaseURL)
        try Self.withDatabase(at: databaseURL) { database in
            try Self.configure(database)
            try Self.checkIntegrity(database)
            try Self.migrate(database)
        }
        try Self.secureDatabaseFiles(databaseURL)
        if let activityDatabaseURL {
            try Self.prepareLocation(activityDatabaseURL)
            try Self.withDatabase(at: activityDatabaseURL) { database in
                try Self.configure(database)
                try Self.checkIntegrity(database)
                let version = try Self.scalarInt(database, "PRAGMA user_version")
                guard version <= Self.activitySchemaVersion else {
                    throw CodexUsageStatisticsCacheError.unsupportedSchema(version)
                }
                try Self.transaction(database) {
                    guard try Self.scalarInt(database, "PRAGMA user_version") < Self.activitySchemaVersion else { return }
                    try Self.execute(database, """
                        CREATE TABLE IF NOT EXISTS account_days(
                            account_id TEXT NOT NULL, day TEXT NOT NULL,
                            tokens INTEGER NOT NULL CHECK(tokens >= 0), fetched_at REAL NOT NULL,
                            PRIMARY KEY(account_id, day)
                        ) WITHOUT ROWID;
                        CREATE TABLE IF NOT EXISTS activity_threads(
                            thread_id TEXT PRIMARY KEY NOT NULL, project TEXT NOT NULL,
                            first_event TEXT NOT NULL, event_count INTEGER NOT NULL,
                            total_tokens INTEGER NOT NULL, complete INTEGER NOT NULL
                        ) WITHOUT ROWID;
                        CREATE TABLE IF NOT EXISTS project_days(
                            thread_id TEXT NOT NULL, day TEXT NOT NULL,
                            tokens INTEGER NOT NULL CHECK(tokens >= 0),
                            PRIMARY KEY(thread_id, day),
                            FOREIGN KEY(thread_id) REFERENCES activity_threads(thread_id)
                        ) WITHOUT ROWID;
                        CREATE INDEX IF NOT EXISTS project_days_date ON project_days(day);
                        CREATE TABLE IF NOT EXISTS activity_metadata(
                            key TEXT PRIMARY KEY NOT NULL
                        ) WITHOUT ROWID;
                        CREATE TABLE IF NOT EXISTS model_days(
                            thread_id TEXT NOT NULL, day TEXT NOT NULL, model TEXT NOT NULL,
                            tokens INTEGER NOT NULL CHECK(tokens >= 0),
                            input INTEGER NOT NULL, cached INTEGER NOT NULL, output INTEGER NOT NULL,
                            PRIMARY KEY(thread_id, day, model),
                            FOREIGN KEY(thread_id) REFERENCES activity_threads(thread_id)
                        ) WITHOUT ROWID;
                        CREATE INDEX IF NOT EXISTS model_days_date ON model_days(day);
                        CREATE TABLE IF NOT EXISTS historical_accounts(
                            account_id TEXT PRIMARY KEY NOT NULL, provider TEXT NOT NULL
                        ) WITHOUT ROWID;
                        CREATE TABLE IF NOT EXISTS historical_usage(
                            point_key TEXT PRIMARY KEY NOT NULL, day TEXT NOT NULL,
                            payload BLOB NOT NULL, observed_at REAL NOT NULL
                        ) WITHOUT ROWID;
                        CREATE INDEX IF NOT EXISTS historical_usage_day ON historical_usage(day);
                        CREATE TABLE IF NOT EXISTS thread_quarters(
                            thread_id TEXT NOT NULL, quarter INTEGER NOT NULL, model TEXT NOT NULL,
                            tokens INTEGER NOT NULL CHECK(tokens >= 0),
                            input INTEGER NOT NULL, cached INTEGER NOT NULL, output INTEGER NOT NULL,
                            PRIMARY KEY(thread_id, quarter, model)
                        ) WITHOUT ROWID;
                        CREATE INDEX IF NOT EXISTS thread_quarters_time ON thread_quarters(quarter);
                        CREATE TABLE IF NOT EXISTS model_days_billed(
                            thread_id TEXT NOT NULL, slot TEXT NOT NULL, model TEXT NOT NULL, tokens INTEGER NOT NULL,
                            billed_input REAL NOT NULL, billed_cached REAL NOT NULL, billed_output REAL NOT NULL,
                            PRIMARY KEY(thread_id, slot, model)
                        ) WITHOUT ROWID;
                        CREATE TABLE IF NOT EXISTS thread_quarters_billed(
                            thread_id TEXT NOT NULL, slot INTEGER NOT NULL, model TEXT NOT NULL, tokens INTEGER NOT NULL,
                            billed_input REAL NOT NULL, billed_cached REAL NOT NULL, billed_output REAL NOT NULL,
                            PRIMARY KEY(thread_id, slot, model)
                        ) WITHOUT ROWID;
                        PRAGMA user_version = \(Self.activitySchemaVersion);
                        """)
                    try Self.installTokenLedger(database, decoder: JSONDecoder())
                    try Self.execute(database, """
                        DROP TABLE historical_usage;
                        DROP TABLE model_days_billed;
                        DROP TABLE thread_quarters_billed;
                        DROP TABLE thread_quarters;
                        DROP TABLE model_days;
                        DROP TABLE project_days;
                        DROP TABLE account_days;
                        """)
                }
            }
            // Seed the ledger once from already retained quota samples. No source transcript
            // or authentication content is copied into the durable activity database.
            if try Self.withDatabase(at: activityDatabaseURL, {
                try Self.scalarInt($0,
                    "SELECT COUNT(*) FROM activity_metadata WHERE key = 'usage_cache_seeded'") == 0
            }) {
                try Self.withDatabase(at: databaseURL) { database in
                    let statement = try Self.prepare(database,
                        "SELECT account_id, snapshot FROM usage_samples ORDER BY fetched_at")
                    defer { sqlite3_finalize(statement) }
                    while sqlite3_step(statement) == SQLITE_ROW {
                        guard let id = Self.text(statement, column: 0) else { continue }
                        let snapshot = try Self.decodeSnapshot(statement, column: 1, decoder: decoder)
                        try Self.mergeDailyUsage(snapshot, accountID: id, at: activityDatabaseURL)
                    }
                    guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                        throw Self.databaseError(database, "Could not seed daily activity")
                    }
                }
                try Self.withDatabase(at: activityDatabaseURL) {
                    try Self.execute($0,
                        "INSERT OR IGNORE INTO activity_metadata VALUES('usage_cache_seeded')")
                }
            }
            try Self.secureDatabaseFiles(activityDatabaseURL)
        }
    }

    public func retainUsageAccounts(_ accounts: [HistoricalUsageAccount]) throws {
        guard let activityDatabaseURL else { return }
        guard accounts.allSatisfy({ UsageHistory.validService($0.providerID.rawValue) }) else {
            throw CodexUsageStatisticsCacheError.invalidSnapshot
        }
        try Self.withDatabase(at: activityDatabaseURL) { database in
            try Self.transaction(database) {
                for account in accounts {
                    let statement = try Self.prepare(database, "INSERT INTO historical_accounts VALUES(?1, ?2) ON CONFLICT(account_id) DO NOTHING")
                    defer { sqlite3_finalize(statement) }
                    Self.bind(account.id.uuidString.lowercased(), to: statement, at: 1)
                    Self.bind(account.providerID.rawValue, to: statement, at: 2)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(database, "Could not retain usage account") }
                    let existing = try Self.prepare(database, "SELECT provider FROM historical_accounts WHERE account_id = ?1")
                    defer { sqlite3_finalize(existing) }
                    Self.bind(account.id.uuidString.lowercased(), to: existing, at: 1)
                    guard sqlite3_step(existing) == SQLITE_ROW, Self.text(existing, column: 0) == account.providerID.rawValue else {
                        throw CodexUsageStatisticsCacheError.invalidSnapshot
                    }
                }
            }
        }
    }

    public func usageHistoryAccounts() throws -> [HistoricalUsageAccount] {
        guard let activityDatabaseURL else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { database in
            let statement = try Self.prepare(database, "SELECT account_id, provider FROM historical_accounts ORDER BY account_id")
            defer { sqlite3_finalize(statement) }
            var accounts: [HistoricalUsageAccount] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let raw = Self.text(statement, column: 0), let id = UUID(uuidString: raw),
                      let provider = Self.text(statement, column: 1), UsageHistory.validService(provider) else {
                    throw CodexUsageStatisticsCacheError.invalidSnapshot
                }
                accounts.append(.init(id: id, providerID: .init(rawValue: provider)))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read usage accounts")
            }
            return accounts
        }
    }

    func retainHistoryPoints(_ points: [RetainedHistoryPoint]) throws {
        guard let activityDatabaseURL, !points.isEmpty else { return }
        try Self.withDatabase(at: activityDatabaseURL) { database in
            try Self.transaction(database) {
                for point in points { try Self.saveRetained(database, item: point) }
            }
        }
    }

    public func latest(for accountID: UUID) throws -> CachedCodexAccountUsage? {
        try Self.withDatabase(at: databaseURL) { database in
            try Self.readLatest(database, accountID: accountID, decoder: decoder,
                                staleAfter: policy.staleAfter, now: now())
        }
    }

    /// Reads only the requested account rows. The request is capped before any
    /// SQLite statement is built, so callers cannot turn this into an unbounded
    /// placeholder list or make the cache scan every retained account.
    public func latest(for accountIDs: [UUID]) throws -> [CachedCodexAccountUsage] {
        let maximumRequestedAccounts = min(policy.maximumAccounts, Self.maximumRequestedAccounts)
        var seen = Set<String>()
        var requestedIDs: [String] = []
        requestedIDs.reserveCapacity(min(accountIDs.count, maximumRequestedAccounts))
        for accountID in accountIDs where requestedIDs.count < maximumRequestedAccounts {
            let rawID = accountID.uuidString.lowercased()
            if seen.insert(rawID).inserted { requestedIDs.append(rawID) }
        }
        guard !requestedIDs.isEmpty else { return [] }

        return try Self.withDatabase(at: databaseURL) { database in
            try Self.readLatest(database, accountIDs: requestedIDs, decoder: decoder,
                                staleAfter: policy.staleAfter, now: now())
        }
    }

    public func allLatest() throws -> [CachedCodexAccountUsage] {
        try Self.withDatabase(at: databaseURL) { database in
            let ids = try Self.accountIDs(database)
            return try ids.compactMap {
                try Self.readLatest(database, accountID: $0, decoder: decoder,
                                    staleAfter: policy.staleAfter, now: now())
            }
        }
    }

    public func history(for accountID: UUID, limit: Int? = nil) throws -> [CodexAccountUsageSnapshot] {
        let requestedLimit = min(max(limit ?? policy.maximumSamplesPerAccount, 0), policy.maximumSamplesPerAccount)
        guard requestedLimit > 0 else { return [] }
        return try Self.withDatabase(at: databaseURL) { database in
            let sql = "SELECT snapshot FROM usage_samples WHERE account_id = ?1 ORDER BY fetched_at DESC, id DESC LIMIT ?2"
            let statement = try Self.prepare(database, sql)
            defer { sqlite3_finalize(statement) }
            Self.bind(accountID.uuidString.lowercased(), to: statement, at: 1)
            sqlite3_bind_int(statement, 2, Int32(requestedLimit))
            var snapshots: [CodexAccountUsageSnapshot] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                snapshots.append(try Self.decodeSnapshot(statement, column: 0, decoder: decoder))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read usage history")
            }
            return snapshots
        }
    }

    public func upsertSuccess(accountID: UUID, snapshot: CodexAccountUsageSnapshot) throws {
        guard snapshot.fetchedAt.timeIntervalSince1970.isFinite else {
            throw CodexUsageStatisticsCacheError.invalidSnapshot
        }
        let payload = try encoder.encode(snapshot)
        guard payload.count <= policy.maximumSnapshotBytes else {
            throw CodexUsageStatisticsCacheError.snapshotTooLarge(payload.count)
        }
        let recordedAt = now()
        guard recordedAt.timeIntervalSince1970.isFinite else {
            throw CodexUsageStatisticsCacheError.invalidSnapshot
        }
        if let activityDatabaseURL {
            try Self.mergeDailyUsage(snapshot, accountID: accountID.uuidString.lowercased(),
                                    at: activityDatabaseURL)
        }
        try Self.withDatabase(at: databaseURL) { database in
            try Self.transaction(database) {
                let status = try Self.prepare(database, """
                    INSERT INTO usage_accounts(account_id, last_attempt_at, failure_code, failure_at)
                    VALUES(?1, ?2, NULL, NULL)
                    ON CONFLICT(account_id) DO UPDATE SET
                        last_attempt_at = excluded.last_attempt_at,
                        failure_code = NULL,
                        failure_at = NULL
                    """)
                defer { sqlite3_finalize(status) }
                Self.bind(accountID.uuidString.lowercased(), to: status, at: 1)
                sqlite3_bind_double(status, 2, recordedAt.timeIntervalSince1970)
                guard sqlite3_step(status) == SQLITE_DONE else {
                    throw Self.databaseError(database, "Could not update usage status")
                }

                try Self.dropRepeatedCharts(database, accountID: accountID, next: snapshot,
                                            decoder: decoder, encoder: encoder)
                let insert = try Self.prepare(database, "INSERT INTO usage_samples(account_id, fetched_at, recorded_at, snapshot) VALUES(?1, ?2, ?3, ?4)")
                defer { sqlite3_finalize(insert) }
                Self.bind(accountID.uuidString.lowercased(), to: insert, at: 1)
                sqlite3_bind_double(insert, 2, snapshot.fetchedAt.timeIntervalSince1970)
                sqlite3_bind_double(insert, 3, recordedAt.timeIntervalSince1970)
                _ = payload.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(insert, 4, bytes.baseAddress, Int32(bytes.count), Self.transient)
                }
                guard sqlite3_step(insert) == SQLITE_DONE else {
                    throw Self.databaseError(database, "Could not save usage snapshot")
                }
                try Self.prune(database, accountID: accountID, policy: policy, now: recordedAt)
            }
        }
        try Self.secureDatabaseFiles(databaseURL)
    }

    public func recordFailure(accountID: UUID, failure: CodexUsageStatisticsFailure) throws {
        let failedAt = now()
        guard failedAt.timeIntervalSince1970.isFinite else {
            throw CodexUsageStatisticsCacheError.invalidSnapshot
        }
        try Self.withDatabase(at: databaseURL) { database in
            try Self.transaction(database) {
                let statement = try Self.prepare(database, """
                    INSERT INTO usage_accounts(account_id, last_attempt_at, failure_code, failure_at)
                    VALUES(?1, ?2, ?3, ?2)
                    ON CONFLICT(account_id) DO UPDATE SET
                        last_attempt_at = excluded.last_attempt_at,
                        failure_code = excluded.failure_code,
                        failure_at = excluded.failure_at
                    """)
                defer { sqlite3_finalize(statement) }
                Self.bind(accountID.uuidString.lowercased(), to: statement, at: 1)
                sqlite3_bind_double(statement, 2, failedAt.timeIntervalSince1970)
                Self.bind(failure.rawValue, to: statement, at: 3)
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw Self.databaseError(database, "Could not record usage failure")
                }
                try Self.pruneAccounts(database, maximumAccounts: policy.maximumAccounts)
            }
        }
        try Self.secureDatabaseFiles(databaseURL)
    }

    public func purge(accountID: UUID) throws {
        try Self.withDatabase(at: databaseURL) { database in
            try Self.transaction(database) {
                for table in ["usage_samples", "usage_accounts"] {
                    let statement = try Self.prepare(database, "DELETE FROM \(table) WHERE account_id = ?1")
                    defer { sqlite3_finalize(statement) }
                    Self.bind(accountID.uuidString.lowercased(), to: statement, at: 1)
                    guard sqlite3_step(statement) == SQLITE_DONE else {
                        throw Self.databaseError(database, "Could not purge cached usage")
                    }
                }
            }
        }
    }

    public func purgeAll() throws {
        try Self.withDatabase(at: databaseURL) { database in
            try Self.transaction(database) {
                try Self.execute(database, "DELETE FROM usage_samples")
                try Self.execute(database, "DELETE FROM usage_accounts")
            }
        }
    }

    public func cleanupSamples() throws -> [CleanupUsageSample] {
        try Self.withDatabase(at: databaseURL) { database in
            let statement = try Self.prepare(database, "SELECT id, account_id, fetched_at, snapshot FROM usage_samples ORDER BY fetched_at DESC, id DESC")
            defer { sqlite3_finalize(statement) }
            var samples: [CleanupUsageSample] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let rawID = Self.text(statement, column: 1), let accountID = UUID(uuidString: rawID),
                      let blob = sqlite3_column_blob(statement, 3) else {
                    throw CodexUsageStatisticsCacheError.invalidSnapshot
                }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 3)))
                samples.append(.init(id: sqlite3_column_int64(statement, 0), accountID: accountID,
                    fetchedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                    bytes: Int64(data.count), digest: CoreSupport.digest(data)))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read Cleanup usage samples")
            }
            return samples
        }
    }

    public func removeCleanupSamples(_ samples: [CleanupUsageSample]) throws {
        guard Set(samples.map(\.id)).count == samples.count else { throw AIManagerError.sourceChanged }
        try Self.withDatabase(at: databaseURL) { database in
            try Self.transaction(database) {
                for sample in samples {
                    let read = try Self.prepare(database, "SELECT account_id, fetched_at, snapshot FROM usage_samples WHERE id = ?1")
                    defer { sqlite3_finalize(read) }
                    sqlite3_bind_int64(read, 1, sample.id)
                    guard sqlite3_step(read) == SQLITE_ROW,
                          Self.text(read, column: 0) == sample.accountID.uuidString.lowercased(),
                          sqlite3_column_double(read, 1) == sample.fetchedAt.timeIntervalSince1970,
                          let blob = sqlite3_column_blob(read, 2),
                          CoreSupport.digest(Data(bytes: blob, count: Int(sqlite3_column_bytes(read, 2)))) == sample.digest else {
                        throw AIManagerError.sourceChanged
                    }
                    let remove = try Self.prepare(database, "DELETE FROM usage_samples WHERE id = ?1")
                    defer { sqlite3_finalize(remove) }
                    sqlite3_bind_int64(remove, 1, sample.id)
                    guard sqlite3_step(remove) == SQLITE_DONE else { throw Self.databaseError(database, "Could not clear selected usage samples") }
                }
            }
        }
    }

    public func dailyUsage(for accountID: UUID) throws -> [CodexDailyUsageSnapshot] {
        guard let activityDatabaseURL else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { database in
            let statement = try Self.prepare(database,
                "SELECT day, SUM(total) FROM token_usage WHERE provider='codex' AND lane='api' AND quarter=-1 AND account=?1 GROUP BY day ORDER BY day")
            defer { sqlite3_finalize(statement) }
            Self.bind(accountID.uuidString.lowercased(), to: statement, at: 1)
            var rows: [CodexDailyUsageSnapshot] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append(.init(startDate: Self.text(statement, column: 0),
                                  tokens: sqlite3_column_int64(statement, 1)))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read daily activity")
            }
            return rows
        }
    }

    public func projectActivity(on day: String) throws -> [CodexProjectDailyActivity] {
        guard Self.validDay(day), let activityDatabaseURL else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { database in
            let statement = try Self.prepare(database, """
                SELECT t.project, SUM(d.total), MIN(t.complete)
                FROM token_usage d JOIN activity_threads t ON t.thread_id=d.session
                WHERE d.provider='codex' AND d.lane='native' AND d.quarter=-1 AND d.day=?1
                GROUP BY t.project ORDER BY SUM(d.total) DESC
                """)
            defer { sqlite3_finalize(statement) }
            Self.bind(day, to: statement, at: 1)
            var rows: [CodexProjectDailyActivity] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let project = Self.text(statement, column: 0) else { continue }
                rows.append(.init(project: project, day: day,
                                  tokens: sqlite3_column_int64(statement, 1),
                                  isComplete: sqlite3_column_int(statement, 2) != 0))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read project activity")
            }
            return rows
        }
    }

    public func sharedDailyActivity(
        from startDay: String, through endDay: String
    ) throws -> [CodexSharedDailyActivity] {
        guard Self.validDay(startDay), Self.validDay(endDay), startDay <= endDay,
              let activityDatabaseURL else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { database in
            let statement = try Self.prepare(database, """
                SELECT d.day, SUM(d.total), MIN(t.complete)
                FROM token_usage d JOIN activity_threads t ON t.thread_id=d.session
                WHERE d.provider='codex' AND d.lane='native' AND d.account='shared:codex' AND d.quarter=-1
                AND d.day BETWEEN ?1 AND ?2 GROUP BY d.day ORDER BY d.day
                """)
            defer { sqlite3_finalize(statement) }
            Self.bind(startDay, to: statement, at: 1)
            Self.bind(endDay, to: statement, at: 2)
            var rows: [CodexSharedDailyActivity] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let day = Self.text(statement, column: 0) else { continue }
                rows.append(.init(day: day, tokens: sqlite3_column_int64(statement, 1),
                                  isComplete: sqlite3_column_int(statement, 2) != 0))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read shared daily activity")
            }
            return rows
        }
    }

    /// Authoritative Codex account/day totals in `startDay...endDay`.
    public func accountDays(from startDay: String, through endDay: String) throws -> [CodexLedgerAccountDay] {
        guard Self.validDay(startDay), Self.validDay(endDay), startDay <= endDay,
              let activityDatabaseURL else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { database in
            let statement = try Self.prepare(database,
                "SELECT account,day,SUM(total) FROM token_usage WHERE provider='codex' AND lane='api' AND quarter=-1 AND day BETWEEN ?1 AND ?2 GROUP BY account,day")
            defer { sqlite3_finalize(statement) }
            Self.bind(startDay, to: statement, at: 1)
            Self.bind(endDay, to: statement, at: 2)
            var rows: [CodexLedgerAccountDay] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let account = Self.text(statement, column: 0), let day = Self.text(statement, column: 1)
                else { continue }
                rows.append(.init(accountID: account, day: day, tokens: sqlite3_column_int64(statement, 2)))
            }
            guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
                throw Self.databaseError(database, "Could not read account activity")
            }
            return rows
        }
    }

    /// Per-project drills, session details and Today slots all aggregate the same durable contributions.
    public func threadDays(from startDay: String, through endDay: String) throws -> [CodexLedgerThreadDay] {
        guard let activityDatabaseURL, Self.validDay(startDay), Self.validDay(endDay) else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(
                db,
                """
                SELECT day,project,model,SUM(total),SUM(input+COALESCE(cache_read,0)+COALESCE(cache_write,0)),
                       SUM(cache_read),SUM(output),SUM(billed_input),SUM(billed_cached),SUM(billed_output)
                FROM token_usage WHERE provider='codex' AND lane='native' AND quarter=-1 AND day BETWEEN ? AND ?
                GROUP BY day,project,model ORDER BY day,project,model
                """)
            defer { sqlite3_finalize(q) }
            Self.bind(startDay, to: q, at: 1)
            Self.bind(endDay, to: q, at: 2)
            var rows: [CodexLedgerThreadDay] = []
            try Self.readRows(db, q) {
                rows.append(
                    .init(
                        day: Self.text(q, column: 0)!, project: Self.text(q, column: 1)!,
                        model: Self.optionalText(q, 2), tokens: sqlite3_column_int64(q, 3),
                        input: sqlite3_column_int64(q, 4), cached: sqlite3_column_int64(q, 5),
                        output: sqlite3_column_int64(q, 6), billedInput: sqlite3_column_double(q, 7),
                        billedCached: sqlite3_column_double(q, 8), billedOutput: sqlite3_column_double(q, 9)))
            }
            return rows
        }
    }

    public func threadQuarters(from first: Int64, through last: Int64) throws -> [CodexLedgerThreadQuarter] {
        guard let activityDatabaseURL, first <= last else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(
                db,
                """
                SELECT quarter,project,model,SUM(total),SUM(input+COALESCE(cache_read,0)+COALESCE(cache_write,0)),
                       SUM(cache_read),SUM(output),SUM(billed_input),SUM(billed_cached),SUM(billed_output)
                FROM token_usage WHERE provider='codex' AND lane='native' AND quarter>=0 AND quarter BETWEEN ? AND ?
                GROUP BY quarter,project,model ORDER BY quarter,project,model
                """)
            defer { sqlite3_finalize(q) }
            sqlite3_bind_int64(q, 1, first)
            sqlite3_bind_int64(q, 2, last)
            var rows: [CodexLedgerThreadQuarter] = []
            try Self.readRows(db, q) {
                rows.append(
                    .init(
                        quarter: sqlite3_column_int64(q, 0), project: Self.text(q, column: 1)!,
                        model: Self.optionalText(q, 2), tokens: sqlite3_column_int64(q, 3),
                        input: sqlite3_column_int64(q, 4), cached: sqlite3_column_int64(q, 5),
                        output: sqlite3_column_int64(q, 6), billedInput: sqlite3_column_double(q, 7),
                        billedCached: sqlite3_column_double(q, 8), billedOutput: sqlite3_column_double(q, 9)))
            }
            return rows
        }
    }

    public func threadSessions(day: String) throws -> [CodexLedgerSessionRow] {
        guard let activityDatabaseURL, Self.validDay(day) else { return [] }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(
                db,
                """
                SELECT u.session,u.project,t.first_event,u.model,u.total,u.input+COALESCE(u.cache_read,0)+COALESCE(u.cache_write,0),
                       u.cache_read,u.output,u.billed_input,u.billed_cached,u.billed_output
                FROM token_usage u JOIN activity_threads t ON t.thread_id=u.session
                WHERE u.provider='codex' AND u.lane='native' AND u.quarter=-1 AND u.day=?
                """)
            defer { sqlite3_finalize(q) }
            Self.bind(day, to: q, at: 1)
            var rows: [CodexLedgerSessionRow] = []
            try Self.readRows(db, q) {
                rows.append(
                    .init(
                        threadID: Self.text(q, column: 0)!, project: Self.text(q, column: 1)!,
                        firstEvent: Self.text(q, column: 2)!, model: Self.optionalText(q, 3),
                        tokens: sqlite3_column_int64(q, 4), input: sqlite3_column_int64(q, 5),
                        cached: sqlite3_column_int64(q, 6), output: sqlite3_column_int64(q, 7),
                        billedInput: sqlite3_column_double(q, 8), billedCached: sqlite3_column_double(q, 9),
                        billedOutput: sqlite3_column_double(q, 10)))
            }
            return rows
        }
    }

    @discardableResult
    func recordTranscriptActivity(
        _ activity: CodexTranscriptActivity, fallbackID: String, source: String? = nil,
        cursor: TokenUsageCursor? = nil, replacing previous: TokenUsageCursor? = nil
    ) throws -> Bool {
        guard let activityDatabaseURL else { return false }
        let id = "codex:" + (activity.threadID ?? fallbackID)
        let project =
            activity.project.flatMap {
                isAbsolutePath($0) ? URL(fileURLWithPath: $0).standardizedFileURL.path : nil
            } ?? "Unknown project"
        guard id.utf8.count <= 4_096, project.utf8.count <= 4_096, activity.firstEvent.utf8.count <= 256,
            activity.eventCount >= 0, activity.totalTokens >= 0, activity.days.count <= 36_600,
            activity.days.allSatisfy({ Self.validDay($0.key) && $0.value >= 0 }),
            (source == nil) == (cursor == nil)
        else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            try Self.transaction(db) {
                if let source, let cursor {
                    guard try Self.readCursor(db, provider: "codex", source: source) == previous else { return false }
                    try Self.saveCursor(db, provider: "codex", source: source, cursor: cursor)
                }
                let existing = try Self.prepare(
                    db,
                    """
                    SELECT first_event,event_count,total_tokens,project,
                           (SELECT account FROM token_usage WHERE provider='codex' AND source=?1 AND lane='native' LIMIT 1)
                    FROM activity_threads WHERE thread_id=?1
                    """)
                defer { sqlite3_finalize(existing) }
                Self.bind(id, to: existing, at: 1)
                let result = sqlite3_step(existing)
                guard result == SQLITE_ROW || result == SQLITE_DONE else {
                    throw Self.databaseError(db, "Could not read retained transcript activity")
                }
                if result == SQLITE_DONE && activity.eventCount == 0 { return true }
                var account = try Self.accountKey(activity.accountID, provider: "codex")
                if result == SQLITE_ROW {
                    if let old = Self.text(existing, column: 4), account != old { account = "shared:codex" }
                    if !activity.complete || Self.text(existing, column: 0) != activity.firstEvent
                        || sqlite3_column_int64(existing, 1) > Int64(activity.eventCount)
                        || sqlite3_column_int64(existing, 2) > activity.totalTokens
                        || Self.text(existing, column: 3) != project
                    {
                        let mark = try Self.prepare(db, "UPDATE activity_threads SET complete=0 WHERE thread_id=?")
                        defer { sqlite3_finalize(mark) }
                        Self.bind(id, to: mark, at: 1)
                        guard sqlite3_step(mark) == SQLITE_DONE else {
                            throw Self.databaseError(db, "Could not mark incomplete transcript")
                        }
                        return true
                    }
                }
                let record = try Self.prepare(
                    db,
                    """
                    INSERT INTO activity_threads VALUES(?,?,?,?,?,?) ON CONFLICT(thread_id) DO UPDATE SET
                    event_count=excluded.event_count,total_tokens=excluded.total_tokens,complete=excluded.complete
                    """)
                defer { sqlite3_finalize(record) }
                Self.bind(id, to: record, at: 1)
                Self.bind(project, to: record, at: 2)
                Self.bind(activity.firstEvent, to: record, at: 3)
                sqlite3_bind_int64(record, 4, Int64(activity.eventCount))
                sqlite3_bind_int64(record, 5, activity.totalTokens)
                sqlite3_bind_int(record, 6, activity.complete ? 1 : 0)
                guard sqlite3_step(record) == SQLITE_DONE else {
                    throw Self.databaseError(db, "Could not save transcript metadata")
                }
                try Self.deleteSource(db, provider: "codex", source: id)
                let observedAt = cursor?.modified ?? now()
                let started = UsageHistory.firstEventDate(activity.firstEvent)
                var remaining = activity.days
                var modeledDays = Set<String>()
                func save(_ usage: CodexModelUsage, day: String, model: String?, quarter: Int64?, event: String? = nil)
                    throws
                {
                    let row = TokenUsageRow(
                        day: day, model: model, project: project, counts: usage.reported ?? .init(total: usage.tokens),
                        coverage: activity.complete ? "utc" : "incomplete", eventID: event, quarter: quarter,
                        sessionID: id, start: started)
                    try Self.writeRow(
                        db, provider: "codex", account: account, source: id, lane: "native", row: row,
                        observedAt: observedAt, billed: usage.billed)
                }
                for (key, usage) in activity.models {
                    let parts = key.components(separatedBy: "\u{1f}")
                    guard parts.count == 2, let total = remaining[parts[0]], usage.tokens >= 0, total >= usage.tokens else {
                        throw CodexUsageStatisticsCacheError.invalidSnapshot
                    }
                    remaining[parts[0]] = total - usage.tokens
                    modeledDays.insert(parts[0])
                    try save(usage, day: parts[0], model: parts[1] == "unknown" ? nil : parts[1], quarter: nil)
                }
                for (day, total) in remaining where total > 0 || !modeledDays.contains(day) {
                    try save(.init(tokens: total), day: day, model: nil, quarter: nil, event: "remainder")
                }
                for (key, usage) in activity.quarters {
                    let parts = key.components(separatedBy: "\u{1f}")
                    guard parts.count == 2, let quarter = Int64(parts[0]), quarter >= 0 else {
                        throw CodexUsageStatisticsCacheError.invalidSnapshot
                    }
                    try save(
                        usage, day: ClaudeCostScanner.utcDayName(Int(quarter / 96)),
                        model: parts[1] == "unknown" ? nil : parts[1], quarter: quarter)
                }
                return true
            }
        }
    }

    func transcriptActivityIsComplete(threadID: String?, fallbackID: String) throws -> Bool {
        guard let activityDatabaseURL else { return false }
        return try Self.withDatabase(at: activityDatabaseURL) { db in
            let q = try Self.prepare(db, "SELECT complete FROM activity_threads WHERE thread_id=?")
            defer { sqlite3_finalize(q) }
            Self.bind("codex:" + (threadID ?? fallbackID), to: q, at: 1)
            var complete = true
            try Self.readRows(db, q) { complete = sqlite3_column_int(q, 0) != 0 }
            return complete
        }
    }

    /// The hourly charts change at most once an hour but ride on every 3-minute sample. When the
    /// new sample repeats the newest stored charts, the older sample drops its copy, so each chart
    /// version is stored once and the newest sample always holds the current charts.
    private static func dropRepeatedCharts(
        _ database: OpaquePointer, accountID: UUID, next: CodexAccountUsageSnapshot,
        decoder: JSONDecoder, encoder: JSONEncoder
    ) throws {
        guard let charts = next.charts else { return }
        let read = try prepare(database, """
            SELECT id, snapshot FROM usage_samples WHERE account_id = ?1 ORDER BY fetched_at DESC, id DESC LIMIT 1
            """)
        defer { sqlite3_finalize(read) }
        bind(accountID.uuidString.lowercased(), to: read, at: 1)
        guard sqlite3_step(read) == SQLITE_ROW else { return }
        let id = sqlite3_column_int64(read, 0)
        let previous = try decodeSnapshot(read, column: 1, decoder: decoder)
        guard previous.charts == charts else { return }
        let payload = try encoder.encode(previous.replacing(extras: previous.extras, charts: nil))
        let update = try prepare(database, "UPDATE usage_samples SET snapshot = ?1 WHERE id = ?2")
        defer { sqlite3_finalize(update) }
        _ = payload.withUnsafeBytes { bytes in
            sqlite3_bind_blob(update, 1, bytes.baseAddress, Int32(bytes.count), transient)
        }
        sqlite3_bind_int64(update, 2, id)
        guard sqlite3_step(update) == SQLITE_DONE else {
            throw databaseError(database, "Could not trim repeated usage charts")
        }
    }

    private static func mergeDailyUsage(
        _ snapshot: CodexAccountUsageSnapshot, accountID: String, at url: URL
    ) throws {
        var days: [String: Int64] = [:]
        for row in snapshot.dailyUsage {
            guard let day = row.startDate, validDay(day), let tokens = row.tokens, tokens >= 0 else { continue }
            let (sum, overflow) = days[day, default: 0].addingReportingOverflow(tokens)
            guard !overflow else { throw CodexUsageStatisticsCacheError.invalidSnapshot }
            days[day] = sum
        }
        try withDatabase(at: url) { database in
            try transaction(database) {
                // Each sample repeats the whole daily list; write only the days whose total changed.
                let stored = try prepare(database, """
                    SELECT day, SUM(total) FROM token_usage
                    WHERE provider='codex' AND account=?1 AND lane='api' AND source='api' GROUP BY day
                    """)
                defer { sqlite3_finalize(stored) }
                bind(accountID.lowercased(), to: stored, at: 1)
                try readRows(database, stored) {
                    if let day = text(stored, column: 0), days[day] == sqlite3_column_int64(stored, 1) {
                        days[day] = nil
                    }
                }
                guard !days.isEmpty else { return }
                let rows = days.map { TokenUsageRow(day: $0.key, counts: .init(total: $0.value), coverage: "provider-day") }
                try saveAPI(
                    database, provider: "codex", account: accountID.lowercased(), rows: rows,
                    observedAt: snapshot.fetchedAt)
            }
        }
        try secureDatabaseFiles(url)
    }

    static func validDay(_ value: String) -> Bool {
        guard value.utf8.count == 10 else { return false }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1970...9999).contains(year) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return false }
        let actual = calendar.dateComponents([.year, .month, .day], from: date)
        return actual.year == year && actual.month == month && actual.day == day
    }

    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let maximumRequestedAccounts = 512

    private static func prepareLocation(_ databaseURL: URL) throws {
        guard databaseURL.isFileURL, isAbsolutePath(databaseURL.path) else {
            throw CodexUsageStatisticsCacheError.invalidLocation("The usage-cache path must be absolute.")
        }
        let fileManager = FileManager.default
        let parent = databaseURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        try validate(parent, expectedType: S_IFDIR, permissions: 0o700, linkCount: nil)
        if !fileManager.fileExists(atPath: databaseURL.path) {
            let descriptor = open(databaseURL.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else {
                throw CodexUsageStatisticsCacheError.invalidLocation("Could not create the private usage-cache file.")
            }
            guard close(descriptor) == 0 else {
                throw CodexUsageStatisticsCacheError.invalidLocation("Could not close the new usage-cache file.")
            }
        }
        try validate(databaseURL, expectedType: S_IFREG, permissions: 0o600, linkCount: 1)
        for sidecar in [URL(fileURLWithPath: databaseURL.path + "-wal"),
                        URL(fileURLWithPath: databaseURL.path + "-shm")]
        where fileManager.fileExists(atPath: sidecar.path) {
            try validate(sidecar, expectedType: S_IFREG, permissions: 0o600, linkCount: 1)
        }
    }

    private static func validate(_ url: URL, expectedType: mode_t, permissions: mode_t, linkCount: nlink_t?) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == expectedType,
              info.st_uid == getuid(),
              info.st_mode & 0o777 == permissions,
              linkCount == nil || info.st_nlink == linkCount else {
            throw CodexUsageStatisticsCacheError.invalidLocation("The usage cache requires private, owner-controlled files.")
        }
    }

    private static func secureDatabaseFiles(_ databaseURL: URL) throws {
        let fileManager = FileManager.default
        for url in [databaseURL,
                    URL(fileURLWithPath: databaseURL.path + "-wal"),
                    URL(fileURLWithPath: databaseURL.path + "-shm")] where fileManager.fileExists(atPath: url.path) {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try validate(url, expectedType: S_IFREG, permissions: 0o600, linkCount: 1)
        }
    }

    static func withDatabase<T>(at url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK, let database else {
            let detail = database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite could not open the file."
            if let database { sqlite3_close(database) }
            throw CodexUsageStatisticsCacheError.database("Could not open usage cache: \(detail)")
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 2_000)
        guard sqlite3_exec(database, "PRAGMA foreign_keys=ON", nil, nil, nil) == SQLITE_OK else {
            throw databaseError(database, "Could not enable usage-cache integrity checks")
        }
        return try body(database)
    }

    private static func configure(_ database: OpaquePointer) throws {
        try execute(database, "PRAGMA journal_mode=WAL")
        try execute(database, "PRAGMA synchronous=NORMAL")
        try execute(database, "PRAGMA foreign_keys=ON")
    }

    private static func checkIntegrity(_ database: OpaquePointer) throws {
        let statement = try prepare(database, "PRAGMA quick_check")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              sqlite3_column_text(statement, 0).map({ String(cString: $0) }) == "ok" else {
            throw CodexUsageStatisticsCacheError.corruptDatabase(
                "The usage cache failed SQLite's integrity check. The original database was preserved."
            )
        }
    }

    private static func migrate(_ database: OpaquePointer) throws {
        let version = try scalarInt(database, "PRAGMA user_version")
        switch version {
        case 0:
            try transaction(database) {
                try execute(database, """
                    CREATE TABLE usage_accounts(
                        account_id TEXT PRIMARY KEY NOT NULL,
                        last_attempt_at REAL NOT NULL,
                        failure_code TEXT,
                        failure_at REAL
                    ) WITHOUT ROWID
                    """)
                try execute(database, """
                    CREATE TABLE usage_samples(
                        id INTEGER PRIMARY KEY,
                        account_id TEXT NOT NULL,
                        fetched_at REAL NOT NULL,
                        recorded_at REAL NOT NULL,
                        snapshot BLOB NOT NULL,
                        FOREIGN KEY(account_id) REFERENCES usage_accounts(account_id) ON DELETE CASCADE
                    )
                    """)
                try execute(database, "CREATE INDEX usage_samples_latest ON usage_samples(account_id, fetched_at DESC, id DESC)")
                try execute(database, "PRAGMA user_version = 1")
            }
        case schemaVersion:
            break
        default:
            throw CodexUsageStatisticsCacheError.unsupportedSchema(version)
        }
    }

    private static func readLatest(
        _ database: OpaquePointer,
        accountID: UUID,
        decoder: JSONDecoder,
        staleAfter: TimeInterval,
        now: Date
    ) throws -> CachedCodexAccountUsage? {
        let statement = try prepare(database, """
            SELECT s.snapshot, s.fetched_at, a.last_attempt_at, a.failure_code, a.failure_at
            FROM usage_accounts a
            LEFT JOIN usage_samples s ON s.id = (
                SELECT id FROM usage_samples
                WHERE account_id = a.account_id
                ORDER BY fetched_at DESC, id DESC LIMIT 1
            )
            WHERE a.account_id = ?1
            """)
        defer { sqlite3_finalize(statement) }
        bind(accountID.uuidString.lowercased(), to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            if sqlite3_errcode(database) == SQLITE_DONE { return nil }
            throw databaseError(database, "Could not read cached usage")
        }
        let snapshot = sqlite3_column_type(statement, 0) == SQLITE_NULL
            ? nil : try decodeSnapshot(statement, column: 0, decoder: decoder)
        let fetchedAt = optionalDate(statement, column: 1)
        let failure = text(statement, column: 3).flatMap(CodexUsageStatisticsFailure.init(rawValue:))
        return CachedCodexAccountUsage(
            accountID: accountID,
            snapshot: snapshot,
            fetchedAt: fetchedAt,
            lastAttemptAt: optionalDate(statement, column: 2),
            failure: failure,
            failureMessage: failure?.message,
            failureAt: optionalDate(statement, column: 4),
            isStale: fetchedAt.map { now.timeIntervalSince($0) >= staleAfter } ?? true
        )
    }

    private static func readLatest(
        _ database: OpaquePointer,
        accountIDs: [String],
        decoder: JSONDecoder,
        staleAfter: TimeInterval,
        now: Date
    ) throws -> [CachedCodexAccountUsage] {
        let placeholders = accountIDs.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
        let statement = try prepare(database, """
            SELECT a.account_id, s.snapshot, s.fetched_at, a.last_attempt_at, a.failure_code, a.failure_at
            FROM usage_accounts a
            LEFT JOIN usage_samples s ON s.id = (
                SELECT id FROM usage_samples
                WHERE account_id = a.account_id
                ORDER BY fetched_at DESC, id DESC LIMIT 1
            )
            WHERE a.account_id IN (\(placeholders))
            """)
        defer { sqlite3_finalize(statement) }
        for (index, accountID) in accountIDs.enumerated() {
            bind(accountID, to: statement, at: Int32(index + 1))
        }

        var result: [CachedCodexAccountUsage] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let rawID = text(statement, column: 0), let accountID = UUID(uuidString: rawID) else {
                continue
            }
            let snapshot = sqlite3_column_type(statement, 1) == SQLITE_NULL
                ? nil : try decodeSnapshot(statement, column: 1, decoder: decoder)
            let fetchedAt = optionalDate(statement, column: 2)
            let failure = text(statement, column: 4).flatMap(CodexUsageStatisticsFailure.init(rawValue:))
            result.append(CachedCodexAccountUsage(
                accountID: accountID,
                snapshot: snapshot,
                fetchedAt: fetchedAt,
                lastAttemptAt: optionalDate(statement, column: 3),
                failure: failure,
                failureMessage: failure?.message,
                failureAt: optionalDate(statement, column: 5),
                isStale: fetchedAt.map { now.timeIntervalSince($0) >= staleAfter } ?? true
            ))
        }
        guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
            throw databaseError(database, "Could not read cached usage")
        }
        let order = Dictionary(uniqueKeysWithValues: accountIDs.enumerated().map { ($1, $0) })
        return result.sorted { (order[$0.accountID.uuidString.lowercased()] ?? .max) < (order[$1.accountID.uuidString.lowercased()] ?? .max) }
    }

    private static func accountIDs(_ database: OpaquePointer) throws -> [UUID] {
        let statement = try prepare(database, "SELECT account_id FROM usage_accounts ORDER BY account_id")
        defer { sqlite3_finalize(statement) }
        var result: [UUID] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let raw = text(statement, column: 0), let id = UUID(uuidString: raw) { result.append(id) }
        }
        guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
            throw databaseError(database, "Could not list cached usage")
        }
        return result
    }

    private static func prune(
        _ database: OpaquePointer,
        accountID: UUID,
        policy: CodexUsageStatisticsCachePolicy,
        now: Date
    ) throws {
        let expired = try prepare(database, "DELETE FROM usage_samples WHERE recorded_at < ?1")
        defer { sqlite3_finalize(expired) }
        sqlite3_bind_double(expired, 1, now.addingTimeInterval(-policy.retention).timeIntervalSince1970)
        guard sqlite3_step(expired) == SQLITE_DONE else { throw databaseError(database, "Could not prune expired usage") }

        let perAccount = try prepare(database, """
            DELETE FROM usage_samples WHERE id IN (
                SELECT id FROM usage_samples WHERE account_id = ?1
                ORDER BY fetched_at DESC, id DESC LIMIT -1 OFFSET ?2
            )
            """)
        defer { sqlite3_finalize(perAccount) }
        bind(accountID.uuidString.lowercased(), to: perAccount, at: 1)
        sqlite3_bind_int(perAccount, 2, Int32(policy.maximumSamplesPerAccount))
        guard sqlite3_step(perAccount) == SQLITE_DONE else { throw databaseError(database, "Could not enforce account history limit") }

        let total = try prepare(database, """
            DELETE FROM usage_samples WHERE id IN (
                SELECT id FROM usage_samples ORDER BY recorded_at DESC, id DESC LIMIT -1 OFFSET ?1
            )
            """)
        defer { sqlite3_finalize(total) }
        sqlite3_bind_int(total, 1, Int32(policy.maximumTotalSamples))
        guard sqlite3_step(total) == SQLITE_DONE else { throw databaseError(database, "Could not enforce cache row limit") }
        try pruneAccounts(database, maximumAccounts: policy.maximumAccounts)
    }

    private static func pruneAccounts(_ database: OpaquePointer, maximumAccounts: Int) throws {
        let statement = try prepare(database, """
            DELETE FROM usage_accounts WHERE account_id IN (
                SELECT account_id FROM usage_accounts
                ORDER BY last_attempt_at DESC, account_id DESC LIMIT -1 OFFSET ?1
            )
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(maximumAccounts))
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw databaseError(database, "Could not enforce cache account limit")
        }
    }

    static func transaction<T>(_ database: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execute(database, "BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute(database, "COMMIT")
            return result
        } catch {
            _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }


    static func prepare(_ database: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw databaseError(database, "Could not prepare usage-cache query")
        }
        return statement
    }

    static func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw databaseError(database, "Could not update usage cache")
        }
    }

    static func scalarInt(_ database: OpaquePointer, _ sql: String) throws -> Int32 {
        let statement = try prepare(database, sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw databaseError(database, "Could not read usage-cache schema") }
        return sqlite3_column_int(statement, 0)
    }

    static func bind(_ value: String, to statement: OpaquePointer, at index: Int32) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    static func text(_ statement: OpaquePointer, column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private static func optionalDate(_ statement: OpaquePointer, column: Int32) -> Date? {
        sqlite3_column_type(statement, column) == SQLITE_NULL
            ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, column))
    }

    private static func decodeSnapshot(
        _ statement: OpaquePointer,
        column: Int32,
        decoder: JSONDecoder
    ) throws -> CodexAccountUsageSnapshot {
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count >= 0, let bytes = sqlite3_column_blob(statement, column) else {
            throw CodexUsageStatisticsCacheError.invalidSnapshot
        }
        do {
            return try decoder.decode(CodexAccountUsageSnapshot.self, from: Data(bytes: bytes, count: count))
        } catch {
            throw CodexUsageStatisticsCacheError.invalidSnapshot
        }
    }

    static func databaseError(_ database: OpaquePointer, _ prefix: String) -> CodexUsageStatisticsCacheError {
        let detail = "\(prefix): \(String(cString: sqlite3_errmsg(database)))"
        let code = sqlite3_extended_errcode(database)
        if code == SQLITE_CORRUPT || code == SQLITE_NOTADB {
            return .corruptDatabase("\(detail). The original database was preserved.")
        }
        return .database(detail)
    }
}
