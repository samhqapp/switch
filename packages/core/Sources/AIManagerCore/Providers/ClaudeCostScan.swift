import Foundation

// Local Claude Code cost scan: reads `projects/**/*.jsonl` session logs, dedupes replayed
// lines, buckets tokens by local day, and prices them from the LiteLLM catalog. Ported from
// OpenUsage's ClaudeLogUsageScanner and ModelPricing, trimmed to one root list and one cache file.

// MARK: - Pricing

/// Per-million-token USD rates for one model.
public struct ModelRate: Codable, Equatable, Sendable {
    public var inputPerMillion: Double
    public var outputPerMillion: Double
    public var cacheWritePerMillion: Double
    public var cacheReadPerMillion: Double
    /// Rates for a request whose prompt exceeds 200k tokens; the whole request is billed at them.
    public var inputAbove200k: Double?
    public var outputAbove200k: Double?
    public var cacheWriteAbove200k: Double?
    public var cacheReadAbove200k: Double?
    /// Multiplier for `speed: "fast"` requests.
    public var fastMultiplier: Double

    static let longContextThreshold = 200_000

    /// A missing cache write rate is 1.25x input; a missing cache read rate is 0.1x input.
    public init(input: Double, output: Double, cacheWrite: Double? = nil, cacheRead: Double? = nil,
                inputAbove200k: Double? = nil, outputAbove200k: Double? = nil,
                cacheWriteAbove200k: Double? = nil, cacheReadAbove200k: Double? = nil,
                fastMultiplier: Double = 1) {
        inputPerMillion = input
        outputPerMillion = output
        cacheWritePerMillion = cacheWrite ?? input * 1.25
        cacheReadPerMillion = cacheRead ?? input * 0.1
        self.inputAbove200k = inputAbove200k
        self.outputAbove200k = outputAbove200k
        self.cacheWriteAbove200k = cacheWriteAbove200k
        self.cacheReadAbove200k = cacheReadAbove200k
        self.fastMultiplier = fastMultiplier
    }

    /// USD for one request. 1-hour cache writes bill at 2x the input rate.
    func cost(input: Int, output: Int, cacheRead: Int, cacheWrite5m: Int, cacheWrite1h: Int,
              fast: Bool, longContext: Bool? = nil) -> Double {
        let long = longContext ?? (input + cacheRead + cacheWrite5m + cacheWrite1h > Self.longContextThreshold)
        func pick(_ base: Double, _ above: Double?) -> Double { long ? (above ?? base) : base }
        let inputRate = pick(inputPerMillion, inputAbove200k)
        let total = Double(input) * inputRate
            + Double(output) * pick(outputPerMillion, outputAbove200k)
            + Double(cacheRead) * pick(cacheReadPerMillion, cacheReadAbove200k)
            + Double(cacheWrite5m) * pick(cacheWritePerMillion, cacheWriteAbove200k)
            + Double(cacheWrite1h) * inputRate * 2
        return total / 1_000_000 * (fast ? fastMultiplier : 1)
    }

    /// Reads LiteLLM `model_prices_and_context_window.json`. Entries need numeric input and
    /// output costs; per-token costs become per-million rates.
    public static func catalog(from data: Data) -> [String: ModelRate] {
        PricingCatalog(data).rates
    }
}

struct PricingCatalog: Sendable {
    private(set) var rates: [String: ModelRate] = [:]
    private var explicitReads = Set<String>()
    private var openAI = [String]()

    init(_ data: Data) {
        guard data.count <= 32 * 1_024 * 1_024,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        func rate(_ entry: [String: Any], _ key: String) -> Double? {
            guard let number = entry[key] as? NSNumber, !JSON.isBoolean(entry[key]) else { return nil }
            let value = number.doubleValue * 1_000_000
            return value.isFinite && value >= 0 ? value : nil
        }
        for (name, value) in root {
            guard let entry = value as? [String: Any],
                  let input = rate(entry, "input_cost_per_token"),
                  let output = rate(entry, "output_cost_per_token") else { continue }
            let fast = ((entry["provider_specific_entry"] as? [String: Any])?["fast"] as? NSNumber)?.doubleValue
            let read = rate(entry, "cache_read_input_token_cost")
            if let read, read > 0 { explicitReads.insert(name) }
            if entry["litellm_provider"] as? String == "openai" { openAI.append(name) }
            rates[name] = ModelRate(
                input: input, output: output,
                cacheWrite: rate(entry, "cache_creation_input_token_cost"),
                cacheRead: read,
                inputAbove200k: rate(entry, "input_cost_per_token_above_200k_tokens"),
                outputAbove200k: rate(entry, "output_cost_per_token_above_200k_tokens"),
                cacheWriteAbove200k: rate(entry, "cache_creation_input_token_cost_above_200k_tokens"),
                cacheReadAbove200k: rate(entry, "cache_read_input_token_cost_above_200k_tokens"),
                fastMultiplier: fast.flatMap { $0 >= 1 && $0.isFinite ? $0 : nil } ?? 1)
        }
    }

    func codexPrice(_ model: String) -> CodexAPIPrice? {
        guard !model.isEmpty else { return nil }
        for key in [model, "openai/\(model)"] + openAI.filter({ $0.hasSuffix("/\(model)") }) {
            guard let rate = rates[key], rate.inputPerMillion > 0, rate.outputPerMillion > 0 else { continue }
            // Codex must not present Claude's inferred cache discount as a published price.
            return .init(model: model, inputPerMillion: rate.inputPerMillion,
                         cachedInputPerMillion: explicitReads.contains(key) ? rate.cacheReadPerMillion : nil,
                         outputPerMillion: rate.outputPerMillion)
        }
        return nil
    }
}

/// The parsed LiteLLM catalogue of each cache file, shared by every pricing source in the process.
/// The 5 MB file is parsed again only when its modification date or size changes.
enum PricingCatalogCache {
    struct Signature: Equatable, Sendable {
        let modified: Date
        let size: Int
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: (signature: Signature, catalog: PricingCatalog)] = [:]

    /// Read from the file system each time: `URL.resourceValues` can return cached values.
    static func signature(_ url: URL) -> Signature? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return Signature(modified: modified, size: size)
    }

    static func rates(at url: URL) -> [String: ModelRate]? {
        catalog(at: url)?.rates
    }

    static func catalog(at url: URL) -> PricingCatalog? {
        lock.withLock {
            guard let signature = signature(url) else { return nil }
            if let hit = entries[url.path], hit.signature == signature { return hit.catalog }
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
            let catalog = PricingCatalog(data)
            entries[url.path] = (signature, catalog)
            return catalog
        }
    }

    /// Seeds the cache after a fetch wrote the file, so no source parses it again.
    static func remember(_ catalog: PricingCatalog, at url: URL) {
        guard let signature = signature(url) else { return }
        lock.withLock { entries[url.path] = (signature, catalog) }
    }
}

/// Model name lookup over a catalog: exact, then the same name without provider prefix, date
/// suffix and version noise, then the longest key that matches at word boundaries.
struct ModelRateTable {
    private let rates: [String: ModelRate]
    private let byBase: [String: ModelRate]
    private let bases: [(base: String, rate: ModelRate)]
    private var memo: [String: ModelRate?] = [:]

