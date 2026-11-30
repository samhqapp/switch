import CSQLite
import Foundation

/// Rows share a billing rate only when their original requests used the same tier, speed
/// and cost source. A recent row also serves the 15-minute chart.
struct ClaudeUsageBucket: Codable, Hashable {
    var session: String?
    var model: String?
    var day: Int
    var localDay: Double
    var quarter: Int?
    var long: Bool
    var fast: Bool
    var carried: Bool
    var missingCache: Int
    /// Indexes in the path-sorted overlap group. A singleton uses its owning file.
    var members: [Int]?
}

struct ClaudeBucketSum: Codable, Hashable {
    var input = 0, output = 0, read = 0, write5m = 0, write1h = 0
    var carried: Double = 0
    var first = Double.greatestFiniteMagnitude
    var total: Int { input + output + read + write5m + write1h }

    mutating func add(_ row: Self) {
        input += row.input
        output += row.output
        read += row.read
        write5m += row.write5m
        write1h += row.write1h
        carried += row.carried
        first = min(first, row.first)
    }

    func cost(_ key: ClaudeUsageBucket, table: inout ModelRateTable) -> Double? {
        if key.carried { return carried }
        guard let model = key.model else { return nil }
        if model == "<synthetic>" { return 0 }
        return table.resolve(model)?.cost(input: input, output: output, cacheRead: read,
            cacheWrite5m: write5m, cacheWrite1h: write1h, fast: key.fast, longContext: key.long)
    }
}

typealias ClaudeBucketMap = [ClaudeUsageBucket: ClaudeBucketSum]

/// Only copied responses need durable identity when one supporting log disappears.
struct ClaudeCopyIdentity: Codable, Hashable {
    var message: String
    var exact: String
    var side: Bool

    init(message: String, request: String?, side: Bool) {
        self.message = CoreSupport.digest(Data(message.utf8))
        self.exact = CoreSupport.digest(Data((self.message + (request ?? "")).utf8))
        self.side = side
    }

    func matches(_ other: Self) -> Bool {
        exact == other.exact || (message == other.message && (side || other.side))
    }
}

struct ClaudeCopyMember: Codable { var identity: ClaudeCopyIdentity; var time: Double }

/// The disposable SQLite file holds only winners during one import. Its cache is bounded
/// even when thousands of files replay the same conversation.
final class ClaudeWinnerIndex {
    private let db: OpaquePointer
    private var lookup: OpaquePointer?, insert: OpaquePointer?, addMembers: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let failure = AIManagerError.operationFailed("Could not aggregate Claude usage.")

