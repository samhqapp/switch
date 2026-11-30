import Foundation

// Local Droid (Factory) usage: `sessions/<working folder>/<uuid>.settings.json` keeps one set of
// token totals for each session. `tokenUsage` is the session's own total; `inclusiveTokenUsage` adds
// its child sessions, which have files of their own, so only `tokenUsage` is read. Thinking tokens
// are part of the output tokens (never larger in any real file), so they are not added again.

public struct DroidSession: Equatable, Sendable {
    /// The file name's UUID.
    public var id: String
    /// The working folder from the paired `.jsonl` first line, else the decoded folder name.
    public var project: String
    public var model: String?
    /// When the session was last active: its settings file's modification date.
    public var modified: Date
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    var reported: TokenUsageCounts = .init()

    public var tokens: Int64 { Int64(input) + Int64(output) + Int64(cacheRead) + Int64(cacheWrite) }
}

/// Shared by the activity card, Overview and the day sheet.
public actor DroidSessionScanner {
    private var cache = DroidUsage.FileCache()
    var settingsReads: Int { cache.settingsReads }
    var projectReads: Int { cache.projectReads }
    var cachedFiles: Int { cache.count }

    public init() {}

    public func sessions(in root: URL, from: Date, to: Date = .distantFuture) -> [DroidSession] {
        cache.sessions(in: root, from: from, to: to)
    }
}

public enum DroidUsage {
    /// Settings files larger than this are skipped (a real one is tens of kilobytes).
    static let maxFileBytes = 5_000_000
    private static let suffix = ".settings.json"

    /// `~/.factory/sessions` of a Droid home.
    public static func sessionsFolder(droidHome: URL) -> URL {
        droidHome.appending(path: "sessions", directoryHint: .isDirectory)
    }

    /// Sessions last active in `[from, to)`. Unreadable, oversized, or token-less files are skipped.
    public static func sessions(in root: URL, from: Date, to: Date = .distantFuture) -> [DroidSession] {
        var cache = FileCache()
        return cache.sessions(in: root, from: from, to: to)
    }

