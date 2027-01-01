import Foundation

/// Only visit known transcript roots. Never walk the home directory or a whole volume.
enum ConversationSources {
    struct Root: Hashable, Sendable {
        let provider: String
        let url: URL
        let kind: String
    }

    // A relative tool home, optional environment override, and transcript locations inside it.
    private struct Tool {
        let name, folder, key: String
        let locations: [(String, String)]

        init(_ name: String, _ folder: String, _ key: String, _ locations: (String, String)...) {
            self.name = name
            self.folder = folder
            self.key = key
            self.locations = locations
        }
    }

    private static let tools: [Tool] = [
        Tool("Claude Code", ".claude", "CLAUDE_CONFIG_DIR", ("projects", "jsonl")),
        Tool("Codex", ".codex", "CODEX_HOME", ("sessions", "codex"), ("archived_sessions", "codex")),
        Tool("Droid", ".factory", "", ("sessions", "jsonl")),
        Tool("Grok Build", ".grok", "GROK_HOME", ("sessions", "grok"), ("archived_sessions", "grok")),
        Tool("Gemini CLI", ".gemini", "GEMINI_CLI_HOME", ("tmp", "chats")),
        Tool("Antigravity CLI", ".gemini/antigravity-cli", "", ("conversations", "agy")),
        Tool("Antigravity", ".gemini/antigravity", "", ("conversations", "agy")),
        Tool("Antigravity IDE", ".gemini/antigravity-ide", "", ("conversations", "agy")),
        Tool("Copilot CLI", ".copilot", "COPILOT_HOME", ("session-state", "copilot"), ("session-store.db", "file:db")),
        Tool("Pi", ".pi/agent", "PI_CODING_AGENT_DIR", ("sessions", "jsonl")),
        Tool("Cursor", ".cursor", "", ("projects", "cursor"), ("chats", "cursorDB")),
        Tool("Cline", ".cline", "", ("data/sessions", "cline")),
        Tool("Qwen Code", ".qwen", "QWEN_HOME", ("projects", "chats")),
        Tool("Qoder", ".qoder", "QODER_CONFIG_DIR", ("projects", "jsonl")),
        Tool("Command Code", ".commandcode", "", ("projects", "jsonl")),
        Tool("Kimi Code", ".kimi-code", "KIMI_CODE_HOME", ("sessions", "wire")),
        Tool("Kiro", ".kiro", "", ("sessions", "json")),
        Tool("Posit", ".posit/assistant", "", ("workspaces", "posit")),
        Tool("Hermes", ".hermes", "HERMES_HOME", ("state.db", "file:db")),
        Tool("ZCode", ".zcode", "", ("cli/db/db.sqlite", "file:db")),
        Tool("OpenCode", ".opencode", "", ("storage/session", "json"), ("opencode.db", "file:db")),
        Tool("OpenCode", ".local/share/opencode", "", ("storage/session", "json"), ("opencode.db", "file:db")),
        Tool("Goose", ".local/share/goose", "", ("sessions/sessions.db", "file:db")),
        Tool("Kilo CLI", ".local/share/kilo", "", ("kilo.db", "file:db")),
        Tool("Devin CLI", ".local/share/devin", "", ("cli/sessions.db", "file:db")),
        Tool("Amp", ".local/share/amp", "", ("threads", "json")),
        Tool("Muse Code", ".local/share/muse", "", ("sessions", "muse"))
    ]

    static func accepts(_ file: URL, in root: Root) -> Bool {
        let name = file.lastPathComponent
        if root.kind.hasPrefix("file:") { return file.path == root.url.path }
        let ext = file.pathExtension
        let json = ext == "json" || ext == "jsonl"
        switch root.kind {
        case "jsonl": return ext == "jsonl"
        case "json": return json
        case "codex": return ext == "jsonl" || name.hasSuffix(".jsonl.zst")
        case "grok": return name == "updates.jsonl" || name == "chat_history.jsonl"
        case "chats": return json && file.deletingLastPathComponent().lastPathComponent == "chats"
        case "agy": return ext == "db" || ext == "pb"
        case "copilot": return name == "events.jsonl" || (ext == "jsonl" && file.deletingLastPathComponent().path == root.url.path)
        case "cursor": return (ext == "txt" || ext == "jsonl") && file.pathComponents.contains("agent-transcripts")
        case "cursorDB": return name == "store.db"
        case "cline": return name.hasSuffix(".messages.json") || name == "api_conversation_history.json"
        case "wire": return name == "wire.jsonl"
        case "posit": return name == "lm-messages.jsonl"
        case "muse": return name == "session.jsonl"
        default: return false
        }
    }

