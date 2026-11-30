import Foundation

/// At most one write runs per file. While it runs, keep only the newest pending snapshot.
public final class SnapshotFileWriter: @unchecked Sendable {
    public static let shared = SnapshotFileWriter()
    private typealias Write = @Sendable () throws -> Void

    private struct Batch {
        let finished: DispatchGroup
        var pending: Write?
    }

    private let lock = NSLock()
    private var files: [URL: Batch] = [:]

    private init() {}

    /// The group completes once the file has no pending saves.
    @discardableResult
    public func submit(to url: URL, _ write: @escaping @Sendable () throws -> Void) -> DispatchGroup {
        let file = url.standardizedFileURL
        return lock.withLock {
            if let active = files[file] {
                files[file]?.pending = write
                return active.finished
            }
            let finished = DispatchGroup()
            files[file] = Batch(finished: finished, pending: write)
            DispatchQueue.global(qos: .utility).async(group: finished) {
                self.drain(file)
            }
            return finished
        }
    }

    private func drain(_ file: URL) {
        while let write = next(for: file) {
            do {
                try write()
            } catch {
                let log = EventLog.shared(directory: file.deletingLastPathComponent().appending(path: "logs"))
                log.record(.error, area: "storage", event: "snapshot_save_failed",
                           status: (error as NSError).code, message: file.lastPathComponent)
            }
        }
    }

    private func next(for file: URL) -> Write? {
        lock.withLock {
            guard let write = files[file]?.pending else {
                files.removeValue(forKey: file)
                return nil
            }
            files[file]?.pending = nil
            return write
        }
    }
}
