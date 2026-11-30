import Foundation
import AIManagerCore

public enum UsageHistorySourceList {
    /// Overview and CLI history use the same roots, account ownership and chart exclusion rules.
    public static func make(paths: ManagerPaths, accounts: [AccountRecord], historyAccounts: [HistoricalUsageAccount],
                            ledger: CodexUsageStatisticsCache?, providerUsage: [UUID: ProviderUsage],
                            claudeScanner: ClaudeCostScanner? = nil, pricing: ClaudeCostScanner.Pricing? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> UsageHistorySources {
        let support = paths.applicationSupport
        var sources = UsageHistorySources(ledger: ledger)
        sources.ingestCodex = { ledger in
            try await CodexTokenScanner.scan(paths: paths, accounts: accounts, ledger: ledger)
        }
        sources.accounts = Dictionary(grouping: historyAccounts, by: { $0.providerID.rawValue })
            .mapValues { $0.map { $0.id.uuidString.lowercased() } }
        // A test home never reads the real Claude, Grok, or Droid folders, nor fetches prices. Its own Grok and
        // Droid folders are synthetic, so they are read.
        let grok = paths.grokHome.appending(path: "sessions", directoryHint: .isDirectory)
        if paths.allowsRead(grok) { sources.grokSessions = grok }
        let droid = DroidUsage.sessionsFolder(droidHome: paths.droidHome)
        if paths.allowsRead(droid) { sources.droidSessions = droid }
        sources.piSessions = PiTokenIngest.sessionDirectories(paths: paths, environment: environment)
        let antigravity = AntigravityTokenIngest.conversationsFolder(home: paths.userHome)
        if paths.allowsRead(antigravity) { sources.antigravityConversations = antigravity }
        let copilot = CopilotTokenIngest.database(home: paths.userHome)
        if paths.allowsRead(copilot) {
            sources.copilotDatabase = copilot
            sources.copilotAccountID = CopilotTokenIngest.owner(
                logs: CopilotTokenIngest.logsFolder(home: paths.userHome), accounts: accounts)
        }
        sources.antigravityAccounts = Dictionary(accounts.compactMap { account in
            account.identity.providerID == .antigravityCLI
                ? account.identity.email.map { ($0.lowercased(), account.id.uuidString.lowercased()) } : nil
        }, uniquingKeysWith: min)
        if paths.isolationRoot == nil {
            let rates = pricing ?? ClaudePricingSource(cacheURL: support.appending(path: "cache/model-pricing.json")).loader()
            sources.pricing = rates
            sources.claude = claudeScanner ?? ClaudeCostScanner(
                rootProvider: { ClaudeCostScanner.defaultRoots(environment: environment, home: paths.userHome) },
                cacheURL: ClaudeCostScanner.cacheURL(in: support), pricing: rates)
            sources.claudeHomes = UsageHistory.claudeProfileHomes(accounts: accounts)
        }
        let scanned: Set<ProviderID> = [.codex, .claudeCode, .grokBuild, .droid]
        sources.charts = accounts.filter { !scanned.contains($0.identity.providerID) }.flatMap { account in
            (providerUsage[account.id]?.charts ?? []).map {
                ProviderChartSource(service: account.identity.providerID.rawValue,
                                    accountID: account.id.uuidString.lowercased(), chart: $0)
            }
        }
        return sources
    }
}
