import Foundation

/// Reads cumulative rollout counters. File cursors track bytes, while thread IDs identify
/// contributions across copies in sessions and archived_sessions.
public enum CodexTokenScanner {
    struct FileSignature: Sendable, Equatable {
        let byteCount: Int64
        let modifiedAt: Date
    }

    struct Candidate: Sendable {
        let url: URL
        let archived: Bool
        let signature: FileSignature

        var compressed: Bool { url.pathExtension.lowercased() == "zst" }
        var rolloutName: String {
            guard compressed else { return url.lastPathComponent }
            let plain = url.deletingPathExtension()
            return plain.pathExtension.lowercased() == "jsonl" ? plain.lastPathComponent : plain.lastPathComponent + ".jsonl"
        }
    }

    public static func scan(paths: ManagerPaths, accounts: [AccountRecord],
                            ledger: CodexUsageStatisticsCache) async throws {
        let shared = CoreSupport.canonical(paths.sharedRoot)
        let groups = Dictionary(grouping: accounts.filter { $0.identity.providerID == .codex }) {
            CoreSupport.canonical($0.home)
        }
        var homes: [(home: URL, owner: String?)] = paths.allowsRead(shared) ? [(shared, nil)] : []
        for (home, owners) in groups.sorted(by: { $0.key.path < $1.key.path }) {
            guard !CoreSupport.sameLocation(home, shared), paths.allowsRead(home) else { continue }
            homes.append((home, owners.count == 1 ? owners[0].id.uuidString.lowercased() : nil))
        }
        // One read of the saved file headers and one walk of each home serve the whole scan.
        let headers = try await ledger.tokenCursors(provider: "codex", includingState: false)
        var walked: [(home: URL, rollouts: [String])] = []
        for (home, owner) in homes {
            let home = CoreSupport.canonical(home)
            let files = try candidates(in: home)
            try await scan(files, home: home, ledger: ledger, accountID: owner, headers: headers)
            walked.append((home, files.map(\.url.path)))
        }
        // After the logs, so a thread they counted is never added again.
        for (home, rollouts) in walked {
            try await CodexThreadBackfill.ingest(home: home, accounts: accounts, ledger: ledger, rollouts: rollouts)
        }
    }

    public static func scan(home: URL, ledger: CodexUsageStatisticsCache,
                            accountID: String? = nil) async throws {
        let home = CoreSupport.canonical(home)
        try await scan(candidates(in: home), home: home, ledger: ledger, accountID: accountID)
    }

    static func scan(_ files: [Candidate], home: URL, ledger: CodexUsageStatisticsCache,
                     accountID: String?, headers known: [String: TokenUsageCursor]? = nil) async throws {
        guard !files.isEmpty else { return }
        let headers: [String: TokenUsageCursor]
        if let known { headers = known }
        else { headers = try await ledger.tokenCursors(provider: "codex", includingState: false) }
        let plain = Set(files.lazy.filter { !$0.compressed }.map(\.rolloutName))
        var firstError: Error?
        for file in files {
            try Task.checkCancellation()
            if file.compressed && plain.contains(file.rolloutName) { continue }
            do {
                try await ingest(file, home: home, ledger: ledger, accountID: accountID, header: headers[file.url.path],
                                 preserving: false)
            } catch is CancellationError { throw CancellationError() }
            catch is ZstdReader.Failure { continue } // Leave the last good cursor untouched and retry next scan.
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    public static func preserve(files: [URL], home: URL, ledger: CodexUsageStatisticsCache,
                                accountID: String? = nil) async throws {
        guard !files.isEmpty else { return }
        let home = CoreSupport.canonical(home)
        let candidates = try Dictionary(uniqueKeysWithValues: Self.candidates(in: home).map { ($0.url.path, $0) })
        for url in files {
            try Task.checkCancellation()
            guard let file = candidates[CoreSupport.canonical(url).path] else { throw AIManagerError.sourceChanged }
            try await ingest(file, home: home, ledger: ledger, accountID: accountID, preserving: true)
        }
    }

    static func candidates(in home: URL) throws -> [Candidate] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .fileSizeKey, .contentModificationDateKey]
        var files: [Candidate] = []
        var visited = 0
        for directory in CoreSupport.historyDirectories {
            let root = home.appending(path: directory, directoryHint: .isDirectory)
            guard manager.fileExists(atPath: root.path) else { continue }
            let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true,
                  let iterator = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            while let url = iterator.nextObject() as? URL {
                try Task.checkCancellation()
                visited += 1
                guard visited <= 500_000 else {
                    throw AIManagerError.invalidSource("History exceeds the 500,000-entry inspection limit.")
                }
                guard let value = try? url.resourceValues(forKeys: keys) else { continue }
                if value.isSymbolicLink == true { continue }  // skipDescendants on a file would skip its siblings
                guard value.isRegularFile == true, ["jsonl", "zst"].contains(url.pathExtension.lowercased()),
                      let size = value.fileSize, let date = value.contentModificationDate else { continue }
                files.append(.init(url: url.standardizedFileURL, archived: directory == "archived_sessions",
                                   signature: .init(byteCount: Int64(size), modifiedAt: date)))
            }
        }
        return files.sorted { $0.url.path < $1.url.path }
    }

