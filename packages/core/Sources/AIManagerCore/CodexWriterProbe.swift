import Foundation

import Darwin

/// Uses Codex's lifetime arg0 lock, never process environments or credential contents.
enum CodexWriterProbe {
    private static let runtimeNames = ["arg0", "arg0-macos"]

    static func check(home: URL) -> WriterState {
        do {
            let (status, data) = try output("/usr/bin/pgrep", ["-x", "codex"])
            if status == 1, data.isEmpty { return .inactive }
            guard status == 0, let text = String(data: data, encoding: .utf8) else { return .unknown }
            let tokens = text.split(whereSeparator: \.isWhitespace)
            let pids = tokens.compactMap { Int32($0) }.filter { $0 > 0 }
            guard !pids.isEmpty, pids.count == tokens.count else { return .unknown }
            return check(home: home, pids: pids)
        } catch { return .unknown }
    }

    static func check(home: URL, pids: [Int32]) -> WriterState {
        let runtimes = runtimeNames.map { home.appending(path: "tmp/\($0)") }
        var unknown = false
        for pid in pids {
            do {
                let paths = try openPaths(pid: pid)
                if paths.contains(where: { path in
                    CoreSupport.isContained(path, by: home)
                        || runtimes.contains { CoreSupport.isContained(path, by: $0) }
                }) { return .active }
                let homes = try paths.compactMap { try lockedHome($0) }
                if homes.isEmpty {
                    if kill(pid, 0) == 0 || errno != ESRCH { unknown = true }
                    continue
                }
                for writerHome in homes {
                    if CoreSupport.isContained(writerHome, by: home)
                        || CoreSupport.isContained(home, by: writerHome) { return .active }
                    // A separate home can still write linked shared settings or history.
                    for entry in CoreSupport.settings + CoreSupport.sharedHistoryEntries {
                        let target = writerHome.appending(path: entry)
                        if CoreSupport.entryExists(target),
                           CoreSupport.isContained(target, by: home)
                            || CoreSupport.isContained(home, by: target) { return .active }
                    }
                }
            } catch {
                if kill(pid, 0) == 0 || errno != ESRCH { unknown = true }
            }
        }
        return unknown ? .unknown : .inactive
    }

    private static func lockedHome(_ path: URL) throws -> URL? {
        let directory = path.deletingLastPathComponent()
        let arg0 = directory.deletingLastPathComponent()
        let tmp = arg0.deletingLastPathComponent()
        guard path.lastPathComponent == ".lock", directory.lastPathComponent.hasPrefix("codex-arg0"),
              runtimeNames.contains(arg0.lastPathComponent), tmp.lastPathComponent == "tmp" else { return nil }
        let descriptor = open(path.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw probeError() }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw probeError() }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return nil
        }
        guard errno == EWOULDBLOCK || errno == EAGAIN else { throw probeError() }
        return tmp.deletingLastPathComponent()
    }

    static func openPaths(pid: Int32) throws -> [URL] {
        let (status, paths) = try listOpenPaths([pid])
        guard status == 0 else { throw probeError() }
        return paths[pid] ?? []
    }

    /// Discovery can use the remaining PIDs when one exits while lsof is running.
    static func discoveryPaths(pids: [Int32]) -> [Int32: [URL]] {
        guard !pids.isEmpty else { return [:] }
        if let (status, paths) = try? listOpenPaths(pids), status == 0 || status == 1 { return paths }
        // A large combined listing can exceed the output cap even when each PID fits.
        return pids.reduce(into: [:]) { result, pid in result[pid] = try? openPaths(pid: pid) }
    }

    private static func listOpenPaths(_ pids: [Int32]) throws -> (Int32, [Int32: [URL]]) {
        let selection = pids.map(String.init).joined(separator: ",")
        let (status, data) = try output("/usr/sbin/lsof", ["-n", "-P", "-a", "-p", selection, "-F0fn"])
        var paths: [Int32: [URL]] = [:]
        var pid: Int32?
        for record in data.split(separator: 0) {
            // lsof terminates fields with NUL and inserts LF before each process or file record.
            let field = record.drop(while: { $0 == 10 })
            if field.first == UInt8(ascii: "p") {
                pid = Int32(String(decoding: field.dropFirst(), as: UTF8.self))
            } else if field.first == UInt8(ascii: "n"), let pid,
                      let path = String(data: field.dropFirst(), encoding: .utf8), isAbsolutePath(path) {
                paths[pid, default: []].append(URL(fileURLWithPath: path))
            }
        }
        return (status, paths)
    }

    private static func output(_ executable: String, _ arguments: [String]) throws -> (Int32, Data) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        var data = Data()
        do {
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 64 * 1_024), !chunk.isEmpty {
                guard data.count + chunk.count <= 4 * 1_024 * 1_024 else { throw probeError() }
                data.append(chunk)
            }
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    private static func probeError() -> AIManagerError {
        .writerStateUnknown
    }
}
