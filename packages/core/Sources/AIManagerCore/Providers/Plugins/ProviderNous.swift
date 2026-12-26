import Foundation

extension ProviderCatalog {
    /// Hermes Agent owns the Nous Portal login; Switch reads its access token, never refreshes it.
    static let nous = ProviderSpec(
        id: "nous", name: "Nous Portal",
        fields: [CredentialField("token", "Access token (optional)", optional: true, env: ["NOUS_PORTAL_ACCESS_TOKEN"])],
        files: [LiveFile(".hermes/auth.json", homeEnv: "HERMES_HOME", optional: true)],
        login: ["hermes", "auth", "add", "nous"],
        dashboard: "https://portal.nousresearch.com/usage",
        usage: { credential in
            guard let stored = NousUsage.token(credential) else {
                throw ProviderError.missingCredential("Sign in with Hermes Agent (hermes auth add nous) or paste an access token.")
            }
            var portal = "https://portal.nousresearch.com"
            if let custom = stored.portal, let url = URL(string: custom), url.scheme == "https",
               let host = url.host, host == "nousresearch.com" || host.hasSuffix(".nousresearch.com") {
                portal = custom.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            }
            let response = try await HTTP.send("\(portal)/api/oauth/account", headers: HTTP.bearer(stored.token))
            if response.status == 401 {
                throw ProviderError.unauthorized("Nous Portal rejected the access token. Run hermes to refresh your login.")
            }
            try HTTP.check(response)
            return try NousUsage.map(try response.json())
        })
}

enum NousUsage {
    /// Pasted token first, then the Hermes auth file (providers.nous, credential_pool.nous[], or a bare object).
    static func token(_ credential: ProviderCredential) -> (token: String, portal: String?)? {
        if let pasted = credential["token"] { return (pasted, nil) }
        for file in credential.files.values {
            guard let root = try? JSON(data: file) else { continue }
            let pool = root.at("credential_pool.nous").array
            for state in [root.at("providers.nous"), pool.first ?? JSON(nil), root] {
                if let token = state["access_token"].string { return (token, state["portal_base_url"].string) }
            }
        }
        return nil
    }

    static func map(_ root: JSON, now: Date = Date()) throws -> ProviderUsage {
        if root["error"].string != nil || !root["error"].object.isEmpty {
            throw ProviderError.unavailable("Nous Portal account endpoint reported an error.")
        }
        let sub = root["subscription"], access = root["paid_service_access"]
        let monthly = sub["monthly_credits"].double
        let remaining = sub["credits_remaining"].double ?? access["subscription_credits_remaining"].double
        let rollover = sub["rollover_credits"].double
        let purchased = root["purchased_credits_remaining"].double ?? access["purchased_credits_remaining"].double
        let total = access["total_usable_credits"].double
        var windows = gauges(root.at("usage_window.gauges"), now: now)
        let metered = windows.contains { $0.usedPercent != nil }
        guard metered || [monthly, remaining, rollover, purchased, total].contains(where: { $0 != nil }) else {
            throw ProviderError.parse("Nous Portal account response has no usage windows or credit amounts.")
        }
        let renewal = sub["current_period_end"].date
        if !metered, let monthly, monthly > 0, let remaining,
           let window = UsageWindow.amounts(id: "monthly", title: "Monthly credits",
                                            used: monthly - max(0, remaining), limit: monthly, resetsAt: renewal) {
            var window = window
            window.detail = "\(Fmt.money(max(0, remaining))) left of \(Fmt.money(monthly))"
            windows.removeAll { $0.id == window.id }
            windows.append(window)
        }
        var subscriptionRows: [UsageRow] = []
        // Plans metered by gauges report a zero credit grant; "$0.00 left" would read as used up.
        let noGrant = (remaining ?? 0) <= 0 && (monthly.map { $0 <= 0 } ?? metered)
        if !noGrant, let remaining {
            let grant = (monthly ?? 0) > 0 ? " of \(Fmt.money(monthly!))" : ""
            subscriptionRows.append(UsageRow("Subscription credits", "\(Fmt.money(max(0, remaining)))\(grant) left"))
        } else if !noGrant, let monthly {
            subscriptionRows.append(UsageRow("Monthly grant", Fmt.money(monthly)))
        }
        if let rollover, rollover > 0 { subscriptionRows.append(UsageRow("Rollover credits", Fmt.money(rollover))) }
        if let renewal { subscriptionRows.append(UsageRow("Renews", PluginFmt.monthDay(renewal))) }
        var rows: [UsageRow] = []
        if let purchased { rows.append(UsageRow("Top-up credits", Fmt.money(purchased))) }
        // Beside gauges, a zero credit total says nothing about what the plan has left.
        let usable = (total ?? purchased).flatMap { metered && $0 == 0 ? nil : $0 }
        if let total, usable != nil { rows.append(UsageRow("Total usable", Fmt.money(total))) }
        let plan = sub["plan"].string ?? (access["has_active_subscription"].bool == true ? "Subscription" : nil)
        return ProviderUsage(
            windows: windows,
            cost: usable.map { UsageCost(balance: $0, period: "Usable credits") },
            sections: [UsageSection("Subscription", subscriptionRows), UsageSection("Credits", rows)], plan: plan,
            email: root.at("user.email").string, organization: root.at("organisation.name").string)
    }

    /// `usage_window.gauges[]`: `used_bp` is an integer from 0 to 10,000 (hundredths of a percent). The first
    /// readable entry of an id wins. A gauge with only unreadable entries stays in place without a percent.
    private static func gauges(_ list: JSON, now: Date) -> [UsageWindow] {
        [("day", "all", "daily", "Daily", 1_440), ("week", "all", "weekly", "Weekly", 10_080),
         ("month", "all", "monthly", "Monthly", 43_200),
         ("top_tier", "top_tier", "top_tier", "Large models monthly", 43_200)].compactMap { key, scope, id, title, minutes in
            let entries = list.array.filter { $0["id"].string == key && $0["scope"].string == scope }
            guard !entries.isEmpty else { return nil }
            func percent(_ gauge: JSON) -> Double? {
                guard gauge["used_bp"].raw is NSNumber, let points = gauge["used_bp"].double,
                      points.rounded() == points, (0...10_000).contains(points) else { return nil }
                return points / 100
            }
            guard let gauge = entries.first(where: { percent($0) != nil }) else {
                return UsageWindow(id: id, title: title, usedPercent: nil, windowMinutes: minutes, detail: "Unavailable")
            }
            // Milliseconds; a reset more than a year ahead is not a real one.
            let reset = gauge["resets_at_ms"].double.map { Date(timeIntervalSince1970: $0 / 1_000) }
                .flatMap { $0.timeIntervalSince1970 > 0 && $0 <= now.addingTimeInterval(366 * 86_400) ? $0 : nil }
            return UsageWindow(id: id, title: title, usedPercent: percent(gauge), resetsAt: reset, windowMinutes: minutes)
        }
    }
}
