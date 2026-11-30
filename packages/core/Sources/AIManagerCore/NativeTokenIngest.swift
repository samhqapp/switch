import Foundation

struct NativeTokenIngestError: LocalizedError {
    var providers: [String]
    var errorDescription: String? { "Could not ingest usage for \(providers.joined(separator: ", ")). Retry the scan." }
}

extension UsageHistory {
    /// Safe to run with the main window closed. Only source cursors and durable contributions are published.
    public static func ingestNative(_ sources: UsageHistorySources, into ledger: CodexUsageStatisticsCache, now: Date) async throws {
        var failed: [String] = []
        if let ingest = sources.ingestCodex {
            do { try await ingest(ledger) } catch { failed.append(ProviderID.codex.rawValue) }
        }
        if let scan = sources.claude {
            // A live session can append during a long cold scan. The scan cache is saved by then,
            // so the next try reads only the changed files.
            do {
                for attempt in 1...3 {
                    do { try await scan.ingest(into: ledger, homes: sources.claudeHomes, now: now); break }
                    catch AIManagerError.sourceChanged where attempt < 3 { continue }
                }
            } catch { failed.append(ProviderID.claudeCode.rawValue) }
        }
        if let root = sources.droidSessions {
            do { try await NativeTokenIngest.droid(root, into: ledger, pricing: sources.pricing, now: now) } catch { failed.append(ProviderID.droid.rawValue) }
        }
        if let root = sources.grokSessions {
            do { try await NativeTokenIngest.grok(root, into: ledger, now: now) } catch { failed.append(ProviderID.grokBuild.rawValue) }
        }
        do { try await ledger.pruneTokenSlots(before: Int64(floor(now.timeIntervalSince1970 / 86_400) - 1) * 96) }
        catch { failed.append("ledger") }
        if !sources.piSessions.isEmpty {
            do { try await PiTokenIngest.ingest(sources.piSessions, into: ledger, now: now) } catch { failed.append("pi") }
        }
        if let folder = sources.antigravityConversations {
            do { try await AntigravityTokenIngest.ingest(folder, accounts: sources.antigravityAccounts, into: ledger, now: now) }
            catch { failed.append(AntigravityTokenIngest.provider) }
        }
        if let database = sources.copilotDatabase {
            do { try await CopilotTokenIngest.ingest(database, accountID: sources.copilotAccountID, into: ledger, now: now) }
            catch { failed.append(CopilotTokenIngest.provider) }
        }
        if !failed.isEmpty { throw NativeTokenIngestError(providers: failed) }
    }
}

enum NativeTokenIngest {
    static let manifestKey = "native:manifest"
    private static let filePrefix = "native:file:"
    private static let copyPrefix = "native:copies:"
    private static let version = 2

    static func coverage(_ counts: TokenUsageCounts, _ grain: String = "utc") -> String {
        [counts.input, counts.output, counts.cacheRead, counts.cacheWrite].contains(nil) ? "partial-" + grain : grain
    }

    struct ClaudeFile {
        var path: String
        var size: Int
        var modified: Date
        var offset: Int
        var account: String?
        var boundary: String?
        var digest: String?
        var context: String
        var parts: [[String]: [TokenUsageRow]]?
        var copies: [CopyClass]
    }

    /// Each response in one class has the same billed counters. Keeping one unit and
    /// hashed identities lets an archive retain the exact share that vanished.
    struct CopyClass: Codable {
        var members: [String]
        var identities: [ClaudeCopyMember]
        var units: [TokenUsageRow]

        func rows() -> [TokenUsageRow] {
            let n = Int64(identities.count)
            let first = identities.map(\.time).min().map(Date.init(timeIntervalSince1970:))
            return units.map { unit in
                var row = unit
                let c = unit.counts
                row.counts = .init(input: c.input.map { $0 * n }, output: c.output.map { $0 * n },
                    cacheRead: c.cacheRead.map { $0 * n }, cacheWrite: c.cacheWrite.map { $0 * n }, total: c.total.map { $0 * n })
                row.costUSD = unit.costUSD.map { $0 * Double(n) }
                row.start = first
                return row
            }
        }
    }

    private struct ClaudeReceipt: Codable {
        var members: [String]
        var content: String?
        var account: String?
        var totals: String
        var owner: String
        var context: String
        var copy: CopyClass?
        var retired = false
    }

