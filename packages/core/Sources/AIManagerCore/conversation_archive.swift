import CryptoKit
import CSQLite
import Darwin
import Foundation
import libzstd

/// Keeps one conversation file, byte for byte, in a standalone SQLite database of zstd chunks.
/// The SHA-256 finds damage. It does not prove who wrote the archive.
enum ConversationArchive {
    static let chunkSize = 4 * 1024 * 1024
    private static let formatVersion: Int64 = 1
    private static let compressionLevel: Int32 = 3

    static func smallFileOrganizations(_ source: URL) throws -> [String] {
        var scanner = OwnerScanner()
        scanner.consume(try ArchiveFile(reading: source).read(upTo: 16_384))
        return scanner.finish().sorted()
    }

    /// Returns the lowercase organization UUIDs named by the file's session-owner rows, with or without an account.
    /// The source is only read. The database must not exist, and appears only after it was compared with the source.
    static func pack(source: URL, database: URL) throws -> Set<String> {
        let input = try ArchiveFile(reading: source)
        let before = try input.identity()
        return try publish(to: database) { partial in
            // Create the file ourselves, so it is private from the first byte.
            _ = try ArchiveFile(creating: partial)
            let organizations = try write(input, to: partial)

            try input.rewind()
            try read(partial) { chunk in
                guard try input.read(upTo: chunk.count) == chunk else {
                    throw AIManagerError.operationFailed("The conversation archive does not match its source.")
                }
            }
            guard try input.read(upTo: 1).isEmpty,
                  try input.identity() == before,
                  try ArchiveFile(reading: source).identity() == before else { throw AIManagerError.sourceChanged }
            return organizations
        }
    }

    /// The destination must not exist, and appears only after every byte passed the checksum.
    static func unpack(database: URL, destination: URL) throws {
        try publish(to: destination) { partial in
            let output = try ArchiveFile(creating: partial)
            try read(database) { try output.write($0) }
            try output.synchronize()
        }
    }

    // MARK: - Database

