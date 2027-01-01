import Foundation

/// A complete replacement per installation. Never copy the activity database or its sidecars.
public struct CloudStats: Codable, Equatable, Sendable {
    public struct Daily: Codable, Equatable, Sendable {
        public let day: String
        public let provider: String
        public let model: String?
        public var tokens: Int64
        public var knownCostUSD: Double?
    }

    private struct Key: Hashable {
        let day: String
        let provider: String
        let model: String?
    }

    public let version: Int
    public let daily: [Daily]

    // Reject paths, addresses and free text in custom model labels.
    private static func label(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 128,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45, 46, 58, 95].contains($0) }) else { return nil }
        return value
    }

    public init(records: [UsageRecord]) throws {
        version = 1
        var totals: [Key: Daily] = [:]
        for record in records where record.tokensForTotal != 0 || record.costForTotalUSD != nil {
            guard CodexUsageStatisticsCache.validDay(record.day) else { throw CocoaError(.fileReadCorruptFile) }
            let key = Key(day: record.day, provider: Self.label(record.provider) ?? "other",
                          model: record.model.flatMap(Self.label))
            var row = totals[key] ?? Daily(day: key.day, provider: key.provider, model: key.model, tokens: 0)
            let sum = row.tokens.addingReportingOverflow(record.tokensForTotal)
            guard !sum.overflow else { throw CocoaError(.fileReadCorruptFile) }
            row.tokens = sum.partialValue
            if let cost = record.costForTotalUSD { row.knownCostUSD = (row.knownCostUSD ?? 0) + cost }
            totals[key] = row
        }
        daily = totals.values.sorted { ($0.day, $0.provider, $0.model ?? "") < ($1.day, $1.provider, $1.model ?? "") }
    }

    @discardableResult
    public func publish(to drive: URL, installation: UUID, enabled: () -> Bool) throws -> Bool {
        guard enabled(), !daily.isEmpty else { return false }
        let fm = FileManager.default
        guard (try drive.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else {
            throw CocoaError(.fileNoSuchFile)
        }
        let folder = drive.appending(path: "Switch", directoryHint: .isDirectory)
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        guard folder.resolvingSymlinksInPath().path == drive.resolvingSymlinksInPath().appending(path: "Switch").path
        else { throw CocoaError(.fileWriteNoPermission) }
        let file = folder.appending(path: "usage_\(installation.uuidString).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(self)
        if fm.fileExists(atPath: file.path) {
            guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
            else { throw CocoaError(.fileWriteNoPermission) }
            let previous = try Data(contentsOf: file)
            if previous == bytes { return false }
            let prior = try JSONDecoder().decode(Self.self, from: previous)
            guard prior.version == version, Set(prior.daily.map(\.day)).isSubset(of: Set(daily.map(\.day)))
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        guard enabled(), !Task.isCancelled else { return false }
        try bytes.write(to: file, options: .atomic)
        return true
    }
}