    static func canReuse(_ file: ClaudeFile, known: [String: TokenUsageCursor]) -> Bool {
        guard let prior = known[filePrefix + file.path], prior.version == version,
              prior.modified == file.modified, prior.size == file.size, prior.boundary == file.boundary,
              let state = prior.state, let receipt = try? JSONDecoder().decode(ClaudeReceipt.self, from: state)
        else { return false }
        return !receipt.retired && receipt.context == file.context && receipt.content == file.digest
    }

    static func observedOwner(path: String, claimed: String?, known: [String: TokenUsageCursor]) -> String? {
        guard let prior = known[filePrefix + path], let state = prior.state,
              let receipt = try? JSONDecoder().decode(ClaudeReceipt.self, from: state), !receipt.retired
        else { return claimed }
        return receipt.account == claimed ? claimed : nil
    }

    private static func data<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func commitClaude(_ files: [ClaudeFile], manifest: String, known: [String: TokenUsageCursor],
                             into ledger: CodexUsageStatisticsCache, now: Date,
                             probe: ([String: Set<ClaudeCopyIdentity>]) throws -> [String: Set<ClaudeCopyIdentity>]) async throws {
        let provider = ProviderID.claudeCode.rawValue
        let current = Set(files.map(\.path))
        let accounts = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.account) })
        var moved: [String: String] = [:]
        let receipts = known.compactMapValues { cursor in
            cursor.state.flatMap { try? JSONDecoder().decode(ClaudeReceipt.self, from: $0) }
        }
        let addedByDigest = Dictionary(grouping: files.filter {
            $0.digest != nil && (receipts[filePrefix + $0.path]?.retired ?? true)
        }, by: { $0.digest! })
        let removed = receipts.filter { key, receipt in
            key.hasPrefix(filePrefix) && !receipt.retired && receipt.content != nil &&
                receipt.members.count == 1 && !current.contains(receipt.members[0])
        }
        for (digest, old) in Dictionary(grouping: removed, by: { $0.value.content! })
        where old.count == 1 && addedByDigest[digest]?.count == 1 {
            moved[old[0].value.members[0]] = addedByDigest[digest]![0].path
        }
        var updates: [TokenUsageSourceUpdate] = [], touched = Set<String>()
        func update(_ source: String, members: [String], file: ClaudeFile, rows: [TokenUsageRow], copy: CopyClass? = nil) throws {
            touched.insert(source)
            func order(_ r: TokenUsageRow) -> (String, Int64, String, String, String) {
                (r.day, r.quarter ?? -1, r.sessionID ?? "", r.model ?? "", r.project ?? "")
            }
            let stable = rows.sorted { order($0) < order($1) }
            let memberOwners = Set(members.map { accounts[$0] ?? nil })
            let account = memberOwners.count == 1 ? memberOwners.first ?? nil : nil
            let receipt = ClaudeReceipt(members: members, content: source.hasPrefix(filePrefix) ? file.digest : nil,
                account: account, totals: CoreSupport.digest(try data(stable)), owner: file.path, context: file.context, copy: copy)
            let cursor = TokenUsageCursor(size: Int64(file.size), modified: file.modified, offset: Int64(file.offset),
                version: version, boundary: file.boundary, state: try data(receipt))
            if known[source] != cursor {
                updates.append(.init(accountID: account, source: source, rows: stable, cursor: cursor, previous: known[source]))
            }
        }
        let unchanged = Set(files.filter { $0.parts == nil }.map(\.path))
        touched.formUnion(receipts.compactMap { key, receipt in unchanged.contains(receipt.owner) ? key : nil })
        for file in files {
            guard let parts = file.parts else { continue }
            try update(filePrefix + file.path, members: [file.path], file: file, rows: parts[[file.path]] ?? [])
            for var copy in file.copies {
                copy.identities.sort { ($0.identity.exact, $0.time) < ($1.identity.exact, $1.time) }
                let key = copyPrefix + CoreSupport.digest(try data([file.path] + copy.members + copy.identities.map(\.identity.exact)))
                try update(key, members: copy.members, file: file, rows: copy.rows(), copy: copy)
            }
        }
        func survivors(_ receipt: ClaudeReceipt) -> [String] {
            receipt.members.compactMap { current.contains($0) ? $0 : moved[$0] }
        }
        var wanted: [String: Set<ClaudeCopyIdentity>] = [:]
        for (key, receipt) in receipts where !touched.contains(key) && !receipt.retired {
            guard let copy = receipt.copy else { continue }
            let present = survivors(receipt)
            if present.count < receipt.members.count {
                for path in present { wanted[path, default: []].formUnion(copy.identities.map(\.identity)) }
            }
        }
        let matches = try probe(wanted)
        for (key, var receipt) in receipts where !receipt.retired && !touched.contains(key) {
            let renamed = key.hasPrefix(filePrefix) && receipt.members.contains { moved[$0] != nil }
            let present = survivors(receipt)
            guard renamed || (key.hasPrefix(copyPrefix) && !present.isEmpty), var cursor = known[key] else { continue }
            var remainder: [TokenUsageRow] = []
            if var copy = receipt.copy, present.count < receipt.members.count {
                let missing = copy.identities.filter { member in
                    !present.contains { matches[$0]?.contains(member.identity) == true }
                }
                if missing.count == copy.identities.count { continue }
                copy.identities = missing
                if !missing.isEmpty { remainder = copy.rows() }
                receipt.copy = missing.isEmpty ? nil : copy
            }
            receipt.retired = remainder.isEmpty
            cursor.state = try data(receipt)
            updates.append(.init(accountID: receipt.account, source: key, rows: remainder, cursor: cursor, previous: known[key]))
        }
        let cursor = TokenUsageCursor(size: Int64(files.count), modified: now, offset: 0, version: version, boundary: manifest)
        updates.append(.init(accountID: nil, source: manifestKey, rows: [], cursor: cursor, previous: known[manifestKey]))
        guard try await ledger.replaceTokenUsage(provider: provider, updates: updates, observedAt: now)
        else { throw AIManagerError.sourceChanged }
    }

    private struct File {
        var url: URL
        var size: Int
        var modified: Date

        func check() throws {
            let fresh = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard fresh.fileSize == size, fresh.contentModificationDate == modified else { throw AIManagerError.sourceChanged }
        }
    }

    private static func files(_ root: URL, since: Date, maximum: Int, matches: (String) -> Bool) throws -> ([File], Error?) {
        var info = stat()
        if stat(root.path, &info) != 0 {
            if errno == ENOENT || errno == ENOTDIR { return ([], nil) }
            throw CocoaError(.fileReadUnknown)
        }
        var failure: Error?
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
            errorHandler: { _, error in failure = error; return true }) else { throw CocoaError(.fileReadUnknown) }
        var found: [String: File] = [:]
        for case let candidate as URL in walker where matches(candidate.lastPathComponent) {
            let url = candidate.resolvingSymlinksInPath()
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: keys) } catch { failure = error; continue }
            guard values.isRegularFile == true, let size = values.fileSize, let modified = values.contentModificationDate,
                  size <= maximum, modified >= since else { continue }
            found[url.path] = File(url: url, size: size, modified: modified)
        }
        return (found.values.sorted { $0.url.path < $1.url.path }, failure)
    }

    private static func since(_ now: Date) -> Date {
        Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 86_400) - Double(UsageHistory.windowDays - 1)) * 86_400)
    }

    static func droid(_ root: URL, into ledger: CodexUsageStatisticsCache, pricing: ClaudeCostScanner.Pricing?, now: Date) async throws {
        let provider = ProviderID.droid.rawValue
        let known = try await ledger.tokenCursors(provider: provider)
        let (found, walkFailure) = try files(root, since: since(now), maximum: DroidUsage.maxFileBytes) { $0.hasSuffix(".settings.json") }
        var failure = walkFailure
        let sessions = Dictionary(grouping: found) { String($0.url.lastPathComponent.dropLast(".settings.json".count)) }
        var rates: ModelRateTable?
        for (id, copies) in sessions {
            do {
            guard let file = copies.max(by: { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }) else { continue }
            let source = "native:session:" + id
            let log = file.url.deletingLastPathComponent().appending(path: id + ".jsonl")
            let meta = try? log.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let projectStamp = "\(file.url.path)\u{0}\(meta?.fileSize ?? -1)\u{0}\(meta?.contentModificationDate?.timeIntervalSince1970 ?? -1)"
            let cursor = TokenUsageCursor(size: Int64(file.size), modified: file.modified, offset: Int64(file.size),
                version: version, boundary: CoreSupport.digest(Data(projectStamp.utf8)))
            guard known[source] != cursor else { continue }
            var rows: [TokenUsageRow] = []
            if let session = try DroidUsage.ledgerSession(file.url, modified: file.modified) {
                if rates == nil { rates = ModelRateTable(await pricing?() ?? [:]) }
                let day = ClaudeCostScanner.utcDayName(Int(floor(file.modified.timeIntervalSince1970 / 86_400)))
                rows = [.init(day: day, model: session.model, project: session.project, counts: session.reported,
                    costUSD: DroidUsage.cost(session, table: &rates!), coverage: coverage(session.reported, "session-last-active"),
                    sessionID: session.id, start: file.modified)]
            }
            try file.check()
            let update = TokenUsageSourceUpdate(accountID: nil, source: source, rows: rows, cursor: cursor, previous: known[source])
            guard try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now)
            else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }

    private struct GrokState: Codable { var digest: NativeLogDigest; var project: String }

    static func grok(_ root: URL, into ledger: CodexUsageStatisticsCache, now: Date) async throws {
        let provider = ProviderID.grokBuild.rawValue
        let known = try await ledger.tokenCursors(provider: provider)
        let (found, walkFailure) = try files(root, since: since(now), maximum: 199_999_999) { $0 == "updates.jsonl" }
        var failure = walkFailure
        let rootPath = root.resolvingSymlinksInPath().path
        let marker = Data("turn_completed".utf8)
        let firstQuarter = Int64(floor(now.timeIntervalSince1970 / 86_400) - 1) * 96
        for file in found {
            do {
            let path = file.url.path, source = filePrefix + path
            let raw = path.dropFirst(rootPath.count).split(separator: "/").first.map(String.init) ?? ""
            let project = raw.removingPercentEncoding ?? raw
            let old = known[source]
            let state = old?.state.flatMap { try? JSONDecoder().decode(GrokState.self, from: $0) }
            if let old, old.version == version, state?.project == project, old.size == Int64(file.size), old.modified == file.modified { continue }
            var resume: NativeLogReader.Resume?
            if let old, let state, old.version == version, state.project == project, old.size < file.size,
               old.offset >= 0, old.offset <= old.size, try NativeLogReader.boundary(file.url, offset: Int(old.offset)) == old.boundary {
                resume = (Int(old.size), Int(old.offset), state.digest)
            }
            var rows: [TokenUsageRow] = [], seen = Set<String>()
            let result = try NativeLogReader.read(file.url, size: file.size, resume: resume, limit: file.size) { line, offset in
                guard line.range(of: marker) != nil else { return }
                let object = try JSONSerialization.jsonObject(with: line)
                for turn in GrokBuildUsage.turns(JSON(object)) {
                    let e = turn.entry
                    let identity = e.key.map { "event\u{0}" + $0 } ?? "line\u{0}\(path)\u{0}\(offset)\u{0}\(e.model ?? "")"
                    let key = CoreSupport.digest(Data(identity.utf8))
                    guard seen.insert(key).inserted else { continue }
                    let day = ClaudeCostScanner.utcDayName(Int(floor(e.date.timeIntervalSince1970 / 86_400)))
                    var row = TokenUsageRow(day: day, model: e.model, project: project, counts: turn.counts,
                        costUSD: e.cost, coverage: coverage(turn.counts), eventID: key, sessionID: path, start: e.date)
                    rows.append(row)
                    let quarter = Int64(floor(e.date.timeIntervalSince1970 / 900))
                    if quarter >= firstQuarter {
                        row.quarter = quarter
                        rows.append(row)
                    }
                }
            }
            let cursor = TokenUsageCursor(size: Int64(file.size), modified: file.modified, offset: Int64(result.offset),
                version: version, boundary: try NativeLogReader.boundary(file.url, offset: result.offset),
                state: try data(GrokState(digest: result.digest, project: project)))
            try file.check()
            let update = TokenUsageSourceUpdate(accountID: nil, source: source, rows: rows, cursor: cursor, previous: old, append: resume != nil)
            guard try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now)
            else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }
}
