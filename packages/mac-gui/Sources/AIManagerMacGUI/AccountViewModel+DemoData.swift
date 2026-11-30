import Foundation
import AIManagerCore

#if AI_MANAGER_PREVIEW
enum DemoData {
    // 2026-09-13 18:00 UTC, 11:30 PM in India: late in the day, so Today shows a full 24 hours.
    static let now = Date(timeIntervalSince1970: 1_789_322_400)

    // Synthetic generic-provider accounts: no credential, no network.
    static let genericAccounts: [AccountRecord] = [
        genericAccount(ProviderID(rawValue: "openrouter")),
        genericAccount(.geminiCLI),
        genericAccount(ProviderID(rawValue: "cursor")),
        genericAccount(ProviderID(rawValue: "zai")),
    ]

    /// The owner's other services, so Preview shows every kind of account: Grok Build, Claude Code,
    /// and Droid (a named login with a masked email hint).
    static let serviceAccounts: [AccountRecord] = {
        var droid = genericAccount(.droid)
        droid.identity.accountID = "Droid personal"
        droid.identity.email = "s***@gmail.com"
        return [genericAccount(.grokBuild), genericAccount(.claudeCode), droid]
    }()

    static func genericAccount(_ providerID: ProviderID) -> AccountRecord {
        let email: String?
        let key: String
        switch providerID.rawValue {
        case "grok-build": (email, key) = ("grok.demo@example.test", "grok-demo")
        case "claude-code": (email, key) = ("claude.demo@example.test", "claude-demo")
        case "droid": (email, key) = (nil, "droid-demo")
        case "openrouter": (email, key) = (nil, "or-9f3a1c27d84e")
        case "gemini-cli": (email, key) = ("ada.lovelace@example.test", "gemini-ada")
        case "cursor": (email, key) = ("grace.hopper@example.test", "cursor-grace")
        case "zai": (email, key) = (nil, "zai-71b0e55c09aa")
        default: (email, key) = (nil, "demo-\(providerID.rawValue)-5d2f")
        }
        let spec = ProviderCatalog.spec(providerID)
        // Stable identifiers so the checks and screenshots can name these accounts.
        let literal: String? = [
            "grok-build": "0E0A1005-7F3A-4C27-9D84-5B1E2A6C0005",
            "claude-code": "0E0A1006-7F3A-4C27-9D84-5B1E2A6C0006",
            "droid": "0E0A1007-7F3A-4C27-9D84-5B1E2A6C0007",
            "openrouter": "0E0A1001-7F3A-4C27-9D84-5B1E2A6C0001",
            "gemini-cli": "0E0A1002-7F3A-4C27-9D84-5B1E2A6C0002",
            "cursor": "0E0A1003-7F3A-4C27-9D84-5B1E2A6C0003",
            "zai": "0E0A1004-7F3A-4C27-9D84-5B1E2A6C0004",
        ][providerID.rawValue]
        let digest = literal.flatMap(UUID.init(uuidString:)) ?? UUID()
        return AccountRecord(
            id: digest,
            identity: AccountIdentity(
                providerID: providerID, email: email, userID: key,
                authMode: spec?.style == .files || [.grokBuild, .droid, .claudeCode].contains(providerID) ? .oauth : .apiKey),
            credentialFile: URL(fileURLWithPath: "/Demo/.switch/\(providerID.rawValue)/\(digest.uuidString).json"),
            home: URL(fileURLWithPath: "/Demo/Accounts/\(providerID.rawValue)", isDirectory: true),
            source: URL(fileURLWithPath: "/Demo/Sources/\(providerID.rawValue)", isDirectory: true),
            importedAt: now.addingTimeInterval(-3 * 86_400),
            verification: VerificationResult(
                state: .verifiedLocally, checkedAt: now,
                detail: "Saved locally. Usage has not been checked yet."),
            lastUsedAt: nil, credentialDigest: "demo-\(providerID.rawValue)-credential",
            autoImported: ["droid", "gemini-cli"].contains(providerID.rawValue))
    }

    /// Providers the Preview treats as already signed in on this Mac.
    static let signedInOnThisMac: Set<String> = ["gemini-cli", "cursor", "kilo"]

    static func liveIdentity(_ providerID: ProviderID) -> CredentialIdentity? {
        switch providerID.rawValue {
        case "gemini-cli": CredentialIdentity(key: "gemini-ada", email: "ada.lovelace@example.test")
        case "cursor": CredentialIdentity(key: "cursor-grace", email: "grace.hopper@example.test", plan: "Pro")
        case "windsurf", "kiro": nil
        default: CredentialIdentity(key: "demo-live-5d2f", email: "demo.user@example.test")
        }
    }

