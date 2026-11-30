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
        if let stats = sources.claudeStats {
            do { try await NativeTokenIngest.claudeStats(stats, into: ledger, now: now) } catch { failed.append(ProviderID.claudeCode.rawValue) }
        }
        if let root = sources.droidSessions {
            let live = sources.droidMissions.flatMap { DroidMissionOwners.load($0).activeSince }
                .map { (account: $0.account.uuidString.lowercased(), since: $0.since) }
            do { try await NativeTokenIngest.droid(root, into: ledger, pricing: sources.pricing, live: live, now: now) }
            catch { failed.append(ProviderID.droid.rawValue) }
        }
        if let root = sources.grokSessions {
            do {
                var owner: (account: String, since: Date)?
                if let log = sources.grokLog {
                    owner = try await NativeTokenIngest.grokOwner(log: log, users: sources.grokUsers, into: ledger, now: now)
                }
                try await NativeTokenIngest.grok(root, into: ledger, owner: owner, now: now)
            } catch { failed.append(ProviderID.grokBuild.rawValue) }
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
        if let folder = sources.openCodeData {
            do { try await OpenCodeTokenIngest.ingest(folder, into: ledger, now: now) }
            catch { failed.append(OpenCodeTokenIngest.provider) }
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

    /// Which Factory organization a session started in and when its log was created, kept in the
    /// cursor so unchanged sessions are not reopened.
    private struct DroidOrigin: Codable, Equatable { var stamp: String; var org: String?; var born: Date? }

    /// `live` is the saved account Switch made Droid's default, and since when (`droid-missions.json`).
    /// When every session created since then names one organization, all of that organization's
    /// sessions go to the account. Other organizations stay shared.
    static func droid(_ root: URL, into ledger: CodexUsageStatisticsCache, pricing: ClaudeCostScanner.Pricing?,
                      live: (account: String, since: Date)? = nil, now: Date) async throws {
        let provider = ProviderID.droid.rawValue
        let known = try await ledger.tokenCursors(provider: provider)
        let (found, walkFailure) = try files(root, since: since(now), maximum: DroidUsage.maxFileBytes) { $0.hasSuffix(".settings.json") }
        var failure = walkFailure
        let sessions = Dictionary(grouping: found) { String($0.url.lastPathComponent.dropLast(".settings.json".count)) }
        var origins: [String: (file: File, origin: DroidOrigin)] = [:]
        for (id, copies) in sessions {
            guard let file = copies.max(by: { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }) else { continue }
            let log = file.url.deletingLastPathComponent().appending(path: id + ".jsonl")
            let meta = try? log.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])
            let projectStamp = "\(file.url.path)\u{0}\(meta?.fileSize ?? -1)\u{0}\(meta?.contentModificationDate?.timeIntervalSince1970 ?? -1)"
            let stamp = CoreSupport.digest(Data(projectStamp.utf8))
            if let state = known["native:session:" + id]?.state, let old = try? JSONDecoder().decode(DroidOrigin.self, from: state),
               old.stamp == stamp {
                origins[id] = (file, old)
            } else {
                origins[id] = (file, DroidOrigin(stamp: stamp, org: DroidUsage.organization(log: log), born: meta?.creationDate))
            }
        }
        var owners: [String: String] = [:]
        if let live {
            let orgs = Set(origins.values.filter { ($0.origin.born ?? .distantPast) >= live.since }.compactMap(\.origin.org))
            if orgs.count == 1, let org = orgs.first { owners[org] = live.account }
        }
        var rates: ModelRateTable?
        for (id, entry) in origins {
            do {
            let file = entry.file, source = "native:session:" + id
            let account = entry.origin.org.flatMap { owners[$0] }
            let cursor = TokenUsageCursor(size: Int64(file.size), modified: file.modified, offset: Int64(file.size),
                version: version, boundary: account.map { entry.origin.stamp + ":" + $0 } ?? entry.origin.stamp,
                state: try data(entry.origin))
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
            let update = TokenUsageSourceUpdate(accountID: account, source: source, rows: rows, cursor: cursor, previous: known[source])
            guard try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now)
            else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }

    static let statsPrefix = "native:stats-cache:"

    /// Claude Code's `stats-cache.json` keeps per-model daily totals (`dailyModelTokens`) after its logs
    /// are deleted. A day no Claude log row covers gets those totals, total only and shared. Once a log
    /// covers the day, the backfill for it is removed.
    static func claudeStats(_ url: URL, into ledger: CodexUsageStatisticsCache, now: Date) async throws {
        let provider = ProviderID.claudeCode.rawValue
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate else { return }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let start = ClaudeCostScanner.utcDayName(Int(floor(since(now).timeIntervalSince1970 / 86_400)))
        var days: [String: [String: Int64]] = [:]
        for entry in object?["dailyModelTokens"] as? [[String: Any]] ?? [] {
            guard let day = entry["date"] as? String, day.count == 10, day >= start,
                  let models = entry["tokensByModel"] as? [String: Any] else { continue }
            for (model, value) in models {
                if let number = value as? NSNumber, !JSON.isBoolean(number), number.int64Value > 0 {
                    days[day, default: [:]][model, default: 0] += number.int64Value
                }
            }
        }
        let known = try await ledger.tokenCursors(provider: provider, includingState: false)
        let covered = try await ledger.tokenSourceDays(provider: provider)
            .filter { !$0.key.hasPrefix(statsPrefix) }.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        var updates: [TokenUsageSourceUpdate] = []
        for (day, models) in days {
            let source = statsPrefix + day, previous = known[source]
            let rows = covered.contains(day) ? [] : models.sorted { $0.key < $1.key }.map { model, tokens in
                TokenUsageRow(day: day, model: model, counts: .init(total: tokens), coverage: coverage(.init(total: tokens), "stats-cache"))
            }
            let digest = CoreSupport.digest(try data(rows.map { [$0.model ?? "", String($0.counts.total ?? 0)] }))
            let cursor = TokenUsageCursor(size: rows.reduce(0) { $0 + ($1.counts.total ?? 0) }, modified: modified, offset: 0,
                                          version: version, boundary: digest)
            if previous == nil && rows.isEmpty { continue }
            guard previous?.boundary != cursor.boundary else { continue }
            updates.append(.init(accountID: nil, source: source, rows: rows, cursor: cursor, previous: previous))
        }
        guard try await ledger.replaceTokenUsage(provider: provider, updates: updates, observedAt: now)
        else { throw AIManagerError.sourceChanged }
    }

    private struct GrokState: Codable {
        var digest: NativeLogDigest
        var project: String
        /// The file's earliest turn, and the account its rows were saved under.
        var first: Date?
        var account: String?
    }

    /// The Grok user ids that `~/.grok/logs/unified.jsonl` showed signed in, and the first time it did.
    /// Kept in a ledger cursor, so a rotated log keeps the evidence.
    private struct GrokLogin: Codable { var digest: NativeLogDigest; var first: Date?; var users: [String] }

    /// The saved account a Grok Build turn belongs to: the log showed exactly one user id and it is that
    /// account's. Turns before the first sign-in line stay shared, since nothing shows who ran them.
    static func grokOwner(log: URL, users: [String: String], into ledger: CodexUsageStatisticsCache, now: Date) async throws
        -> (account: String, since: Date)? {
        let provider = ProviderID.grokBuild.rawValue, source = "native:grok-login"
        let old = try await ledger.tokenCursor(provider: provider, source: source)
        var login = old?.state.flatMap { try? JSONDecoder().decode(GrokLogin.self, from: $0) }
        // A fresh URL: resource values are cached per URL instance.
        if let values = try? URL(fileURLWithPath: log.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
           let size = values.fileSize, let modified = values.contentModificationDate,
           old?.size != Int64(size) || old?.modified != modified {
            var resume: NativeLogReader.Resume?
            if let old, let login, old.size <= size, try NativeLogReader.boundary(log, offset: Int(old.offset)) == old.boundary {
                resume = (Int(old.size), Int(old.offset), login.digest)
            }
            var first = login?.first, found = Set(login?.users ?? [])
            let marker = Data("user_info check".utf8)
            let result = try NativeLogReader.read(log, size: size, resume: resume, limit: size) { line, _ in
                guard line.range(of: marker) != nil, let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      object["msg"] as? String == "auth init user_info check",
                      let user = (object["ctx"] as? [String: Any])?["user_id"] as? String, !user.isEmpty,
                      let time = (object["ts"] as? String).flatMap({ UsageHistory.firstEventDate($0 + ":0") }) else { return }
                found.insert(user)
                first = min(first ?? time, time)
            }
            login = GrokLogin(digest: result.digest, first: first, users: found.sorted())
            let cursor = TokenUsageCursor(size: Int64(size), modified: modified, offset: Int64(result.offset), version: version,
                boundary: try NativeLogReader.boundary(log, offset: result.offset), state: try data(login))
            _ = try await ledger.replaceTokenUsage(provider: provider, updates: [.init(accountID: nil, source: source, rows: [],
                cursor: cursor, previous: old)], observedAt: now)
        }
        guard let login, let first = login.first, login.users.count == 1, let account = users[login.users[0]] else { return nil }
        return (account, first)
    }

    static func grok(_ root: URL, into ledger: CodexUsageStatisticsCache, owner: (account: String, since: Date)? = nil,
                     now: Date) async throws {
        let provider = ProviderID.grokBuild.rawValue
        let known = try await ledger.tokenCursors(provider: provider)
        let (found, walkFailure) = try files(root, since: since(now), maximum: 199_999_999) { $0 == "updates.jsonl" }
        var failure = walkFailure
        let rootPath = root.resolvingSymlinksInPath().path
        let marker = Data("turn_completed".utf8)
        let firstQuarter = Int64(floor(now.timeIntervalSince1970 / 86_400) - 1) * 96
        func account(_ first: Date?) -> String? {
            guard let owner, let first, first >= owner.since else { return nil }
            return owner.account
        }
        for file in found {
            do {
            let path = file.url.path, source = filePrefix + path
            let raw = path.dropFirst(rootPath.count).split(separator: "/").first.map(String.init) ?? ""
            let project = raw.removingPercentEncoding ?? raw
            let old = known[source]
            let state = old?.state.flatMap { try? JSONDecoder().decode(GrokState.self, from: $0) }
            // A state saved before owners were known has no `first`; read it once more to learn it.
            let sameOwner = state.map { (owner == nil || $0.first != nil) && account($0.first) == $0.account } ?? false
            if let old, old.version == version, state?.project == project, sameOwner, old.size == Int64(file.size),
               old.modified == file.modified { continue }
            var resume: NativeLogReader.Resume?
            if let old, let state, old.version == version, state.project == project, sameOwner, old.size < file.size,
               old.offset >= 0, old.offset <= old.size, try NativeLogReader.boundary(file.url, offset: Int(old.offset)) == old.boundary {
                resume = (Int(old.size), Int(old.offset), state.digest)
            }
            var rows: [TokenUsageRow] = [], seen = Set<String>()
            func read() throws -> (offset: Int, digest: NativeLogDigest) {
            rows = []; seen = []
            return try NativeLogReader.read(file.url, size: file.size, resume: resume, limit: file.size) { line, offset in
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
            }
            var result = try read()
            // A file with no turns yet keeps `distantFuture`, so it is not reread on every scan.
            var first = ([resume == nil ? nil : state?.first] + rows.map(\.start)).compactMap { $0 }.min() ?? .distantFuture
            if resume != nil, account(first) != state?.account {
                // An appended turn older than the first sign-in moves the whole file back to shared.
                resume = nil
                result = try read()
                first = rows.compactMap(\.start).min() ?? .distantFuture
            }
            let cursor = TokenUsageCursor(size: Int64(file.size), modified: file.modified, offset: Int64(result.offset),
                version: version, boundary: try NativeLogReader.boundary(file.url, offset: result.offset),
                state: try data(GrokState(digest: result.digest, project: project, first: first, account: account(first))))
            try file.check()
            let update = TokenUsageSourceUpdate(accountID: account(first), source: source, rows: rows, cursor: cursor,
                                                previous: old, append: resume != nil)
            guard try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now)
            else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }
}
