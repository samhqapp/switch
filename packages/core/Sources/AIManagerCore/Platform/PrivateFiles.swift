import Foundation

/// Atomically writes owner-only files for other targets.
public enum PrivateFiles {
    /// Atomically replaces `url` with `data`, creating its folder owner-only first.
    public static func write(_ data: Data, to url: URL) throws {
        try CoreSupport.atomicWrite(data, to: url, fileManager: .default)
    }
}
