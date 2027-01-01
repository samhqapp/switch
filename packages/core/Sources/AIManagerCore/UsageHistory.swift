import Foundation

/// Attribution only. Historical accounts cannot be used to sign in, refresh, or switch.
public struct HistoricalUsageAccount: Codable, Equatable, Sendable {
    public let id: UUID
    public let providerID: ProviderID

    public init(id: UUID, providerID: ProviderID) {
        self.id = id
        self.providerID = providerID
    }
}

struct RetainedHistoryPoint: Codable, Sendable {
    let key: String
    let point: UsageHistoryPoint
    let observedAt: Date

    var isValid: Bool {
        key.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && UsageHistory.validService(point.service)
            && point.day.count == 10 && UsageHistory.epochDay(point.day) != nil
            && point.tokens >= 0 && observedAt.timeIntervalSince1970.isFinite
            && (point.costUSD == nil || (point.costUSD!.isFinite && point.costUSD! >= 0))
            && (point.accountID == nil || UUID(uuidString: point.accountID!) != nil
                || UsageHistory.sharedService(point.accountID!) == point.service)
            && [point.model, point.project].allSatisfy { value in
                value == nil || (value!.utf8.count <= 4096 && !value!.unicodeScalars.contains { $0.value < 32 })
            }
    }

    static func scan(_ point: UsageHistoryPoint, observedAt: Date) -> Self {
        let key = ["scan", point.service, point.accountID ?? "", point.day, point.model ?? "", point.project ?? ""]
        return .init(key: CoreSupport.digest(Data(key.joined(separator: "\u{0}").utf8)), point: point, observedAt: observedAt)
    }
}

// Usage history for the Overview dashboard: one year of daily points from the activity ledger,
// Claude Code logs, Grok Build sessions and provider charts, grouped by account, model or project.
//
// Attribution: a point carries an account when its source belongs to one account (Codex
// authoritative account/day totals, a Claude profile with its own history folder, a provider chart).
// A log from a shared home keeps the provider's shared account marker across account switches and deletions.

public struct UsageHistoryPoint: Codable, Equatable, Sendable {
    /// UTC day, `yyyy-MM-dd`.
    public var day: String
    /// Provider id, such as `codex`, `claude-code`, `grok-build`.
    public var service: String
    public var accountID: String?
    public var model: String?
    /// Project folder path, or "Unknown project", for transcript points. Nil for account totals.
    public var project: String?
    public var tokens: Int64
    public var counts: TokenUsageCounts?
    public var coverage: String?
    var dayTotal: Bool?
    var accountGroup: Bool?
    public internal(set) var modelGroup: Bool?
    public internal(set) var projectGroup: Bool?
    public internal(set) var includeCost: Bool?
    /// Estimated USD when a price is known (an input-rate equivalent, never billed cost).
    public var costUSD: Double?

    public init(day: String, service: String, accountID: String? = nil, model: String? = nil,
                project: String? = nil, tokens: Int64, costUSD: Double? = nil,
                counts: TokenUsageCounts? = nil, coverage: String? = nil) {
        self.day = day
        self.service = service
        self.accountID = accountID
        self.model = model
        self.project = project
        self.tokens = tokens
        self.costUSD = costUSD
        self.counts = counts
        self.coverage = coverage
    }

    /// An account/day total has neither model nor project. It overlaps the transcripts of the
    /// same service, so day totals take the larger of the two views, never their sum.
    var isAccountTotal: Bool { model == nil && project == nil }
}

/// One thread, log, or session with usage on one UTC day.
public struct UsageDaySession: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    /// Provider id, such as `codex`, `claude-code`, `grok-build`.
    public let service: String
    public var accountID: String?
    /// The Codex thread id Conversations knows the transcript by; nil for other tools.
    public let threadID: String?
    public let project: String
    /// The model with the most tokens that day.
    public let model: String?
    public let start: Date?
    public let tokens: Int64
    public let costUSD: Double?

    public init(id: String, service: String, accountID: String? = nil, threadID: String? = nil,
                project: String, model: String? = nil, start: Date? = nil, tokens: Int64, costUSD: Double? = nil) {
        self.id = id
        self.service = service
        self.accountID = accountID
        self.threadID = threadID
        self.project = project
        self.model = model
        self.start = start
        self.tokens = tokens
        self.costUSD = costUSD
    }
}

