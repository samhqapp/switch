import Foundation

struct ProviderPaths {
    @TaskLocal static var managerPaths: ManagerPaths?
    /// The token ledger of the reading AccountManager. Local log providers ingest into it by cursor and read their spend back.
    @TaskLocal static var ledger: CodexUsageStatisticsCache?

    var home: URL
    var env: [String: String]

    static var current: Self {
        Self(home: (managerPaths ?? ManagerPaths.environment()).userHome, env: ProcessInfo.processInfo.environment)
    }

    func allowsRead(_ url: URL) -> Bool {
        (Self.managerPaths?.isolationRoot ?? override("AI_MANAGER_ROOT"))
            .map { CoreSupport.isContained(url, by: $0) } ?? true
    }

    func value(_ key: String) -> String? {
        env[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    func override(_ key: String) -> URL? {
        guard let path = value(key) else { return nil }
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home.appending(path: String(path.dropFirst(2)))
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func xdg(_ key: String, fallback: String) -> URL {
        if let path = value(key), path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return home.appending(path: fallback, directoryHint: .isDirectory)
    }

    func openCodeDatabase(in directory: URL) -> URL? {
        guard let path = value("OPENCODE_DB") else { return directory.appending(path: "opencode.db") }
        if path == ":memory:" { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: false) }
        return directory.appending(path: path)
    }

    func appConfig(_ name: String) -> URL {
        home.appending(path: "Library/Application Support").appending(path: name)
    }

    func ideLogs(_ name: String) -> URL {
        home.appending(path: "Library/Logs").appending(path: name)
    }

    func root(_ root: ProviderFileRoot) -> URL {
        switch root {
        case .cursor: return appConfig("Cursor")
        case .windsurf: return appConfig("Windsurf")
        case .kiro: return appConfig("kiro-cli")
        case .kilo: return xdg("XDG_DATA_HOME", fallback: ".local/share").appending(path: "kilo")
        case .openCode:
            return override("OPENCODE_DATA_DIR") ?? xdg("XDG_DATA_HOME", fallback: ".local/share").appending(path: "opencode")
        case .gcloud:
            return override("CLOUDSDK_CONFIG") ?? home.appending(path: ".config/gcloud")
        case .gemini: return (override("GEMINI_CLI_HOME") ?? home).appending(path: ".gemini")
        case .kimi: return override("KIMI_CODE_HOME") ?? home.appending(path: ".kimi-code")
        case .devin:
            return xdg("XDG_DATA_HOME", fallback: ".local/share").appending(path: "devin")
        }
    }

    func stagedEnvironment() -> [String: String] {
        let selectors = [
            "HOME": home.path,
            "XDG_CONFIG_HOME": home.appending(path: ".config").path,
            "XDG_DATA_HOME": home.appending(path: ".local/share").path,
            "XDG_CACHE_HOME": home.appending(path: ".cache").path,
            "XDG_STATE_HOME": home.appending(path: ".local/state").path,
        ]
        return env.merging(selectors) { _, staged in staged }
    }

    mutating func set(_ key: String, to value: String) {
        env[key] = value
    }
}