    private static func write(_ input: ArchiveFile, to url: URL) throws -> Set<String> {
        let database = try ArchiveDatabase(url, flags: SQLITE_OPEN_READWRITE)
        // A failed partial file is deleted whole, so it needs no journal file beside it.
        try database.execute("PRAGMA journal_mode=MEMORY; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON;")
        try database.execute("""
            BEGIN IMMEDIATE;
            CREATE TABLE archive(id INTEGER PRIMARY KEY CHECK(id = 1), version INTEGER NOT NULL,
                byte_count INTEGER NOT NULL, chunk_count INTEGER NOT NULL, sha256 BLOB NOT NULL);
            CREATE TABLE chunks(position INTEGER PRIMARY KEY, byte_count INTEGER NOT NULL, data BLOB NOT NULL);
            """)
        let insert = try database.prepare("INSERT INTO chunks(position, byte_count, data) VALUES(?1, ?2, ?3)")
        var scanner = OwnerScanner()
        var hash = SHA256()
        var byteCount: Int64 = 0
        var chunkCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(upTo: chunkSize)
            if chunk.isEmpty { break }
            scanner.consume(chunk)
            hash.update(data: chunk)
            try insert.bind(chunkCount, at: 1)
            try insert.bind(Int64(chunk.count), at: 2)
            try insert.bind(compress(chunk), at: 3)
            try insert.finishRow()
            byteCount += Int64(chunk.count)
            chunkCount += 1
        }
        let summary = try database.prepare(
            "INSERT INTO archive(id, version, byte_count, chunk_count, sha256) VALUES(1, ?1, ?2, ?3, ?4)")
        try summary.bind(formatVersion, at: 1)
        try summary.bind(byteCount, at: 2)
        try summary.bind(chunkCount, at: 3)
        try summary.bind(Data(hash.finalize()), at: 4)
        try summary.finishRow()
        try database.execute("COMMIT")
        return scanner.finish()
    }

    /// Calls `body` before the final checksum is known. Callers must discard their output when this throws.
    private static func read(_ url: URL, body: (Data) throws -> Void) throws {
        // Check the path first and close it: closing a second descriptor later would drop SQLite's file locks.
        _ = try ArchiveFile(reading: url)
        // An archive is one file. A leftover journal could change what SQLite reads.
        for suffix in ["-journal", "-wal"] {
            var info = stat()
            guard lstat(url.path + suffix, &info) != 0, errno == ENOENT else { throw damaged }
        }
        let database = try ArchiveDatabase(url, flags: SQLITE_OPEN_READONLY)
        // Refuse an oversized row before SQLite allocates it.
        sqlite3_limit(database.handle, SQLITE_LIMIT_LENGTH, Int32(ZSTD_compressBound(chunkSize) + 1024))

        let summary = try database.prepare("SELECT version, byte_count, chunk_count, sha256 FROM archive")
        guard try summary.step(), summary.integer(0) == formatVersion else { throw damaged }
        let byteCount = summary.integer(1)
        let chunkCount = summary.integer(2)
        let checksum = summary.data(3)
        guard byteCount >= 0, chunkCount >= 0, try !summary.step() else { throw damaged }

        let chunks = try database.prepare("SELECT position, byte_count, data FROM chunks ORDER BY position")
        var hash = SHA256()
        var bytesRead: Int64 = 0
        var chunksRead: Int64 = 0
        while try chunks.step() {
            try Task.checkCancellation()
            let size = chunks.integer(1)
            guard chunksRead < chunkCount, chunks.integer(0) == chunksRead,
                  size > 0, size <= Int64(chunkSize), size <= byteCount - bytesRead else { throw damaged }
            let chunk = try decompress(chunks.data(2), size: Int(size))
            hash.update(data: chunk)
            try body(chunk)
            bytesRead += size
            chunksRead += 1
        }
        guard chunksRead == chunkCount, bytesRead == byteCount, Data(hash.finalize()) == checksum else { throw damaged }
    }

    fileprivate static var damaged: AIManagerError {
        .operationFailed("The conversation archive is damaged or incomplete.")
    }

    // MARK: - Chunks

    private static func compress(_ chunk: Data) throws -> Data {
        var output = Data(count: ZSTD_compressBound(chunk.count))
        let written = output.withUnsafeMutableBytes { target in
            chunk.withUnsafeBytes { source in
                ZSTD_compress(target.baseAddress, target.count, source.baseAddress, source.count, compressionLevel)
            }
        }
        guard ZSTD_isError(written) == 0 else {
            throw AIManagerError.operationFailed("Could not compress the conversation.")
        }
        output.count = written
        return output
    }

    private static func decompress(_ data: Data, size: Int) throws -> Data {
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                ZSTD_decompress(target.baseAddress, target.count, source.baseAddress, source.count)
            }
        }
        guard ZSTD_isError(written) == 0, written == size else { throw damaged }
        return output
    }

    // MARK: - Files

    /// Builds a hidden sibling, then renames it into place without ever replacing an existing item.
    private static func publish<Result>(to url: URL, build: (URL) throws -> Result) throws -> Result {
        var info = stat()
        guard lstat(url.path, &info) != 0, errno == ENOENT else { throw AIManagerError.unsafePath(url.path) }
        let folder = url.deletingLastPathComponent()
        let partial = folder.appending(path: ".conversation-\(UUID().uuidString).partial")
        defer { unlink(partial.path) }
        let result = try build(partial)
        try Task.checkCancellation()
        guard renamex_np(partial.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw ArchiveFile.systemError() }

        // Make the new name durable before a caller removes the other copy.
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if descriptor >= 0 {
            fsync(descriptor)
            close(descriptor)
        }
        return result
    }
}

/// Finds session-owner rows without holding a long transcript line in memory.
private struct OwnerScanner {
    private struct Entry: Decodable {
        let type: String
        let organizationUuid: UUID
    }