/// Tokens in one 15-minute slot, for the Today view. Only sources with event times have slots:
/// Codex, Claude Code, and Grok Build transcripts. Codex account totals, Droid, and provider charts
/// keep daily numbers only.
public struct UsageSlotPoint: Equatable, Sendable, Codable {
    /// Seconds since 1970 divided by 900.
    public var quarter: Int64
    /// The slot's usage; `day` is the slot's UTC day.
    public var point: UsageHistoryPoint

    public init(quarter: Int64, point: UsageHistoryPoint) {
        self.quarter = quarter
        self.point = point
    }

    init(quarter: Int64, service: String, accountID: String? = nil, model: String?, project: String,
         tokens: Int64, costUSD: Double?) {
        self.init(quarter: quarter, point: UsageHistoryPoint(
            day: ClaudeCostScanner.utcDayName(Int(quarter / 96)), service: service, accountID: accountID,
            model: model, project: project, tokens: tokens, costUSD: costUSD))
    }
}

public enum UsagePeriod: String, Codable, CaseIterable, Sendable {
    /// Local midnight to now, one bucket per hour.
    case today, week, month, year

    public var days: Int {
        switch self {
        case .today: 1
        case .week: 7
        case .month: 30
        case .year: 365
        }
    }
}

public enum UsageGrouping: String, Codable, CaseIterable, Sendable {
    case account, model, project
}

public struct UsageGroup: Codable, Equatable, Sendable {
    /// Account id, model name, or project path. "unknown" holds transcript tokens with no model.
    public let key: String
    /// Display text for models and projects; the account id for accounts (the caller maps names).
    public let label: String
    /// Providers that contributed, most tokens first (for brand colors).
    public let services: [String]
    public let tokens: Int64
    /// Sum of the priced share; nil when nothing in the group has a price.
    public let costUSD: Double?
    /// Tokens per day, aligned with `UsageSummary.days`.
    public let daily: [Int64]
    /// Estimated USD per hour for Today, aligned with `UsageSummary.days`. Unknown prices are nil.
    public var hourlyCostUSD: [Double?]? = nil
    public var counts: TokenUsageCounts? = nil
}

public struct UsageTotals: Codable, Equatable, Sendable {
    public let tokens: Int64
    public let costUSD: Double?
    public let activeAccounts: Int
    public let busiestDay: String?
    public let busiestDayTokens: Int64
    public var busiestHour: String? = nil
    public var busiestHourTokens: Int64? = nil
    public var counts: TokenUsageCounts? = nil
}

public struct UsageSummary: Codable, Equatable, Sendable {
    public let period: UsagePeriod
    public let grouping: UsageGrouping
    /// Oldest first, ending today (UTC). For `.today`: the start of each local hour, ISO 8601 with
    /// the local offset, from local midnight to the next one (23 or 25 hours on a DST change day).
    public let days: [String]
    /// For `.today`, how many hours have begun. Later hours are still to come, not zero.
    public var startedHours: Int? = nil
    /// Tokens per day across everything, aligned with `days` (the heatmap for `.year`).
    public let dailyTotals: [Int64]
    /// Most tokens first.
    public let groups: [UsageGroup]
    public let totals: UsageTotals
}

public struct UsageDayDetail: Codable, Sendable {
    public let points: [UsageHistoryPoint]
    public let sessions: [UsageDaySession]

    public init(points: [UsageHistoryPoint], sessions: [UsageDaySession]) {
        self.points = points
        self.sessions = sessions
    }
}

public struct UsageHistorySnapshot: Sendable, Codable {
    public let points: [UsageHistoryPoint]
    /// Today in UTC.
    public let today: String
    /// Sources that failed to read, such as "ledger". Their data is missing, not zero.
    public var unavailableSources: [String]
    /// Usage per 15-minute slot since the start of yesterday (UTC), for `.today`.
    public let slots: [UsageSlotPoint]
    private var charts: [UsageSummary]?
    var originalCount: Int?
    public var pointCount: Int { originalCount ?? points.count }

    /// Keep local-hour bucketing in the app, but leave the year's individual ledger rows in the helper.
    public func forOverview() -> Self {
        var result = Self(points: [], today: today, unavailableSources: unavailableSources, slots: slots)
        result.originalCount = pointCount
        result.charts = UsagePeriod.allCases.filter { $0 != .today }.flatMap { period in
            UsageGrouping.allCases.map { summary(period: period, grouping: $0) }
        }
        return result
    }

    public init(points: [UsageHistoryPoint], today: String, unavailableSources: [String] = [],
                slots: [UsageSlotPoint] = []) {
        self.points = points
        self.today = today
        self.unavailableSources = unavailableSources
        self.slots = slots
    }

