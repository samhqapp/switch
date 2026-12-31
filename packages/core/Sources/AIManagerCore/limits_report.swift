import Foundation

// `ai-manager limits`: account limits for coding agents. A number is at most `LimitsReader.maxAge` old
// unless it cannot be read again, and nothing personal is stored or printed.

/// The per-account "pause automatic usage checks" setting, kept in the app's preferences.
public enum UsageRefreshPause {
    public static let appDomain = "com.mandalsuraj.ai-manager"
    public static let prefix = "pauseAutomaticUsage.account."
    public static func key(_ id: UUID) -> String { prefix + id.uuidString }

    public static func isPaused(_ id: UUID, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key(id))
    }
}

public struct LimitsReport: Encodable, Equatable, Sendable {
    public enum State: String, Encodable, Sendable {
        case ok, low, spent, unknown
        case runningOut = "running_out"
    }

    public struct Window: Encodable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var usedPercent: Double?
        public var remainingPercent: Double?
        public var resetsAt: Date?
        public var resetsInSeconds: Int?
        public var windowSeconds: Int?
        /// Average since the window started.
        public var percentPerHour: Double?
        /// Over the last hour of readings; needs two readings at least five minutes apart.
        public var recentPercentPerHour: Double?
        /// Set only when the average rate reaches the limit before the reset.
        public var runsOutInSeconds: Int?
        public var state: State
    }

    public struct Cost: Encodable, Equatable, Sendable {
        public var used: Double?
        public var limit: Double?
        public var balance: Double?
        public var currency: String
        public var period: String?
        public var resetsAt: Date?
    }

    public struct Account: Encodable, Equatable, Sendable {
        public var id: UUID
        public var provider: String
        public var providerName: String
        public var isDefault: Bool
        public var plan: String?
        public var checkedAt: Date?
        public var ageSeconds: Int?
        public var stale: Bool
        public var paused: Bool
        public var problem: String?
        public var windows: [Window]
        public var cost: Cost?

        enum CodingKeys: String, CodingKey {
            case id, provider, providerName, plan, checkedAt, ageSeconds, stale, paused, problem, windows, cost
            case isDefault = "default"
        }
    }

    public var schema = "switch.agent_limits.v1"
    public var generatedAt: Date
    public var maxAgeSeconds: Int
    public var accounts: [Account]

    public static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

public struct LimitsAccount: Sendable {
    public var id: UUID
    public var provider: String
    public var providerName: String
    public var isDefault: Bool

    public init(id: UUID, provider: String, providerName: String, isDefault: Bool) {
        (self.id, self.provider, self.providerName, self.isDefault) = (id, provider, providerName, isDefault)
    }
}

/// Keeps the last reading of each account in `<applicationSupport>/cache/agent_limits.json`, so many
/// callers share one provider request per account and minute.
public struct LimitsReader: Sendable {
    public static let maxAge: TimeInterval = 60
    static let rateLimitWait: TimeInterval = 5 * 60
    static let historySpan: TimeInterval = 60 * 60
    static let recentSpan: TimeInterval = 5 * 60

    struct Point: Codable { var used: Double; var resetsAt: Date? }
    struct Sample: Codable { var at: Date; var windows: [String: Point] }

    struct Entry: Codable {
        var usage: ProviderUsage?
        var readAt: Date?
        var failedAt: Date?
        var problem: String?
        var wait: TimeInterval?
        var samples: [Sample] = []

        /// Stores only the numbers: no e-mail, organization, detail text, sections, or charts.
        mutating func keep(_ full: ProviderUsage, readAt date: Date) {
            let windows = full.windows.map { window -> UsageWindow in
                var window = window
                window.detail = nil
                window.id = LimitsReader.clean(window.id)
                window.title = LimitsReader.clean(window.title)
                return window
            }
            var cost = full.cost
            if let period = cost?.period { cost?.period = LimitsReader.clean(period) }
            if let currency = cost?.currency { cost?.currency = LimitsReader.clean(currency) }
            usage = ProviderUsage(windows: windows, cost: cost, plan: full.plan.map(LimitsReader.clean),
                                  fetchedAt: full.fetchedAt)
            readAt = date
            (failedAt, problem, wait) = (nil, nil, nil)
            guard full.fetchedAt > samples.last?.at.addingTimeInterval(30) ?? .distantPast else { return }
            let points = windows.compactMap { window in
                window.usedPercent.map { (window.id, Point(used: $0, resetsAt: window.resetsAt)) }
            }
            samples.append(.init(at: full.fetchedAt, windows: Dictionary(points) { first, _ in first }))
            samples = Array(samples.filter {
                full.fetchedAt.timeIntervalSince($0.at) <= LimitsReader.historySpan
            }.suffix(60))
        }
    }