    /// Running total for one transcript; the prompt backup reader also fills it.
    struct Totals: Codable, Sendable {
        var previous: Int64 = 0
        var count = 0
        var first = ""
        var complete = true

        var display: Int64? { complete && count > 0 ? previous : nil }

        mutating func observe(_ object: [String: Any], at timestamp: Date?, inherited: Bool)
            -> (delta: Int64, usage: [String: Any])? {
            guard let payload = object["payload"] as? [String: Any], object["type"] as? String == "event_msg",
                  payload["type"] as? String == "token_count", let info = payload["info"] as? [String: Any]
            else { return nil }
            guard let usage = info["total_token_usage"] as? [String: Any],
                  let total = CodexTokenScanner.counter(usage["total_tokens"]) else {
                complete = false
                return nil
            }
            count += 1
            if first.isEmpty { first = "\(object["timestamp"] as? String ?? ""):\(total)" }
            guard !inherited, total >= previous, timestamp != nil else { complete = false; return nil }
            let delta = total - previous
            previous = total
            return complete ? (delta, usage) : nil
        }
    }

    static func inherited(_ metadata: [String: Any]) -> Bool {
        metadata["forked_from_id"] is String || metadata["history_base"] is [String: Any]
            || metadata["subagent_history_start_ordinal"] is NSNumber
    }

    private static func counter(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, String(cString: number.objCType) != "c",
              let integer = Int64(number.stringValue), integer >= 0 else { return nil }
        return integer
    }

    private struct Lane: Codable {
        var highest: Int64 = 0
        var lastWasReported = true

        mutating func advance(_ value: Any?, fromZero: Bool) -> (raw: Int64, reported: Int64?) {
            guard let next = counter(value) else {
                lastWasReported = false
                return (0, nil)
            }
            let known = (lastWasReported || fromZero) && next >= highest
            lastWasReported = next >= highest
            let delta = max(next, highest) - highest
            highest = max(highest, next)
            return (delta, known ? delta : nil)
        }
    }

    private struct State: Codable {
        var totals = Totals()
        var threadID: String?
        var project: String?
        var hasMetadata = false
        var inherited = false
        var unreadable = false
        var model = "unknown"
        var tier: String?
        // Raw cumulative input includes both cache classes. Keep it for per-request pricing.
        var input = Lane(), output = Lane(), cached = Lane(), write = Lane()
        var days: [String: Int64] = [:]
        var models: [String: CodexModelUsage] = [:]
        var quarters: [String: CodexModelUsage] = [:]

        var complete: Bool { totals.complete && !unreadable && !inherited }

        func activity(accountID: String?) -> CodexTranscriptActivity {
            .init(threadID: threadID, project: project, firstEvent: totals.first, eventCount: totals.count,
                  totalTokens: totals.previous, days: days, complete: complete, models: models, quarters: quarters,
                  accountID: accountID)
        }

