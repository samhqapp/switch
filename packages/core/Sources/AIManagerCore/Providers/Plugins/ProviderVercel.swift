import Foundation

extension ProviderCatalog {
    static let vercel = ProviderSpec(
        id: "vercel", name: "Vercel AI Gateway",
        fields: [.apiKey("AI_GATEWAY_API_KEY")],
        dashboard: "https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fai-gateway",
        usage: { credential in
            let key = try credential.require("apiKey")
            return try VercelUsage.map(try await HTTP.json("https://ai-gateway.vercel.sh/v1/credits", headers: HTTP.bearer(key)))
        })
}

enum VercelUsage {
    static func map(_ json: JSON) throws -> ProviderUsage {
        // Amounts arrive as decimal strings such as "12.34".
        guard let balance = json["balance"].double, let spent = json["total_used"].double, spent >= 0 else {
            throw ProviderError.parse("Vercel AI Gateway returned an unrecognized credit balance.")
        }
        let pass = tokenPass(json["token_pass"])
        return ProviderUsage(windows: pass.windows,
                             cost: UsageCost(used: spent, balance: balance, period: "Lifetime"),
                             sections: [UsageSection("Team credits", [UsageRow("Available balance", Fmt.money(balance)),
                                                                      UsageRow("Lifetime spend", Fmt.money(spent))]),
                                        UsageSection("Token Pass", pass.rows)],
                             plan: "API")
    }

    /// The optional Token Pass: a 5-hour window and a monthly grant. An unreadable amount shows its meter as
    /// unavailable and leaves the team credits alone.
    private static func tokenPass(_ pass: JSON) -> (windows: [UsageWindow], rows: [UsageRow]) {
        guard !pass.object.isEmpty else { return ([], []) }
        func amount(_ value: JSON) -> Double? { value.double.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
        let granted = amount(pass["granted"]), remaining = amount(pass["remaining"]), reset = pass["resets_at"].date
        var windows: [UsageWindow] = []
        var rows = [UsageRow("Remaining credit", remaining.map { Fmt.money($0) } ?? "Unavailable")]
        if let reset { rows.append(UsageRow("Monthly reset", PluginFmt.monthDay(reset))) }

        let window = pass["window"]
        if window.exists {
            var meter = UsageWindow(id: "token-pass-window", title: "Token Pass 5-hour", usedPercent: nil,
                                    resetsAt: window["resets_at"].date, windowMinutes: 300, detail: "Unavailable")
            if let limit = amount(window["limit"]), limit > 0, let used = amount(window["used"]) {
                let amounts = "\(Fmt.money(used)) / \(Fmt.money(limit))"
                rows.append(UsageRow("5-hour window", amounts))
                // The window cannot give more than the month has left.
                if let remaining, remaining < limit, remaining <= max(0, limit - used) {
                    meter.usedPercent = (limit - remaining) / limit * 100
                    meter.resetsAt = reset
                    meter.detail = "\(Fmt.money(remaining)) left this month"
                } else {
                    meter.usedPercent = used / limit * 100
                    meter.detail = amounts
                }
            }
            windows.append(meter)
        }
        if let granted, granted > 0 {
            let used = remaining.map { max(0, granted - $0) }
            let amounts = used.map { "\(Fmt.money($0)) / \(Fmt.money(granted))" }
            windows.append(UsageWindow(id: "token-pass-monthly", title: "Token Pass monthly",
                                       usedPercent: used.map { $0 / granted * 100 }, resetsAt: reset,
                                       windowMinutes: 43_200, detail: amounts ?? "Unavailable"))
            rows.append(UsageRow("Monthly usage", amounts ?? "\(Fmt.money(granted)) granted"))
        }
        return (windows, rows)
    }
}