    fileprivate struct FileCache {
        private struct Stamp: Equatable {
            static let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
            let modified: Date
            let size: Int

            init?(_ url: URL) {
                guard var values = try? url.resourceValues(forKeys: Self.keys) else { return nil }
                if values.isSymbolicLink == true {
                    guard let target = try? url.resolvingSymlinksInPath().resourceValues(forKeys: Self.keys) else { return nil }
                    values = target
                }
                guard values.isRegularFile == true, let modified = values.contentModificationDate,
                      let size = values.fileSize else { return nil }
                self.modified = modified
                self.size = size
            }
        }

        private struct Entry {
            var settings: Stamp
            var log: Stamp?
            var session: DroidSession?
        }

        private var files: [String: Entry] = [:]
        var count: Int { files.count }
        private(set) var settingsReads = 0
        private(set) var projectReads = 0

        mutating func sessions(in root: URL, from: Date, to: Date) -> [DroidSession] {
            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(Stamp.keys)) else { return [] }
            var found: [DroidSession] = []
            // Only files inside the requested range stay cached; older ones are evicted.
            var seen = Set<String>()
            for case let url as URL in walker where url.lastPathComponent.hasSuffix(suffix) {
                guard let stamp = Stamp(url), stamp.size <= maxFileBytes else { continue }
                let path = url.path
                guard stamp.modified >= from, stamp.modified < to else { continue }
                seen.insert(path)
                let id = String(url.lastPathComponent.dropLast(suffix.count))
                let log = url.deletingLastPathComponent().appending(path: id + ".jsonl")
                var logStamp = Stamp(log)
                let previous = files[path]
                var session: DroidSession?
                if let previous, previous.settings == stamp {
                    session = previous.session
                } else {
                    settingsReads += 1
                    guard let data = try? Data(contentsOf: url) else { continue }
                    session = parse(data, id: id, modified: stamp.modified)
                }
                if var parsed = session {
                    if let previous, let project = previous.session?.project, previous.log == logStamp {
                        parsed.project = project
                    } else {
                        if logStamp != nil { projectReads += 1 }
                        if logStamp != nil, let project = try? project(log: log) {
                            parsed.project = project
                        } else {
                            parsed.project = projectFolder(url)
                            logStamp = nil // Retry when a previously unreadable transcript becomes readable.
                        }
                    }
                    session = parsed
                    found.append(parsed)
                }
                files[path] = Entry(settings: stamp, log: logStamp, session: session)
            }
            files = files.filter { seen.contains($0.key) }
            return found
        }
    }

    private static func parse(_ data: Data, id: String, modified: Date) -> DroidSession? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let session = parse(object, id: id, modified: modified), session.tokens > 0 else { return nil }
        return session
    }

    private static func parse(_ object: [String: Any], id: String, modified: Date) -> DroidSession? {
        guard let usage = object["tokenUsage"] as? [String: Any] else { return nil }
        func count(_ key: String) -> Int64? {
            guard let number = usage[key] as? NSNumber, !JSON.isBoolean(number) else { return nil }
            return max(number.int64Value, 0)
        }
        var counts = TokenUsageCounts(input: count("inputTokens"), output: count("outputTokens"),
            cacheRead: count("cacheReadTokens"), cacheWrite: count("cacheCreationTokens"))
        guard [counts.input, counts.output, counts.cacheRead, counts.cacheWrite].contains(where: { $0 != nil }) else { return nil }
        counts.total = counts.displayedTotal
        let session = DroidSession(
            id: id, project: "", model: (object["model"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            modified: modified, input: Int(counts.input ?? 0), output: Int(counts.output ?? 0),
            cacheRead: Int(counts.cacheRead ?? 0), cacheWrite: Int(counts.cacheWrite ?? 0), reported: counts)
        return session
    }

    static func ledgerSession(_ settings: URL, modified: Date) throws -> DroidSession? {
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        let id = String(settings.lastPathComponent.dropLast(suffix.count))
        guard var session = parse(object, id: id, modified: modified) else { return nil }
        let log = settings.deletingLastPathComponent().appending(path: id + ".jsonl")
        session.project = (try? project(log: log)) ?? projectFolder(settings)
        return session
    }

    /// The first line of the paired `.jsonl` holds `cwd`; only its first 64 KB are read. Without it,
    /// the folder name (the path with `/` written as `-`) stands in.
    private static func project(log: URL) throws -> String {
        if let cwd = try header(log: log)?["cwd"] as? String, !cwd.isEmpty { return cwd }
        return projectFolder(log)
    }

    /// The Factory organization the session was started in, from the same first line.
    static func organization(log: URL) -> String? {
        (try? header(log: log))?["organizationId"] as? String
    }

    private static func header(log: URL) throws -> [String: Any]? {
        let handle = try FileHandle(forReadingFrom: log)
        defer { try? handle.close() }
        guard let head = try handle.read(upToCount: 65_536),
              let line = head.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first,
              let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              object["type"] as? String == "session_start" else { return nil }
        return object
    }

    private static func projectFolder(_ file: URL) -> String {
        let name = file.deletingLastPathComponent().lastPathComponent
        return name.hasPrefix("-") ? name.replacingOccurrences(of: "-", with: "/") : (name.isEmpty ? "Unknown project" : name)
    }

    /// Estimated USD at the model's catalog rate; nil for an unknown model.
    static func cost(_ session: DroidSession, table: inout ModelRateTable) -> Double? {
        guard let model = session.model, let rate = table.resolve(model) else { return nil }
        return rate.cost(input: session.input, output: session.output, cacheRead: session.cacheRead,
                         cacheWrite5m: session.cacheWrite, cacheWrite1h: 0, fast: false)
    }

    /// One entry per local calendar day (`calendar`) with usage, oldest first, for the activity panel.
    /// ponytail: a session's tokens all land on its last-active day (Droid stores per-session totals
    /// only); split by message timestamps if multi-day sessions skew the chart.
    public static func daily(
        _ sessions: [DroidSession], rates: [String: ModelRate], calendar: Calendar = .current
    ) -> [ClaudeDailyCost] {
        var table = ModelRateTable(rates)
        var days: [String: ClaudeDailyCost] = [:]
        for session in sessions {
            let parts = calendar.dateComponents([.year, .month, .day], from: session.modified)
            let key = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            var day = days[key] ?? ClaudeDailyCost(date: key)
            day.inputTokens += session.input
            day.outputTokens += session.output
            day.cacheReadTokens += session.cacheRead
            day.cacheWriteTokens += session.cacheWrite
            if let cost = cost(session, table: &table) {
                day.costUSD = (day.costUSD ?? 0) + cost
            } else if let model = session.model, !day.unpricedModels.contains(model) {
                day.unpricedModels.append(model)
            }
            days[key] = day
        }
        return days.values.sorted { $0.date < $1.date }.map { var day = $0; day.unpricedModels.sort(); return day }
    }
}