    private let folder: URL
    var cacheURL: URL { folder.appending(path: "agent_limits.json") }

    public init(applicationSupport: URL) {
        folder = applicationSupport.appending(path: "cache", directoryHint: .isDirectory)
    }

    /// `saved` is what the app already holds; `fetch` is asked only for accounts whose reading is too old.
    public func report(
        accounts: [LimitsAccount], known: Set<UUID>, saved: [UUID: ProviderUsage], paused: Set<UUID> = [],
        lowPercent: Double = 20, now: () -> Date = { Date() },
        fetch: ([UUID]) async -> [UUID: Result<ProviderUsage, Error>]
    ) async throws -> LimitsReport {
        let lock = try OperationLock(at: folder.appending(path: "agent_limits.lock"), fileManager: .default)
        let deadline = ContinuousClock.now + .seconds(90)
        while !lock.hold(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        defer { withExtendedLifetime(lock) {} }

        var entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: cacheURL))) ?? [:]
        let start = now()
        for account in accounts {
            var entry = entries[account.id.uuidString] ?? Entry()
            if let usage = saved[account.id], usage.fetchedAt <= start,
               usage.fetchedAt > max(entry.readAt ?? .distantPast, entry.failedAt ?? .distantPast) {
                entry.keep(usage, readAt: usage.fetchedAt)
            }
            entries[account.id.uuidString] = entry
        }

        let due = accounts.map(\.id).filter { id in
            guard !paused.contains(id), let entry = entries[id.uuidString] else { return false }
            if let failedAt = entry.failedAt, start.timeIntervalSince(failedAt) < entry.wait ?? Self.maxAge {
                return false
            }
            guard let readAt = entry.readAt else { return true }
            return start.timeIntervalSince(readAt) >= Self.maxAge
        }
        var results: [UUID: Result<ProviderUsage, Error>] = [:]
        if !due.isEmpty { results = await fetch(due) }
        let end = now()
        for (id, result) in results {
            var entry = entries[id.uuidString] ?? Entry()
            switch result {
            case .success(let usage):
                entry.keep(usage, readAt: end)
            case .failure(let error):
                let problem = Self.problem(error)
                (entry.failedAt, entry.problem, entry.wait) = (end, problem.code, problem.wait)
                // Old numbers never sit beside a sign-in request.
                if problem.code == "sign_in_needed" { (entry.usage, entry.readAt, entry.samples) = (nil, nil, []) }
            }
            entries[id.uuidString] = entry
        }

        let ids = Set(known.map(\.uuidString))
        entries = entries.filter { ids.contains($0.key) }
        try PrivateFiles.write(try JSONEncoder().encode(entries), to: cacheURL)

        return LimitsReport(
            generatedAt: end, maxAgeSeconds: Int(Self.maxAge),
            accounts: accounts.map {
                Self.account($0, entries[$0.id.uuidString] ?? Entry(), paused: paused.contains($0.id),
                             lowPercent: lowPercent, now: end)
            })
    }

    /// A fixed word, never the provider's message, which can quote the request.
    static func problem(_ error: Error) -> (code: String, wait: TimeInterval) {
        switch error as? ProviderError {
        case .unauthorized?, .missingCredential?:
            return ("sign_in_needed", maxAge)
        case .rateLimited(_, let retryAfter)?:
            let asked = retryAfter.flatMap { $0.isFinite ? $0 : nil } ?? 0
            return ("rate_limited", min(max(asked, rateLimitWait), ProviderRefreshPolicy.maxRetryAfter))
        case .network?:
            return ("network", maxAge)
        default:
            return ("unavailable", maxAge)
        }
    }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"[^\s@<>()]+@[^\s@<>()]+"#, with: "[hidden]", options: .regularExpression)
    }

    private static func account(_ account: LimitsAccount, _ entry: Entry, paused: Bool, lowPercent: Double,
                                now: Date) -> LimitsReport.Account {
        let usage = entry.usage
        let age: TimeInterval? = usage.map { max(0, now.timeIntervalSince($0.fetchedAt)) }
        let readAt = usage?.fetchedAt ?? now
        let windows: [LimitsReport.Window] = (usage?.windows ?? []).map {
            Self.window($0, samples: entry.samples, readAt: readAt, lowPercent: lowPercent, now: now)
        }
        let cost: LimitsReport.Cost? = usage?.cost.map {
            LimitsReport.Cost(used: $0.used, limit: $0.limit, balance: $0.balance, currency: $0.currency,
                              period: $0.period, resetsAt: $0.resetsAt)
        }
        let ageSeconds: Int? = age.flatMap { Fmt.int($0) }
        let stale = (age ?? .infinity) > Self.maxAge
        return LimitsReport.Account(
            id: account.id, provider: account.provider, providerName: account.providerName,
            isDefault: account.isDefault, plan: usage?.plan, checkedAt: usage?.fetchedAt, ageSeconds: ageSeconds,
            stale: stale, paused: paused, problem: entry.problem, windows: windows, cost: cost)
    }

    private static func window(_ window: UsageWindow, samples: [Sample], readAt: Date, lowPercent: Double,
                               now: Date) -> LimitsReport.Window {
        let used = window.usedPercent
        let remaining = used.map { max(0, 100 - $0) }
        var average: Double?, recent: Double?, runsOut: TimeInterval?
        if let used, let resetsAt = window.resetsAt, let minutes = window.windowMinutes, minutes > 0,
           readAt < resetsAt {
            let period = TimeInterval(minutes) * 60
            let elapsed = UsagePace.elapsed(resetsAt: resetsAt, period: period, now: readAt)
            if elapsed >= UsagePace.minElapsed(period: period) { average = used / elapsed * 3600 }
            runsOut = UsagePace.secondsToRunOut(used: used, limit: 100, resetsAt: resetsAt, period: period,
                                                now: readAt)
                .map { max(0, $0 - now.timeIntervalSince(readAt)) }
        }
        if let used {
            // Oldest first. A reading from another period of the same window does not count.
            let earlier = samples.lazy.compactMap { sample -> (at: Date, used: Double)? in
                guard readAt.timeIntervalSince(sample.at) >= Self.recentSpan,
                      let point = sample.windows[window.id],
                      abs((point.resetsAt ?? .distantPast)
                        .timeIntervalSince(window.resetsAt ?? .distantPast)) < 120
                else { return nil }
                return (sample.at, point.used)
            }.first
            if let earlier, used >= earlier.used {
                recent = (used - earlier.used) / readAt.timeIntervalSince(earlier.at) * 3600
            }
        }
        let state: LimitsReport.State
        if remaining == nil || window.resetsAt.map({ $0 <= now }) == true {
            state = .unknown
        } else if remaining == 0 {
            state = .spent
        } else if runsOut != nil {
            state = .runningOut
        } else {
            state = remaining! <= lowPercent ? .low : .ok
        }
        func rounded(_ value: Double?) -> Double? { value.map { ($0 * 10).rounded() / 10 } }
        return .init(
            id: window.id, title: window.title, usedPercent: used, remainingPercent: remaining,
            resetsAt: window.resetsAt,
            resetsInSeconds: window.resetsAt.flatMap { Fmt.int(max(0, $0.timeIntervalSince(now))) },
            windowSeconds: window.windowMinutes.map { $0 * 60 }, percentPerHour: rounded(average),
            recentPercentPerHour: rounded(recent), runsOutInSeconds: runsOut.flatMap { Fmt.int($0) },
            state: state)
    }
}