    static func roots(paths: ManagerPaths, full: Bool) -> [Root] {
        let volumes = full && paths.isolationRoot == nil
            ? FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey],
                options: [.skipHiddenVolumes])?.filter {
                    $0.path.hasPrefix("/Volumes/") && (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
                } ?? [] : []
        return discover(paths: paths, full: full, volumes: volumes,
                        environment: paths.isolationRoot == nil ? ProcessInfo.processInfo.environment : [:])
    }

    static func discover(paths: ManagerPaths, full: Bool, volumes: [URL], environment: [String: String]) -> [Root] {
        let home = paths.userHome
        let fm = FileManager.default
        var roots = [Root]()
        var seen = Set<String>()
        func add(_ provider: String, _ location: URL, _ kind: String) {
            var directory: ObjCBool = false
            guard paths.allowsRead(location), fm.fileExists(atPath: location.path, isDirectory: &directory),
                  directory.boolValue != kind.hasPrefix("file:") else { return }
            let url = location.resolvingSymlinksInPath().standardizedFileURL
            guard paths.allowsRead(url), seen.insert(url.path).inserted else { return }
            roots.append(Root(provider: provider, url: url, kind: kind))
        }
        func install(_ tool: Tool, at folder: URL) {
            guard fm.fileExists(atPath: folder.path) else { return }
            for (path, kind) in tool.locations { add(tool.name, folder.appending(path: path), kind) }
        }
        func editors(_ base: URL) {
            guard paths.allowsRead(base), fm.fileExists(atPath: base.path) else { return }
            for editor in ["Code", "Code - Insiders", "VSCodium", "Cursor", "Windsurf", "Kiro", "Antigravity"] {
                let user = base.appending(path: editor + "/User")
                guard fm.fileExists(atPath: user.path) else { continue }
                let global = user.appending(path: "globalStorage")
                add(editor, global.appending(path: "emptyWindowChatSessions"), "json")
                for (name, id) in [("Cline", "saoudrizwan.claude-dev"), ("Roo Code", "rooveterinaryinc.roo-cline"),
                                   ("Kilo Code", "kilocode.kilo-code")] {
                    add(name, global.appending(path: id + "/tasks"), "cline")
                }
                if editor == "Cursor" { add(editor, global.appending(path: "state.vscdb"), "file:db") }
                let folder = user.appending(path: "workspaceStorage")
                guard paths.allowsRead(folder.resolvingSymlinksInPath()),
                      let entries = fm.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                  options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { continue }
                for case let workspace as URL in entries {
                    add(editor, workspace.appending(path: "chatSessions"), "json")
                }
            }
        }
        func scanHome(_ base: URL, portable: Bool) {
            guard paths.allowsRead(base), fm.fileExists(atPath: base.path) else { return }
            for tool in tools {
                install(tool, at: base.appending(path: tool.folder))
                if portable {
                    let folder = tool.folder.hasPrefix(".local/share/") ? String(tool.folder.dropFirst(13)) : String(tool.folder.dropFirst())
                    install(tool, at: base.appending(path: folder))
                }
            }
            if full {
                editors(base.appending(path: "Library/Application Support"))
                editors(base.appending(path: ".config"))
            }
        }
        scanHome(home, portable: false)
        for tool in tools {
            if let value = environment[tool.key], value.hasPrefix("/") { install(tool, at: URL(fileURLWithPath: value)) }
            if tool.folder.hasPrefix(".local/share/"), let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") {
                install(tool, at: URL(fileURLWithPath: xdg).appending(path: String(tool.folder.dropFirst(13))))
            }
            switch tool.folder {
            case ".codex":
                install(tool, at: paths.defaultHome)
                if full && paths.allowsRead(paths.orcaAccountsRoot) {
                    for folder in CodexProviderAdapter(fileManager: fm).discoveryCandidates(paths: paths, explicit: nil) {
                        install(tool, at: folder)
                    }
                }
            case ".factory": install(tool, at: paths.droidHome)
            case ".grok": install(tool, at: paths.grokHome)
            default: break
            }
        }
        if let amp = environment["AMP_THREADS_DIR"], amp.hasPrefix("/") { add("Amp", URL(fileURLWithPath: amp), "json") }
        if full {
            scanHome(home.appending(path: "data/_custom"), portable: true)
            for volume in volumes {
                for suffix in ["", "data", "data/_custom", "Users/" + home.lastPathComponent, "home/" + home.lastPathComponent] {
                    scanHome(volume.appending(path: suffix), portable: true)
                }
            }
        }
        return roots
    }
}