    /// Usage whose resets are relative to the real clock, so countdowns and pace stay lifelike.
    static var providerUsageStates: [UUID: ProviderUsageState] {
        var result: [UUID: ProviderUsageState] = [:]
        for (offset, account) in (serviceAccounts + genericAccounts).enumerated() {
            let providerID = account.identity.providerID
            var state = ProviderUsageState(
                usage: providerUsage(for: providerID, offset: offset), checkedAt: Date())
            if providerID.rawValue == "zai" {
                state.error = "The provider is rate limiting usage checks. Switch will retry later."
            }
            // Droid keeps its last usage but waits for the owner to allow access to its login.
            if providerID == .droid { state.needsKeychainAccess = true }
            result[account.id] = state
        }
        return result
    }

    /// Synthetic incidents: a minor one for Codex (yellow dot), a major one for Gemini CLI (red),
    /// and scheduled maintenance for Claude Code (yellow).
    static var providerStatus: [ProviderID: ProviderStatusEntry] {
        let now = Date()
        return [
            .codex: ProviderStatusEntry(
                incident: ProviderIncident(
                    indicator: .minor, description: "Elevated error rates for Codex tasks",
                    updatedAt: now.addingTimeInterval(-14 * 60)),
                checkedAt: now),
            .geminiCLI: ProviderStatusEntry(
                incident: ProviderIncident(
                    indicator: .major, description: "Gemini CLI requests are failing for some users",
                    updatedAt: now.addingTimeInterval(-42 * 60)),
                checkedAt: now),
            .claudeCode: ProviderStatusEntry(
                incident: ProviderIncident(
                    indicator: .maintenance, description: "Scheduled maintenance for Claude Code",
                    updatedAt: now.addingTimeInterval(-3_600)),
                checkedAt: now),
        ]
    }