    /// Inclusive UTC bounds, using the same accounting rules as the preset charts.
    /// An empty start means the first available point, including days before the annual heatmap.
    public func rangeSummary(period: UsagePeriod, grouping: UsageGrouping, fromDay: String,
                             throughDay: String) -> UsageSummary {
        let start = fromDay.isEmpty ? points.lazy.map(\.day).min() ?? throughDay : fromDay
        guard let first = UsageHistory.epochDay(start), let last = UsageHistory.epochDay(throughDay),
              first <= last else {
            return Self.summarize(period: period, grouping: grouping, days: [throughDay], placed: [])
        }
        return dailySummary(period: period, grouping: grouping, days: Self.days(last - first + 1, endingAt: throughDay))
    }

    private func dailySummary(period: UsagePeriod, grouping: UsageGrouping, days: [String]) -> UsageSummary {
        var index: [String: Int] = [:]
        for (offset, day) in days.enumerated() { index[day] = offset }
        return Self.summarize(period: period, grouping: grouping, days: days,
                              placed: points.compactMap { point in index[point.day].map { ($0, point) } })
    }

    /// One pass over the points; cheap enough to call on every period or grouping change. `now` and
    /// `calendar` set the local day for `.today`; the other periods use UTC days.
    public func summary(period: UsagePeriod, grouping: UsageGrouping, now: Date = Date(),
                        calendar: Calendar = .current) -> UsageSummary {
        if let chart = charts?.first(where: { $0.period == period && $0.grouping == grouping }) { return chart }
        guard period == .today else {
            return dailySummary(period: period, grouping: grouping, days: Self.days(period.days, endingAt: today))
        }
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        // One bucket per local clock hour: a new bucket starts when the local hour changes or the clock
        // goes back, so a half-hour DST jump (Lord Howe) and a repeated hour each keep their own bucket.
        let first = Int64((start.timeIntervalSince1970 / 900).rounded(.down))
        var hourOfQuarter: [Int] = []
        var starts: [Date] = []
        var last: (hour: Int, minute: Int)?
        var quarter = first
        while Double(quarter) * 900 < end.timeIntervalSince1970 {
            let date = Date(timeIntervalSince1970: Double(quarter) * 900)
            let clock = calendar.dateComponents([.hour, .minute], from: date)
            let (hour, minute) = (clock.hour ?? 0, clock.minute ?? 0)
            if last.map({ hour != $0.hour || minute <= $0.minute }) ?? true { starts.append(date) }
            last = (hour, minute)
            hourOfQuarter.append(starts.count - 1)
            quarter += 1
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = calendar.timeZone
        let names = starts.map { formatter.string(from: $0) }
        // Slots after the current quarter (a clock skew or a bad timestamp) are not usage yet.
        let current = Int64((now.timeIntervalSince1970 / 900).rounded(.down))
        let placed = slots.compactMap { slot -> (Int, UsageHistoryPoint)? in
            let index = Int(slot.quarter - first)
            guard slot.quarter <= current, hourOfQuarter.indices.contains(index) else { return nil }
            return (hourOfQuarter[index], slot.point)
        }
        var summary = Self.summarize(period: period, grouping: grouping, days: names, placed: placed)
        let nowIndex = Int(current - first)
        summary.startedHours = hourOfQuarter.indices.contains(nowIndex)
            ? hourOfQuarter[nowIndex] + 1 : (nowIndex < 0 ? 1 : names.count)
        return summary
    }

    /// Groups points already placed in a bucket of `days`.
    private static func summarize(period: UsagePeriod, grouping: UsageGrouping, days: [String],
                                  placed: [(Int, UsageHistoryPoint)]) -> UsageSummary {
        let zeros = [Int64](repeating: 0, count: days.count)

        struct Accumulator {
            var label: String
            var tokens: Int64 = 0
            var cost: Double?
            var daily: [Int64]
            var hourlyCost: [Double?]?
            var services: [String: Int64] = [:]
            var counts: TokenUsageCounts?
        }
        var groups: [String: Accumulator] = [:]
        var accountViews: [String: [Int64]] = [:]
        var transcriptViews: [String: [Int64]] = [:]
        var selectedTotals = zeros
        var selectedCounts: TokenUsageCounts?
        var cost: Double?
        var accounts = Set<String>()
        // A shared home's usage proves at least one account of that tool was active.
        var sharedTools = Set<String>(), accountTools = Set<String>()

        for (slot, point) in placed {
            if let selected = point.dayTotal {
                if selected {
                    selectedTotals[slot] += point.tokens
                    let counts = point.counts ?? .init(total: point.tokens)
                    selectedCounts = selectedCounts?.combined(with: counts) ?? counts
                }
            } else if point.isAccountTotal {
                accountViews[point.service, default: zeros][slot] += point.tokens
            } else {
                transcriptViews[point.service, default: zeros][slot] += point.tokens
            }
            if point.includeCost != false, let value = point.costUSD { cost = (cost ?? 0) + value }
            if let account = point.accountID, point.tokens > 0 || (point.costUSD ?? 0) > 0 {
                if UsageHistory.isShared(account) { sharedTools.insert(point.service) }
                else { accounts.insert(account); accountTools.insert(point.service) }
            }

            let key: String?
            let label: String
            switch grouping {
            case .account:
                key = point.accountGroup == false ? nil : point.accountID
                label = point.accountID ?? ""
            case .model:
                key = point.modelGroup == false || point.isAccountTotal ? nil : (point.model ?? "unknown")
                label = point.model ?? "Unknown model"
            case .project:
                key = point.projectGroup == false ? nil : point.project
                label = point.project.map(projectLabel) ?? ""
            }
            guard let key else { continue }
            var group = groups.removeValue(forKey: key) ?? Accumulator(
                label: label, daily: zeros, hourlyCost: period == .today ? Array(repeating: nil, count: days.count) : nil)
            group.tokens += point.tokens
            if let c = point.counts, c != TokenUsageCounts() {
                group.counts = group.counts?.combined(with: c) ?? c
            }
            group.daily[slot] += point.tokens
            group.services[point.service, default: 0] += point.tokens
            if let value = point.costUSD {
                group.cost = (group.cost ?? 0) + value
                let previousCost = group.hourlyCost?[slot] ?? 0
                group.hourlyCost?[slot] = previousCost + value
            }
            groups[key] = group
        }

        var dailyTotals = selectedTotals
        for service in Set(accountViews.keys).union(transcriptViews.keys) {
            let account = accountViews[service] ?? zeros
            let transcript = transcriptViews[service] ?? zeros
            for slot in zeros.indices { dailyTotals[slot] += max(account[slot], transcript[slot]) }
        }
        let busiest = dailyTotals.enumerated().max { ($0.element, $1.offset) < ($1.element, $0.offset) }
        let busiestBucket = busiest.flatMap { $0.element > 0 ? days[$0.offset] : nil }
        let busiestTokens = busiest?.element ?? 0
        let ordered = groups.map { key, group in
            UsageGroup(key: key, label: group.label,
                       services: group.services.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key),
                       tokens: group.tokens, costUSD: group.cost, daily: group.daily, hourlyCostUSD: group.hourlyCost,
                       counts: group.counts)
        }.sorted { ($1.tokens, $0.key) < ($0.tokens, $1.key) }
        return UsageSummary(
            period: period, grouping: grouping, days: days, dailyTotals: dailyTotals, groups: ordered,
            totals: UsageTotals(
                tokens: dailyTotals.reduce(0, +), costUSD: cost, activeAccounts: accounts.count + sharedTools.subtracting(accountTools).count,
                busiestDay: busiestBucket, busiestDayTokens: busiestTokens,
                busiestHour: period == .today ? busiestBucket : nil,
                busiestHourTokens: period == .today ? busiestTokens : nil, counts: selectedCounts))
    }

