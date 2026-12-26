import Foundation

// Balance contract: OpenUsage 70dead30 (MIT).
extension ProviderCatalog {
    static let capy = ProviderSpec(
        id: "capy", name: "Capy (beta)",
        fields: [.apiKey("CAPY_API_KEY")],
        dashboard: "https://capy.ai/settings/api",
        usage: { try await CapyUsage.fetch(key: $0.require("apiKey")) })
}

enum CapyUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }

    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let response = try await send("https://api.capy.ai/api/v1/usage/balance", HTTP.bearer(key))
        try HTTP.check(response, rejected: "Capy rejected the API key. Use a read-only key with access to the whole organization.")
        guard response.status == 200 else {
            throw ProviderError.http(response.status, "Capy returned an unexpected balance response.")
        }
        return try map(response.json())
    }

    /// Dollars, reviews and machine minutes are three allowances with their own units and resets; none is
    /// converted into another. `unlimited` covers the dollars only.
    static func map(_ json: JSON) throws -> ProviderUsage {
        let invalid = ProviderError.parse("Capy returned an unrecognized balance response.")
        guard JSON.isBoolean(json["unlimited"].raw), let unlimited = json["unlimited"].bool,
              !json["included"].exists || json["included"].raw is [Any] else { throw invalid }
        let included = json["included"].array
        let features = included.compactMap { $0["feature"].raw as? String }
        guard features.count == included.count, Set(features).count == features.count else { throw invalid }

        func window(id: String, title: String, granted: JSON, remaining: JSON, reset: JSON,
                    amount: (Double) -> String) throws -> UsageWindow {
            guard !granted.exists || granted.number != nil, !remaining.exists || remaining.number != nil else { throw invalid }
            var window = UsageWindow(id: id, title: title, usedPercent: nil, resetsAt: reset.date, detail: "Unavailable")
            guard let left = remaining.number else { return window }
            guard let grant = granted.number, grant > 0, left <= grant else {
                window.detail = "\(amount(left)) left"
                return window
            }
            // An overdrawn balance goes past 100%, so the debt stays visible.
            window.usedPercent = (grant - left) / grant * 100
            window.detail = "\(amount(grant - left)) / \(amount(grant))"
            return window
        }
        var windows = [unlimited
            ? UsageWindow(id: "credits", title: "Credits", usedPercent: 0, detail: "Unlimited")
            : try window(id: "credits", title: "Credits", granted: json["grantedDollars"], remaining: json["remainingDollars"],
                         reset: json["resetsAt"]) { Fmt.money($0) }]
        for (feature, unit, id, title) in [("review_credits", "credits", "reviews", "Reviews"),
                                           ("machine_minutes", "minutes", "machine-minutes", "Machine minutes")] {
            guard let item = included.first(where: { $0["feature"].string == feature }),
                  item["unit"].string?.lowercased() == unit else { continue }
            windows.append(try window(id: id, title: title, granted: item["granted"], remaining: item["remaining"],
                                      reset: item["resetsAt"]) { Fmt.number($0, digits: 2) })
        }
        guard windows.contains(where: { $0.detail != "Unavailable" }) else {
            throw ProviderError.parse("Capy returned no balance amounts.")
        }
        return ProviderUsage(windows: windows, organization: json.at("organization.name").string)
    }
}