public struct LimitsEvent: Encodable, Equatable, Sendable {
    /// `low`, `running_out`, `spent`, or `reset`.
    public var event: String
    public var at: Date
    public var account: UUID
    public var provider: String
    public var window: String
    public var remainingPercent: Double?
    public var resetsAt: Date?
}

/// Turns successive reports into events: one when a window enters a state, one when it has room again.
public struct LimitsWatch: Sendable {
    private var seen: [String: LimitsReport.Window] = [:]

    public init() {}

    public mutating func events(for report: LimitsReport) -> [LimitsEvent] {
        var events: [LimitsEvent] = []
        for account in report.accounts {
            // An unknown window keeps its last state, so a failed read cannot repeat an event.
            for window in account.windows where window.state != .unknown {
                let key = "\(account.id.uuidString)/\(window.id)"
                let old = seen.updateValue(window, forKey: key)
                let renewed = old.map { old in
                    (old.state == .spent && window.state != .spent)
                        || (old.resetsAt.map { $0 <= report.generatedAt } == true
                            && (window.usedPercent ?? 0) < (old.usedPercent ?? 0))
                } ?? false
                var names = renewed ? ["reset"] : []
                if window.state != .ok, renewed || window.state != old?.state { names.append(window.state.rawValue) }
                events += names.map {
                    LimitsEvent(event: $0, at: report.generatedAt, account: account.id, provider: account.provider,
                                window: window.id, remainingPercent: window.remainingPercent,
                                resetsAt: window.resetsAt)
                }
            }
        }
        return events
    }
}