    init() throws {
        var opened: OpaquePointer?
        guard sqlite3_open("", &opened) == SQLITE_OK, let opened else {
            sqlite3_close(opened)
            throw Self.failure
        }
        db = opened
        let sql = """
            PRAGMA journal_mode=OFF;
            PRAGMA cache_size=-1024;
            PRAGMA temp_store=FILE;
            CREATE TABLE winner(mid TEXT, req TEXT, side INTEGER, speed INTEGER, total INTEGER,
                bucket INTEGER, stamp REAL, i INTEGER, o INTEGER, r INTEGER, w5 INTEGER, w1 INTEGER, cost REAL,
                owner INTEGER, members TEXT);
            CREATE INDEX by_message ON winner(mid,req);
            BEGIN;
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, """
                SELECT rowid,side,speed,total,owner,members FROM winner
                WHERE mid=?1 AND (req=?2 OR side=1 OR ?3=1)
                ORDER BY (req=?2) DESC,rowid LIMIT 1
                """, -1, &lookup, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, """
                INSERT OR REPLACE INTO winner(rowid,mid,req,side,speed,total,bucket,stamp,i,o,r,w5,w1,cost,owner,members)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, -1, &insert, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "UPDATE winner SET members=? WHERE rowid=?", -1, &addMembers, nil) == SQLITE_OK
        else { throw Self.failure }
    }

    deinit {
        sqlite3_finalize(lookup)
        sqlite3_finalize(insert)
        sqlite3_finalize(addMembers)
        sqlite3_close(db)
    }

    func add(_ e: ClaudeUsageEvent, id: String, bucket: Int, owner: Int) throws {
        let req = e.requestID ?? ""
        sqlite3_reset(lookup)
        guard sqlite3_bind_text(lookup, 1, id, Int32(id.utf8.count), Self.transient) == SQLITE_OK,
              sqlite3_bind_text(lookup, 2, req, Int32(req.utf8.count), Self.transient) == SQLITE_OK,
              sqlite3_bind_int(lookup, 3, e.sidechain ? 1 : 0) == SQLITE_OK else { throw Self.failure }
        let step = sqlite3_step(lookup)
        var previous: Int64?
        var members = ""
        if step == SQLITE_ROW {
            let side = sqlite3_column_int(lookup, 1) != 0
            let speed = sqlite3_column_int(lookup, 2) != 0
            let total = Int(sqlite3_column_int64(lookup, 3))
            let wins: Bool
            if side != e.sidechain { wins = side }
            else if e.total != total { wins = e.total > total }
            else { wins = e.hasSpeed && !speed }
            previous = sqlite3_column_int64(lookup, 0)
            let former = Int(sqlite3_column_int64(lookup, 4))
            members = sqlite3_column_text(lookup, 5).map { String(cString: $0) } ?? ""
            let old = members
            if owner != former {
                var files = Set(members.split(separator: ",").compactMap { Int($0) })
                files.insert(former)
                files.insert(owner)
                members = files.sorted().map(String.init).joined(separator: ",")
            }
            if !wins {
                if members != old {
                    sqlite3_reset(lookup)
                    sqlite3_reset(addMembers)
                    guard sqlite3_bind_text(addMembers, 1, members, -1, Self.transient) == SQLITE_OK,
                          sqlite3_bind_int64(addMembers, 2, previous!) == SQLITE_OK,
                          sqlite3_step(addMembers) == SQLITE_DONE else { throw Self.failure }
                }
                return
            }
        } else if step != SQLITE_DONE { throw Self.failure }
        sqlite3_reset(lookup)
        sqlite3_reset(insert)
        let identity = previous.map { sqlite3_bind_int64(insert, 1, $0) } ?? sqlite3_bind_null(insert, 1)
        guard identity == SQLITE_OK,
              sqlite3_bind_text(insert, 2, id, Int32(id.utf8.count), Self.transient) == SQLITE_OK,
              sqlite3_bind_text(insert, 3, req, Int32(req.utf8.count), Self.transient) == SQLITE_OK,
              sqlite3_bind_int(insert, 4, e.sidechain ? 1 : 0) == SQLITE_OK,
              sqlite3_bind_int(insert, 5, e.hasSpeed ? 1 : 0) == SQLITE_OK,
              sqlite3_bind_int64(insert, 6, Int64(e.total)) == SQLITE_OK,
              sqlite3_bind_int64(insert, 7, Int64(bucket)) == SQLITE_OK,
              sqlite3_bind_double(insert, 8, e.time.timeIntervalSince1970) == SQLITE_OK,
              sqlite3_bind_int64(insert, 9, Int64(e.input)) == SQLITE_OK,
              sqlite3_bind_int64(insert, 10, Int64(e.output)) == SQLITE_OK,
              sqlite3_bind_int64(insert, 11, Int64(e.cacheRead)) == SQLITE_OK,
              sqlite3_bind_int64(insert, 12, Int64(e.cacheWrite5m)) == SQLITE_OK,
              sqlite3_bind_int64(insert, 13, Int64(e.cacheWrite1h)) == SQLITE_OK,
              sqlite3_bind_double(insert, 14, e.costUSD ?? 0) == SQLITE_OK,
              sqlite3_bind_int64(insert, 15, Int64(owner)) == SQLITE_OK,
              sqlite3_bind_text(insert, 16, members, -1, Self.transient) == SQLITE_OK,
              sqlite3_step(insert) == SQLITE_DONE else { throw Self.failure }
    }

    func sums(_ visit: (Int, [Int]?, ClaudeBucketSum) -> Void) throws {
        sqlite3_reset(lookup)
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT bucket,sum(i),sum(o),sum(r),sum(w5),sum(w1),sum(cost),min(stamp),members
            FROM winner GROUP BY bucket,members
            """, -1, &query, nil) == SQLITE_OK else { throw Self.failure }
        defer { sqlite3_finalize(query) }
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            func integer(_ index: Int32) -> Int { Int(sqlite3_column_int64(query, index)) }
            let members = sqlite3_column_text(query, 8).map { String(cString: $0) } ?? ""
            visit(integer(0), members.isEmpty ? nil : members.split(separator: ",").compactMap { Int($0) },
                  ClaudeBucketSum(input: integer(1), output: integer(2), read: integer(3),
                write5m: integer(4), write1h: integer(5), carried: sqlite3_column_double(query, 6),
                first: sqlite3_column_double(query, 7)))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.failure }
    }

    func copies(_ visit: (Int, [Int], ClaudeBucketSum, ClaudeCopyMember) -> Void) throws {
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT bucket,members,mid,req,side,stamp,i,o,r,w5,w1,cost FROM winner WHERE members!=''
            """, -1, &q, nil) == SQLITE_OK else { throw Self.failure }
        defer { sqlite3_finalize(q) }
        var step = sqlite3_step(q)
        while step == SQLITE_ROW {
            func string(_ i: Int32) -> String {
                guard let text = sqlite3_column_text(q, i) else { return "" }
                return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(q, i))), as: UTF8.self)
            }
            func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(q, i)) }
            let stamp = sqlite3_column_double(q, 5)
            let sum = ClaudeBucketSum(input: int(6), output: int(7), read: int(8), write5m: int(9), write1h: int(10),
                                     carried: sqlite3_column_double(q, 11), first: stamp)
            let identity = ClaudeCopyIdentity(message: string(2), request: string(3), side: int(4) != 0)
            visit(int(0), string(1).split(separator: ",").compactMap { Int($0) }, sum, .init(identity: identity, time: stamp))
            step = sqlite3_step(q)
        }
        guard step == SQLITE_DONE else { throw Self.failure }
    }
}
