import Foundation

/// Exclusive token classes. A missing counter differs from a reported zero.
public struct TokenUsageCounts: Codable, Equatable, Sendable {
    public var input: Int64?
    public var output: Int64?
    public var cacheRead: Int64?
    public var cacheWrite: Int64?
    public var total: Int64?
    /// The source's input counter before removing cache subsets, when it reports one.
    public var reportedInput: Int64?

    public init(
        input: Int64? = nil, output: Int64? = nil, cacheRead: Int64? = nil,
        cacheWrite: Int64? = nil, total: Int64? = nil, reportedInput: Int64? = nil
    ) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.total = total
        self.reportedInput = reportedInput
    }

    /// Summing a missing class into a known class would mislabel the result as complete.
    public func combined(with other: Self) -> Self {
        func sum(_ lhs: Int64?, _ rhs: Int64?) -> Int64? {
            guard let lhs, let rhs else { return nil }
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? nil : sum
        }
        return .init(
            input: sum(input, other.input), output: sum(output, other.output),
            cacheRead: sum(cacheRead, other.cacheRead), cacheWrite: sum(cacheWrite, other.cacheWrite),
            total: sum(total, other.total), reportedInput: sum(reportedInput, other.reportedInput))
    }

    var displayedTotal: Int64 {
        if let total { return total }
        let classes = reportedInput.map { [$0, output] } ?? [input, output, cacheRead, cacheWrite]
        return classes.compactMap { $0 }.reduce(0) { sum, next in
            let (value, overflow) = sum.addingReportingOverflow(next)
            return overflow ? Int64.max : value
        }
    }
}

public struct TokenUsageRow: Codable, Equatable, Sendable {
    public var day: String
    public var model: String?
    public var project: String?
    public var counts: TokenUsageCounts
    public var costUSD: Double?
    public var coverage: String
    public var eventID: String?
    public var quarter: Int64?
    public var sessionID: String?
    public var start: Date?

    public init(
        day: String, model: String? = nil, project: String? = nil, counts: TokenUsageCounts,
        costUSD: Double? = nil, coverage: String = "utc", eventID: String? = nil,
        quarter: Int64? = nil, sessionID: String? = nil, start: Date? = nil
    ) {
        self.day = day
        self.model = model
        self.project = project
        self.counts = counts
        self.costUSD = costUSD
        self.coverage = coverage
        self.eventID = eventID
        self.quarter = quarter
        self.sessionID = sessionID
        self.start = start
    }
}

public struct TokenUsageCursor: Equatable, Sendable {
    public var size: Int64
    public var modified: Date
    public var offset: Int64
    public var version: Int
    public var boundary: String?
    public var state: Data?

    public init(
        size: Int64, modified: Date, offset: Int64, version: Int = 1,
        boundary: String? = nil, state: Data? = nil
    ) {
        self.size = size
        self.modified = modified
        self.offset = offset
        self.version = version
        self.boundary = boundary
        self.state = state
    }
}

public struct TokenUsageSourceUpdate: Sendable {
    public let accountID: String?
    public let source: String
    public let rows: [TokenUsageRow]
    public let cursor: TokenUsageCursor
    public let previous: TokenUsageCursor?
    public let append: Bool
    /// With `append`: a row whose event is already saved replaces it instead of being skipped (a record that grew).
    public let replaceEvents: Bool

    public init(
        accountID: String?, source: String, rows: [TokenUsageRow],
        cursor: TokenUsageCursor, previous: TokenUsageCursor?, append: Bool = false, replaceEvents: Bool = false
    ) {
        self.accountID = accountID
        self.source = source
        self.rows = rows
        self.cursor = cursor
        self.previous = previous
        self.append = append
        self.replaceEvents = replaceEvents
    }
}
