import Foundation

/// How often one account's usage is read on its own: once a minute as a rule, sooner while a limit is being
/// used up fast, and less often while its numbers stand still.
public struct UsageRefreshPace: Equatable, Sendable {
    public static let fast: TimeInterval = 30
    public static let normal: TimeInterval = 60
    public static let slow: TimeInterval = 2 * 60
    public static let still: TimeInterval = 5 * 60
    /// A rise this steep empties a five-hour window well before it resets.
    static let fastPercentPerHour = 30.0

    private var used: [String: Double] = [:]
    private var money: [Double?] = []
    private var changedAt: Date?
    private var rising = false
    /// Start of the latest read, automatic or asked for.
    public private(set) var startedAt: Date?

    public init() {}

    public mutating func started(at now: Date = Date()) { startedAt = now }

    /// Takes the numbers of a successful read. Only used shares, spend and balance count: reset times and
    /// text rows can move on their own.
    public mutating func record(_ windows: [UsageWindow], cost: UsageCost? = nil, at now: Date = Date()) {
        let next = Dictionary(windows.compactMap { window in window.usedPercent.map { (window.id, $0) } },
                              uniquingKeysWith: max)
        let spent = [cost?.used, cost?.balance]
        if let changedAt {
            guard next != used || spent != money else { return }
            let hours = max(now.timeIntervalSince(changedAt), Self.fast) / 3600
            rising = next.contains { id, percent in
                used[id].map { (percent - $0) / hours >= Self.fastPercentPerHour } ?? false
            }
        }
        (used, money, changedAt) = (next, spent, now)
    }

    /// The wait the numbers call for, before any provider limit.
    public func interval(at now: Date = Date()) -> TimeInterval {
        guard let changedAt else { return Self.normal }
        let unchanged = now.timeIntervalSince(changedAt)
        // Whole percents move in steps, so a fast pace outlasts the gap between two of them.
        if rising && unchanged < 3 * 60 { return Self.fast }
        if unchanged < 10 * 60 { return Self.normal }
        return unchanged < 30 * 60 ? Self.slow : Self.still
    }

    /// The shortest wait between two automatic reads that a provider's request limits allow. Claude Code's
    /// ten minutes is enforced by its own reader (`ClaudeCodeProfiles.usageInterval`), which answers from
    /// its saved result in between.
    public static func floor(_ id: ProviderID) -> TimeInterval {
        switch id.rawValue {
        // OpenAI's Codex CLI reads these limits every 60 s, and every 30 s from 75% used
        // (openai/codex, codex-rs/tui/src/chatwidget/rate_limits.rs).
        case "codex": fast
        // Tavily's usage endpoint allows ten requests per ten minutes; this leaves half for manual ones.
        case "tavily": 2 * 60
        // Doubao's check is itself a model request, and AWS bills Bedrock's metric queries.
        case "doubao", "bedrock": 5 * 60
        // No published figure: never faster than once a minute. A 429 and its Retry-After still apply.
        default: normal
        }
    }

    /// The popover can skip the adaptive wait, but never the provider's minimum interval.
    public func allows(_ id: ProviderID, at now: Date = Date()) -> Bool {
        startedAt.map { now >= $0.addingTimeInterval(Self.floor(id)) } ?? true
    }

    /// Idle accounts fall back to one read per minute. Only a provider limit can extend that wait.
    public func nextRead(_ id: ProviderID, at now: Date = Date()) -> Date? {
        let wait = max(Self.floor(id), min(Self.normal, interval(at: now)))
        return startedAt?.addingTimeInterval(wait)
    }

    /// True when a timer tick should read this account.
    public func isDue(_ id: ProviderID, at now: Date = Date()) -> Bool {
        nextRead(id, at: now).map { now >= $0 } ?? true
    }
}
