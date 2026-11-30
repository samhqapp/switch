import Foundation

public enum PiTokenIngest {
    private static let provider = "pi"
    private static let cursorVersion = 1

    public static func sessionDirectories(paths: ManagerPaths,
                                          environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        PiUsage.sessionDirectories(environment: environment, home: paths.userHome).filter(paths.allowsRead)
    }

    private struct Stamp: Equatable {
        let size: Int
        let modified: Date
        let device: Int32
        let inode: UInt64

        init?(_ url: URL) {
            var statInfo = stat()
            guard lstat(url.path, &statInfo) == 0, statInfo.st_mode & S_IFMT == S_IFREG,
                  let bytes = Int(exactly: statInfo.st_size), bytes >= 0,
                  let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return nil }
            size = bytes
            self.modified = modified
            device = statInfo.st_dev
            inode = statInfo.st_ino
        }

        func matches(_ cursor: TokenUsageCursor) -> Bool {
            cursor.version == cursorVersion && cursor.size == Int64(size) && cursor.modified == modified
                && cursor.boundary?.hasPrefix("\(device):\(inode):") == true
        }
    }

    /// Returns whether any session log in the history window exists.
    @discardableResult
    static func ingest(_ directories: [URL], into ledger: CodexUsageStatisticsCache, now: Date) async throws -> Bool {
        let today = Int(floor(now.timeIntervalSince1970 / 86_400))
        let since = Date(timeIntervalSince1970: Double(today - UsageHistory.windowDays + 1) * 86_400)
        let headers = try await ledger.tokenCursors(provider: provider, includingState: false)
        var files: [String: Stamp] = [:]
        for directory in directories {
            let root = directory.resolvingSymlinksInPath()
            var failure: Error?
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles], errorHandler: { _, error in failure = error; return false })
            else { throw CocoaError(.fileReadUnknown) }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                try Task.checkCancellation()
                let path = url.standardizedFileURL.path
                guard files[path] == nil, let stamp = Stamp(url), stamp.modified >= since else { continue }
                files[path] = stamp
            }
            if let failure { throw failure }
        }

        for path in files.keys.sorted() {
            try Task.checkCancellation()
            guard let stamp = files[path] else { continue }
            let source = "native:file:" + path
            if let header = headers[source], stamp.matches(header) { continue }
            let file = URL(fileURLWithPath: path)
            let old = try await ledger.tokenCursor(provider: provider, source: source)
            if let old, stamp.matches(old) { continue }
            var parser = PiUsage.Parser(file: file)
            var resume: NativeLogReader.Resume?
            if let old, old.version == cursorVersion, old.size < Int64(stamp.size),
               (0...old.size).contains(old.offset), let boundary = old.boundary,
               try NativeLogReader.boundary(file, offset: Int(old.offset)) == boundary,
               let state = old.state, let resumed = try? JSONDecoder().decode(PiUsage.Parser.self, from: state) {
                parser = resumed
                resume = (Int(old.size), Int(old.offset), NativeLogDigest(prefix: Data(), full: ""))
            }
            var rows: [TokenUsageRow] = []
            var seen = Set<String>()
            let scan = try NativeLogReader.read(file, size: stamp.size, resume: resume, limit: 8 * 1_024 * 1_024,
                                               digest: false) { bytes, offset in
                try Task.checkCancellation()
                guard let entry = parser.entry(in: bytes), entry.date >= since else { return }
                let identity = entry.id.map { "message\u{0}" + $0.precomposedStringWithCanonicalMapping }
                    ?? "line\u{0}\(path)\u{0}\(offset)"
                let event = CoreSupport.digest(Data(identity.utf8))
                guard seen.insert(event).inserted else { return }
                let timestamp = entry.date.timeIntervalSince1970
                let day = Int(floor(timestamp / 86_400))
                var row = TokenUsageRow(day: ClaudeCostScanner.utcDayName(day), model: entry.model, project: entry.project,
                    counts: entry.counts, costUSD: entry.recordedCost, coverage: NativeTokenIngest.coverage(entry.counts),
                    eventID: event, sessionID: entry.session, start: entry.date)
                rows.append(row)
                if day >= today - 1 {
                    row.quarter = Int64(floor(timestamp / 900))
                    rows.append(row)
                }
            }
            let boundary = try NativeLogReader.boundary(file, offset: scan.offset)
            guard Stamp(file) == stamp else { throw AIManagerError.sourceChanged }
            let cursor = TokenUsageCursor(size: Int64(stamp.size), modified: stamp.modified, offset: Int64(scan.offset),
                version: cursorVersion, boundary: boundary, state: try JSONEncoder().encode(parser))
            let update = TokenUsageSourceUpdate(accountID: nil, source: source, rows: rows, cursor: cursor,
                                                previous: old, append: resume != nil)
            if try await ledger.replaceTokenUsage(provider: provider, updates: [update], observedAt: now) { continue }
            guard let committed = try await ledger.tokenCursor(provider: provider, source: source),
                  stamp.matches(committed), committed.boundary == boundary else { throw AIManagerError.sourceChanged }
        }
        return !files.isEmpty
    }
}
