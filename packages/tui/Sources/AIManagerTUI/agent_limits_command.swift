import Foundation
import AIManagerCore

extension LimitsCommands {
    /// `limits [provider|account-uuid] [--low percent] [--watch [--exec program]]`. The output is always JSON.
    static func limits(_ input: CommandLineInput, manager: AccountManager) async throws {
        try rejectUnknownFlags(input, allowed: ["--json", "--low", "--watch", "--exec"], code: 2)
        guard input.positional.count <= 1 else {
            throw CLIError.exit(2, "Use at most one provider ID or account UUID.")
        }
        var low = 20.0
        if input.values.contains("--low") {
            guard let value = input.option("--low").flatMap({ Double($0) }),(0...100).contains(value) else {
                throw CLIError.exit(2, "--low must be a number from 0 to 100.")
            }
            low = value
        }
        let watching = input.values.contains("--watch")
        var hook: URL?
        if input.values.contains("--exec") {
            guard watching, let path = input.option("--exec") else {
                throw CLIError.exit(2, "Use --watch --exec <program>.")
            }
            let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw CLIError.exit(2, "\(url.path) is not a program that can run.")
            }
            hook = url
        }

        let cache = codexCache(input.paths)
        let first = try await agentReport(input, manager: manager, cache: cache, low: low)
        guard watching else {
            try write(LimitsReport.encoder(pretty: true).encode(first))
            return
        }
        var watch = LimitsWatch()
        var report: LimitsReport? = first
        while true {
            if let current = report {
                for event in watch.events(for: current) {
                    let line = try LimitsReport.encoder(pretty: false).encode(event)
                    try write(line)
                    if let hook { run(hook, event: line) }
                }
            }
            try await Task.sleep(for: .seconds(LimitsReader.maxAge))
            do {
                report = try await agentReport(input, manager: manager, cache: cache, low: low)
            } catch {
                // The app may be changing accounts; the next minute tries again.
                report = nil
                FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
            }
        }
    }

    private static func agentReport(_ input: CommandLineInput, manager: AccountManager,
                                    cache: CodexUsageStatisticsCache?, low: Double) async throws -> LimitsReport {
        let status = try await manager.status()
        let accounts = try selected(status.accounts, target: input.positional.first)

        var saved = (try? AccountManager.savedProviderUsage(in: input.paths.applicationSupport)) ?? [:]
        let codex = accounts.filter { $0.identity.providerID == .codex }
        for entry in (try? await cache?.latest(for: codex.map(\.id))) ?? [] {
            if let snapshot = entry.snapshot, let account = codex.first(where: { $0.id == entry.accountID }),
               let usage = codexUsage(snapshot, account: account) {
                saved[entry.accountID] = usage
            }
        }

        var paused: Set<UUID> = []
        if input.paths.isolationRoot == nil {
            let defaults = UserDefaults(suiteName: UsageRefreshPause.appDomain) ?? .standard
            paused = Set(accounts.map(\.id).filter { UsageRefreshPause.isPaused($0, defaults: defaults) })
        }

        let listed = accounts.map {
            LimitsAccount(id: $0.id, provider: $0.identity.providerID.rawValue,
                          providerName: AIManagerCLI.providerName($0.identity.providerID),
                          isDefault: status.isDefault($0))
        }
        return try await LimitsReader(applicationSupport: input.paths.applicationSupport).report(
            accounts: listed, known: Set(status.accounts.map(\.id)), saved: saved, paused: paused, lowPercent: low
        ) { ids in
            let due = accounts.filter { ids.contains($0.id) }
            let results = await fetchAll(due) { account in
                try await fetchUsage(account, manager: manager, cache: cache, force: true)
            }
            return Dictionary(uniqueKeysWithValues: zip(due.map(\.id), results))
        }
    }

    private static func write(_ data: Data) throws {
        try FileHandle.standardOutput.write(contentsOf: data + Data("\n".utf8))
    }

    /// Starts the hook without a shell and without waiting, so a slow one cannot stop the watch.
    /// Its output goes to stderr, which keeps stdout one JSON event per line.
    private static func run(_ hook: URL, event: Data) {
        let process = Process()
        process.executableURL = hook
        process.environment = ProcessInfo.processInfo.environment
            .merging(["SWITCH_EVENT": String(decoding: event, as: UTF8.self)]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.standardError
        do { try process.run() } catch {
            FileHandle.standardError.write(Data("Error: the hook could not start.\n".utf8))
        }
    }
}
