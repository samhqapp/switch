import CSQLite
import Foundation

/// Antigravity CLI (`agy`) keeps one SQLite file per conversation in `~/.gemini/antigravity-cli/conversations`.
/// Each model call is a `steps` row whose `metadata` protobuf holds the call time (field 1) and its token
/// counts (field 9: 1 model, 2 new input, 3 output, 4 cache write, 5 cache read, 7 response id; 3 already is
/// 9 reasoning + 10 text). `gen_metadata` repeats the same counts and names each model (field 1: 3 model, 19 name);
/// its rows with no step are failed calls with no tokens. Read in place and read-only; no message text is read.
/// The account comes from `agy`'s process logs (`log/*.log`): each holds the signed-in `email=` and the
/// conversation ids that process ran.
public enum AntigravityTokenIngest {
    static let provider = ProviderID.antigravityCLI.rawValue
    private static let version = 2

    public static func conversationsFolder(home: URL) -> URL {
        home.appending(path: ".gemini/antigravity-cli/conversations", directoryHint: .isDirectory)
    }

    struct Call: Equatable {
        var id: String
        var date: Date
        var model: String?
        var counts: TokenUsageCounts
    }

    static func calls(in database: URL) throws -> [Call] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)

        var models: [UInt64: String] = [:]
        try? blobs(db, "SELECT data FROM gen_metadata") { data in
            guard let call = Proto(data)?.message(1), let model = call.varints[3],
                  let name = call.bytes[19].flatMap({ String(data: $0, encoding: .utf8) }), !name.isEmpty else { return }
            models[model] = name
        }
        var calls: [Call] = []
        try blobs(db, "SELECT metadata, idx FROM steps WHERE metadata IS NOT NULL ORDER BY idx") { data in
            guard let step = Proto(data), let usage = step.message(9), let time = step.message(1),
                  let seconds = time.varints[1] else { return }
            let date = Date(timeIntervalSince1970: Double(seconds) + Double(time.varints[2] ?? 0) / 1e9)
            func count(_ field: Int) -> Int64 { Int64(clamping: usage.varints[field] ?? 0) }
            let counts = TokenUsageCounts(input: count(2), output: count(3), cacheRead: count(5), cacheWrite: count(4),
                                          total: count(2) + count(3) + count(5) + count(4))
            let id = usage.bytes[7].flatMap { String(data: $0, encoding: .utf8) }
                ?? "\(database.lastPathComponent)#\(seconds)#\(calls.count)"
            calls.append(Call(id: id, date: date, model: usage.varints[1].flatMap { models[$0] }, counts: counts))
        }
        return calls
    }

    private static func blobs(_ db: OpaquePointer?, _ sql: String, _ each: (Data) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            guard let pointer = sqlite3_column_blob(statement, 0) else { continue }
            each(Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0))))
        }
    }

    /// Size and change time of the database and its WAL: `agy` writes new steps to the WAL first.
    private static func stamp(_ db: URL) -> (size: Int, modified: Date, wal: String)? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let values = try? db.resourceValues(forKeys: keys), values.isRegularFile == true,
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let wal = try? URL(fileURLWithPath: db.path + "-wal").resourceValues(forKeys: keys)
        return (size, modified, "wal:\(wal?.fileSize ?? -1):\(wal?.contentModificationDate?.timeIntervalSince1970 ?? -1)")
    }

    struct ProcessLog {
        var email: String
        var created: Date
        /// Conversations this process created or sent a message to.
        var ran: Set<String>
        /// Every conversation id the log names, such as one it only listed or watched.
        var named: Set<String>
    }

    private static let uuid = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    private static let ranPattern = try! NSRegularExpression(pattern:
        "(?:Created conversation|user message to conversation|Streaming conversation|cascade_id:)\\s*(\(uuid))")
    private static let namedPattern = try! NSRegularExpression(pattern: uuid)
    private static let emailPattern = try! NSRegularExpression(pattern: "email=([^\\s,\"]+)")

    /// Nil when the log has no single signed-in email.
    static func processLog(_ text: String, created: Date) -> ProcessLog? {
        let range = NSRange(text.startIndex..., in: text)
        func values(_ pattern: NSRegularExpression, group: Int) -> Set<String> {
            Set(pattern.matches(in: text, range: range).compactMap { Range($0.range(at: group), in: text).map { String(text[$0]) } })
        }
        let emails = Set(values(emailPattern, group: 1).map { $0.lowercased() })
        guard emails.count == 1, let email = emails.first else { return nil }
        return ProcessLog(email: email, created: created, ran: values(ranPattern, group: 1),
                          named: values(namedPattern, group: 0))
    }

    private final class LogCache: @unchecked Sendable {
        let lock = NSLock()
        var logs: [String: (size: Int, modified: Date, log: ProcessLog?)] = [:]
    }
    private static let logCache = LogCache()

    /// Reads only logs that are new or changed since the last call in this run.
    static func processLogs(in folder: URL) -> [ProcessLog] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        else { return [] }
        let paths = Set(files.map(\.path))
        logCache.lock.withLock { logCache.logs = logCache.logs.filter { paths.contains($0.key) } }
        var result: [ProcessLog] = []
        for file in files where file.pathExtension == "log" {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let size = values.fileSize, let modified = values.contentModificationDate else { continue }
            logCache.lock.lock()
            let cached = logCache.logs[file.path]
            logCache.lock.unlock()
            if let cached, cached.size == size, cached.modified == modified {
                if let log = cached.log { result.append(log) }
                continue
            }
            let log = (try? Data(contentsOf: file)).flatMap { data in
                processLog(String(decoding: data, as: UTF8.self), created: values.creationDate ?? modified)
            }
            logCache.lock.lock()
            logCache.logs[file.path] = (size, modified, log)
            logCache.lock.unlock()
            if let log { result.append(log) }
        }
        return result
    }

    /// The email of the process that ran the conversation; else of the one that named it; else, with no log naming
    /// it, of the newest process started before its first call. Nil when two accounts claim it or no log is older.
    static func email(conversation id: String, firstCall: Date?, logs: [ProcessLog]) -> String? {
        for claims in [logs.filter { $0.ran.contains(id) }, logs.filter { $0.named.contains(id) }] where !claims.isEmpty {
            let emails = Set(claims.map(\.email))
            return emails.count == 1 ? emails.first : nil
        }
        guard let firstCall else { return nil }
        return logs.filter { $0.created <= firstCall }.max { $0.created < $1.created }?.email
    }

    /// Re-reads only conversations whose database or WAL changed, or all of them when the saved accounts change.
    /// A deleted conversation keeps its days. `accounts` maps a lowercase email to its Switch account id.
    static func ingest(_ folder: URL, accounts: [String: String] = [:], into ledger: CodexUsageStatisticsCache,
                       now: Date) async throws {
        let names: [URL]
        do {
            names = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        let known = try await ledger.tokenCursors(provider: provider)
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        let since = Date(timeIntervalSince1970: Double(today - UsageHistory.windowDays + 1) * 86_400)
        let accountStamp = accounts.isEmpty ? "" : "|accounts:" + CoreSupport.digest(Data(
            accounts.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator: "\n").utf8))
        var logs: [ProcessLog]?
        var failure: Error?
        for candidate in names.sorted(by: { $0.path < $1.path }) where candidate.pathExtension == "db" {
            do {
                let url = candidate.resolvingSymlinksInPath()
                guard let before = stamp(url), before.modified >= since else { continue }
                let source = "native:file:" + url.path
                let cursor = TokenUsageCursor(size: Int64(before.size), modified: before.modified, offset: 0,
                                              version: version, boundary: before.wal + accountStamp)
                guard known[source] != cursor else { continue }
                let found = try calls(in: url)
                if logs == nil { logs = processLogs(in: folder.deletingLastPathComponent().appending(path: "log")) }
                let conversation = url.deletingPathExtension().lastPathComponent
                let accountID = email(conversation: conversation, firstCall: found.map(\.date).min(), logs: logs ?? [])
                    .flatMap { accounts[$0] }
                var rows: [TokenUsageRow] = []
                for call in found where call.date >= since {
                    let seconds = call.date.timeIntervalSince1970
                    let day = Int(floor(seconds / 86_400))
                    var row = TokenUsageRow(
                        day: ClaudeCostScanner.utcDayName(day), model: call.model, counts: call.counts,
                        coverage: NativeTokenIngest.coverage(call.counts),
                        eventID: CoreSupport.digest(Data(("antigravity\u{0}" + call.id).utf8)),
                        sessionID: conversation, start: call.date)
                    rows.append(row)
                    if day >= today - 1 {
                        row.quarter = Int64(floor(seconds / 900))
                        rows.append(row)
                    }
                }
                guard let after = stamp(url), after.size == before.size, after.modified == before.modified,
                      after.wal == before.wal else { throw AIManagerError.sourceChanged }
                let update = TokenUsageSourceUpdate(accountID: accountID, source: source, rows: rows, cursor: cursor,
                                                    previous: known[source])
                guard try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now)
                else { throw AIManagerError.sourceChanged }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }
}

/// The few protobuf wire types `agy` metadata uses. The first value of a field wins. Nil when malformed.
struct Proto {
    var varints: [Int: UInt64] = [:]
    var bytes: [Int: Data] = [:]

    init?(_ data: Data) {
        let buffer = [UInt8](data)
        var index = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0, shift: UInt64 = 0
            while index < buffer.count, shift < 64 {
                let byte = buffer[index]
                index += 1
                result |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
            return nil
        }
        while index < buffer.count {
            guard let key = varint(), key >> 3 > 0, key >> 3 < 1 << 29 else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                if varints[field] == nil { varints[field] = value }
            case 1: index += 8
            case 5: index += 4
            case 2:
                guard let length = varint(), length <= UInt64(buffer.count - index) else { return nil }
                if bytes[field] == nil { bytes[field] = Data(buffer[index..<index + Int(length)]) }
                index += Int(length)
            default: return nil
            }
            guard index <= buffer.count else { return nil }
        }
    }

    func message(_ field: Int) -> Proto? { bytes[field].flatMap(Proto.init) }
}
