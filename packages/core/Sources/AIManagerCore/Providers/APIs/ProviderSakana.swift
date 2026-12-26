import Foundation

// Usage contract: CodexBar 5764f5ca (MIT), copyright 2026 Peter Steinberger.
extension ProviderCatalog {
    static let sakana = ProviderSpec(
        id: "sakana", name: "Sakana Code",
        fields: [.apiKey()],
        dashboard: "https://console.sakana.ai/billing",
        usage: { try await SakanaUsage.fetch(key: $0.require("apiKey")) })
}

enum SakanaUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }

    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let response = try await send("https://api.sakana.ai/v1/usage", HTTP.bearer(key))
        try HTTP.check(response)
        guard response.status == 200 else {
            throw ProviderError.http(response.status, "Sakana returned an unexpected usage response.")
        }
        return try map(response.json())
    }

    private static let plans = [
        "subscription": "Subscription", "subscription_then_payasyougo": "Subscription, then pay-as-you-go",
        "payasyougo": "Pay-as-you-go", "postpaid_invoice": "Postpaid invoice",
    ]

    /// The two windows count only for a subscription. Pay-as-you-go money is integer microdollars and stays a
    /// balance of its own; it never feeds a window.
    static func map(_ json: JSON) throws -> ProviderUsage {
        let mode = json["billing_mode"].string ?? ""
        let subscribed = mode.hasPrefix("subscription") && plans[mode] != nil
        func window(_ field: String, id: String, title: String, minutes: Int) throws -> UsageWindow? {
            let value = json[field]
            guard value.exists else { return nil }
            guard let used = value["usage_percent"].number, used >= 0 else {
                throw ProviderError.parse("Sakana returned an invalid \(title) usage percentage.")
            }
            return UsageWindow(id: id, title: title, usedPercent: used, resetsAt: value["reset_at"].date, windowMinutes: minutes)
        }
        let windows = subscribed ? [
            try window("window_usage", id: "session", title: "5-hour", minutes: 300),
            try window("weekly_usage", id: "weekly", title: "Weekly", minutes: 10_080),
        ].compactMap { $0 } : []
        var cost: UsageCost?
        if json["pay_as_you_go"].exists {
            guard let micros = json["pay_as_you_go"]["available_amount_micro_usd"].wholeNumber, micros >= 0 else {
                throw ProviderError.parse("Sakana returned an invalid pay-as-you-go balance.")
            }
            cost = UsageCost(balance: micros / 1_000_000, period: "Pay-as-you-go")
        }
        // Only an invoiced account has nothing to count; any other empty answer is missing data.
        guard !windows.isEmpty || cost != nil || mode == "postpaid_invoice" else {
            throw ProviderError.parse("Sakana returned no usage limits or balance.")
        }
        return ProviderUsage(windows: windows, cost: cost, plan: plans[mode])
    }
}
