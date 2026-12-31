import Foundation

/// A local, revocable agreement between two specific Claude sign-ins.
public struct ClaudeResume {
    public static let dialog = "CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"
    private struct Owner: Codable, Equatable {
        let accountUuid: UUID
        let organizationUuid: UUID
    }
    private struct Config: Decodable { let oauthAccount: Owner }
    private struct Entry: Decodable { let type: String; let sessionId: UUID }
    private let paths: ManagerPaths
    public init(paths: ManagerPaths) { self.paths = paths }
    private var file: URL { paths.vaultRoot.appending(path: "claude/resume_pair.json") }

    private func owner(_ home: URL) throws -> Owner {
        let base = home.standardizedFileURL.path == paths.userHome.appending(path: ".claude").path
            ? paths.userHome : home
        return try JSONDecoder().decode(Config.self, from: Data(contentsOf: base.appending(path: ".claude.json"))).oauthAccount
    }

    func approve(_ homes: [URL]) throws {
        let owners = try homes.map(owner)
        guard owners.count == 2, owners[0] != owners[1] else {
            throw AIManagerError.operationFailed("Save exactly two distinct Claude Code logins before approving resumes.")
        }
        try CoreSupport.atomicWrite(try JSONEncoder().encode(owners), to: file, fileManager: .default)
    }

    func revoke() throws {
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    public func allows(home: URL, cwd: String, session: String) -> Bool {
        guard let id = UUID(uuidString: session),
              let data = try? Data(contentsOf: file),
              let pair = try? JSONDecoder().decode([Owner].self, from: data), pair.count == 2,
              let target = try? owner(home), pair.contains(target) else { return false }
        let transcript = home.appending(path: "projects").appending(path: RunningCLIs.encodedProjectName(cwd))
            .appending(path: "\(session).jsonl")
        // Claude repeats the owner near the end. A missing or truncated record keeps the prompt.
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return false }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            let limit = 512 * 1024
            if size > limit { try handle.seek(toOffset: size - UInt64(limit)) }
            else { try handle.seek(toOffset: 0) }
            guard let tail = try handle.read(upToCount: limit), tail.last == 10 else { return false }
            let lines = tail.split(separator: 10).dropFirst(size > limit ? 1 : 0)
            let marker = Data(#""session-owner""#.utf8)
            for line in lines.reversed() where line.range(of: marker) != nil {
                let entry = try JSONDecoder().decode(Entry.self, from: line)
                guard entry.type == "session-owner" else { continue }
                let source = try JSONDecoder().decode(Owner.self, from: line)
                return entry.sessionId == id && source != target && pair.contains(source)
            }
        } catch { return false }
        return false
    }
}
