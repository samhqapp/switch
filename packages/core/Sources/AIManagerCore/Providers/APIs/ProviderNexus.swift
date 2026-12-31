import Foundation

// Usage contract: OpenUsage a46661a8 (MIT), copyright 2026 Robin Ebers.
extension ProviderCatalog {
    static let nexus = ProviderSpec(
        id: "nexus", name: "Fireworks Nexus",
        fields: [.apiKey("NEXUS_API_KEY")],
        dashboard: "https://nexus.fireworks.ai/home",
        usage: { try await NexusUsage.fetch(key: $0.require("apiKey")) })
}

/// A Nexus plan's session and billing-period limits, read as Fireworks' own Nexus CLI does.
enum NexusUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }
    private static let api = "https://api.fireworks.ai"

    /// The key names its account and email; the account's user with that email is the one to read.
    static func fetch(key: String, send: Send = liveSend) async throws -> ProviderUsage {
        let headers = HTTP.bearer(key)
        let verified = try await send(api + "/verifyApiKey", headers)
        try HTTP.check(verified)
        // Both values go into request paths and the filter, so only plain resource characters pass.
        var account = verified.headers["x-fireworks-account-id"] ?? ""
        if account.hasPrefix("accounts/") { account.removeFirst("accounts/".count) }
        let email = verified.headers["x-fireworks-developer-email"] ?? ""
        let noPerson = ProviderError.unavailable(
            "This key does not belong to a Nexus user. Use a personal API key from Nexus settings.")
        guard isID(account), !email.isEmpty, !email.contains("\""),
              let filter = "email=\"\(email)\"".addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw noPerson }

        let base = "\(api)/v1/accounts/\(account)"
        let found = try await send("\(base)/users?filter=\(filter)&pageSize=2", headers)
        try HTTP.check(found)
        let users = try found.json()["users"].array
        let prefix = "accounts/\(account)/users/"
        guard users.count == 1, let name = users[0]["name"].string, name.hasPrefix(prefix),
              isID(String(name.dropFirst(prefix.count))) else { throw noPerson }

        let response = try await send("\(api)/v1/\(name)/nexusPlanUsage", headers)
        if [400, 403, 404].contains(response.status) {
            throw ProviderError.unavailable("This key has no active Nexus plan.")
        }
        try HTTP.check(response)
        var usage = try map(response.json())
        // The plan's name is a bonus: a failure here must not hide the limits.
        if let plans = try? await send("\(base)/nexusPlans", headers), plans.status == 200 {
            usage.plan = (try? plans.json()).flatMap(plan)
        }
        return usage
    }

    private static func isID(_ text: String) -> Bool {
        text.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    /// `rollingWindow` is the 5-hour session, null until a request opens one; `monthly` is the billing period.
    static func map(_ json: JSON) throws -> ProviderUsage {
        func window(_ id: String, _ title: String, _ value: JSON, minutes: Int?) throws -> UsageWindow? {
            guard value.exists, !(value.raw is NSNull) else { return nil }
            guard let used = value["usedPercent"].double, used.isFinite, used >= 0 else {
                throw ProviderError.parse("Nexus returned an unrecognized usage limit.")
            }
            let end = value["endTime"].date
            var span = minutes
            if span == nil, let end, let start = value["startTime"].date, end > start {
                span = Fmt.int(end.timeIntervalSince(start) / 60)
            }
            return UsageWindow(id: id, title: title, usedPercent: used, resetsAt: end, windowMinutes: span)
        }
        let session = try window("session", "Session", json["rollingWindow"], minutes: 300)
        let monthly = try window("monthly", "Monthly", json["monthly"], minutes: nil)
        guard session != nil || monthly != nil else {
            throw ProviderError.unavailable("Nexus reports no usage limits for this plan.")
        }
        let idle = UsageWindow(id: "session", title: "Session", usedPercent: 0, windowMinutes: 300)
        return ProviderUsage(windows: [session ?? idle, monthly].compactMap { $0 })
    }

    /// Max and Ultra are levels of the PRO tier; TEAMS is sold as Team.
    static func plan(_ json: JSON) -> String? {
        guard let plan = json["nexusPlans"].array
            .first(where: { ["ACTIVE", "CANCELING"].contains($0["state"].string ?? "") }) else { return nil }
        let level = plan["level"].string.flatMap { ["STANDARD", "LEVEL_UNSPECIFIED"].contains($0) ? nil : $0 }
        guard let name = level ?? plan["tier"].string, name != "TIER_UNSPECIFIED" else { return nil }
        return name == "TEAMS" ? "Team" : name.capitalized
    }
}