        mutating func consume(_ object: [String: Any], dates: Dates, firstRecord: Bool) {
            let type = object["type"] as? String
            let payload = object["payload"] as? [String: Any]
            if type == "session_meta", let payload {
                guard !hasMetadata else { return }
                hasMetadata = true
                threadID = nonempty(payload["id"]) ?? nonempty(payload["session_id"]) ?? threadID
                project = nonempty(payload["cwd"])
                inherited = CodexTokenScanner.inherited(payload)
                return
            }
            if firstRecord { threadID = nonempty(object["id"]) }
            if type == "turn_context", let name = nonempty(payload?["model"]) {
                model = String(name.prefix(256))
                return
            }
            guard type == "event_msg", let payload else { return }
            if payload["type"] as? String == "thread_settings_applied" {
                let value = (payload["thread_settings"] as? [String: Any])?["service_tier"] as? String
                tier = ["priority", "fast", "ultrafast"].contains(value ?? "") ? value : nil
                return
            }
            guard payload["type"] as? String == "token_count" else { return }
            let timestamp = (object["timestamp"] as? String).flatMap { dates.fractional.date(from: $0) ?? dates.plain.date(from: $0) }
            let priorTotal = totals.previous
            guard let (delta, usage) = totals.observe(object, at: timestamp, inherited: inherited),
                  let timestamp else { return }
            // A repeated cumulative snapshot creates no new model/day or coverage gaps.
            guard delta > 0 || totals.count == 1 else { return }
            let inputStep = input.advance(usage["input_tokens"], fromZero: priorTotal == 0)
            let readStep = cached.advance(usage["cached_input_tokens"], fromZero: priorTotal == 0)
            let writeStep = write.advance(usage["cache_write_input_tokens"], fromZero: priorTotal == 0)
            let outputStep = output.advance(usage["output_tokens"], fromZero: priorTotal == 0)
            var exclusive: Int64?
            if let input = inputStep.reported, let cached = readStep.reported, let write = writeStep.reported,
               input >= cached, input - cached >= write {
                exclusive = input - cached - write
            }
            var step = CodexModelUsage(tokens: delta, input: inputStep.raw, cached: readStep.raw, output: outputStep.raw)
            step.cacheWrite = writeStep.reported
            step.reported = .init(input: exclusive, output: outputStep.reported, cacheRead: readStep.reported,
                                  cacheWrite: writeStep.reported, total: delta)
            let factors = CodexRequestPricing.multipliers(model: model, tier: tier, date: timestamp, input: step.input)
            let day = dates.day.string(from: timestamp)
            days[day, default: 0] += delta
            models[day + "\u{1F}" + model, default: .init()].add(step, factors: factors)
            let quarter = Int64(floor(timestamp.timeIntervalSince1970 / 900))
            if quarter >= dates.firstQuarter {
                quarters["\(quarter)\u{1F}" + model, default: .init()].add(step, factors: factors)
            }
        }

        private func nonempty(_ value: Any?) -> String? {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
    }

    private struct Dates {
        let fractional = ISO8601DateFormatter()
        let plain = ISO8601DateFormatter()
        let day = ISO8601DateFormatter()
        let firstQuarter = Int64((Date().timeIntervalSince1970 - 2 * 86_400) / 900)

        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            day.formatOptions = [.withFullDate]
            day.timeZone = TimeZone(secondsFromGMT: 0)
        }
    }

