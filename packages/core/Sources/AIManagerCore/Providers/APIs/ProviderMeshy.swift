import Foundation

// Balance contract: CodexBar 0f1d9a74 (MIT), copyright 2026 Peter Steinberger.
extension ProviderCatalog {
    static let meshy = ProviderSpec(
        id: "meshy", name: "Meshy",
        fields: [.apiKey("MESHY_API_KEY")],
        dashboard: "https://www.meshy.ai/developers/keys",
        usage: { try await MeshyUsage.fetch(key: $0.require("apiKey")) })
}

enum MeshyUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }

    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let response = try await send("https://api.meshy.ai/openapi/v2/balance", HTTP.bearer(key))
        try HTTP.check(response)
        guard response.status == 200 else {
            throw ProviderError.http(response.status, "Meshy returned an unexpected balance response.")
        }
        return try map(response.json())
    }

    /// `balance` is a whole number of credits, not money.
    static func map(_ json: JSON) throws -> ProviderUsage {
        guard let balance = json["balance"].wholeNumber, balance >= 0 else {
            throw ProviderError.parse("Meshy returned an unrecognized balance response.")
        }
        return ProviderUsage(sections: [UsageSection("Credits", [UsageRow("Balance", Fmt.number(balance))])])
    }
}
