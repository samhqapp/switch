import Foundation

extension ProviderCatalog {
    static let venice = ProviderSpec(
        id: "venice", name: "Venice",
        fields: [.apiKey("VENICE_API_KEY", "VENICE_KEY")],
        dashboard: "https://venice.ai/settings/api",
        usage: { credential in
            let key = try credential.require("apiKey")
            return try await VeniceUsage.fetch(key: key)
        })
}

enum VeniceUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }

    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let headers = HTTP.bearer(key)
        let billing = try await send("https://api.venice.ai/api/v1/billing/balance", headers)
        guard billing.status == 401 || billing.status == 403 else {
            try HTTP.check(billing)
            return try map(billing.json())
        }
        // Billing needs an Admin key; an inference key can still read its balance (CodexBar venice.js).
        let limits = try await send("https://api.venice.ai/api/v1/api_keys/rate_limits", headers)
        if limits.status == 401 || limits.status == 403 { try HTTP.check(billing) }
        try HTTP.check(limits)
        let data = try limits.json()["data"], balances = data["balances"]
        guard let permitted = data["accessPermitted"].raw as? Bool, balances.exists else {
            throw ProviderError.parse("Venice returned an unrecognized balance response.")
        }
        // Venice spends DIEM before USD, and this reply names no currency.
        var body: [String: Any] = ["canConsume": permitted]
        var amounts: [String: Any] = [:]
        if let diem = balances["DIEM"].double { amounts["diem"] = diem }
        if let usd = balances["USD"].double { amounts["usd"] = usd }
        body["balances"] = amounts
        if let currency = (balances["DIEM"].double ?? 0) > 0 ? "DIEM" : balances["USD"].double.map({ _ in "USD" }) {
            body["consumptionCurrency"] = currency
        }
        return try map(JSON(body))
    }

    static func map(_ json: JSON) throws -> ProviderUsage {
        guard let canConsume = json["canConsume"].raw as? Bool, json["balances"].exists else {
            throw ProviderError.parse("Venice returned an unrecognized balance response.")
        }
        let currency = json["consumptionCurrency"].string?.uppercased()
        let diem = json.at("balances.diem").double, usd = json.at("balances.usd").double
        let allocation = json["diemEpochAllocation"].double
        func money(_ value: Double) -> String { String(format: "$%.2f USD remaining", value) }
        func tokens(_ value: Double) -> String { String(format: "DIEM %.2f remaining", value) }

        var used = 100.0
        var text = "No Venice API balance available"
        if !canConsume {
            // Keep the fetched balance visible (as a plain amount, not "remaining"); the full bar still marks it blocked.
            if let usd, currency == "USD" || diem == nil {
                text = Fmt.money(usd)
            } else if let diem {
                text = String(format: "DIEM %.2f", diem)
            } else {
                text = "Balance unavailable for API calls"
            }
        } else if currency == "USD", let usd, usd > 0 {
            used = 0; text = money(usd)
        } else if currency != "USD", let diem, let allocation, allocation > 0 {
            used = (allocation - diem) / allocation * 100
            text = String(format: "DIEM %.2f / %.2f epoch allocation", diem, allocation)
        } else if let diem, diem > 0 {
            used = 0; text = tokens(diem)
        } else if let usd, usd > 0 {
            used = 0; text = money(usd)
        }
        var rows: [UsageRow] = []
        if let diem { rows.append(UsageRow("DIEM", Fmt.number(diem, digits: 2))) }
        if let usd { rows.append(UsageRow("USD", Fmt.money(usd))) }
        return ProviderUsage(
            windows: [UsageWindow(id: "balance", title: "Balance", usedPercent: used, detail: text)],
            cost: usd.map { UsageCost(balance: $0) },
            sections: [UsageSection("Balances", rows)])
    }
}
