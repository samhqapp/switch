import Foundation

// Budget contract: CodexBar 42c8cfb2 (MIT), copyright 2026 Peter Steinberger.
extension ProviderCatalog {
    static let mistral = ProviderSpec(
        id: "mistral", name: "Mistral API & Vibe",
        fields: [.apiKey("MISTRAL_API_KEY")],
        dashboard: "https://admin.mistral.ai/organization/usage",
        usage: { try await MistralUsage.fetch(key: $0.require("apiKey")) })
}

enum MistralUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }

    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let response = try await send("https://api.mistral.ai/v1/billing/budget", ["x-api-key": key])
        try HTTP.check(response, rejected: "Mistral rejected the API key. Check that it has the see_org_inference_usage permission.")
        guard response.status == 200 else {
            throw ProviderError.http(response.status, "Mistral returned an unexpected budget response.")
        }
        return try map(response.json())
    }

    /// Two separate allowances. One that is present but unreadable keeps its place without a percent, so the
    /// other one never stands in for it. The amounts are allowance, not billed spend, so there is no cost.
    static func map(_ json: JSON) throws -> ProviderUsage {
        let windows = [("api_budget", "api", "API budget"), ("vibe_budget", "vibe", "Vibe budget")]
            .compactMap { field, id, title -> UsageWindow? in
                let budget = json[field]
                guard budget.exists else { return nil }
                let reset = budget["reset_at"].date
                guard let percent = budget["usage_percentage"].number, percent >= 0,
                      let limit = budget["initial_budget"].number, limit > 0,
                      let currency = (budget["currency"].raw as? String)?.trimmingCharacters(in: .whitespaces).uppercased(),
                      !currency.isEmpty else {
                    return UsageWindow(id: id, title: title, usedPercent: nil, resetsAt: reset, detail: "Unavailable")
                }
                let used = Fmt.money(limit * percent / 100, currency: currency)
                return UsageWindow(id: id, title: title, usedPercent: percent, resetsAt: reset,
                                   detail: "\(used) / \(Fmt.money(limit, currency: currency))")
            }
        guard windows.contains(where: { $0.usedPercent != nil }) else {
            throw ProviderError.parse("Mistral returned no usable API or Vibe budget.")
        }
        return ProviderUsage(windows: windows)
    }
}
