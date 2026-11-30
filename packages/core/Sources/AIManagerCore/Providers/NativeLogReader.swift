import CryptoKit
import Foundation

/// The prefix is the digest chain through the last complete block. Rehashing the last
/// partial block makes the full identity independent of how many appends were observed.
struct NativeLogDigest: Codable, Equatable {
    var prefix: Data
    var full: String
}

enum NativeLogReader {
    private static let capacity = 128 * 1_024
    typealias Resume = (size: Int, offset: Int, digest: NativeLogDigest)

    static func read(_ url: URL, size: Int, resume: Resume? = nil, limit: Int, digest: Bool = true,
                     chunk: (Data) -> Void = { _ in },
                     line: (Data, Int) throws -> Void) throws -> (offset: Int, digest: NativeLogDigest) {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<UInt64>.alignment)
        defer { buffer.deallocate() }
        let begin = resume?.offset ?? 0
        let checkpoint = (resume?.size ?? 0) / capacity * capacity
        var consumed = min(begin / capacity * capacity, checkpoint)
        guard lseek(descriptor, off_t(consumed), SEEK_SET) == consumed else { throw CocoaError(.fileReadUnknown) }
        var prefix = resume?.digest.prefix ?? Data(), last = prefix
        var pending = Data(), oversized = false, offset = begin
        while consumed < size {
            let length = min(size - consumed, capacity)
            var filled = 0
            while filled < length {
                let amount = Darwin.read(descriptor, buffer + filled, length - filled)
                if amount == -1 && errno == EINTR { continue }
                guard amount > 0 else { throw CocoaError(.fileReadCorruptFile) }
                filled += amount
            }
            try autoreleasepool {
                let bytes = Data(bytesNoCopy: buffer, count: length, deallocator: .none)
                if digest && consumed >= checkpoint {
                    var hash = SHA256()
                    hash.update(data: prefix)
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: length))
                    last = Data(hash.finalize())
                    if length == capacity { prefix = last }
                }
                chunk(bytes)
                var start = max(0, begin - consumed)
                while start < length {
                    let newline = memchr(buffer + start, 10, length - start)
                    let end = newline.map { buffer.distance(to: $0) } ?? length
                    let count = end - start
                    if pending.count + count > limit { oversized = true }
                    if !oversized {
                        if newline != nil && pending.isEmpty {
                            try line(Data(bytesNoCopy: buffer + start, count: count, deallocator: .none), offset)
                        } else {
                            pending.append((buffer + start).assumingMemoryBound(to: UInt8.self), count: count)
                            if newline != nil { try line(pending, offset) }
                        }
                    }
                    if newline != nil {
                        offset = consumed + end + 1
                        pending.removeAll(keepingCapacity: true)
                        oversized = false
                    }
                    start = end + 1
                }
            }
            consumed += length
        }
        return (offset, NativeLogDigest(prefix: prefix, full: last.base64EncodedString()))
    }

    /// Same physical file, same first bytes and same bytes immediately before the cursor.
    static func boundary(_ url: URL, offset: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, offset >= 0, info.st_size >= offset
        else { throw CocoaError(.fileReadCorruptFile) }
        let count = min(4096, offset)
        var hash = SHA256()
        for position in [0, offset - count] where count > 0 {
            try handle.seek(toOffset: UInt64(position))
            let bytes = try handle.read(upToCount: count) ?? Data()
            guard bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
            hash.update(data: bytes)
        }
        return "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(Data(hash.finalize()).base64EncodedString())"
    }
}