    init(_ rates: [String: ModelRate]) {
        self.rates = rates
        // The shortest original key wins a base name (`claude-sonnet-4-5` over `bedrock/...`).
        var index: [String: (key: String, rate: ModelRate)] = [:]
        for (key, rate) in rates {
            let base = Self.baseName(key)
            if let current = index[base], (current.key.count, current.key) <= (key.count, key) { continue }
            index[base] = (key, rate)
        }
        byBase = index.mapValues(\.rate)
        bases = index.sorted { ($0.key.count, $1.key) > ($1.key.count, $0.key) }.map { ($0.key, $0.value.rate) }
    }

    mutating func resolve(_ model: String) -> ModelRate? {
        if let known = memo[model] { return known }
        let found = lookup(model)
        memo[model] = .some(found)
        return found
    }

    private func lookup(_ model: String) -> ModelRate? {
        if let exact = rates[model] { return exact }
        let base = Self.baseName(model)
        if let hit = byBase[base] { return hit }
        // `bases` runs longest key first, so the first boundary match is the longest.
        return bases.first { Self.contains(base, key: $0.base) || Self.contains($0.base, key: base) }?.rate
    }

    /// Lowercase, no provider prefix (`anthropic/`, `us.anthropic.`), no `[1m]`, `-v1:0` or
    /// date suffix, and `.` or `@` read as `-`.
    static func baseName(_ raw: String) -> String {
        var name = raw.lowercased()
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if let range = name.range(of: "anthropic.") { name = String(name[range.upperBound...]) }
        for pattern in [#"\[[^\]]*\]$"#, #"-v\d+(:\d+)?$"#, #"[-@]\d{8}$"#] {
            name = name.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return name.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "@", with: "-")
    }

    /// `key` inside `value` between non-alphanumerics, where the rest does not continue a numeric
    /// version: `claude-sonnet-4` matches `claude-sonnet-4-20250514` but not `claude-sonnet-4-5`.
    static func contains(_ value: String, key: String) -> Bool {
        let v = Array(value.utf8), k = Array(key.utf8)
        guard !k.isEmpty, k.count <= v.count else { return false }
        func alnum(_ b: UInt8) -> Bool { (48...57).contains(b) || (97...122).contains(b) || (65...90).contains(b) }
        for start in 0...(v.count - k.count) where v[start..<start + k.count].elementsEqual(k) {
            if start > 0, alnum(v[start - 1]) { continue }
            let rest = Array(v[(start + k.count)...])
            guard let first = rest.first else { return true }
            if alnum(first) { continue }
            guard let last = k.last, (48...57).contains(last), first == UInt8(ascii: "-") || first == UInt8(ascii: ".")
            else { return true }
            let digits = rest.dropFirst().prefix { (48...57).contains($0) }.count
            let after = rest.dropFirst(1 + digits).first
            if digits == 0 || (digits == 8 && after.map { !alnum($0) } ?? true) { return true }
        }
        return false
    }
}

/// Loads LiteLLM rates with the Codex price cache rules: one catalog URL, 24 h cache, and the
/// stale cache when the network fails. Pass the same `cacheURL` as `CodexAPIPricingResolver` to
/// share one file.
public actor ClaudePricingSource {
    public typealias Fetch = @Sendable (URL) async throws -> Data

    private let cacheURL: URL
    private let now: @Sendable () -> Date
    private let fetch: Fetch
    private var loaded: (rates: [String: ModelRate], at: Date)?
    private var failedAt: Date?
    /// A failed fetch is not retried for this long.
    static let retryAfter: TimeInterval = 30 * 60

    public init(cacheURL: URL, now: @escaping @Sendable () -> Date = { Date() },
                fetch: @escaping Fetch = { url in
                    let response = try await HTTP.send(url.absoluteString)
                    guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
                    return response.data
                }) {
        self.cacheURL = cacheURL
        self.now = now
        self.fetch = fetch
    }

    /// Rates LiteLLM may lack, at Anthropic's published prices (CodexBar 71c557860). A catalog entry wins.
    static let bundled: [String: ModelRate] = [
        "claude-mythos-5-2": ModelRate(input: 8, output: 40, cacheWrite: 10, cacheRead: 0.2),
    ]

    /// Never throws: returns the stale catalog, or only the bundled rates, when nothing is reachable.
    public func rates() async -> [String: ModelRate] {
        Self.bundled.merging(await catalogRates()) { _, catalog in catalog }
    }

    private func catalogRates() async -> [String: ModelRate] {
        let current = now()
        if let loaded, current.timeIntervalSince(loaded.at) < CodexAPIPricingResolver.cacheTTL { return loaded.rates }
        let modified = PricingCatalogCache.signature(cacheURL)?.modified
        if let modified, current.timeIntervalSince(modified) < CodexAPIPricingResolver.cacheTTL,
           let parsed = PricingCatalogCache.rates(at: cacheURL), !parsed.isEmpty {
            return remember(parsed, at: current)
        }
        if let failedAt, current.timeIntervalSince(failedAt) < Self.retryAfter {
            return loaded?.rates ?? PricingCatalogCache.rates(at: cacheURL) ?? [:]
        }
        do {
            let data = try await fetch(CodexAPIPricingResolver.catalogURL)
            let parsed = PricingCatalog(data)
            guard !parsed.rates.isEmpty else { throw URLError(.cannotParseResponse) }
            if store(data) { PricingCatalogCache.remember(parsed, at: cacheURL) }
            failedAt = nil
            return remember(parsed.rates, at: current)
        } catch {
            failedAt = current
            return loaded?.rates ?? PricingCatalogCache.rates(at: cacheURL) ?? [:]
        }
    }

    /// The closure form `ClaudeCostScanner` takes.
    public nonisolated func loader() -> @Sendable () async -> [String: ModelRate] {
        { await self.rates() }
    }

    private func remember(_ rates: [String: ModelRate], at date: Date) -> [String: ModelRate] {
        loaded = (rates, date)
        return rates
    }

    private func store(_ data: Data) -> Bool {
        try? FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: cacheURL, options: .atomic)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
        return true
    }
}

// MARK: - Scan

public struct ClaudeDailyCost: Codable, Equatable, Sendable {
    /// Local calendar day, yyyy-MM-dd.
    public var date: String
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    /// Sum of the priced share of the day; nil when nothing that day could be priced.
    public var costUSD: Double?
    /// Models with tokens that day that have no rate. Their cost is not in `costUSD`.
    public var unpricedModels: [String]

    public init(date: String, inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0,
                cacheWriteTokens: Int = 0, costUSD: Double? = nil, unpricedModels: [String] = []) {
        self.date = date
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.costUSD = costUSD
        self.unpricedModels = unpricedModels
    }
}

/// Transient fields needed while resolving one response.
struct ClaudeUsageEvent {
    var time: Date
    var input: Int
    var output: Int
    var cacheRead: Int
    var cacheWrite5m: Int
    var cacheWrite1h: Int
    var missingCache: Int
    var fast: Bool
    /// The line had a `speed` field (dedup tiebreaker).
    var hasSpeed: Bool
    var messageID: String?
    var requestID: String?
    var sidechain: Bool
    var costUSD: Double?
    /// Raw model name, `<synthetic>` included.
    var model: String?
    /// The line's `sessionId`. A response copied into another log keeps its own session.
    var session: String?
    /// The line's `cwd` while one file is parsed; the record keeps it per session instead. Never stored.
    var cwd: String?

    var total: Int { input + output + cacheRead + cacheWrite5m + cacheWrite1h }

}

