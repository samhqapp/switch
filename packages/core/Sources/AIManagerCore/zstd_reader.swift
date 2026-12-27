import libzstd
import Foundation

/// Decode a complete sequence of frames. Never allocate the size advertised by the file.
final class ZstdReader {
    enum Failure: Error { case invalidFrame, limitExceeded }
    private let stream: OpaquePointer
    private var input = Data()
    private var position = 0
    private var frameEnded = false
    private var remaining: Int

    init(maximumBytes: Int = 512 * 1024 * 1024) throws {
        guard let decoder = ZSTD_createDStream() else { throw CocoaError(.fileReadUnknown) }
        // Bound the decoder's history window to 64 MiB even for unknown-size frames.
        guard ZSTD_isError(ZSTD_DCtx_setParameter(decoder, ZSTD_d_windowLogMax, 26)) == 0 else {
            ZSTD_freeDStream(decoder)
            throw CocoaError(.fileReadUnknown)
        }
        stream = decoder
        remaining = maximumBytes
    }

    deinit { ZSTD_freeDStream(stream) }

    func read(from handle: FileHandle) throws -> Data? {
        var output = Data(count: ZSTD_DStreamOutSize())
        while true {
            try Task.checkCancellation()
            if position == input.count {
                input = try handle.read(upToCount: ZSTD_DStreamInSize()) ?? Data()
                position = 0
                if input.isEmpty && frameEnded { return nil }
            }
            let written = try input.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBytes { buffer in
                    var source = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: position)
                    var target = ZSTD_outBuffer(dst: buffer.baseAddress, size: buffer.count, pos: 0)
                    let result = ZSTD_decompressStream(stream, &target, &source)
                    guard ZSTD_isError(result) == 0, source.pos > position || target.pos > 0 else {
                        throw Failure.invalidFrame
                    }
                    frameEnded = result == 0
                    position = source.pos
                    return target.pos
                }
            }
            guard written <= remaining else { throw Failure.limitExceeded }
            remaining -= written
            if written > 0 {
                output.count = written
                return output
            }
        }
    }
}