    private static func ingest(_ file: Candidate, home: URL, ledger: CodexUsageStatisticsCache,
                               accountID: String?, header: TokenUsageCursor? = nil, preserving: Bool) async throws {
        let url = file.url, source = url.path, compressed = file.compressed
        let fallback = CoreSupport.digest(Data((home.path + "\u{0}" + file.rolloutName).utf8))
        // The inode also distinguishes same-sized replacement files with a preserved mtime.
        let attributes = try FileManager.default.attributesOfItem(atPath: source)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let inode = attributes[.systemFileNumber] as? NSNumber else { throw AIManagerError.sourceChanged }
        // Hard links can expose the same rollout outside an otherwise exclusive account home.
        let owner = (attributes[.referenceCount] as? NSNumber)?.intValue == 1 ? accountID : nil
        let prefix = (owner ?? "shared") + ":" + inode.stringValue + ":"
        let size = file.signature.byteCount, modified = file.signature.modifiedAt
        guard let identity = Self.identity(source) else { throw AIManagerError.sourceChanged }
        func unchanged(_ cursor: TokenUsageCursor?) -> Bool {
            guard cursor?.version == 1, cursor?.size == size, cursor?.modified == modified,
                  let saved = cursor?.boundary, saved.hasPrefix(prefix) else { return false }
            // Four parts: saved before the file identity was kept, and trusted as before.
            let parts = saved.split(separator: ":")
            return parts.count == 4 || parts.last.map(String.init) == identity
        }
        if !preserving, unchanged(header) { return }
        for _ in 0..<2 {
            try Task.checkCancellation()
            let old = try await ledger.tokenCursor(provider: "codex", source: source)
            let sameFile = old?.version == 1 && old?.boundary?.hasPrefix(prefix) == true
            if !preserving, unchanged(old) { return }
            var state = State(), offset: Int64 = 0
            if !compressed, !preserving, let old, sameFile, size > old.size, old.offset >= 0, old.offset <= old.size,
               let stored = old.state,
               old.boundary?.hasPrefix(prefix + (try boundary(url, offset: old.offset)) + ":" + CoreSupport.digest(stored)) == true,
               let resumed = try? JSONDecoder().decode(State.self, from: stored) {
                state = resumed
                offset = old.offset
            }
            let dates = Dates()
            state.quarters = state.quarters.filter {
                ($0.key.split(separator: "\u{1F}").first.flatMap { Int64($0) } ?? 0) >= dates.firstQuarter
            }
            // Compressed cursors describe physical bytes. Replay changed streams from the first frame.
            let decoder = compressed ? try ZstdReader() : nil
            let reader = try JSONLReader(url: url, startingAt: UInt64(offset), decoder: decoder)
            var partial = false
            while compressed || offset < size, let record = try withAutoreleasePool({ try reader.next() }) {
                try Task.checkCancellation()
                let start = Int64(reader.lastRecordOffset)
                guard compressed || reader.lastRecordEndedWithNewline else { offset = start; partial = true; break }
                let end = start + Int64(record.count) + 1
                guard compressed || end <= size else { throw AIManagerError.sourceChanged }
                withAutoreleasePool {
                    let bytes = start == 0 && record.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(record.dropFirst(3)) : record
                    if let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
                        state.consume(object, dates: dates, firstRecord: start == 0)
                    } else { state.unreadable = true }
                }
                offset = end
            }
            if compressed && state.unreadable { throw ZstdReader.Failure.invalidFrame }
            // JSONLReader skips empty, newline-terminated records.
            if !partial { offset = size }
            let digest = try boundary(url, offset: offset)
            let after = try FileManager.default.attributesOfItem(atPath: source)
            guard (after[.size] as? NSNumber)?.int64Value == size,
                  (after[.modificationDate] as? Date)?.timeIntervalSince1970 == modified.timeIntervalSince1970,
                  (after[.systemFileNumber] as? NSNumber) == inode,
                  Self.identity(source) == identity else { throw AIManagerError.sourceChanged }
            if state.threadID == nil, state.totals.count == 0, let previous = old?.state,
               let retained = try? JSONDecoder().decode(State.self, from: previous) {
                // A file truncated before its metadata still belongs to its retained thread.
                state.threadID = retained.threadID
                state.project = retained.project
            }
            let encoded = try JSONEncoder().encode(state)
            let cursor = TokenUsageCursor(size: size, modified: modified, offset: offset,
                                         boundary: prefix + digest + ":" + CoreSupport.digest(encoded) + ":" + identity,
                                         state: encoded)
            let saved = try await ledger.recordTranscriptActivity(state.activity(accountID: owner), fallbackID: fallback,
                                                                  source: source, cursor: cursor, replacing: old)
            guard saved else { continue }
            if preserving {
                guard !partial, state.complete,
                      try await ledger.transcriptActivityIsComplete(threadID: state.threadID, fallbackID: fallback) else {
                    throw AIManagerError.invalidSource("Activity could not be fully preserved for \(url.lastPathComponent).")
                }
            }
            return
        }
        throw AIManagerError.sourceChanged
    }

    /// Device, link count and change time. With inode, size and modification time they also catch
    /// a rewrite that kept both of those.
    private static func identity(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return "\(info.st_dev).\(info.st_nlink).\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    private static func boundary(_ url: URL, offset: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = Int(min(offset, 4_096))
        guard length > 0 else { return CoreSupport.digest(Data()) }
        guard let head = try handle.read(upToCount: length), head.count == length else { throw AIManagerError.sourceChanged }
        try handle.seek(toOffset: UInt64(offset - Int64(length)))
        guard let tail = try handle.read(upToCount: length), tail.count == length else { throw AIManagerError.sourceChanged }
        return CoreSupport.digest(head + tail)
    }
}