/// Turns JSONL bytes into events. Owns its date formatters, so use one per scan.
struct ClaudeLogParser {
    static let maxLineBytes = 1_048_576
    private static let marker = Data(#""usage""#.utf8)
    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let plain = ISO8601DateFormatter()

    /// The first working directory a log names. Reads only the bytes up to that value.
    static func cwd(in data: Data) -> String? {
        guard let found = data.range(of: Data(#""cwd":""#.utf8)) else { return nil }
        var end = found.upperBound
        var escaped = false
        while end < data.endIndex, end - found.upperBound < 4_096 {
            if escaped { escaped = false } else if data[end] == 0x5C { escaped = true } else if data[end] == 0x22 { break }
            end += 1
        }
        guard end < data.endIndex, data[end] == 0x22 else { return nil }
        let quoted = Data([0x22]) + data[found.upperBound..<end] + Data([0x22])
        return (try? JSONSerialization.jsonObject(with: quoted, options: .fragmentsAllowed)) as? String
    }

    /// Read bounded chunks, discarding oversized lines until their next newline.
    func scan(_ url: URL, size: Int, resume: NativeLogReader.Resume?, digest: Bool,
              visit: (ClaudeUsageEvent) throws -> Void) throws -> (project: String?, offset: Int, digest: NativeLogDigest) {
        var cwdTail = Data(), project: String?
        let result = try NativeLogReader.read(url, size: size, resume: resume, limit: Self.maxLineBytes, digest: digest,
            chunk: { bytes in
                guard project == nil else { return }
                if !cwdTail.isEmpty { project = Self.cwd(in: cwdTail + bytes.prefix(4_104)) }
                if project == nil { project = Self.cwd(in: bytes) }
                if project == nil {
                    cwdTail = bytes.withUnsafeBytes { raw in
                        let count = min(raw.count, 4_104)
                        return Data(bytes: raw.baseAddress! + raw.count - count, count: count)
                    }
                }
            }, line: { bytes, _ in
                if bytes.range(of: Self.marker) != nil {
                    for event in parseLine(bytes) { try visit(event) }
                }
            })
        return (project, result.offset, result.digest)
    }

    func parseLine(_ line: Data) -> [ClaudeUsageEvent] {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let stamp = object["timestamp"] as? String,
              let time = fractional.date(from: stamp) ?? plain.date(from: stamp),
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              Self.isValid(object, message: message, usage: usage),
              let tokens = Self.tokens(usage) else { return [] }
        let model = message["model"] as? String
        var parent = ClaudeUsageEvent(
            time: time, input: tokens.input, output: tokens.output, cacheRead: tokens.cacheRead,
            cacheWrite5m: tokens.cw5m, cacheWrite1h: tokens.cw1h, missingCache: tokens.missingCache, fast: tokens.fast,
            hasSpeed: tokens.hasSpeed, messageID: message["id"] as? String,
            requestID: object["requestId"] as? String,
            sidechain: object["isSidechain"] as? Bool ?? false,
            costUSD: (object["costUSD"] as? NSNumber)?.doubleValue, model: model,
            session: object["sessionId"] as? String, cwd: (object["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        var events = [parent]
        // Advisor iterations are extra requests on their own model; other iterations are
        // already inside the parent totals.
        var advisor = 0
        for iteration in usage["iterations"] as? [[String: Any]] ?? []
        where iteration["type"] as? String == "advisor_message" {
            guard let name = iteration["model"] as? String, !name.isEmpty,
                  let t = Self.tokens(iteration) else { continue }
            parent.input = t.input; parent.output = t.output; parent.cacheRead = t.cacheRead
            parent.cacheWrite5m = t.cw5m; parent.cacheWrite1h = t.cw1h; parent.fast = t.fast
            parent.missingCache = t.missingCache
            parent.hasSpeed = t.hasSpeed; parent.costUSD = nil; parent.model = name
            parent.messageID = (message["id"] as? String).map { "\($0):advisor:\(advisor)" }
            events.append(parent)
            advisor += 1
        }
        return events
    }

    private static func tokens(_ usage: [String: Any])
        -> (input: Int, output: Int, cacheRead: Int, cw5m: Int, cw1h: Int, missingCache: Int, fast: Bool, hasSpeed: Bool)? {
        guard let input = usage["input_tokens"] as? NSNumber, let output = usage["output_tokens"] as? NSNumber
        else { return nil }
        let speed = usage["speed"] as? String
        if let speed, speed != "fast", speed != "standard" { return nil }
        var cw5m = 0, cw1h = 0
        if let split = usage["cache_creation"] as? [String: Any] {
            cw5m = (split["ephemeral_5m_input_tokens"] as? NSNumber)?.intValue ?? 0
            cw1h = (split["ephemeral_1h_input_tokens"] as? NSNumber)?.intValue ?? 0
        } else {
            cw5m = (usage["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
        }
        let split = usage["cache_creation"] as? [String: Any]
        let reportedWrite = usage["cache_creation_input_tokens"] is NSNumber ||
            (split?["ephemeral_5m_input_tokens"] is NSNumber && split?["ephemeral_1h_input_tokens"] is NSNumber)
        let missing = (usage["cache_read_input_tokens"] is NSNumber ? 0 : 1) + (reportedWrite ? 0 : 2)
        return (max(input.intValue, 0), max(output.intValue, 0),
                max((usage["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0, 0),
                max(cw5m, 0), max(cw1h, 0), missing, speed == "fast", speed != nil)
    }

    /// Claude never writes null into these fields, an empty id or model, or a non-semver version;
    /// a line that does comes from a foreign tool.
    private static func isValid(_ object: [String: Any], message: [String: Any], usage: [String: Any]) -> Bool {
        let nullable: [([String: Any], [String])] = [
            (object, ["cwd", "costUSD", "version", "sessionId", "requestId", "isApiErrorMessage"]),
            (message, ["id", "model"]),
            (usage, ["speed", "cache_read_input_tokens", "cache_creation_input_tokens"]),
        ]
        for (container, keys) in nullable where keys.contains(where: { container[$0] is NSNull }) { return false }
        if let version = object["version"] as? String,
           version.range(of: #"^\d+\.\d+\.\d"#, options: .regularExpression) == nil { return false }
        for value in [object["sessionId"], object["requestId"], message["id"], message["model"]] {
            if let text = value as? String, text.isEmpty { return false }
        }
        return true
    }
}

/// One UTC day of Claude Code usage for one model and project. `accountID` is set only when the
/// log file lives in a single account's own home (see `ClaudeCostScanner.history`).
public struct ClaudeHistoryRow: Equatable, Sendable {
    public var day: String
    public var model: String?
    public var project: String
    public var accountID: String?
    public var tokens: Int64
    public var inputTokens: Int64 = 0
    public var outputTokens: Int64 = 0
    public var cacheReadTokens: Int64 = 0
    public var cacheWriteTokens: Int64 = 0
    public var costUSD: Double?
}

public struct ClaudeSourceHistory: Sendable {
    public var path: String
    public var size: Int
    public var mtime: Double
    public var committedOffset: Int
    public var days: [ClaudeHistoryRow]
}

/// One Claude Code session (session ID and working directory) on one UTC day.
public struct ClaudeDaySession: Equatable, Sendable {
    public var sessionID: String
    public var project: String
    public var accountID: String?
    public var model: String?
    public var start: Date
    public var tokens: Int64
    public var costUSD: Double?
}

public actor ClaudeCostScanner {
    public typealias Pricing = @Sendable () async -> [String: ModelRate]

    private struct FileRecord: Codable {
        var size: Int
        var mtime: Double
        var offset: Int
        var digest: NativeLogDigest?
        var boundary: String?
        var calendarID: String
        var slotStart: Int
        var project: String?
        var cwds: [String: String]
        /// Fingerprints only select candidates. Equal fingerprints never decide that records match.
        var messages: Data
        var buckets: ClaudeBucketMap
        /// Winners for the last selection of files overlapping this one.
        var group: String?
        var groupBuckets: ClaudeBucketMap?
    }

    private struct Source {
        var file: Found
        var record: FileRecord
        var buckets: ClaudeBucketMap
        var groupPaths: [String]
        /// Set when only the links were read: the sessions of the sums left unopened.
        var sessions: Set<String>?
    }

    /// Saved beside a file's sums: what grouping, copy and project checks need, without opening them.
    private struct FileLinks: Codable {
        var offset: Int
        var digest: NativeLogDigest?
        var boundary: String?
        var calendarID: String
        var slotStart: Int
        var project: String?
        var cwds: [String: String]
        var messages: Data
        var sessions: Set<String>
        var group: String?
        var groupSessions: Set<String>?

        init(_ r: FileRecord) {
            (offset, digest, boundary, calendarID) = (r.offset, r.digest, r.boundary, r.calendarID)
            (slotStart, project, cwds, messages, group) = (r.slotStart, r.project, r.cwds, r.messages, r.group)
            sessions = Set(r.buckets.keys.compactMap(\.session))
            groupSessions = r.groupBuckets.map { Set($0.keys.compactMap(\.session)) }
        }

        func record(size: Int, mtime: Double) -> FileRecord {
            FileRecord(size: size, mtime: mtime, offset: offset, digest: digest, boundary: boundary,
                       calendarID: calendarID, slotStart: slotStart, project: project, cwds: cwds, messages: messages,
                       buckets: [:], group: group, groupBuckets: group == nil ? nil : [:])
        }
    }

    private var records: [String: FileRecord] = [:]
    private var pendingWrites = Set<String>()
    public func releaseCachedRecords() {
        records = records.filter { pendingWrites.contains($0.key) }
    }

    private var lastPruned: Double?
    private var lastScanDay: Int?
    private let rootProvider: @Sendable () -> [URL]
    private var profileHomes: [URL] = []
    private let cacheURL: URL?
    private var legacyCacheURLs: [URL]
    private let pricing: Pricing
    private let calendar: Calendar
    /// Files parsed (not served from the cache) over this scanner's life.
    private(set) var filesParsed = 0
    private(set) var cacheRecordsDecoded = 0

    public init(roots: [URL], cacheURL: URL?, legacyCacheURLs: [URL] = [],
                pricing: @escaping Pricing, calendar: Calendar = .current) {
        self.init(rootProvider: { roots }, cacheURL: cacheURL, legacyCacheURLs: legacyCacheURLs,
                  pricing: pricing, calendar: calendar)
    }

    public init(rootProvider: @escaping @Sendable () -> [URL] = { ClaudeCostScanner.defaultRoots() },
                cacheURL: URL?, legacyCacheURLs: [URL] = [],
                pricing: @escaping Pricing, calendar: Calendar = .current) {
        self.rootProvider = rootProvider
        self.cacheURL = cacheURL
        self.legacyCacheURLs = legacyCacheURLs
        self.pricing = pricing
        self.calendar = calendar
    }

    public static func cacheURL(in applicationSupport: URL) -> URL {
        applicationSupport.appending(path: "cache/claude-usage.sqlite")
    }

    public func setProfileHomes(_ homes: [URL]) {
        profileHomes = homes
    }

    /// `projects/` dirs of `$CLAUDE_CONFIG_DIR` (comma list), `$XDG_CONFIG_HOME/claude` and
    /// `~/.claude` that exist.
    public static func defaultRoots(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let paths = ProviderPaths(home: home, env: environment)
        var candidates = (paths.value("CLAUDE_CONFIG_DIR") ?? "").split(separator: ",")
            .map { URL(fileURLWithPath: $0.trimmingCharacters(in: .whitespaces)) }
        let xdg = paths.xdg("XDG_CONFIG_HOME", fallback: ".config")
        candidates += [xdg.appending(path: "claude", directoryHint: .isDirectory),
                       home.appending(path: ".claude", directoryHint: .isDirectory)]
        return candidates.compactMap(projectsDirectory)
    }

    /// The root itself, or its `projects/` child when it is a config dir.
    private static func projectsDirectory(_ root: URL) -> URL? {
        let inner = root.appending(path: "projects", directoryHint: .isDirectory)
        for url in [inner, root] where isDirectory(url) { return url }
        return nil
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// One entry per local day with usage in the last `days` days (today included), oldest first.
    public func daily(days: Int = 30, now: Date = Date()) async throws -> [ClaudeDailyCost] {
        let today = calendar.startOfDay(for: now)
        let since = calendar.date(byAdding: .day, value: -(max(days, 1) - 1), to: today) ?? today
        let sources = refresh(since: since.timeIntervalSince1970, now: now).sources
        var table = await rateTable(sources)
        struct Day { var sums = ClaudeBucketSum(); var cost: Double?; var unpriced = Set<String>() }
        var totals: [Double: Day] = [:]
        for source in sources {
            for (key, sum) in source.buckets where key.localDay >= since.timeIntervalSince1970 {
                var day = totals[key.localDay] ?? Day()
                day.sums.add(sum)
                if let cost = sum.cost(key, table: &table) { day.cost = (day.cost ?? 0) + cost }
                else if let model = key.model, sum.total > 0 { day.unpriced.insert(model) }
                totals[key.localDay] = day
            }
        }
        return totals.sorted { $0.key < $1.key }.map { start, day in
            let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: start))
            return ClaudeDailyCost(date: String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0),
                inputTokens: day.sums.input, outputTokens: day.sums.output, cacheReadTokens: day.sums.read,
                cacheWriteTokens: day.sums.write5m + day.sums.write1h, costUSD: day.cost,
                unpricedModels: day.unpriced.sorted())
        }
    }

    private func rateTable(_ sources: [Source]) async -> ModelRateTable {
        for source in sources where source.buckets.keys.contains(where: { !$0.carried && $0.model != nil && $0.model != "<synthetic>" }) {
            return ModelRateTable(await pricing())
        }
        return ModelRateTable([:])
    }

    public func history(days: Int = 365, now: Date = Date(),
                        account: (String) -> String? = { _ in nil }) async -> [ClaudeHistoryRow] {
        await historyWithSlots(days: days, now: now, account: account).days
    }

    private struct HistoryKey: Hashable {
        var day: Int
        var model: String?
        var project: String
        var account: String?
    }

    private struct HistoryTotal {
        var sum = ClaudeBucketSum()
        var cost: Double?

        mutating func add(_ incoming: ClaudeBucketSum, _ usd: Double?) {
            sum.add(incoming)
            if let usd { cost = (cost ?? 0) + usd }
        }
    }

    private static func rows(_ totals: [HistoryKey: HistoryTotal], slots: Bool) -> [ClaudeHistoryRow] {
        var names: [Int: String] = [:]
        return totals.map { key, value in
            let day = names[key.day] ?? (slots ? String(key.day) : utcDayName(key.day))
            names[key.day] = day
            let sum = value.sum
            return ClaudeHistoryRow(day: day, model: key.model, project: key.project, accountID: key.account,
                tokens: Int64(sum.total), inputTokens: Int64(sum.input), outputTokens: Int64(sum.output),
                cacheReadTokens: Int64(sum.read), cacheWriteTokens: Int64(sum.write5m + sum.write1h), costUSD: value.cost)
        }.sorted { ($0.day, $0.project, $0.model ?? "", $0.accountID ?? "") < ($1.day, $1.project, $1.model ?? "", $1.accountID ?? "") }
    }

    /// Identical dedup and project attribution for the ledger, the day chart and the recent slots.
    private func historyRows(days: Int, now: Date, perSource: Bool, account: (String) -> String?)
        async -> (days: [ClaudeHistoryRow], slots: [ClaudeHistoryRow], sources: [ClaudeSourceHistory], complete: Bool) {
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        let first = today - (max(days, 1) - 1)
        let (sources, complete) = refresh(since: Double(first) * 86_400, now: now)
        let cwds = sessionDirectories(sources)
        var table = await rateTable(sources)
        var daily: [HistoryKey: HistoryTotal] = [:], quarters: [HistoryKey: HistoryTotal] = [:]
        var rows: [ClaudeSourceHistory] = []
        for source in sources {
            let file = source.file, owner = account(file.path)
            let fallback = source.record.project ?? URL(fileURLWithPath: file.path).deletingLastPathComponent().lastPathComponent
            for (key, sum) in source.buckets where key.day >= first && key.model != "<synthetic>" && sum.total > 0 {
                let project = key.session.flatMap { cwds[$0] } ?? fallback
                var row = HistoryKey(day: key.day, model: key.model, project: project, account: owner)
                let usd = sum.cost(key, table: &table)
                daily[row, default: HistoryTotal()].add(sum, usd)
                if !perSource, let quarter = key.quarter, quarter >= (today - 1) * 96 {
                    row.day = quarter
                    quarters[row, default: HistoryTotal()].add(sum, usd)
                }
            }
            if perSource {
                rows.append(ClaudeSourceHistory(path: file.path, size: file.size, mtime: file.mtime,
                    committedOffset: source.record.offset, days: Self.rows(daily, slots: false)))
                daily.removeAll(keepingCapacity: true)
            }
        }
        return (Self.rows(daily, slots: false), Self.rows(quarters, slots: true), rows, complete)
    }

    public func sourceHistory(days: Int = 365, now: Date = Date(), account: (String) -> String? = { _ in nil })
        async throws -> [ClaudeSourceHistory] {
        let view = await historyRows(days: days, now: now, perSource: true, account: account)
        guard view.complete else { throw AIManagerError.operationFailed("Claude usage sources changed or could not be read. Retry the scan.") }
        return view.sources
    }

    public func historyWithSlots(days: Int = 365, now: Date = Date(), account: (String) -> String? = { _ in nil })
        async -> (days: [ClaudeHistoryRow], slots: [ClaudeHistoryRow]) {
        let view = await historyRows(days: days, now: now, perSource: false, account: account)
        return (view.days, view.slots)
    }

    /// Ingestion can finish after a metadata walk when the persistent cursor set has not changed.
    func ingest(into ledger: CodexUsageStatisticsCache, homes: [String: URL], now: Date) async throws {
        let provider = ProviderID.claudeCode.rawValue
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        let first = today - UsageHistory.windowDays + 1
        let since = Double(first) * 86_400
        let walked = discover()
        guard walked.complete else { throw CocoaError(.fileReadUnknown) }
        let files = walked.files.filter { $0.mtime >= since }
        let owners = homes.map { ($0.key, $0.value.resolvingSymlinksInPath().path + "/") }
        func owner(_ path: String) -> String? {
            let matches = owners.filter { path.hasPrefix($0.1) }
            guard matches.count == 1 else { return nil }
            var info = stat()
            return lstat(path, &info) == 0 && info.st_nlink == 1 ? matches[0].0 : nil
        }
        let claims = Dictionary(uniqueKeysWithValues: files.map { ($0.path, owner($0.path)) })
        let ownersKey = files.map { (claims[$0.path] ?? nil) ?? "" }.joined(separator: "\u{0}")
        let manifest = CoreSupport.digest(Data("\(today):\(Self.signature(files)):\(ownersKey)".utf8))
        if try await ledger.tokenCursor(provider: provider, source: NativeTokenIngest.manifestKey)?.boundary == manifest { return }
        let known = try await ledger.tokenCursors(provider: provider)
        let accounts = Dictionary(uniqueKeysWithValues: files.map { f in
            (f.path, NativeTokenIngest.observedOwner(path: f.path, claimed: claims[f.path] ?? nil, known: known))
        })
        struct Weight: Hashable {
            var members: [String]
            var bucket: ClaudeUsageBucket
            var unit: ClaudeBucketSum
        }
        var copies: [String: [Weight: [ClaudeCopyMember]]] = [:]
        let collect: CopyVisitor = { path, members, bucket, sum, id in
            var unit = sum
            unit.first = 0
            copies[path, default: [:]][Weight(members: members, bucket: bucket, unit: unit), default: []].append(id)
        }
        var (sources, complete) = refresh(since: since, now: now, copies: collect, linksOnly: true)
        guard complete, sources.map(\.file) == files else { throw AIManagerError.sourceChanged }
        var dirs = sessionDirectories(sources)
        func describe(_ source: Source) -> NativeTokenIngest.ClaudeFile {
            let url = URL(fileURLWithPath: source.file.path)
            let fallback = source.record.project ?? url.deletingLastPathComponent().lastPathComponent
            let sessions = (source.sessions ?? Set(source.buckets.keys.compactMap(\.session))).sorted()
            let attribution = sessions.map { dirs[$0] ?? fallback }
            let selection = source.groupPaths.count > 1 ? source.record.group ?? "" : ""
            let groupOwners = source.groupPaths.map { (accounts[$0] ?? nil) ?? "" }
            let context = CoreSupport.digest(Data(([String(today), selection, fallback] + groupOwners +
                attribution).joined(separator: "\u{0}").utf8))
            return NativeTokenIngest.ClaudeFile(path: source.file.path, size: source.file.size,
                modified: Date(timeIntervalSince1970: source.file.mtime), offset: source.record.offset,
                account: accounts[source.file.path] ?? nil, boundary: source.record.boundary,
                digest: source.record.digest?.full, context: context, parts: nil, copies: [])
        }
        // Open the sums of the files whose saved contribution no longer matches, and only those.
        var missing = false
        for index in sources.indices where sources[index].sessions != nil {
            let source = sources[index]
            if NativeTokenIngest.canReuse(describe(source), known: known) { continue }
            guard let record = savedRecord(source.file, group: source.record.group) else { missing = true; break }
            records[source.file.path] = record
            sources[index] = Source(file: source.file, record: record,
                buckets: record.group == nil ? record.buckets : record.groupBuckets ?? [:], groupPaths: source.groupPaths)
        }
        if missing {
            // Links without their sums: decode and regroup everything, as without links.
            copies = [:]
            (sources, complete) = refresh(since: since, now: now, copies: collect)
            guard complete, sources.map(\.file) == files else { throw AIManagerError.sourceChanged }
            dirs = sessionDirectories(sources)
        }
        var rates = await rateTable(sources)
        var result: [NativeTokenIngest.ClaudeFile] = []
        struct Key: Hashable {
            var members: [String]
            var session: String
            var project: String
            var model: String?
            var day: Int
            var quarter: Int64?
        }
        for source in sources {
            let url = URL(fileURLWithPath: source.file.path)
            let fallback = source.record.project ?? url.deletingLastPathComponent().lastPathComponent
            let session = url.deletingPathExtension().lastPathComponent
            var file = describe(source)
            if NativeTokenIngest.canReuse(file, known: known) {
                result.append(file)
                continue
            }
            var rows: [Key: TokenUsageRow] = [:]
            for (bucket, sum) in source.buckets where bucket.day >= first && bucket.model != "<synthetic>" && bucket.members == nil {
                let memberships = [source.file.path]
                let project = bucket.session.flatMap { dirs[$0] } ?? fallback
                var key = Key(members: memberships, session: bucket.session ?? session, project: project,
                              model: bucket.model, day: bucket.day, quarter: nil)
                let split = TokenUsageCounts(input: Int64(sum.input), output: Int64(sum.output),
                    cacheRead: bucket.missingCache & 1 == 0 ? Int64(sum.read) : nil,
                    cacheWrite: bucket.missingCache & 2 == 0 ? Int64(sum.write5m + sum.write1h) : nil, total: Int64(sum.total))
                let usd = sum.cost(bucket, table: &rates)
                let stamp = Date(timeIntervalSince1970: sum.first)
                func add(_ key: Key) {
                    if var row = rows[key] {
                        row.counts = row.counts.combined(with: split)
                        row.coverage = NativeTokenIngest.coverage(row.counts)
                        if let usd { row.costUSD = (row.costUSD ?? 0) + usd }
                        row.start = min(row.start ?? stamp, stamp)
                        rows[key] = row
                    } else {
                        rows[key] = TokenUsageRow(day: Self.utcDayName(key.day), model: key.model, project: key.project,
                            counts: split, costUSD: usd, coverage: NativeTokenIngest.coverage(split),
                            quarter: key.quarter, sessionID: key.session, start: stamp)
                    }
                }
                add(key)
                if let slot = bucket.quarter, slot >= (today - 1) * 96 {
                    key.quarter = Int64(slot)
                    add(key)
                }
            }
            let parts = Dictionary(grouping: rows, by: { $0.key.members }).mapValues { $0.map(\.value) }
            file.parts = parts
            if copies[file.path] == nil && source.buckets.keys.contains(where: { $0.members != nil }) {
                let paths = Set(source.groupPaths)
                _ = try build(files.filter { paths.contains($0.path) }, parser: ClaudeLogParser(), zone: source.record.calendarID,
                              slotStart: today - 1, copies: collect)
            }
            for (weight, ids) in copies[file.path] ?? [:] {
                let key = weight.bucket, unit = weight.unit
                guard key.day >= first, key.model != "<synthetic>" else { continue }
                let counts = TokenUsageCounts(input: Int64(unit.input), output: Int64(unit.output),
                    cacheRead: key.missingCache & 1 == 0 ? Int64(unit.read) : nil,
                    cacheWrite: key.missingCache & 2 == 0 ? Int64(unit.write5m + unit.write1h) : nil, total: Int64(unit.total))
                var row = TokenUsageRow(day: Self.utcDayName(key.day), model: key.model,
                    project: key.session.flatMap { dirs[$0] } ?? fallback, counts: counts,
                    costUSD: unit.cost(key, table: &rates), coverage: NativeTokenIngest.coverage(counts),
                    sessionID: key.session ?? session)
                var units = [row]
                if let slot = key.quarter, slot >= (today - 1) * 96 {
                    row.quarter = Int64(slot)
                    units.append(row)
                }
                file.copies.append(.init(members: weight.members, identities: ids, units: units))
            }
            result.append(file)
        }
        let sizes = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.size) })
        try await NativeTokenIngest.commitClaude(result, manifest: manifest, known: known, into: ledger, now: now) { probes in
            let parser = ClaudeLogParser()
            var matches: [String: Set<ClaudeCopyIdentity>] = [:]
            for (path, wanted) in probes {
                guard let size = sizes[path] else { continue }
                let byMessage = Dictionary(grouping: wanted, by: \.message)
                _ = try parser.scan(URL(fileURLWithPath: path), size: size, resume: nil, digest: false) { e in
                    guard let message = e.messageID else { return }
                    let id = ClaudeCopyIdentity(message: message, request: e.requestID, side: e.sidechain)
                    for prior in byMessage[id.message] ?? [] where prior.matches(id) {
                        matches[path, default: []].insert(prior)
                    }
                }
            }
            return matches
        }
    }

    private func sessionDirectories(_ sources: [Source]) -> [String: String] {
        var cwds: [String: String] = [:]
        for source in sources { cwds.merge(source.record.cwds) { first, _ in first } }
        return cwds
    }

    public func daySessions(day: String, account: (String) -> String? = { _ in nil }) async -> [ClaudeDaySession] {
        guard let epoch = UsageHistory.epochDay(day) else { return [] }
        let sources = refresh(since: Double(epoch) * 86_400, now: nil).sources
        let cwds = sessionDirectories(sources)
        var table = await rateTable(sources)
        struct Key: Hashable { var id: String; var project: String; var account: String? }
        struct Total { var usage = HistoryTotal(); var models: [String: Int] = [:] }
        var totals: [Key: Total] = [:]
        for source in sources {
            let url = URL(fileURLWithPath: source.file.path), owner = account(source.file.path)
            let project = source.record.project ?? url.deletingLastPathComponent().lastPathComponent
            for (key, sum) in source.buckets where key.day == epoch && key.model != "<synthetic>" && sum.total > 0 {
                let row = Key(id: key.session ?? url.deletingPathExtension().lastPathComponent,
                              project: key.session.flatMap { cwds[$0] } ?? project, account: owner)
                totals[row, default: Total()].usage.add(sum, sum.cost(key, table: &table))
                if let model = key.model { totals[row, default: Total()].models[model, default: 0] += sum.total }
            }
        }
        return totals.map { key, value in
            ClaudeDaySession(sessionID: key.id, project: key.project, accountID: key.account,
                model: value.models.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key,
                start: Date(timeIntervalSince1970: value.usage.sum.first),
                tokens: Int64(value.usage.sum.total), costUSD: value.usage.cost)
        }
    }

    /// `yyyy-MM-dd` of a day count since 1970-01-01 (UTC).
    static func utcDayName(_ epochDay: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(epochDay) * 86_400))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: Discovery

    private typealias Found = ClaudeUsageStore.File

    /// Every `*.jsonl` under the roots, symlinks followed, one entry per real path, path-sorted.
    private func discover() -> (files: [Found], complete: Bool) {
        var visited = Set<String>()
        var files: [String: Found] = [:]
        var complete = true
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        func walk(_ directory: URL, optionalRoot: Bool = false) {
            let real = directory.resolvingSymlinksInPath()
            guard visited.insert(real.path).inserted else { return }
            let children: [URL]
            do { children = try FileManager.default.contentsOfDirectory(at: real, includingPropertiesForKeys: nil) }
            catch {
                let failure = error as NSError
                if !(optionalRoot && failure.domain == NSCocoaErrorDomain &&
                     [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(failure.code)) {
                    complete = false
                }
                return
            }
            for child in children where child.lastPathComponent != ".switch-trash" {
                let target = child.resolvingSymlinksInPath()
                guard let values = try? target.resourceValues(forKeys: Set(keys)) else { complete = false; continue }
                if values.isDirectory == true {
                    walk(target)
                } else if values.isRegularFile == true, target.pathExtension == "jsonl",
                          let mtime = values.contentModificationDate {
                    files[target.path] = Found(path: target.path, size: values.fileSize ?? 0,
                                               mtime: mtime.timeIntervalSince1970)
                }
            }
        }
        for root in rootProvider() { walk(Self.projectsDirectory(root) ?? root, optionalRoot: true) }
        for home in profileHomes { walk(home.appending(path: "projects", directoryHint: .isDirectory), optionalRoot: true) }
        return (files.values.sorted { $0.path < $1.path }, complete)
    }

    // MARK: Cache

    private typealias CopyVisitor = (String, [String], ClaudeUsageBucket, ClaudeBucketSum, ClaudeCopyMember) -> Void

    /// The saved sums of an unchanged file, grouped as its links say. Nil when they are gone.
    private func savedRecord(_ file: Found, group: String?) -> FileRecord? {
        guard let store = cacheURL.flatMap({ try? ClaudeUsageStore(url: $0) }),
              let data = try? store.read(path: file.path, size: file.size, mtime: file.mtime),
              let plain = try? (data as NSData).decompressed(using: .lzfse) as Data,
              let saved = try? JSONDecoder().decode(FileRecord.self, from: plain),
              saved.size == file.size, saved.mtime == file.mtime, saved.group == group,
              group == nil || saved.groupBuckets != nil else { return nil }
        cacheRecordsDecoded += 1
        return saved
    }

    /// With `linksOnly`, an unchanged file that has links keeps its sums unopened. Such records
    /// are never cached or written back.
    private func refresh(since: Double, now: Date?, copies: CopyVisitor? = nil,
                         linksOnly: Bool = false) -> (sources: [Source], complete: Bool) {
        if let now { lastScanDay = Int(floor(now.timeIntervalSince1970 / 86_400)) }
        let today = lastScanDay ?? Int(floor(Date().timeIntervalSince1970 / 86_400))
        let slotStart = today - 1
        let cutoff = min(since, Double(today - 364) * 86_400)
        let discovery = discover()
        let found = discovery.files.filter { $0.mtime >= cutoff }
        let requested = found.filter { $0.mtime >= since }
        let paths = Set(found.map(\.path))
        records = records.filter { paths.contains($0.key) }
        pendingWrites.formIntersection(paths)

        legacyCacheURLs = legacyCacheURLs.filter { url in
            guard url.standardizedFileURL != cacheURL?.standardizedFileURL,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
        let store = cacheURL.flatMap { try? ClaudeUsageStore(url: $0) }
        if store?.rebuilt == true { pendingWrites.formUnion(records.keys) }
        let migrating = !legacyCacheURLs.isEmpty || store?.legacyTable == true
        let loading = migrating ? found : requested
        let zone = "\(calendar.identifier)/\(calendar.timeZone.identifier)"
        let parser = ClaudeLogParser()
        var linked: [String: (record: FileRecord, links: FileLinks)] = [:]
        for file in loading {
            autoreleasepool {
                var record = records[file.path]
                var previous = record
                if record?.size != file.size || record?.mtime != file.mtime {
                    record = nil
                    if linksOnly, !migrating, let data = store?.links(path: file.path, size: file.size, mtime: file.mtime),
                       let links = try? JSONDecoder().decode(FileLinks.self, from: data),
                       links.messages.count.isMultiple(of: 8), links.calendarID == zone, links.slotStart == slotStart {
                        records.removeValue(forKey: file.path)
                        linked[file.path] = (links.record(size: file.size, mtime: file.mtime), links)
                        return
                    }
                    if let data = try? store?.read(path: file.path, size: file.size, mtime: file.mtime),
                       let plain = try? (data as NSData).decompressed(using: .lzfse) as Data,
                       let saved = try? JSONDecoder().decode(FileRecord.self, from: plain),
                       saved.messages.count.isMultiple(of: 8), saved.size == file.size, saved.mtime == file.mtime {
                        record = saved
                        cacheRecordsDecoded += 1
                        // Saved before links were kept: write them once.
                        if linksOnly { pendingWrites.insert(file.path) }
                    }
                    if record == nil, previous == nil, let data = try? store?.previousPayload(path: file.path, smallerThan: file.size),
                       let plain = try? (data as NSData).decompressed(using: .lzfse) as Data {
                        previous = try? JSONDecoder().decode(FileRecord.self, from: plain)
                    }
                }
                if var saved = record, saved.calendarID == zone,
                   saved.slotStart <= slotStart || !saved.buckets.keys.contains(where: { $0.quarter == nil && $0.day >= slotStart }) {
                    if saved.slotStart != slotStart {
                        saved.buckets = Self.collapseSlots(saved.buckets, before: slotStart)
                        saved.groupBuckets = saved.groupBuckets.map { Self.collapseSlots($0, before: slotStart) }
                        saved.slotStart = slotStart
                        pendingWrites.insert(file.path)
                    }
                    records[file.path] = saved
                } else {
                    records.removeValue(forKey: file.path)
                    let appended = previous.flatMap { try? append(file, previous: $0, parser: parser, zone: zone, slotStart: slotStart) }
                    if let saved = appended ?? (try? build([file], parser: parser, zone: zone, slotStart: slotStart).first) {
                        records[file.path] = saved
                        pendingWrites.insert(file.path)
                    }
                }
            }
        }
        var complete = discovery.complete && loading.allSatisfy { records[$0.path] != nil || linked[$0.path] != nil }
        func view(_ path: String) -> FileRecord? { records[path] ?? linked[path]?.record }
        func resolve(_ selection: [Found]) -> [Source] {
            var sources: [Source] = []
            for group in groups(selection.filter { view($0.path) != nil }, messages: { view($0)?.messages }) {
                let id = group.count > 1 ? Self.signature(group) : nil
                if let id, group.contains(where: { view($0.path)?.group != id || view($0.path)?.groupBuckets == nil }) {
                    do {
                        // A changed group needs the full record of each of its files.
                        for file in group where records[file.path] == nil {
                            records[file.path] = try savedRecord(file, group: linked[file.path]?.record.group)
                                ?? build([file], parser: parser, zone: zone, slotStart: slotStart).first
                            pendingWrites.insert(file.path)
                        }
                        let rebuilt = try build(group, parser: parser, zone: zone, slotStart: slotStart, copies: copies)
                        for (file, result) in zip(group, rebuilt) {
                            records[file.path]?.group = id
                            records[file.path]?.groupBuckets = result.buckets
                            pendingWrites.insert(file.path)
                        }
                    } catch {
                        complete = false
                        continue
                    }
                }
                let groupPaths = group.map(\.path)
                for file in group {
                    if let record = records[file.path] {
                        sources.append(Source(file: file, record: record,
                            buckets: id == nil ? record.buckets : record.groupBuckets ?? [:], groupPaths: groupPaths))
                    } else if let saved = linked[file.path] {
                        sources.append(Source(file: file, record: saved.record, buckets: [:], groupPaths: groupPaths,
                            sessions: id == nil ? saved.links.sessions : saved.links.groupSessions ?? []))
                    }
                }
            }
            return sources.sorted { $0.file.path < $1.file.path }
        }
        if migrating, found != requested { _ = resolve(found) }
        let sources = resolve(requested)
        if let store, !pendingWrites.isEmpty || cutoff != lastPruned || migrating {
            do {
                let migration = migrating && complete ? (loading, cutoff) : nil
                let result = try store.update(pruneBefore: cutoff != lastPruned ? cutoff : nil, migration: migration) {
                    for path in pendingWrites {
                        guard let record = records[path] else { continue }
                        try autoreleasepool {
                            let encoded = try JSONEncoder().encode(record)
                            let packed = try (encoded as NSData).compressed(using: .lzfse) as Data
                            try store.write(path: path, size: record.size, mtime: record.mtime, data: packed)
                            try store.writeLinks(path: path, size: record.size, mtime: record.mtime,
                                                 data: try JSONEncoder().encode(FileLinks(record)))
                        }
                    }
                }
                pendingWrites = result.missing
                lastPruned = cutoff
                if result.durable, !loading.isEmpty {
                    legacyCacheURLs.removeAll(where: ClaudeUsageStore.removeLegacyFile)
                }
            } catch {
                // Keep the previous database transaction and retry these aggregate writes next scan.
            }
        } else if cacheURL == nil {
            pendingWrites.removeAll()
        }
        return (sources, complete)
    }

    private static func collapseSlots(_ buckets: ClaudeBucketMap, before day: Int) -> ClaudeBucketMap {
        guard buckets.keys.contains(where: { $0.quarter != nil && $0.day < day }) else { return buckets }
        var result: ClaudeBucketMap = [:]
        for (var key, sum) in buckets {
            if key.day < day { key.quarter = nil }
            result[key, default: ClaudeBucketSum()].add(sum)
        }
        return result
    }

    private func append(_ file: Found, previous: FileRecord, parser: ClaudeLogParser,
                        zone: String, slotStart: Int) throws -> FileRecord? {
        guard let digest = previous.digest, let boundary = previous.boundary, previous.size < file.size,
              previous.calendarID == zone, previous.slotStart <= slotStart, previous.offset <= previous.size,
              previous.messages.count.isMultiple(of: 8),
              try NativeLogReader.boundary(URL(fileURLWithPath: file.path), offset: previous.offset) == boundary,
              var tail = try build([file], parser: parser, zone: zone, slotStart: slotStart,
                                   resume: (previous.size, previous.offset, digest)).first else { return nil }
        let oldIDs = previous.messages.withUnsafeBytes { bytes in
            Set(stride(from: 0, to: bytes.count, by: 8).map { bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self) })
        }
        let newIDs = tail.messages.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 8).map { bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self) }
        }
        guard oldIDs.isDisjoint(with: newIDs) else { return nil }
        tail.messages = oldIDs.union(newIDs).sorted().withUnsafeBytes { Data($0) }
        tail.project = previous.project ?? tail.project
        tail.cwds.merge(previous.cwds) { _, old in old }
        for (key, sum) in Self.collapseSlots(previous.buckets, before: slotStart) {
            tail.buckets[key, default: ClaudeBucketSum()].add(sum)
        }
        return tail
    }

    private static func signature(_ group: [Found]) -> String {
        // Files are path-sorted. POSIX file names cannot contain the NUL separator.
        let members = group.map { "\($0.path)\u{0}\($0.size)\u{0}\($0.mtime.bitPattern)" }
        return CoreSupport.digest(Data((["members-v1"] + members).joined(separator: "\u{0}").utf8))
    }

    /// Components are conservative: a hash collision costs another exact comparison.
    private func groups(_ files: [Found], messages: (String) -> Data?) -> [[Found]] {
        var parent = Array(files.indices)
        func root(_ i: Int) -> Int {
            var n = i
            while parent[n] != n {
                parent[n] = parent[parent[n]]
                n = parent[n]
            }
            return n
        }
        var owner: [UInt64: Int] = [:]
        for (i, file) in files.enumerated() {
            messages(file.path)?.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for offset in stride(from: 0, to: bytes.count, by: 8) {
                    let hash = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                    if let previous = owner[hash] {
                        let a = root(i), b = root(previous)
                        parent[max(a, b)] = min(a, b)
                    } else { owner[hash] = i }
                }
            }
        }
        var sets: [Int: [Found]] = [:]
        for (i, file) in files.enumerated() { sets[root(i), default: []].append(file) }
        return Array(sets.values)
    }

    private func build(_ files: [Found], parser: ClaudeLogParser, zone: String, slotStart: Int,
                       resume: NativeLogReader.Resume? = nil, copies: CopyVisitor? = nil) throws -> [FileRecord] {
        let winners = try ClaudeWinnerIndex()
        var records: [FileRecord] = []
        var keys: [(file: Int, key: ClaudeUsageBucket)] = []
        var currentDay: DateInterval?
        for (index, file) in files.enumerated() {
            let record = try autoreleasepool {
                var cwds: [String: String] = [:], messages = Set<UInt64>()
                var buckets: ClaudeBucketMap = [:], bucketIDs: [ClaudeUsageBucket: Int] = [:]
                let url = URL(fileURLWithPath: file.path)
                let stamp = try parser.scan(url, size: file.size, resume: resume, digest: files.count == 1) { event in
                    if let session = event.session, cwds[session] == nil, let cwd = event.cwd { cwds[session] = cwd }
                    let time = event.time.timeIntervalSince1970
                    let day = Int(floor(time / 86_400))
                    if currentDay == nil || event.time < currentDay!.start || event.time >= currentDay!.end {
                        currentDay = calendar.dateInterval(of: .day, for: event.time)
                    }
                    let key = ClaudeUsageBucket(session: event.session, model: event.model, day: day,
                        localDay: currentDay?.start.timeIntervalSince1970 ?? calendar.startOfDay(for: event.time).timeIntervalSince1970,
                        quarter: day >= slotStart ? Int(floor(time / 900)) : nil,
                        long: event.total - event.output > ModelRate.longContextThreshold, fast: event.fast,
                        carried: event.costUSD != nil, missingCache: event.missingCache)
                    guard let id = event.messageID else {
                        buckets[key, default: ClaudeBucketSum()].add(ClaudeBucketSum(input: event.input, output: event.output,
                            read: event.cacheRead, write5m: event.cacheWrite5m, write1h: event.cacheWrite1h,
                            carried: event.costUSD ?? 0, first: time))
                        return
                    }
                    if files.count == 1 {
                        messages.insert(id.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 })
                    }
                    let bucket: Int
                    if let known = bucketIDs[key] { bucket = known }
                    else {
                        bucket = keys.count
                        bucketIDs[key] = bucket
                        keys.append((index, key))
                    }
                    try winners.add(event, id: id, bucket: bucket, owner: index)
                }
                let metadata = try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                guard metadata.fileSize == file.size, metadata.contentModificationDate?.timeIntervalSince1970 == file.mtime
                else { throw CocoaError(.fileReadCorruptFile) }
                let hashes = messages.sorted().withUnsafeBytes { Data($0) }
                return FileRecord(size: file.size, mtime: file.mtime, offset: stamp.offset,
                    digest: files.count == 1 ? stamp.digest : nil,
                    boundary: files.count == 1 ? try NativeLogReader.boundary(url, offset: stamp.offset) : nil, calendarID: zone,
                    slotStart: slotStart, project: stamp.project.flatMap { $0.isEmpty ? nil : $0 }, cwds: cwds,
                    messages: hashes, buckets: buckets)
            }
            records.append(record)
            filesParsed += 1
        }
        try winners.sums { id, members, value in
            let file = keys[id].file
            var key = keys[id].key
            key.members = members
            records[file].buckets[key, default: ClaudeBucketSum()].add(value)
        }
        if let copies {
            try winners.copies { id, members, sum, identity in
                let (file, key) = keys[id]
                copies(files[file].path, members.map { files[$0].path }, key, sum, identity)
            }
        }
        return records
    }
}