    /// 30 synthetic days ending today with a weekday rhythm, so charts look lifelike.
    static func demoChart(id: String, title: String, unit: String, scale: Double) -> UsageChart? {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "UTC")
        day.dateFormat = "yyyy-MM-dd"
        var values: [String: Double] = [:]
        for offset in 0..<30 {
            let date = Date().addingTimeInterval(-Double(offset) * 86_400)
            let wave = 0.55 + 0.45 * abs(sin(Double(offset) * 0.9))
            let weekend = Calendar(identifier: .gregorian).isDateInWeekend(date) ? 0.3 : 1
            values[day.string(from: date)] = (scale * wave * weekend * 100).rounded() / 100
        }
        return UsageChart.daily(id: id, title: title, unit: unit, values: values)
    }

    /// Synthetic Claude Code activity across all profiles.
    static var claudeActivity: ClaudeActivitySummary {
        ClaudeActivitySummary(
            rows: [
                ClaudeActivityRow(
                    label: "Today", tokens: 18_400_000, costUSD: 12.37,
                    detail: "Input 410,000, output 190,000, cache read 16,900,000, cache write 900,000 tokens."),
                ClaudeActivityRow(
                    label: "Yesterday", tokens: 31_900_000, costUSD: 21.08,
                    detail: "Input 720,000, output 330,000, cache read 29,000,000, cache write 1,850,000 tokens."),
                ClaudeActivityRow(
                    label: "Last 30 days", tokens: 612_000_000, costUSD: 403.9,
                    detail: "Input 14,000,000, output 6,100,000, cache read 560,000,000, cache write 31,900,000 tokens."),
            ],
            unpricedModels: ["claude-preview-synthetic"], computedAt: Date(),
            chart: demoChart(id: "claude-daily", title: "Daily cost (API-equivalent estimate)", unit: "USD", scale: 24))
    }

    /// Synthetic Droid missions, newest first: one owned by the demo Droid account, two with an unknown owner.
    static func droidMissions(accounts: [AccountRecord]) -> [DroidMission] {
        let owner = accounts.first { $0.identity.providerID == .droid }?.id
        func mission(_ id: String, _ title: String, daysAgo: Double, total: Int, completed: Int, cancelled: Int, owner: UUID?) -> DroidMission {
            let created = now.addingTimeInterval(-daysAgo * 86_400)
            return DroidMission(
                id: id, missionID: "mis_\(id)", state: "paused", workingDirectory: "/Demo/Projects/\(id)",
                createdAt: created, updatedAt: created, title: title, total: total, completed: completed,
                cancelled: cancelled, owner: owner)
        }
        return [
            mission("demo-mission-1", "Build the inventory dashboard", daysAgo: 4, total: 160, completed: 131, cancelled: 26, owner: owner),
            mission("demo-mission-2", "Refactor the sync engine", daysAgo: 11, total: 103, completed: 76, cancelled: 26, owner: nil),
            mission("demo-mission-3", "Add the export screen", daysAgo: 30, total: 3, completed: 3, cancelled: 0, owner: nil),
        ]
    }

    /// Synthetic Droid activity.
    static var droidActivity: ClaudeActivitySummary {
        ClaudeActivitySummary(
            rows: [
                ClaudeActivityRow(
                    label: "Today", tokens: 6_200_000, costUSD: 4.1,
                    detail: "Input 150,000, output 80,000, cache read 5,600,000, cache write 370,000 tokens."),
                ClaudeActivityRow(
                    label: "Yesterday", tokens: 11_800_000, costUSD: 7.65,
                    detail: "Input 260,000, output 140,000, cache read 10,700,000, cache write 700,000 tokens."),
                ClaudeActivityRow(
                    label: "Last 30 days", tokens: 214_000_000, costUSD: 139.2,
                    detail: "Input 5,000,000, output 2,300,000, cache read 195,000,000, cache write 11,700,000 tokens."),
            ],
            unpricedModels: ["kimi-k3"], computedAt: Date(),
            chart: demoChart(id: "droid-daily", title: "Daily cost (API-equivalent estimate)", unit: "USD", scale: 9))
    }

    static func providerUsage(for providerID: ProviderID, offset: Int) -> ProviderUsage {
        let now = Date()
        func window(_ id: String, _ title: String, used: Double, minutes: Int, resetsIn: TimeInterval,
                    detail: String? = nil) -> UsageWindow {
            UsageWindow(id: id, title: title, usedPercent: used, resetsAt: now.addingTimeInterval(resetsIn),
                        windowMinutes: minutes, detail: detail)
        }
        switch providerID.rawValue {
        case "claude-code":
            return ProviderUsage(
                windows: [
                    window("session", "Session", used: 31, minutes: 300, resetsIn: 3 * 3_600 + 12 * 60),
                    window("weekly", "Weekly", used: 46, minutes: 10_080, resetsIn: 4 * 86_400 + 3_600),
                    // A model-specific weekly window is named by its model.
                    window("weekly-fable", "Weekly Fable", used: 72, minutes: 10_080,
                           resetsIn: 4 * 86_400 + 3_600),
                ],
                plan: "Max", email: "claude.demo@example.test", fetchedAt: now.addingTimeInterval(-120))
        case "droid":
            return ProviderUsage(
                windows: [window("standard", "Standard tokens", used: 41, minutes: 43_200,
                                 resetsIn: 12 * 86_400, detail: "20.5M / 50M tokens")],
                plan: "Pro", fetchedAt: now.addingTimeInterval(-300))
        case "openrouter":
            return ProviderUsage(
                cost: UsageCost(used: 37.6, balance: 12.4, currency: "USD", period: "This month"),
                sections: [UsageSection("Key", [UsageRow("Label", "dev-laptop"), UsageRow("Free tier", "No")])],
                fetchedAt: now.addingTimeInterval(-90),
                charts: [demoChart(id: "activity-spend", title: "Daily spend", unit: "USD", scale: 2.4)].compactMap { $0 })
        case "gemini-cli":
            return ProviderUsage(
                windows: [
                    window("pro", "Pro models", used: 62, minutes: 1_440, resetsIn: 10 * 3_600,
                           detail: "620 / 1,000 requests"),
                    window("flash", "Flash models", used: 18, minutes: 1_440, resetsIn: 10 * 3_600,
                           detail: "180 / 1,000 requests"),
                ],
                plan: "Code Assist", email: "ada.lovelace@example.test", fetchedAt: now.addingTimeInterval(-150))
        case "cursor":
            return ProviderUsage(
                windows: [window("requests", "Included requests", used: 66, minutes: 43_200,
                                 resetsIn: 9 * 86_400 + 2 * 3_600, detail: "330 / 500 requests")],
                cost: UsageCost(used: 4.1, limit: 50, balance: 18.25, currency: "USD", period: "This cycle"),
                sections: [UsageSection("Plan", [UsageRow("Seats", "1"), UsageRow("On-demand", "Enabled")])],
                plan: "Pro", email: "grace.hopper@example.test", fetchedAt: now.addingTimeInterval(-240),
                charts: [demoChart(id: "spend-daily", title: "Daily tokens", unit: "tokens", scale: 1_800_000)].compactMap { $0 })
        default:
            return ProviderUsage(
                windows: [
                    window("session", "Session", used: 24, minutes: 300, resetsIn: 2 * 3_600 + 20 * 60),
                    window("weekly", "Weekly", used: 38, minutes: 10_080, resetsIn: 3 * 86_400 + 4 * 3_600),
                ],
                plan: "Coding Plan", fetchedAt: now.addingTimeInterval(-780))
        }
    }

    static let paths = ManagerPaths(
        applicationSupport: URL(fileURLWithPath: "/Switch Demo", isDirectory: true),
        defaultHome: URL(fileURLWithPath: "/Demo/Codex", isDirectory: true),
        sharedRoot: URL(fileURLWithPath: "/Demo/Shared", isDirectory: true),
        orcaAccountsRoot: URL(fileURLWithPath: "/Demo/Orca", isDirectory: true)
    )

    static let chatThreads = [
        chatThread(
            id: "demo-chat-accounts", threadID: "019f4b6d-accounts",
            title: "Polish the account import flow so long source paths and workspace names never push the row past the card edge",
            preview: "The source rows now stay aligned and the review step is ready.",
            project: "/Projects/Switch", minutesAgo: 8, messages: 10, tokens: 15_200,
            appSource: .app, model: "gpt-6.2-sol"),
        chatThread(
            id: "demo-chat-linux", threadID: "019f4b6d-linux",
            title: "Verify the Linux release matrix",
            preview: "Both ARM64 and AMD64 passed in clean read-only containers.",
            project: "/Projects/Switch", minutesAgo: 74, messages: 3, appSource: .cli, model: "gpt-6.2-sol"),
        chatThread(
            id: "demo-chat-claude-history", threadID: "5b0e2c1a-history",
            title: "Show Claude Code sessions in History",
            preview: "Claude sessions now sit beside Codex chats, newest first.",
            project: "/Projects/Switch", minutesAgo: 31, messages: 5, appSource: .claude, model: "claude-opus-5-5"),
        chatThread(
            id: "demo-chat-claude-site", threadID: "5b0e2c1a-site",
            title: "Tighten the pricing section spacing",
            preview: "The cards now share one baseline at every width.",
            project: "/Projects/Website", minutesAgo: 312, messages: 3, appSource: .claude,
            model: "claude-sonnet-5-5"),
        chatThread(
            id: "demo-chat-icon", threadID: "019f4b6d-icon",
            title: "Trace the final Switch icon",
            preview: "The approved pixel trace is packaged for light and dark appearances.",
            project: "/Projects/Switch", minutesAgo: 1_460, messages: 4, archived: true, appSource: .vscode),
    ]

    static let stressChatThreads: [ChatThreadSummary] = chatThreads + (chatThreads.count..<1_717).map {
        chatThread(
            id: "stress-chat-\($0)",
            threadID: "synthetic-\($0)",
            title: "Synthetic chat \(String(format: "%04d", $0))",
            preview: "A bounded synthetic row used to verify virtual chat rendering.",
            project: "/Tests/Chat History",
            minutesAgo: $0 + 1,
            messages: 8)
    }

    static func chatDetail(_ id: String) -> ChatThreadDetail? {
        guard let thread = chatThreads.first(where: { $0.id == id }) else { return nil }
        let copy: [(ChatMessageRole, String)]
        switch id {
        case "demo-chat-accounts":
            copy = [
                (.user, "Make the Codex account import flow compact and easy to scan."),
                (.assistant, "I aligned the provider, source, and scope sections to one grid."),
                (.tool, "read_file\nAccountWindow.swift"),
                (.other, "Checked the modal grid and row spacing."),
                (.user, "Keep every source row visible and give the groups more breathing room."),
                (.assistant, "The import step now groups each source with its location and chat count. The choice stays visible while the review panel updates below it.\n\n" + (1...24).map { "Step \($0): the source list, the review count, and the selected location stay in sync after each change." }.joined(separator: "\n")),
                (.tool, "```swift\nlet sources = discoveredSources.filter(\\.isSupported)\nfor source in sources {\n  review(source)\n}\n```"),
                (.other, "The selected source and review count matched after switching tabs."),
                (.user, "Check scrolling over the message and code blocks too."),
                (.assistant, "The source rows now stay aligned and the review step is ready."),
            ]
        case "demo-chat-linux":
            copy = [
                (.user, "Run the core and CLI checks on both Linux architectures."),
                (.assistant, "The read-only ARM64 container passed."),
                (.assistant, "Both ARM64 and AMD64 passed in clean read-only containers."),
            ]
        case "demo-chat-claude-history":
            copy = [
                (.user, "Claude chats are missing from History. Add them next to Codex."),
                (.other, "Checked where Claude Code keeps its session files."),
                (.tool, "Read\n{\"file_path\":\"ChatHistoryIndex.swift\"}"),
                (.assistant, "The index read only Codex files. I added a Claude index and merged both lists."),
                (.assistant, "Claude sessions now sit beside Codex chats, newest first."),
            ]
        case "demo-chat-claude-site":
            copy = [
                (.user, "The pricing cards do not line up on a phone."),
                (.tool, "Edit\n{\"file_path\":\"pricing.css\"}"),
                (.assistant, "The cards now share one baseline at every width."),
            ]
        default:
            copy = [
                (.user, "Use the approved pixel trace everywhere."),
                (.assistant, "I preserved the exact silhouette and rebuilt each icon size."),
                (.user, "Check the light and dark variants at small sizes."),
                (.assistant, "The approved pixel trace is packaged for light and dark appearances."),
            ]
        }
        return ChatThreadDetail(
            thread: thread,
            messages: copy.enumerated().map { index, item in
                ChatMessage(
                    id: "\(id)#\(index)", role: item.0, text: item.1,
                    timestamp: thread.updatedAt.addingTimeInterval(Double(index - copy.count) * 45))
            },
            omittedMessageCount: 0)
    }

    /// Two Codex CLI accounts: one signed in and the default, one that needs sign-in.
    static let accounts = [
        account(id: "7A08CA5E-F528-4E45-B730-DAF68B0A3133", email: "ladygaga@gmail.com", workspace: "personal", state: .verifiedWithCodex, detail: "Codex CLI account check completed at 10:15 AM."),
        account(id: "5EA89BE0-D9A1-4727-983B-91640279C396", email: "bankai39@gmail.com", workspace: "design-team", state: .needsSignIn, detail: "Sign in before this account can launch Codex."),
    ]

    private static func utcDay(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// A year of synthetic daily usage for the Overview: an account total for each Codex and Gemini
    /// demo account, plus transcripts by model and project (Claude Code, Droid, and Grok Build ones
    /// go to their only account).
    static func usageHistory(accounts: [AccountRecord]) -> UsageHistorySnapshot {
        let today = Int(now.timeIntervalSince1970 / 86_400)
        func noise(_ day: Int, _ salt: Int) -> Double {
            abs(sin(Double(day * 31 + salt * 17) * 12.9898) * 43_758.5453).truncatingRemainder(dividingBy: 1)
        }
        func tokens(_ day: Int, _ salt: Int, _ base: Double) -> Int64 {
            let age = Double(day - (today - 364)) / 364
            let weekday = (day + 4) % 7  // 0 is Sunday
            let rhythm = weekday == 0 || weekday == 6 ? 0.35 : 1
            let spike = noise(day, salt + 50) > 0.93 ? 2.2 : 1
            if noise(day, salt + 90) < 0.07 { return 0 }
            return Int64(base * (0.55 + 0.45 * age) * rhythm * spike * (0.4 + 1.2 * noise(day, salt)))
        }
        // Six groups at most by account: the one-line legend holds no seventh.
        let owned = accounts.filter { ["codex", "gemini-cli"].contains($0.identity.providerID.rawValue) }
        let transcripts: [(service: String, model: String, project: String, base: Double)] = [
            ("codex", "gpt-5.6-sol", "/Users/demo/dev/switch", 2_500_000),
            ("codex", "gpt-5.6-sol", "/Users/demo/dev/site", 1_200_000),
            ("codex", "gpt-5.5-luna", "/Users/demo/dev/dotfiles", 600_000),
            ("claude-code", "claude-sonnet-5-5", "/Users/demo/dev/switch", 2_200_000),
            ("claude-code", "claude-opus-5", "/Users/demo/dev/recap", 1_100_000),
            ("claude-code", "claude-haiku-5", "/Users/demo/dev/dotfiles", 400_000),
            ("grok-build", "grok-build-2", "/Users/demo/dev/switch", 500_000),
            ("droid", "claude-sonnet-5-5", "/Users/demo/dev/switch", 1_500_000),
            ("droid", "kimi-k3", "/Users/demo/dev/site", 700_000),
        ]
        let owners = Dictionary(grouping: accounts, by: { $0.identity.providerID.rawValue })
            .mapValues { $0.map { $0.id.uuidString.lowercased() } }
        var points: [UsageHistoryPoint] = []
        for day in (today - 364)...today {
            let name = utcDay(Date(timeIntervalSince1970: Double(day) * 86_400))
            for (index, account) in owned.enumerated() {
                let count = tokens(day, index + 1, 3_000_000 / Double(index + 1))
                points.append(UsageHistoryPoint(
                    day: name, service: account.identity.providerID.rawValue,
                    accountID: account.id.uuidString.lowercased(), tokens: count, costUSD: Double(count) * 3.1e-6))
            }
            for (index, row) in transcripts.enumerated() {
                let count = tokens(day, index + 20, row.base)
                points.append(UsageHistoryPoint(
                    day: name, service: row.service,
                    accountID: UsageHistory.owner(service: row.service, accountID: nil, accounts: owners),
                    model: row.model, project: row.project, tokens: count, costUSD: Double(count) * 4.2e-6))
            }
        }
        return UsageHistorySnapshot(points: points, today: utcDay(Date(timeIntervalSince1970: Double(today) * 86_400)),
                                    slots: usageSlots(rows: transcripts, owners: owners))
    }

    /// Today's synthetic usage per 15-minute slot, local midnight to `now`, for the tools that keep
    /// event times (Codex, Claude Code, Grok Build): quiet at night, busy in the afternoon.
    private static func usageSlots(rows: [(service: String, model: String, project: String, base: Double)],
                                   owners: [String: [String]]) -> [UsageSlotPoint] {
        let first = Int64(Calendar.current.startOfDay(for: now).timeIntervalSince1970 / 900)
        let last = Int64(now.timeIntervalSince1970 / 900)
        var slots: [UsageSlotPoint] = []
        for quarter in first...max(first, last) {
            let hour = Double(quarter - first) / 4
            // A small overnight trickle keeps the Today chart one unbroken band.
            let curve = max(0.06, sin((hour - 7) / 16 * .pi)) + (hour < 2 ? 0.25 : 0)
            for (index, row) in rows.enumerated() where row.service != "droid" {
                let noise = abs(sin(Double(quarter) * 12.9898 + Double(index) * 78.233) * 43_758.5453)
                    .truncatingRemainder(dividingBy: 1)
                let tokens = Int64(row.base / 40 * curve * (0.3 + noise))
                guard tokens > 0 else { continue }
                slots.append(UsageSlotPoint(quarter: quarter, point: UsageHistoryPoint(
                    day: utcDay(Date(timeIntervalSince1970: Double(quarter) * 900)), service: row.service,
                    accountID: UsageHistory.owner(service: row.service, accountID: nil, accounts: owners),
                    model: row.model, project: row.project, tokens: tokens, costUSD: Double(tokens) * 4.2e-6)))
            }
        }
        return slots
    }

    /// Synthetic sessions for one demo day: each transcript point becomes a session; the first two
    /// Codex ones have transcripts in the demo library, the rest were "removed".
    static func usageDay(_ day: String, points: [UsageHistoryPoint]) -> OverviewDayInput {
        let dayPoints = points.filter { $0.day == day }
        let library = ["019f4b6d-accounts", "019f4b6d-linux"]
        let base = Double((OverviewDay.epoch(day) ?? 0) * 86_400)
        var codex = 0
        let sessions: [UsageDaySession] = dayPoints.filter { $0.project != nil && $0.tokens > 0 }.enumerated().map { index, point in
            var threadID: String?
            if point.service == "codex" {
                threadID = codex < library.count ? library[codex] : "removed-\(codex)"
                codex += 1
            }
            return UsageDaySession(
                id: "\(point.service):\(index)", service: point.service, threadID: threadID,
                project: point.project ?? "", model: point.model, start: Date(timeIntervalSince1970: base + 8 * 3_600 + Double(index) * 5_400),
                tokens: point.tokens, costUSD: point.costUSD)
        }.sorted { $0.tokens > $1.tokens }
        return OverviewDayInput(
            points: dayPoints, sessions: sessions,
            threads: Dictionary(chatThreads.map { ($0.threadID, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    static func usage(account: AccountRecord, offset: Int) -> CodexAccountUsageSnapshot {
        let used = [42, 68, 17][offset % 3]
        let resetNow = Date()
        return CodexAccountUsageSnapshot(
            account: CodexAccountDetailsSnapshot(
                kind: "chatgpt",
                email: account.identity.email,
                plan: offset == 1 ? "Team" : "Plus"
            ),
            requiresOpenAIAuthentication: true,
            rateLimits: CodexRateLimitsSnapshot(
                accountID: account.identity.accountID,
                ordinaryUsageAllowed: offset != 2,
                defaultBucket: CodexRateLimitBucketSnapshot(
                    id: "codex",
                    name: "Codex",
                    plan: offset == 1 ? "Team" : "Plus",
                    model: "gpt-5.6-sol",
                    primary: CodexRateLimitWindowSnapshot(
                        usedPercent: used,
                        windowDurationMinutes: 300,
                        resetsAt: resetNow.addingTimeInterval(Double(75 + offset * 20) * 60)
                    ),
                    secondary: CodexRateLimitWindowSnapshot(
                        usedPercent: min(used + 11, 100),
                        windowDurationMinutes: 10_080,
                        resetsAt: resetNow.addingTimeInterval(Double(2 + offset) * 86_400)
                    ),
                    credits: CodexCreditsSnapshot(
                        hasCredits: true,
                        unlimited: offset == 1,
                        balance: offset == 1 ? nil : "12.50"
                    ),
                    spendControlReached: offset == 2
                ),
                buckets: [
                    "codex-mini": CodexRateLimitBucketSnapshot(
                        id: "codex-mini",
                        name: "Fast models",
                        plan: offset == 1 ? "Team" : "Plus",
                        model: "gpt-5.6-luna",
                        primary: CodexRateLimitWindowSnapshot(
                            usedPercent: min(used + 8, 100),
                            windowDurationMinutes: 1_440,
                            resetsAt: resetNow.addingTimeInterval(Double(12 + offset) * 3_600)
                        ),
                        secondary: nil,
                        credits: nil,
                        spendControlReached: false
                    )
                ]
            ),
            usage: CodexUsageSummarySnapshot(
                lifetimeTokens: Int64(2_840_000 + offset * 490_000),
                peakDailyTokens: Int64(184_000 + offset * 23_000),
                currentStreakDays: Int64(4 + offset),
                longestStreakDays: 12,
                longestRunningTurnSeconds: 214
            ),
            // Synthetic days counted back from today, so Today and Yesterday are never empty.
            dailyUsage: (0..<21).map { day in
                CodexDailyUsageSnapshot(
                    startDate: utcDay(resetNow.addingTimeInterval(-Double(day) * 86_400)),
                    tokens: Int64(max(4_000, 5_200_000 - day * 230_000 + offset * 500_000)))
            },
            fetchedAt: resetNow.addingTimeInterval(Double(-offset * 480))
        )
    }

    static let discoveries = [
        source(id: "default-home", path: "/Demo/Sources/.codex", email: "ladygaga@gmail.com", workspace: "personal", settings: ["config.toml", "AGENTS.md", "rules", "skills"], active: 248, archived: 19),
        source(id: "orca-team", path: "/Demo/Sources/Orca/team", email: "bankai39@gmail.com", workspace: "research-team", settings: ["config.toml", "rules", "skills", "hooks.json"], active: 291, archived: 9),
        DiscoveredSource(
            id: "needs-sign-in",
            path: URL(fileURLWithPath: "/Demo/Sources/Needs Sign-in", isDirectory: true),
            identity: nil,
            support: .missingAuth,
            settings: ["config.toml"],
            history: HistorySummary(activeTranscripts: 28, archivedTranscripts: 4, hasIndexes: true),
            inspectionError: "No auth.json was found."
        ),
        DiscoveredSource(
            id: "keychain-only",
            path: URL(fileURLWithPath: "/Demo/Sources/Keychain Only", isDirectory: true),
            identity: nil,
            support: .keychainOnly,
            settings: [],
            history: HistorySummary(),
            inspectionError: "Sign in with Codex to create file-based credentials."
        ),
    ]

    static let manualSource = source(id: "chosen-home", path: "/Demo/Sources/Chosen Home", email: "joestar89@gmail.com", workspace: "freelance", settings: ["config.toml", "AGENTS.md"], active: 37, archived: 2)

    static func importPlan(source: DiscoveredSource, identity: AccountIdentity, mode: ImportMode, paths: ManagerPaths) -> ImportPlan {
        let id: UUID
        switch source.id {
        case "orca-team":
            id = UUID(uuidString: "5E0D7961-54CB-4D75-9CDA-715A3FF20F17")!
        case "chosen-home":
            id = UUID(uuidString: "B0BCF8B7-A01C-42F8-A494-3FB9D16504BB")!
        default:
            id = UUID(uuidString: "84EB5AA2-E27F-4A92-9C4D-C1A678565F31")!
        }
        let conflicts = mode == .full ? [
            SettingConflict(relativePath: "config.toml", importedDigest: "demo-imported-config", sharedDigest: "demo-shared-config"),
            SettingConflict(relativePath: "rules", importedDigest: "demo-imported-rules", sharedDigest: "demo-shared-rules", externalTarget: URL(fileURLWithPath: "/Demo/External Rules", isDirectory: true)),
        ] : []
        var manifest = [
            ManifestEntry(relativePath: "auth.json", category: .credential, byteCount: 2_048, selected: true, disposition: "Copy credential"),
            ManifestEntry(relativePath: "config.toml", category: .setting, byteCount: 1_024, selected: mode == .full, disposition: mode == .full ? "Review conflict" : "Keep shared"),
        ]
        if mode == .full {
            manifest.append(ManifestEntry(relativePath: "sessions", category: .transcript, byteCount: 48_000_000, selected: true, disposition: "Merge 248 chats"))
        }
        return ImportPlan(
            id: id, source: source.path,
            destination: paths.applicationSupport.appending(path: "accounts/\(id.uuidString)/home", directoryHint: .isDirectory),
            backup: paths.applicationSupport.appending(path: "backups/\(id.uuidString)", directoryHint: .isDirectory),
            mode: mode, identity: identity, sourceAuthDigest: "demo-auth-digest", reviewedDataDigest: "demo-reviewed-digest",
            manifest: manifest, conflicts: conflicts,
            warnings: mode == .full ? ["Shared settings choices affect every account opened from this Mac."] : [],
            requiredBytes: mode == .full ? 48_003_072 : 3_072,
            credentialDestination: paths.credentialStore.appending(path: "\(id.uuidString).json"),
            sharedDestination: paths.sharedRoot
        )
    }

    static func importResult(plan: ImportPlan) -> ImportResult {
        let account = AccountRecord(
            id: plan.id, identity: plan.identity,
            credentialFile: plan.credentialDestination,
            home: plan.destination, source: plan.source, importedAt: now,
            verification: VerificationResult(state: .imported, checkedAt: now, detail: "Demo import passed the local account check."),
            credentialDigest: "demo-imported-credential"
        )
        return ImportResult(account: account, backup: plan.backup, importedFiles: plan.manifest.filter(\.selected).count,
                            importedChats: plan.mode == .full ? 248 : 0, unresolved: [], verification: account.verification)
    }

    static func recovery(paths: ManagerPaths) -> RecoveryOperation {
        RecoveryOperation(
            id: UUID(uuidString: "91A8C7EB-CF4B-4991-A17B-E9CC68C66E15")!, kind: "import", phase: .staged,
            source: URL(fileURLWithPath: "/Demo/Sources/Interrupted Import", isDirectory: true),
            destination: paths.applicationSupport.appending(path: "accounts/recovery/home", directoryHint: .isDirectory),
            backup: paths.applicationSupport.appending(path: "backups/recovery", directoryHint: .isDirectory)
        )
    }

    static func recoveryConflict(paths: ManagerPaths) -> RecoveryOperation {
        RecoveryOperation(
            id: UUID(uuidString: "146E18F1-41BB-45EC-BA80-F309458F1414")!, kind: "switch", phase: .conflicted,
            source: paths.defaultHome.appending(path: "auth.json"),
            destination: paths.defaultHome.appending(path: "auth.json"),
            backup: paths.applicationSupport.appending(path: "backups/conflicted-switch", directoryHint: .isDirectory)
        )
    }

    static func divergence(paths: ManagerPaths) -> LinkedSettingsDivergence {
        LinkedSettingsDivergence(
            accountID: accounts[1].id, relativePath: "config.toml", localPath: accounts[1].home.appending(path: "config.toml"),
            intendedTarget: paths.sharedRoot.appending(path: "config.toml"), localFingerprint: "demo-local-settings",
            backupRoot: paths.applicationSupport.appending(path: "backups/settings", directoryHint: .isDirectory)
        )
    }

    private static func account(id: String, email: String, workspace: String, state: VerificationState, detail: String) -> AccountRecord {
        AccountRecord(
            id: UUID(uuidString: id)!, identity: AccountIdentity(email: email, userID: "user-\(id)", accountID: "acct-\(workspace)", workspaceID: workspace, authMode: .chatGPT),
            home: URL(fileURLWithPath: "/Demo/Accounts/\(workspace)", isDirectory: true),
            source: URL(fileURLWithPath: "/Demo/Sources/\(workspace)", isDirectory: true), importedAt: now.addingTimeInterval(-86_400),
            verification: VerificationResult(state: state, checkedAt: state == .needsSignIn ? nil : now, detail: detail),
            lastUsedAt: state == .verifiedWithCodex ? now : nil, credentialDigest: "demo-\(workspace)-credential"
        )
    }

    private static func source(id: String, path: String, email: String, workspace: String, settings: [String], active: Int, archived: Int) -> DiscoveredSource {
        DiscoveredSource(
            id: id, path: URL(fileURLWithPath: path, isDirectory: true),
            identity: AccountIdentity(email: email, userID: "source-user-\(workspace)", accountID: "source-\(workspace)", workspaceID: workspace, authMode: .chatGPT),
            support: .supportedChatGPT, settings: settings,
            history: HistorySummary(activeTranscripts: active, archivedTranscripts: archived, hasIndexes: true)
        )
    }

    private static func chatThread(
        id: String,
        threadID: String,
        title: String,
        preview: String,
        project: String,
        minutesAgo: Int,
        messages: Int,
        tokens: Int64? = nil,
        archived: Bool = false,
        appSource: ChatThreadSource = .codex,
        model: String? = nil
    ) -> ChatThreadSummary {
        ChatThreadSummary(
            id: id,
            threadID: threadID,
            title: title,
            preview: preview,
            workingDirectory: project,
            updatedAt: now.addingTimeInterval(Double(-minutesAgo * 60)),
            archived: archived,
            messageCount: messages,
            fileByteCount: Int64(messages * 2_048),
            source: paths.sharedRoot.appending(path: "sessions/\(id).jsonl"),
            unreadableRecordCount: 0,
            totalTokens: tokens,
            appSource: appSource,
            model: model)
    }
}
#endif