    static func projectLabel(_ project: String) -> String {
        let name = URL(fileURLWithPath: project).lastPathComponent
        return isAbsolutePath(project) && !name.isEmpty ? name : project
    }

    /// `count` UTC days ending at `end`, oldest first.
    static func days(_ count: Int, endingAt end: String) -> [String] {
        guard let last = UsageHistory.epochDay(end) else { return [] }
        return (0..<count).map { ClaudeCostScanner.utcDayName(last - count + 1 + $0) }
    }
}

/// A provider's own daily chart for one account, such as 30 days of tokens or spend. Only
/// providers without a transcript scanner belong here (Codex, Claude Code, Grok Build and Droid are
/// read from their logs and ledger); their charts are ignored.
public struct ProviderChartSource: Sendable {
    public var service: String
    public var accountID: String
    public var chart: UsageChart

    public init(service: String, accountID: String, chart: UsageChart) {
        self.service = service
        self.accountID = accountID
        self.chart = chart
    }
}

public struct UsageHistorySources: Sendable {
    public var ingestCodex: (@Sendable (CodexUsageStatisticsCache) async throws -> Void)?
    /// The activity ledger: Codex account/day totals and shared-home transcript days.
    public var ledger: CodexUsageStatisticsCache?
    /// Claude Code logs, shared with the activity card.
    public var claude: ClaudeCostScanner?
    /// Claude profile id -> its config folder. A log is attributed to a profile only when its real
    /// path lies inside that folder, which is not the case for profiles that link to shared history.
    public var claudeHomes: [String: URL]
    /// Grok Build `sessions` folder.
    public var grokSessions: URL?
    /// Grok Build `logs/unified.jsonl`, whose sign-in lines name the user, and user id -> saved account id.
    public var grokLog: URL?
    public var grokUsers: [String: String] = [:]
    /// Droid `sessions` folder (`DroidUsage.sessionsFolder`).
    public var droidSessions: URL?
    /// Switch's `droid-missions.json`: which saved Droid account is live, and since when.
    public var droidMissions: URL?
    public var piSessions: [URL]
    /// Antigravity CLI `conversations` folder (`AntigravityTokenIngest.conversationsFolder`).
    public var antigravityConversations: URL?
    /// Copilot CLI `session-store.db` (`CopilotTokenIngest.database`) and the saved account it belongs to, if known.
    public var copilotDatabase: URL?
    public var copilotAccountID: String?
    /// Lowercase email -> lowercase id of each saved Antigravity CLI account.
    public var antigravityAccounts: [String: String] = [:]
    /// OpenCode data folder holding `opencode*.db` (`OpenCodeTokenIngest.dataFolder`).
    public var openCodeData: URL?
    /// Provider id -> lowercase ids of its saved accounts, for `UsageHistory.owner`.
    public var accounts: [String: [String]]
    public var charts: [ProviderChartSource]
    /// LiteLLM rates, used for Codex and Droid cost.
    public var pricing: (@Sendable () async -> [String: ModelRate])?

