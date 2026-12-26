import Foundation

import CryptoKit

extension AccountManager {
    func historySummary(in home: URL) -> HistorySummary {
        HistorySummary(
            activeTranscripts: transcriptCount(in: home.appending(path: "sessions")),
            archivedTranscripts: transcriptCount(in: home.appending(path: "archived_sessions")),
            hasIndexes: ["history.jsonl", "session_index.jsonl"].contains {
                let values = try? home.appending(path: $0).resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return values?.isRegularFile == true && values?.isSymbolicLink != true
            }
        )
    }

    private func transcriptCount(in root: URL) -> Int {
        guard fileManager.fileExists(atPath: root.path),
              let rootValues = try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { return 0 }
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var count = 0
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited > 500_000 { break }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { enumerator.skipLinkDescendants(); continue }
            if values?.isRegularFile == true, url.pathExtension == "jsonl" { count += 1 }
        }
        return count
    }

    func transcriptFingerprint(_ source: URL) throws -> String {
        var hasher = SHA256()
        var visited = 0
        for name in CoreSupport.historyDirectories {
            let root = source.appending(path: name)
            guard fileManager.fileExists(atPath: root.path) else { continue }
            if try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { continue }
            guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else { continue }
            while let url = enumerator.nextObject() as? URL {
                visited += 1
                guard visited <= 500_000 else {
                    throw AIManagerError.invalidSource("History exceeds the 500,000-entry inspection limit.")
                }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true { enumerator.skipLinkDescendants(); continue }
                guard values.isRegularFile == true else { continue }
                hasher.update(data: Data(url.path.dropFirst(source.path.count).utf8))
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                while true {
                    var ended = false
                    try withAutoreleasePool {
                        guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { ended = true; return }
                        hasher.update(data: data)
                    }
                    if ended { break }
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct TranscriptInfo {
        var url: URL
        var identity: String
        var recordCount: Int
        var contentDigest: String
        var archived: Bool
    }

    private func transcriptInfo(_ url: URL, archived: Bool) throws -> TranscriptInfo {
        let reader = try JSONLReader(url: url)
        var hasher = SHA256()
        var count = 0
        var identity: String?
        while true {
            var ended = false
            try withAutoreleasePool {
                guard let record = try reader.next() else { ended = true; return }
                guard let object = try? JSONSerialization.jsonObject(with: record) as? [String: Any] else {
                    throw AIManagerError.invalidSource("malformed JSONL record")
                }
                if object["type"] as? String == "session_meta" {
                    guard let payload = object["payload"] as? [String: Any],
                          let id = payload["id"] as? String, !id.isEmpty else {
                        throw AIManagerError.invalidSource("session_meta.payload.id is missing")
                    }
                    guard identity == nil || identity == id else {
                        throw AIManagerError.invalidSource("conflicting session_meta.payload.id values")
                    }
                    identity = id
                }
                hasher.update(data: record)
                hasher.update(data: Data([0x0A]))
                count += 1
            }
            if ended { break }
        }
        guard count > 0, let identity else {
            throw AIManagerError.invalidSource("session_meta.payload.id is missing")
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .init(url: url, identity: identity, recordCount: count, contentDigest: digest, archived: archived)
    }

    private func transcriptFiles(_ root: URL, archived: Bool) throws -> (files: [TranscriptInfo], unresolved: [String]) {
        guard fileManager.fileExists(atPath: root.path) else { return ([], []) }
        if try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            return ([], ["symbolic link was not scanned"])
        }
        guard
              let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else { return ([], []) }
        var result: [TranscriptInfo] = []
        var unresolved: [String] = []
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            guard visited <= 500_000 else {
                throw AIManagerError.invalidSource("History exceeds the 500,000-entry inspection limit.")
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { enumerator.skipLinkDescendants(); continue }
            guard values.isRegularFile == true, url.pathExtension == "jsonl" else { continue }
            do {
                result.append(try transcriptInfo(url, archived: archived))
            } catch {
                let base = root.standardizedFileURL.pathComponents
                let relative = url.standardizedFileURL.pathComponents.dropFirst(base.count).joined(separator: "/")
                unresolved.append("\(relative): \(error.localizedDescription)")
            }
        }
        return (result, unresolved)
    }

    func mergeHistory(from sourceHome: URL, operation: inout RecoveryOperation) throws -> (imported: Int, unresolved: [String], destinations: [String: String]) {
        var existing: [String: TranscriptInfo] = [:]
        var duplicateShared = Set<String>()
        var unresolved: [String] = []
        for (name, archived) in [("sessions", false), ("archived_sessions", true)] {
            let scan = try transcriptFiles(paths.sharedRoot.appending(path: name), archived: archived)
            unresolved += scan.unresolved.map { "shared \(name)/\($0)" }
            for info in scan.files {
                if duplicateShared.contains(info.identity) {
                    unresolved.append("duplicate shared transcript ID \(info.identity): \(info.url.lastPathComponent)")
                } else if let first = existing.removeValue(forKey: info.identity) {
                    duplicateShared.insert(info.identity)
                    unresolved.append(
                        "duplicate shared transcript ID \(info.identity): \(first.url.lastPathComponent), \(info.url.lastPathComponent)")
                } else {
                    existing[info.identity] = info
                }
            }
        }
        var imported = 0
        for (name, archived) in [("sessions", false), ("archived_sessions", true)] {
            let sourceRoot = sourceHome.appending(path: name)
            let scan = try transcriptFiles(sourceRoot, archived: archived)
            unresolved += scan.unresolved.map { "\(name)/\($0)" }
            for incoming in scan.files {
                if duplicateShared.contains(incoming.identity) {
                    unresolved.append("\(incoming.identity): skipped because the shared transcript ID is duplicated")
                    continue
                }
                if try file(incoming.url, contains: Data(sourceHome.path.utf8)) {
                    unresolved.append("\(incoming.identity): transcript retains a source path needed for resume context")
                }
                if let current = existing[incoming.identity] {
                    if current.archived != incoming.archived {
                        try preserveConflict(incoming.url, identity: incoming.identity, operation: operation)
                        unresolved.append("\(incoming.identity): active/archive classification conflict")
                    } else if current.recordCount == incoming.recordCount, current.contentDigest == incoming.contentDigest {
                        continue
                    } else if incoming.recordCount > current.recordCount, try transcript(current.url, isPrefixOf: incoming.url, recordCount: current.recordCount) {
                        try replaceRecoverably(source: incoming.url, destination: current.url, operation: &operation, backupName: "history/\(incoming.identity).jsonl")
                        existing[incoming.identity] = .init(url: current.url, identity: incoming.identity, recordCount: incoming.recordCount, contentDigest: incoming.contentDigest, archived: incoming.archived)
                        imported += 1
                    } else if current.recordCount > incoming.recordCount, try transcript(incoming.url, isPrefixOf: current.url, recordCount: incoming.recordCount) {
                        continue
                    } else {
                        try preserveConflict(incoming.url, identity: incoming.identity, operation: operation)
                        unresolved.append("\(incoming.identity): divergent transcript preserved in backup")
                    }
                } else {
                    let sourceComponents = sourceRoot.standardizedFileURL.pathComponents
                    let incomingComponents = incoming.url.standardizedFileURL.pathComponents
                    let relative = incomingComponents.dropFirst(sourceComponents.count).joined(separator: "/")
                    guard CoreSupport.safeRelativePath(relative) else { throw AIManagerError.unsafePath(relative) }
                    let destination = paths.sharedRoot.appending(path: name).appending(path: relative)
                    if fileManager.fileExists(atPath: destination.path) {
                        try preserveConflict(incoming.url, identity: incoming.identity, operation: operation)
                        unresolved.append("\(incoming.identity): filename collision with a different transcript identity")
                    } else {
                        try replaceRecoverably(source: incoming.url, destination: destination, operation: &operation, backupName: "history-created/\(incoming.identity).jsonl")
                        existing[incoming.identity] = .init(url: destination, identity: incoming.identity, recordCount: incoming.recordCount, contentDigest: incoming.contentDigest, archived: archived)
                        imported += 1
                    }
                }
            }
            let auxiliary = try mergeAuxiliaryHistoryFiles(sourceRoot: sourceRoot, destinationRoot: paths.sharedRoot.appending(path: name), operation: &operation)
            imported += auxiliary.imported
            unresolved += auxiliary.unresolved
        }
        let sharedComponents = paths.sharedRoot.standardizedFileURL.pathComponents
        var destinations: [String: String] = [:]
        for (identity, info) in existing {
            let components = info.url.standardizedFileURL.pathComponents
            guard components.count > sharedComponents.count,
                  Array(components.prefix(sharedComponents.count)) == sharedComponents else { continue }
            let relative = components.dropFirst(sharedComponents.count).joined(separator: "/")
            if CoreSupport.safeRelativePath(relative), relative.hasPrefix("sessions/") || relative.hasPrefix("archived_sessions/") {
                destinations[identity] = relative
            }
        }
        return (imported, unresolved, destinations)
    }

    private func transcript(_ prefix: URL, isPrefixOf complete: URL, recordCount: Int) throws -> Bool {
        let prefixReader = try JSONLReader(url: prefix)
        let completeReader = try JSONLReader(url: complete)
        for _ in 0..<recordCount {
            let equal = try withAutoreleasePool {
                guard let left = try prefixReader.next(), let right = try completeReader.next() else { return false }
                return left == right
            }
            guard equal else { return false }
        }
        return try prefixReader.next() == nil
    }

    private func file(_ url: URL, contains needle: Data) throws -> Bool {
        guard !needle.isEmpty else { return true }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var overlap = Data()
        while true {
            var ended = false
            var found = false
            try withAutoreleasePool {
                guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { ended = true; return }
                var window = overlap
                window.append(chunk)
                found = window.range(of: needle) != nil
                overlap = Data(window.suffix(max(0, needle.count - 1)))
            }
            if found { return true }
            if ended { break }
        }
        return false
    }

    private func mergeAuxiliaryHistoryFiles(sourceRoot: URL, destinationRoot: URL, operation: inout RecoveryOperation) throws -> (imported: Int, unresolved: [String]) {
        guard fileManager.fileExists(atPath: sourceRoot.path),
              (try sourceRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              let enumerator = fileManager.enumerator(at: sourceRoot, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else { return (0, []) }
        var imported = 0
        var unresolved: [String] = []
        var visited = 0
        while let source = enumerator.nextObject() as? URL {
            visited += 1
            guard visited <= 500_000 else {
                throw AIManagerError.invalidSource("History exceeds the 500,000-entry inspection limit.")
            }
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { enumerator.skipLinkDescendants(); continue }
            guard values.isRegularFile == true, source.pathExtension != "jsonl" else { continue }
            let base = sourceRoot.standardizedFileURL.pathComponents
            let components = source.standardizedFileURL.pathComponents
            let relative = components.dropFirst(base.count).joined(separator: "/")
            guard CoreSupport.safeRelativePath(relative) else { throw AIManagerError.unsafePath(relative) }
            let destination = destinationRoot.appending(path: relative)
            if !fileManager.fileExists(atPath: destination.path) {
                try replaceRecoverably(source: source, destination: destination, operation: &operation, backupName: "history-created-files/\(relative)")
                imported += 1
            } else if try treeDigest(source) != treeDigest(destination) {
                let preserved = operation.backup.appending(path: "conflicts/files/\(relative)")
                try copyPortable(source, to: preserved)
                unresolved.append("\(relative): divergent referenced file preserved in backup")
            }
        }
        return (imported, unresolved)
    }

    private func preserveConflict(_ source: URL, identity: String, operation: RecoveryOperation) throws {
        let safe = identity.replacingOccurrences(of: "/", with: "_")
        let destination = operation.backup.appending(path: "conflicts/\(safe)/\(source.lastPathComponent)")
        try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: fileManager)
        try copyPortable(source, to: destination)
    }
}

final class JSONLReader {
    private let handle: FileHandle
    private let decoder: ZstdReader?
    private var buffer = Data()
    private var offset = 0
    private var bufferOffset: UInt64 = 0
    private(set) var lastRecordOffset: UInt64 = 0
    private(set) var lastRecordEndedWithNewline = true
    private var reachedEnd = false
    private let maximumRecordBytes: Int

    init(
        url: URL,
        maximumRecordBytes: Int = 64 * 1_024 * 1_024,
        startingAt startOffset: UInt64 = 0,
        decoder: ZstdReader? = nil
    ) throws {
        self.maximumRecordBytes = maximumRecordBytes
        self.decoder = decoder
        handle = try FileHandle(forReadingFrom: url)
        if startOffset > 0 {
            try handle.seek(toOffset: startOffset)
            bufferOffset = startOffset
        }
    }

    deinit { try? handle.close() }

    func next() throws -> Data? {
        var searchFrom = offset
        while true {
            if searchFrom < buffer.count, let newline = buffer[searchFrom...].firstIndex(of: 0x0A) {
                guard newline - offset <= maximumRecordBytes else {
                    throw AIManagerError.invalidSource("A JSONL record exceeds the validation limit.")
                }
                lastRecordOffset = bufferOffset + UInt64(offset)
                lastRecordEndedWithNewline = true
                let record = Data(buffer[offset..<newline])
                offset = newline + 1
                compactIfNeeded()
                if record.isEmpty { searchFrom = offset; continue }
                return record
            }
            if reachedEnd {
                guard offset < buffer.count else { return nil }
                guard buffer.count - offset <= maximumRecordBytes else {
                    throw AIManagerError.invalidSource("A JSONL record exceeds the validation limit.")
                }
                lastRecordOffset = bufferOffset + UInt64(offset)
                lastRecordEndedWithNewline = false
                let record = Data(buffer[offset...])
                offset = buffer.count
                return record.isEmpty ? nil : record
            }
            guard buffer.count - offset <= maximumRecordBytes else {
                throw AIManagerError.invalidSource("A JSONL record exceeds the validation limit.")
            }
            searchFrom = buffer.count
            let chunk: Data?
            if let decoder { chunk = try decoder.read(from: handle) }
            else { chunk = try handle.read(upToCount: 1_048_576) }
            if let chunk, !chunk.isEmpty { buffer.append(chunk) }
            else { reachedEnd = true }
        }
    }

    private func compactIfNeeded() {
        if offset >= 1_048_576 {
            bufferOffset += UInt64(offset)
            buffer.removeSubrange(0..<offset)
            offset = 0
        }
    }
}
