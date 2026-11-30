import CSQLite
import Foundation

/// Antigravity CLI (`agy`) keeps one SQLite file per conversation in `~/.gemini/antigravity-cli/conversations`.
/// Each model call is a `steps` row whose `metadata` protobuf holds the call time (field 1) and its token
/// counts (field 9: 1 model, 2 input, 3 output, 4 cache write, 5 cache read, 7 response id). `gen_metadata`
/// names each model (field 1: 3 model, 19 name). Read in place and read-only; no message text is read.
public enum AntigravityTokenIngest {
    static let provider = ProviderID.antigravityCLI.rawValue
    private static let version = 1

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

    /// Re-reads only conversations whose database or WAL changed. A deleted conversation keeps its days.
    static func ingest(_ folder: URL, into ledger: CodexUsageStatisticsCache, now: Date) async throws {
        let names: [URL]
        do {
            names = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        let known = try await ledger.tokenCursors(provider: provider)
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        let since = Date(timeIntervalSince1970: Double(today - UsageHistory.windowDays + 1) * 86_400)
        var failure: Error?
        for candidate in names.sorted(by: { $0.path < $1.path }) where candidate.pathExtension == "db" {
            do {
                let url = candidate.resolvingSymlinksInPath()
                guard let before = stamp(url), before.modified >= since else { continue }
                let source = "native:file:" + url.path
                let cursor = TokenUsageCursor(size: Int64(before.size), modified: before.modified, offset: 0,
                                              version: version, boundary: before.wal)
                guard known[source] != cursor else { continue }
                var rows: [TokenUsageRow] = []
                for call in try calls(in: url) where call.date >= since {
                    let seconds = call.date.timeIntervalSince1970
                    let day = Int(floor(seconds / 86_400))
                    var row = TokenUsageRow(
                        day: ClaudeCostScanner.utcDayName(day), model: call.model, counts: call.counts,
                        coverage: NativeTokenIngest.coverage(call.counts),
                        eventID: CoreSupport.digest(Data(("antigravity\u{0}" + call.id).utf8)),
                        sessionID: url.deletingPathExtension().lastPathComponent, start: call.date)
                    rows.append(row)
                    if day >= today - 1 {
                        row.quarter = Int64(floor(seconds / 900))
                        rows.append(row)
                    }
                }
                guard let after = stamp(url), after.size == before.size, after.modified == before.modified,
                      after.wal == before.wal else { throw AIManagerError.sourceChanged }
                let update = TokenUsageSourceUpdate(accountID: nil, source: source, rows: rows, cursor: cursor,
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
