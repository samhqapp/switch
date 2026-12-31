import CSQLite
import Foundation
import XCTest
@testable import AIManagerCore

final class ConversationArchiveTests: XCTestCase {
    private var root: URL!
    private var source: URL { root.appending(path: "session.jsonl") }
    private var database: URL { root.appending(path: "session.sqlite") }
    private var restored: URL { root.appending(path: "restored.jsonl") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ConversationArchiveTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// Random bytes hold newlines, zeros and invalid UTF-8, and do not compress.
    private func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        return data
    }

    private func ownerRow(_ organization: String, account: String? = nil) -> Data {
        let accountField = account.map { #""accountUuid":"\#($0)","# } ?? ""
        return Data((#"{"type":"session-owner",\#(accountField)"organizationUuid":"\#(organization)"}"# + "\n").utf8)
    }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private func assertNoLeftovers(_ expected: Set<String>, line: UInt = #line) throws {
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), expected, line: line)
    }

    private func edit(_ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertGreaterThan(sqlite3_changes(db), 0, sql)
    }

    func testBinaryRoundTripAcrossChunks() throws {
        for size in [0, 1, ConversationArchive.chunkSize, 2 * ConversationArchive.chunkSize + 17] {
            let bytes = randomBytes(size)
            try bytes.write(to: source)
            _ = try ConversationArchive.pack(source: source, database: database)
            try ConversationArchive.unpack(database: database, destination: restored)
            XCTAssertTrue(try Data(contentsOf: restored) == bytes, "\(size) bytes")
            XCTAssertTrue(try Data(contentsOf: source) == bytes, "The source changed at \(size) bytes")
            XCTAssertEqual(try permissions(database), 0o600)
            XCTAssertEqual(try permissions(restored), 0o600)
            try assertNoLeftovers(["session.jsonl", "session.sqlite", "restored.jsonl"])
            try FileManager.default.removeItem(at: database)
            try FileManager.default.removeItem(at: restored)
        }
    }

    func testReturnsOrganizationsWithoutAnAccountAndAcrossChunkEdges() throws {
        let first = UUID().uuidString.lowercased()
        let split = UUID().uuidString.lowercased()
        let last = UUID().uuidString.lowercased()
        let quoted = UUID().uuidString.lowercased()
        var bytes = ownerRow(first)
        bytes.append(ownerRow(first.uppercased(), account: UUID().uuidString))
        bytes.append(Data((#"{"type":"user","text":"\"session-owner\"","organizationUuid":"\#(quoted)"}"# + "\n").utf8))
        bytes.append(Data(#"{"type":"session-owner","organizationUuid":"broken"}"#.utf8) + Data([10]))
        // One long line that ends 21 bytes before the chunk edge, so the next owner row is cut in two.
        bytes.append(Data(repeating: 120, count: ConversationArchive.chunkSize - bytes.count - 21))
        bytes.append(10)
        bytes.append(ownerRow(split))
        bytes.append(ownerRow(last).dropLast())
        try bytes.write(to: source)

        XCTAssertEqual(try ConversationArchive.pack(source: source, database: database), [first, split, last])
        try ConversationArchive.unpack(database: database, destination: restored)
        XCTAssertTrue(try Data(contentsOf: restored) == bytes)
    }

    func testLinkedParentStillRejectsLinkedDatabase() throws {
        let parent = root.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: root)
        let db = parent.appending(path: "session.sqlite")
        try Data("fixture".utf8).write(to: source)
        _ = try ConversationArchive.pack(source: source, database: db)
        try ConversationArchive.unpack(database: db, destination: restored)
        XCTAssertEqual(try Data(contentsOf: restored), try Data(contentsOf: source))
        let alias = parent.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: db)
        XCTAssertThrowsError(try ConversationArchive.unpack(database: alias, destination: parent.appending(path: "other")))
    }

    func testNoOwnerRowReturnsAnEmptySet() throws {
        try Data("{\"type\":\"user\"}\n".utf8).write(to: source)
        XCTAssertEqual(try ConversationArchive.pack(source: source, database: database), [])
    }

    func testRejectsTamperedRows() throws {
        try randomBytes(2 * ConversationArchive.chunkSize + 17).write(to: source)
        _ = try ConversationArchive.pack(source: source, database: database)
        let good = try Data(contentsOf: database)
        for sql in [
            "DELETE FROM archive",
            "UPDATE archive SET version = 2",
            "UPDATE archive SET sha256 = zeroblob(32)",
            "UPDATE archive SET byte_count = byte_count - 1",
            "UPDATE archive SET byte_count = byte_count + 1",
            "UPDATE archive SET chunk_count = chunk_count + 1",
            "DELETE FROM chunks WHERE position = 2",
            "DELETE FROM chunks WHERE position = 0",
            "UPDATE chunks SET data = zeroblob(100) WHERE position = 1",
            "UPDATE chunks SET data = zeroblob(8388608) WHERE position = 1",
            "UPDATE chunks SET byte_count = 1099511627776 WHERE position = 1",
            "UPDATE chunks SET data = (SELECT data FROM chunks WHERE position = 0) WHERE position = 1",
        ] {
            try good.write(to: database)
            try edit(sql)
            XCTAssertThrowsError(try ConversationArchive.unpack(database: database, destination: restored), sql)
            try assertNoLeftovers(["session.jsonl", "session.sqlite"])
        }
    }

    func testRejectsTruncationAndFlippedBytes() throws {
        try randomBytes(ConversationArchive.chunkSize + 17).write(to: source)
        _ = try ConversationArchive.pack(source: source, database: database)
        let good = try Data(contentsOf: database)
        var flipped = good
        flipped[good.count / 2] ^= 1
        for damaged in [Data(), good.prefix(100), good.prefix(good.count / 2), good.dropLast(4096), flipped] {
            try damaged.write(to: database)
            XCTAssertThrowsError(try ConversationArchive.unpack(database: database, destination: restored))
            try assertNoLeftovers(["session.jsonl", "session.sqlite"])
        }
    }

    func testNeverReplacesAnExistingFile() throws {
        let bytes = Data("conversation\n".utf8)
        let other = Data("keep me".utf8)
        try bytes.write(to: source)
        try other.write(to: database)
        XCTAssertThrowsError(try ConversationArchive.pack(source: source, database: database))
        XCTAssertEqual(try Data(contentsOf: database), other)

        try FileManager.default.removeItem(at: database)
        _ = try ConversationArchive.pack(source: source, database: database)
        try other.write(to: restored)
        XCTAssertThrowsError(try ConversationArchive.unpack(database: database, destination: restored))
        XCTAssertEqual(try Data(contentsOf: restored), other)

        // A dangling link is also an existing item.
        try FileManager.default.removeItem(at: restored)
        try FileManager.default.createSymbolicLink(at: restored, withDestinationURL: root.appending(path: "missing"))
        XCTAssertThrowsError(try ConversationArchive.unpack(database: database, destination: restored))
        try assertNoLeftovers(["session.jsonl", "session.sqlite", "restored.jsonl"])
    }

    func testRejectsLinksFoldersAndLeftoverJournals() throws {
        let files = FileManager.default
        try Data("conversation\n".utf8).write(to: source)
        let link = root.appending(path: "link")
        let output = root.appending(path: "output")

        try files.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try ConversationArchive.pack(source: link, database: output))
        try files.removeItem(at: link)
        try files.linkItem(at: source, to: link)
        XCTAssertThrowsError(try ConversationArchive.pack(source: link, database: output))
        try files.removeItem(at: link)
        XCTAssertThrowsError(try ConversationArchive.pack(source: root, database: output))

        _ = try ConversationArchive.pack(source: source, database: database)
        try files.createSymbolicLink(at: link, withDestinationURL: database)
        XCTAssertThrowsError(try ConversationArchive.unpack(database: link, destination: output))
        try files.removeItem(at: link)
        let journal = root.appending(path: "session.sqlite-journal")
        try Data("old".utf8).write(to: journal)
        XCTAssertThrowsError(try ConversationArchive.unpack(database: database, destination: output))
        try files.removeItem(at: journal)
        try assertNoLeftovers(["session.jsonl", "session.sqlite"])
    }

    func testCancellationLeavesNoFile() async throws {
        try Data("conversation\n".utf8).write(to: source)
        let (source, database, restored) = (self.source, self.database, self.restored)
        let packing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try ConversationArchive.pack(source: source, database: database)
        }
        do {
            try await packing.value
            XCTFail("A cancelled pack must throw")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        try assertNoLeftovers(["session.jsonl"])

        _ = try ConversationArchive.pack(source: source, database: database)
        let unpacking = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try ConversationArchive.unpack(database: database, destination: restored)
        }
        do {
            try await unpacking.value
            XCTFail("A cancelled unpack must throw")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        try assertNoLeftovers(["session.jsonl", "session.sqlite"])
    }
}