    // An owner row is a few hundred bytes. Longer lines are messages or images.
    private static let maximumLine = 1024 * 1024
    private static let marker = Data(#""session-owner""#.utf8)
    private var line = Data()
    private var skipsLine = false
    private var organizations = Set<String>()

    mutating func consume(_ chunk: Data) {
        chunk.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count {
                let found = memchr(base + start, 10, bytes.count - start)
                let end = found.map { UnsafeRawPointer($0) - base } ?? bytes.count
                append(UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
                if found != nil { endLine() }
                start = end + 1
            }
        }
    }

    mutating func finish() -> Set<String> {
        endLine()
        return organizations
    }

    private mutating func append(_ bytes: UnsafeRawBufferPointer) {
        guard !skipsLine else { return }
        guard line.count + bytes.count <= Self.maximumLine else {
            skipsLine = true
            line.removeAll()
            return
        }
        line.append(contentsOf: bytes)
    }

    private mutating func endLine() {
        defer {
            line.removeAll(keepingCapacity: true)
            skipsLine = false
        }
        guard !skipsLine, line.range(of: Self.marker) != nil,
              let entry = try? JSONDecoder().decode(Entry.self, from: line),
              entry.type == "session-owner" else { return }
        organizations.insert(entry.organizationUuid.uuidString.lowercased())
    }
}

/// A regular file with one name, opened without following a link.
private final class ArchiveFile {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    private let descriptor: Int32

    init(reading url: URL) throws {
        // O_NONBLOCK keeps a named pipe from blocking the open.
        descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw AIManagerError.unsafePath(url.path) }
            throw Self.systemError()
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Self.systemError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw AIManagerError.unsafePath(url.path) }
    }

    init(creating url: URL) throws {
        descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0, fchmod(descriptor, 0o600) == 0 else { throw Self.systemError() }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    static func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func identity() throws -> Identity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Self.systemError() }
        return Identity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                        seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    func rewind() throws {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw Self.systemError() }
    }

    /// Returns fewer bytes only at the end of the file.
    func read(upTo count: Int) throws -> Data {
        var data = Data(count: count)
        let filled = try data.withUnsafeMutableBytes { bytes in
            var filled = 0
            while filled < count {
                let result = Darwin.read(descriptor, bytes.baseAddress! + filled, count - filled)
                if result == 0 { break }
                if result < 0 {
                    if errno == EINTR { continue }
                    throw Self.systemError()
                }
                filled += result
            }
            return filled
        }
        data.count = filled
        return data
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let result = Darwin.write(descriptor, bytes.baseAddress! + written, bytes.count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw Self.systemError()
                }
                written += result
            }
        }
    }

    func synchronize() throws {
        // Some file systems do not support F_FULLFSYNC.
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw Self.systemError() }
    }
}

private final class ArchiveDatabase {
    private(set) var handle: OpaquePointer?

    init(_ url: URL, flags: Int32) throws {
        // SQLite checks every path component. Resolve the already validated parent
        // (including macOS /var -> /private/var), never the database itself.
        // Foundation shortens /private/var back to /var, which fails SQLITE_OPEN_NOFOLLOW.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { throw ArchiveFile.systemError() }
        defer { free(parent) }
        let file = URL(fileURLWithPath: String(cString: parent), isDirectory: true).appending(path: url.lastPathComponent)
        guard sqlite3_open_v2(file.path, &handle, flags | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { throw error() }
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, Int32(ConversationArchive.chunkSize * 2))
    }

    // close_v2 waits for statements that are still alive.
    deinit { sqlite3_close_v2(handle) }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    func prepare(_ sql: String) throws -> ArchiveStatement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        return ArchiveStatement(statement, database: self)
    }

    func error() -> AIManagerError {
        .operationFailed("Conversation archive: \(sqlite3_errmsg(handle).map { String(cString: $0) } ?? "SQLite error")")
    }
}

private final class ArchiveStatement {
    private let handle: OpaquePointer?
    private let database: ArchiveDatabase

    init(_ handle: OpaquePointer?, database: ArchiveDatabase) {
        self.handle = handle
        self.database = database
    }

    deinit { sqlite3_finalize(handle) }

    func bind(_ value: Int64, at index: Int32) throws {
        guard sqlite3_bind_int64(handle, index, value) == SQLITE_OK else { throw database.error() }
    }

    func bind(_ value: Data, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result = value.withUnsafeBytes {
            sqlite3_bind_blob(handle, index, $0.baseAddress, Int32($0.count), transient)
        }
        guard result == SQLITE_OK else { throw database.error() }
    }

    func step() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw database.error()
        }
    }

    func finishRow() throws {
        guard try !step() else { throw ConversationArchive.damaged }
        guard sqlite3_reset(handle) == SQLITE_OK else { throw database.error() }
    }

    func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }

    func data(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(handle, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(handle, column)))
    }
}
