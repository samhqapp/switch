import CSQLite
import Foundation

/// SQLite's data_version is comparable only on the same connection. Keep one read-only handle
/// per selected history file, with no transaction held between quota refreshes.
final class OpenCodeSpendHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var databases: [URL: Database] = [:]
    private enum Message: Hashable {
        case id(String)
        case anonymous(URL, String, Int64)
    }
    private var counted: [Message: MajorsSpend.Entry] = [:]
    private var days: [Date: MajorsSpend.Entry] = [:]
    private var paidMessages: [Date: Int] = [:]
    private var lastCalendar: Calendar?
    private var lastSince: Date?

    func dailyTotals(files: [URL], since: Date, calendar: Calendar) -> [MajorsSpend.Entry] {
        lock.lock()
        defer { lock.unlock() }
        var rebuild = lastSince != since || lastCalendar != calendar || Set(databases.keys) != Set(files)
        var changes = Set<Message>()
        databases = databases.filter { files.contains($0.key) }
        for file in files {
            do {
                var info = stat()
                guard stat(file.path, &info) == 0 else { throw ReadError.unavailable }
                if databases[file]?.inode != info.st_ino || databases[file]?.device != info.st_dev {
                    databases[file] = nil
                    databases[file] = try Database(file: file, info: info)
                    rebuild = true
                }
                if try databases[file]?.refresh(since: since, size: info.st_size, changes: &changes) == true { rebuild = true }
            } catch {
                databases[file] = nil
                rebuild = true
            }
        }
        let tables = files.flatMap { databases[$0]?.tables ?? [] }
        if rebuild {
            counted.removeAll(keepingCapacity: true)
            days.removeAll(keepingCapacity: true)
            paidMessages.removeAll(keepingCapacity: true)
            for table in tables { changes.formUnion(table.rows.keys) }
        }
        func add(_ entry: MajorsSpend.Entry, sign: Int) {
            let day = calendar.startOfDay(for: entry.date)
            var total = days[day] ?? MajorsSpend.Entry(date: day, cost: 0, tokens: 0)
            if let cost = entry.cost, cost > 0 {
                paidMessages[day, default: 0] += sign
                total.cost = paidMessages[day] == 0 ? 0 : (total.cost ?? 0) + Double(sign) * cost
            }
            total.tokens += sign * entry.tokens
            days[day] = total
        }
        for key in changes {
            let current = tables.lazy.compactMap { $0.rows[key] }.first { $0.date >= since }
            guard current != counted[key] else { continue }
            if let previous = counted[key] { add(previous, sign: -1) }
            if let current { add(current, sign: 1) }
            counted[key] = current
        }
        lastCalendar = calendar
        lastSince = since
        return Array(days.values)
    }

    private enum ReadError: Error { case unavailable }

    private final class Table {
        let name: String
        var cursor: Int64?
        var rows: [Message: MajorsSpend.Entry] = [:]
        var active: [Int64: Message] = [:]

        init(name: String) { self.name = name }
    }

    private final class Database {
        let file: URL
        let inode: ino_t
        let device: dev_t
        let db: OpaquePointer
        var tables: [Table] = []
        var version: Int64?
        var schema: Int64?
        var size: off_t = 0
        var pages: Int64 = 0
        var oldest: Date?

        init(file: URL, info: stat) throws {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
                sqlite3_close(handle)
                throw ReadError.unavailable
            }
            db = handle
            self.file = file
            inode = info.st_ino
            device = info.st_dev
            sqlite3_busy_timeout(db, 1_500)
        }

        deinit { sqlite3_close(db) }

        func refresh(since: Date, size: off_t, changes: inout Set<Message>) throws -> Bool {
            let version = try integer("PRAGMA data_version")
            guard version != self.version || size < self.size || since < (oldest ?? .distantFuture) else { return false }
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw ReadError.unavailable }
            defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            let schema = try integer("PRAGMA schema_version")
            let pages = try integer("PRAGMA page_count")
            var rebuild = schema != self.schema || size < self.size || pages < self.pages || since < (oldest ?? .distantFuture)
            if rebuild {
                tables = []
                for name in ["message", "session_message"] {
                    var columns = Set<String>()
                    try query("PRAGMA table_info(\(name))") { stmt in
                        columns.insert(String(cString: sqlite3_column_text(stmt, 1)))
                    }
                    if columns.isSuperset(of: ["id", "data", "time_created"]), name == "message" || columns.contains("type") {
                        tables.append(Table(name: name))
                    }
                }
            }
            for table in tables {
                if try refresh(table, since: since, changes: &changes) { rebuild = true }
            }
            self.version = version
            self.schema = schema
            self.size = size
            self.pages = pages
            oldest = since
            return rebuild
        }

        private func refresh(_ table: Table, since: Date, changes: inout Set<Message>) throws -> Bool {
            let upper = try integer("SELECT COALESCE(MAX(rowid), 0) FROM \(table.name)")
            let shrank = upper < (table.cursor ?? .min)
            if shrank {
                table.cursor = nil
                table.rows.removeAll()
                table.active.removeAll()
            }
            if since != oldest {
                table.rows = table.rows.filter { $0.value.date >= since }
            }
            let assistant = table.name == "message" ? "json_extract(data,'$.role') = 'assistant'" : "type = 'assistant'"
            let running = table.name == "message" ? "0" : "(type = 'compaction' AND json_extract(data,'$.status') = 'running')"
            let completed = table.name == "message" ? "0" : "(type = 'compaction' AND json_extract(data,'$.status') = 'completed')"
            let active = "((\(assistant) AND json_extract(data,'$.time.completed') IS NULL) OR \(running))"
            let hosted = "COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) IN ('opencode-go','opencode')"
            let sql = """
                SELECT rowid, id, time_created, \(active), json_extract(data,'$.cost'),
                       COALESCE(json_extract(data,'$.tokens.total'), COALESCE(json_extract(data,'$.tokens.input'),0)
                       + COALESCE(json_extract(data,'$.tokens.output'),0) + COALESCE(json_extract(data,'$.tokens.reasoning'),0)
                       + COALESCE(json_extract(data,'$.tokens.cache.read'),0) + COALESCE(json_extract(data,'$.tokens.cache.write'),0)),
                       ((\(assistant) OR \(completed)) AND \(hosted) AND json_type(data,'$.cost') IN ('integer','real'))
                FROM \(table.name)
                """
            func read(_ predicate: String?) throws {
                // On a warm read, seek rowids even when v2 also offers its 30-day time index.
                let range = predicate.map { " NOT INDEXED WHERE \($0) AND" } ?? " WHERE"
                try query(sql + range + " time_created >= ?1 AND json_valid(data) AND (\(assistant) OR \(running) OR \(completed))",
                          since: since.timeIntervalSince1970 * 1000) { stmt in
                    let row = sqlite3_column_int64(stmt, 0)
                    let key = sqlite3_column_text(stmt, 1).map { Message.id(String(cString: $0)) }
                        ?? .anonymous(file, table.name, row)
                    if sqlite3_column_int(stmt, 3) != 0 { table.active[row] = key }
                    let ms = sqlite3_column_double(stmt, 2)
                    guard sqlite3_column_int(stmt, 6) != 0, ms > 0 else { return }
                    table.rows[key] = MajorsSpend.Entry(date: Date(timeIntervalSince1970: ms / 1000),
                        cost: max(0, sqlite3_column_double(stmt, 4)),
                        tokens: Fmt.clampedInt(sqlite3_column_double(stmt, 5), 0...1_000_000_000_000_000))
                    changes.insert(key)
                }
            }
            let pending = Array(table.active.keys)
            for key in table.active.values {
                table.rows[key] = nil
                changes.insert(key)
            }
            table.active.removeAll(keepingCapacity: true)
            for start in stride(from: 0, to: pending.count, by: 500) {
                let keys = pending[start..<min(start + 500, pending.count)].map(String.init).joined(separator: ",")
                try read("rowid IN (\(keys))")
            }
            // shortcut: external edits to settled rows need a rebuild; use an indexed change log if OpenCode adds one.
            if let cursor = table.cursor {
                if upper > cursor { try read("rowid > \(cursor)") }
            } else {
                try read(nil)
            }
            table.cursor = upper
            return shrank
        }

        private func integer(_ sql: String) throws -> Int64 {
            var value: Int64?
            try query(sql) { value = sqlite3_column_int64($0, 0) }
            guard let value else { throw ReadError.unavailable }
            return value
        }

        private func query(_ sql: String, since: Double? = nil,
                           row: (OpaquePointer) -> Void) throws {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw ReadError.unavailable }
            if let since { sqlite3_bind_double(stmt, 1, since) }
            var code = sqlite3_step(stmt)
            while code == SQLITE_ROW {
                row(stmt)
                code = sqlite3_step(stmt)
            }
            guard code == SQLITE_DONE else { throw ReadError.unavailable }
        }
    }
}