    public init(ledger: CodexUsageStatisticsCache? = nil, claude: ClaudeCostScanner? = nil,
                claudeHomes: [String: URL] = [:], grokSessions: URL? = nil, droidSessions: URL? = nil, piSessions: [URL] = [],
                antigravityConversations: URL? = nil,
                accounts: [String: [String]] = [:], charts: [ProviderChartSource] = [],
                pricing: (@Sendable () async -> [String: ModelRate])? = nil) {
        self.antigravityConversations = antigravityConversations
        self.ledger = ledger
        self.claude = claude
        self.claudeHomes = claudeHomes
        self.grokSessions = grokSessions
        self.droidSessions = droidSessions
        self.piSessions = piSessions
        self.accounts = accounts
        self.charts = charts
        self.pricing = pricing
    }
}

public actor UsageHistory {
    public static let windowDays = 365

    private var sources: UsageHistorySources

    public init(sources: UsageHistorySources) {
        self.sources = sources
    }

    public func updateSources(_ sources: UsageHistorySources) {
        self.sources = sources
    }

    /// Persist the window's latest provider charts before a separate process reads the ledger.
    public func retainCharts() async throws {
        guard let ledger = sources.ledger else { throw CocoaError(.fileReadUnknown) }
        try await ledger.retainHistoryPoints(Self.retainedChartPoints(sources.charts, fetchedAt: .distantPast))
    }

    /// The last 365 UTC days. Unchanged logs are served from caches, so a repeat call reads only
    /// stat data and the ledger. Run it off the main actor; a first call may parse logs.
    public func snapshot(now: Date = Date(), ingest: Bool = true, nativeFailures: [String]? = nil) async -> UsageHistorySnapshot {
        let sources = self.sources
        let today = ClaudeCostScanner.utcDayName(Int((now.timeIntervalSince1970 / 86_400).rounded(.down)))
        let end = Int((now.timeIntervalSince1970 / 86_400).rounded(.down))
        var points: [UsageHistoryPoint] = []
        var slots: [UsageSlotPoint] = []
        // From the start of yesterday (UTC): local midnight is never further back in any time zone.
        let firstQuarter = Int64((now.timeIntervalSince1970 / 86_400).rounded(.down) - 1) * 96
        var unavailable: [String] = []
        guard let ledger = sources.ledger else {
            return UsageHistorySnapshot(points: [], today: today, unavailableSources: ["ledger"])
        }
        if ingest {
            if let nativeFailures { unavailable = nativeFailures }
            else { unavailable = await Self.scanNative(sources, into: ledger, now: now) }
            do { try await ledger.retainHistoryPoints(Self.retainedChartPoints(sources.charts, fetchedAt: .distantPast)) }
            catch { unavailable.append("provider-charts") }
        }
        let last = Int64(now.timeIntervalSince1970 / 900)
        var rates: ModelRateTable?
        do {
            // Overlap selection is scoped to a single UTC day. Keep only a fortnight of raw rows live.
            for range in Self.batches(days: Self.windowDays, endingAt: end) {
                let rows = try await ledger.historyRows(from: range.lowerBound, through: range.upperBound,
                                                        quarters: min(firstQuarter, last)...last)
                for row in Self.selectHistory(await Self.price(rows, pricing: sources.pricing, table: &rates)) {
                    if let quarter = row.quarter { slots.append(.init(quarter: quarter, point: row.point)) }
                    else { points.append(row.point) }
                }
            }
        } catch {
            points.removeAll()
            slots.removeAll()
            unavailable.append("ledger")
        }
        return UsageHistorySnapshot(points: points, today: today, unavailableSources: unavailable, slots: slots)
    }

    /// What `snapshot(ingest: false).forOverview()` returns, rebuilding only the days whose ledger
    /// rows, app version or prices changed since they were last saved.
    public func overviewSnapshot(now: Date = Date()) async -> UsageHistorySnapshot {
        let sources = self.sources
        let today = ClaudeCostScanner.utcDayName(Int((now.timeIntervalSince1970 / 86_400).rounded(.down)))
        if let ledger = sources.ledger,
           let read = try? await ledger.daySummaries(days: Self.windowDays, now: now, pricing: sources.pricing) {
            var snapshot = UsageHistorySnapshot(points: read.points, today: today, slots: read.slots)
            snapshot.originalCount = read.count
            return snapshot.forOverview()
        }
        // Saved sums that cannot be read must not hide history the ledger can still give.
        return await snapshot(now: now, ingest: false).forOverview()
    }

    public func rangeSummary(period: UsagePeriod, grouping: UsageGrouping, fromDay: String,
                             throughDay: String, now: Date = Date()) async throws -> UsageSummary {
        guard let ledger = sources.ledger, fromDay <= throughDay,
              fromDay.isEmpty || CodexUsageStatisticsCache.validDay(fromDay),
              CodexUsageStatisticsCache.validDay(throughDay) else { throw CocoaError(.fileReadUnknown) }
        let read = try await ledger.daySummaries(days: Self.windowDays, now: now, pricing: sources.pricing,
                                                  range: fromDay...throughDay)
        try Task.checkCancellation()
        return UsageHistorySnapshot(points: read.points, today: throughDay)
            .rangeSummary(period: period, grouping: grouping, fromDay: fromDay, throughDay: throughDay)
    }

    /// One point per UTC day of the last `days`, for the account activity cards. A provider with local
    /// logs gets `sharedAccount(provider)` points over every account, counted like the Overview's day
    /// totals; any other provider gets each account's own reports. Reads the ledger only; run it off the main actor.
    public static func activityDays(
        ledger: CodexUsageStatisticsCache, days: Int, now: Date = Date(),
        pricing: (@Sendable () async -> [String: ModelRate])? = nil
    ) async throws -> [UsageHistoryPoint] {
        let today = Int((now.timeIntervalSince1970 / 86_400).rounded(.down))
        var sharedServices = Set<String>()
        var rates: ModelRateTable?
        var perAccount: [String: UsageHistoryPoint] = [:], perService: [String: UsageHistoryPoint] = [:]
        for range in batches(days: days, endingAt: today) {
            let stored = try await ledger.historyRows(from: range.lowerBound, through: range.upperBound)
            for row in selectHistory(await price(stored, pricing: pricing, table: &rates)) {
                if row.shared { sharedServices.insert(row.point.service) }
                add(row, shared: false, to: &perAccount)
                add(row, shared: true, to: &perService)
            }
        }
        // A shared home found in a later batch applies to the whole period.
        return perAccount.values.filter { !sharedServices.contains($0.service) }
            + perService.values.filter { sharedServices.contains($0.service) }

        func add(_ row: StoredTokenUsage, shared: Bool, to merged: inout [String: UsageHistoryPoint]) {
            let p = row.point
            let counted = shared ? p.dayTotal == true : row.lane != "cost"
            let cost = shared && p.includeCost == false ? nil : p.costUSD
            guard counted || cost != nil, let account = shared ? sharedAccount(p.service) : p.accountID else { return }
            let key = account + "|" + p.day
            var point = merged[key] ?? UsageHistoryPoint(
                day: p.day, service: p.service, accountID: account, tokens: 0,
                counts: TokenUsageCounts(input: 0, output: 0, cacheRead: 0, cacheWrite: 0))
            if counted {
                point.tokens += p.tokens
                // A total-only row (an account report, an old log) makes the split unknown, never zero.
                point.counts = point.counts?.combined(with: p.counts ?? .init(total: p.tokens))
            }
            if let cost { point.costUSD = (point.costUSD ?? 0) + cost }
            merged[key] = point
        }
    }

    private static func batches(days: Int, endingAt end: Int) -> [ClosedRange<String>] {
        stride(from: end - days + 1, through: end, by: 14).map {
            ClaudeCostScanner.utcDayName($0)...ClaudeCostScanner.utcDayName(min($0 + 13, end))
        }
    }


    static func validService(_ service: String) -> Bool {
        !service.isEmpty && service.utf8.count <= 100
            && service.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    static func retainedChartPoints(_ sources: [ProviderChartSource], fetchedAt: Date) -> [RetainedHistoryPoint] {
        let scanned: Set<String> = [ProviderID.codex.rawValue, ProviderID.claudeCode.rawValue,
                                   ProviderID.grokBuild.rawValue, ProviderID.droid.rawValue]
        return sources.flatMap { source -> [RetainedHistoryPoint] in
            guard !scanned.contains(source.service), UUID(uuidString: source.accountID) != nil,
                  validService(source.service), ["usd", "tokens"].contains(source.chart.unit.lowercased()) else { return [] }
            var daily: [String: Double] = [:]
            for point in source.chart.points {
                guard let date = point.date, date.timeIntervalSince1970.isFinite,
                      (-62_135_596_800...253_402_300_799).contains(date.timeIntervalSince1970),
                      let epoch = Int(exactly: floor(date.timeIntervalSince1970 / 86_400)),
                      point.value.isFinite, point.value >= 0 else { continue }
                let day = ClaudeCostScanner.utcDayName(epoch)
                guard day.count == 10, Self.epochDay(day) != nil else { continue }
                daily[day, default: 0] += min(point.value, 1e15)
            }
            let unit = source.chart.unit.lowercased()
            return daily.map { day, value in
                let key = ["chart", source.service, source.accountID.lowercased(), source.chart.id, unit, day]
                return RetainedHistoryPoint(
                    key: CoreSupport.digest(Data(key.joined(separator: "\u{0}").utf8)),
                    point: .init(day: day, service: source.service, accountID: source.accountID.lowercased(),
                                 tokens: unit == "tokens" ? Int64(min(value, 1e15)) : 0,
                                 costUSD: unit == "usd" ? value : nil), observedAt: fetchedAt)
            }
        }
    }

    // MARK: Attribution

    /// Tools whose logs sit in one shared home, so a point may have no account of its own.
    private static let sharedHomeServices: Set<String> = [
        ProviderID.claudeCode.rawValue, ProviderID.grokBuild.rawValue, ProviderID.droid.rawValue]
    private static let sharedPrefix = "shared:"

    /// A shared home has no historical owner, even when just one account is currently saved.
    public static func owner(service: String, accountID: String?, accounts: [String: [String]]) -> String? {
        if let accountID { return accountID }
        guard sharedHomeServices.contains(service) else { return nil }
        return sharedPrefix + service
    }

    public static func isShared(_ accountID: String) -> Bool { accountID.hasPrefix(sharedPrefix) }

    /// The group of every account of `service`, such as `shared:codex`.
    public static func sharedAccount(_ service: String) -> String { sharedPrefix + service }

    /// The tool of a `shared:<service>` group.
    public static func sharedService(_ accountID: String) -> String? {
        isShared(accountID) ? String(accountID.dropFirst(sharedPrefix.count)) : nil
    }

    // MARK: Sources

    /// `shared` is built on the first batch that needs a price and reused by the later ones: building it
    /// normalizes every catalog name, so one load must not repeat that for each fortnight.
    private static func price(_ rows: [StoredTokenUsage], pricing: ClaudeCostScanner.Pricing?,
                              table shared: inout ModelRateTable?) async -> [StoredTokenUsage] {
        guard rows.contains(where: { $0.billed != nil && $0.point.model != nil }) else { return rows }
        var table: ModelRateTable
        if let shared { table = shared } else { table = ModelRateTable(await pricing?() ?? [:]) }
        defer { shared = table }
        return price(rows, table: &table)
    }

    static func price(_ rows: [StoredTokenUsage], table: inout ModelRateTable) -> [StoredTokenUsage] {
        rows.map { original in
            var row = original
            if let billed = row.billed {
                row.point.costUSD = Self.codexCost(
                    model: row.point.model, input: billed.input, cached: billed.cached,
                    output: billed.output, table: &table)
            }
            return row
        }
    }

    /// Billed token sums (uncached input, cached input, output) already carry each request's tier
    /// and long-context factors, so standard list rates price them. Published list prices cover
    /// models the LiteLLM catalog lacks.
    private static func codexCost(model: String?, input: Double, cached: Double, output: Double,
                                  table: inout ModelRateTable) -> Double? {
        guard let model, input + cached + output > 0, let rates = codexRate(model, table: &table) else { return nil }
        return (input * rates[0] + cached * rates[1] + output * rates[2]) / 1_000_000
    }

    /// Per-million input, cached input and output rates of a Codex model.
    static func codexRate(_ model: String, table: inout ModelRateTable) -> [Double]? {
        if let rate = table.resolve(model) {
            return [rate.inputPerMillion, rate.cacheReadPerMillion, rate.outputPerMillion]
        }
        guard let list = CodexRequestPricing.listPrice(model) else { return nil }
        return [list.inputPerMillion, list.cachedInputPerMillion ?? list.inputPerMillion, list.outputPerMillion]
    }

    // MARK: Sessions of one day

    public func dayPoints(day: String) async throws -> [UsageHistoryPoint] {
        guard let ledger = sources.ledger else { return [] }
        let rows = try await ledger.historyRows(from: day, through: day)
        var rates: ModelRateTable?
        return Self.selectHistory(await Self.price(rows, pricing: sources.pricing, table: &rates)).map(\.point)
    }

    /// The sessions with usage on one UTC day, most tokens first, from the same files as `snapshot`:
    /// Codex threads from the ledger, Claude Code logs, Grok Build sessions. Sources that keep no
    /// per-session data (provider charts, account totals) add none. Run it off the main actor.
    public func daySessions(day: String) async -> [UsageDaySession] {
        let sources = self.sources
        guard let ledger = sources.ledger,
              let stored = try? await ledger.historyRows(from: day, through: day, sessionsOnly: true) else { return [] }
        var rates: ModelRateTable?
        let rows = await Self.price(stored, pricing: sources.pricing, table: &rates)
        struct Session: Hashable {
            let provider: String
            let account: String?
            let id: String
        }
        let sessions = Dictionary(grouping: rows) {
            Session(provider: $0.point.service, account: $0.point.accountID, id: $0.session ?? "")
        }
        return sessions.map { key, rows in
            var modelTokens: [String: Int64] = [:]
            var tokens: Int64 = 0, cost: Double?
            for row in rows {
                tokens += row.point.tokens
                if let model = row.point.model { modelTokens[model, default: 0] += row.point.tokens }
                if let usd = row.point.costUSD { cost = (cost ?? 0) + usd }
            }
            let id = key.provider == "codex" ? key.id : key.provider + ":" + key.id
            return UsageDaySession(
                id: id, service: key.provider, accountID: key.account,
                threadID: key.provider == "codex" ? String(key.id.dropFirst(6)) : nil,
                project: rows.first?.point.project ?? "Unknown project",
                model: modelTokens.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key,
                start: rows.compactMap(\.start).min(), tokens: tokens, costUSD: cost)
        }.sorted { ($1.tokens, $0.id) < ($0.tokens, $1.id) }
    }

    /// `<ISO timestamp>:<total>`: the date before the last colon.
    static func firstEventDate(_ event: String) -> Date? {
        guard let colon = event.lastIndex(of: ":") else { return nil }
        let text = String(event[..<colon])
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }


    /// Saved native profile folders, keyed by the stable account IDs used by the ledger.
    public static func claudeProfileHomes(accounts: [AccountRecord]) -> [String: URL] {
        // The in-place `~/.claude` account is skipped: every profile's shared history lives there.
        Dictionary(uniqueKeysWithValues: accounts.filter {
            $0.identity.providerID == .claudeCode && $0.home.lastPathComponent != ".claude"
        }.map {
            ($0.id.uuidString.lowercased(), $0.home)
        })
    }

    /// Days since 1970-01-01 of a `yyyy-MM-dd` string (UTC).
    static func epochDay(_ day: String) -> Int? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return Int((date.timeIntervalSince1970 / 86_400).rounded())
    }
}
