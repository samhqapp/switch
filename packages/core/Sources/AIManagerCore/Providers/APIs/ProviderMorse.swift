import Foundation

// Key contract: CodexBar 178131a6 (MIT), copyright 2026 Peter Steinberger.
extension ProviderCatalog {
    static let morse = ProviderSpec(
        id: "morse", name: "Morse",
        fields: [.apiKey("MORSE_API_KEY")],
        dashboard: "https://console.trymorse.ai/keys",
        usage: { try await MorseUsage.fetch(key: $0.require("apiKey")) })
}

enum MorseUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }

    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let response = try await send("https://inference.trymorse.ai/v1/key", HTTP.bearer(key))
        try HTTP.check(response)
        guard response.status == 200 else {
            throw ProviderError.http(response.status, "Morse returned an unexpected key response.")
        }
        return try map(response.json())
    }

    /// Money is integer microdollars. The account balance is signed: a negative one is debt. A key with its own
    /// spend limit also reports that limit; a $0 limit shows its amounts without a bar.
    static func map(_ json: JSON) throws -> ProviderUsage {
        func dollars(_ value: JSON, signed: Bool = false) throws -> Double {
            guard let micros = value.wholeNumber, signed || micros >= 0 else {
                throw ProviderError.parse("Morse returned invalid amounts.")
            }
            return micros / 1_000_000
        }
        let account = json.at("account.balance_micros"), spend = json["spend_limit"]
        let balance = account.exists ? try dollars(account, signed: true) : nil
        guard balance != nil || spend.exists else {
            throw ProviderError.parse("Morse returned no balance or spend limit.")
        }
        var windows: [UsageWindow] = []
        var rows: [UsageRow] = []
        if spend.exists {
            let limit = try dollars(spend["limit_micros"]), spent = try dollars(spend["spent_micros"])
            let remaining = try dollars(json.at("spend_remaining.micros"))
            if limit > 0 {
                windows.append(UsageWindow(
                    id: "limit", title: "Key limit", usedPercent: spent / limit * 100,
                    resetsAt: spend["reset"].string == "never" ? nil : spend["resets_at"].date,
                    detail: "\(Fmt.money(spent)) / \(Fmt.money(limit))"))
            }
            rows = [UsageRow("Remaining", Fmt.money(remaining)), UsageRow("Limit", Fmt.money(limit))]
        }
        return ProviderUsage(windows: windows, cost: balance.map { UsageCost(balance: $0) },
                             sections: [UsageSection("Key limit", rows)])
    }
}
