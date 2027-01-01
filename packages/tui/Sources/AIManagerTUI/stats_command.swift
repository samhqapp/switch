import AIManagerCore
import Foundation
import SwitchAppModel

struct StatsCommand {
    enum Period: String, Encodable {
        case today, week, month, year, all

        func start(through end: Date, format: ISO8601DateFormatter) -> String {
            guard let span = UsagePeriod(rawValue: rawValue) else { return "1970-01-01" }
            return format.string(from: end.addingTimeInterval(-86_400 * Double(span.days - 1)))
        }
    }

    struct Report: Encodable {
        struct Coverage: Encodable {
            let from: String
            let through: String
            let provider: String?
            let timeZone = "UTC"
        }

        let period: Period
        let coverage: Coverage
        let scanCompletedAt: Date?
        let stale: Bool
        let missing: Bool
        let records: [UsageRecord]

        func json() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }

    let paths: ManagerPaths
    let period: Period
    let provider: String?
    let indexed: Bool
    let live: Bool
    let maxAge: Int

    init(_ input: CommandLineInput) throws {
        var args = input.values.makeIterator()
        var seen = Set<String>()
        var options = [String: String]()
        while let flag = args.next() {
            guard seen.insert(flag).inserted else { throw CLIError.exit(2, "Pass \(flag) only once.") }
            switch flag {
            case "--json", "--indexed", "--live": break
            case "--max-age", "--period", "--provider":
                guard let value = args.next(), !value.isEmpty, !value.hasPrefix("-") else {
                    throw CLIError.exit(2, "\(flag) needs a value.")
                }
                options[flag] = value
            default: throw CLIError.exit(2, "Unexpected stats argument '\(flag)'. Run switch help.")
            }
        }
        guard input.json else { throw CLIError.exit(2, "stats requires --json.") }
        guard seen.intersection(["--indexed", "--live", "--max-age"]).count <= 1 else {
            throw CLIError.exit(2, "Choose only one of --indexed, --live, or --max-age.")
        }
        guard let age = Int(options["--max-age"] ?? "300"), age >= 0 else {
            throw CLIError.exit(2, "--max-age must be a nonnegative integer in seconds.")
        }
        guard let period = Period(rawValue: options["--period"] ?? "week") else {
            throw CLIError.exit(2, "Period must be today, week, month, year, or all.")
        }
        paths = input.paths
        self.period = period
        provider = options["--provider"]
        indexed = seen.contains("--indexed")
        live = seen.contains("--live")
        maxAge = age
    }

    static func importAnalysis(_ input: CommandLineInput) async throws {
        guard input.values.count == (input.json ? 3 : 2), input.values.first == "import",
              !input.values[1].isEmpty, !input.values[1].hasPrefix("-"),
              !input.json || input.values.last == "--json" else {
            throw CLIError.exit(2, "Run switch stats import <usage_analysis.sqlite> [--json].")
        }
        let result = try await ledger(at: input.paths).importUsageAnalysis(
            from: URL(fileURLWithPath: input.values[1]), home: input.paths.userHome)
        if input.json {
            print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
        } else {
            print("Matched \\(result.projectMappings) project mappings. Added \\(result.zcodeRequests) ZCode requests "
                + "and \\(result.continueEvents) Continue events. Skipped \\(result.duplicates) duplicates "
                + "and \\(result.skipped) invalid or empty events.")
        }
    }

    // AccountManager sets up provider stores. Neither indexed reads nor imports need them.
    private static func ledger(at paths: ManagerPaths) throws -> CodexUsageStatisticsCache {
        try CodexUsageStatisticsCache(
            databaseURL: paths.applicationSupport.appending(path: "cache/account-usage.sqlite"),
            activityDatabaseURL: paths.applicationSupport.appending(path: "activity/daily.sqlite"))
    }

    func report() async throws -> Report {
        let ledger = try Self.ledger(at: paths)
        return try await report(ledger: ledger) {
            let manager = try AccountManager(paths: paths)
            let sources = UsageHistorySourceList.make(
                paths: paths, accounts: try await manager.status().accounts,
                historyAccounts: try await manager.usageHistoryAccounts(), ledger: ledger, providerUsage: [:])
            await sources.claude?.setProfileHomes(Array(sources.claudeHomes.values))
            try await UsageHistory.ingestNative(sources, into: ledger, now: Date())
        }
    }

    func report(ledger: CodexUsageStatisticsCache, now: () -> Date = { Date() },
                refresh: () async throws -> Void) async throws -> Report {
        var completed = try await ledger.usageScanCompletedAt()
        var end = now()
        var stale = completed.map { end < $0 || end.timeIntervalSince($0) >= Double(maxAge) } ?? true
        if !indexed && (live || stale) {
            try await refresh()
            try Task.checkCancellation()
            end = now()
            try await ledger.markUsageScanCompleted(at: end)
            completed = end
            stale = false
        }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withFullDate]
        format.timeZone = TimeZone(secondsFromGMT: 0)
        let from = period.start(through: end, format: format)
        let through = format.string(from: end)
        let records = try await ledger.usageRecords(from: from, through: through, provider: provider)
        return Report(period: period, coverage: .init(from: from, through: through, provider: provider),
                      scanCompletedAt: completed, stale: stale, missing: completed == nil, records: records)
    }
}
