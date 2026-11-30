import Foundation

extension ProviderCatalog {
    static let aiand = ProviderSpec(
        id: "aiand", name: "ai&",
        fields: [.apiKey("AIAND_API_KEY")],
        dashboard: "https://console.aiand.com",
        usage: { credential in
            let headers = HTTP.bearer(try credential.require("apiKey"))
            var pages: [JSON] = []
            var cursor = ""
            for _ in 0..<10 {
                let json = try await HTTP.json("https://api.aiand.com/logs?range=30days&limit=100\(cursor)", headers: headers)
                pages.append(json)
                guard json["has_more"].bool == true, let after = json["next_after"].string,
                      let afterID = json["next_after_id"].string else { break }
                let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))
                cursor = "&after=\(after.addingPercentEncoding(withAllowedCharacters: allowed) ?? after)"
                    + "&after_id=\(afterID.addingPercentEncoding(withAllowedCharacters: allowed) ?? afterID)"
            }
            return try AiandUsage.map(pages)
        })
}

enum AiandUsage {
    /// `pages` are the `/logs` responses in order. The last page must have `has_more` false for an exact total.
    static func map(_ pages: [JSON], now: Date = Date()) throws -> ProviderUsage {
        var total = Decimal(0)
        var currency: String?
        var days = ProviderTokenDays()
        var seen = Set<String>()
        let complete = pages.last?["has_more"].bool == false
        let first = PluginFmt.day(now.addingTimeInterval(-30 * 86_400)), last = PluginFmt.day(now)
        for page in pages {
            guard page["data"].raw is [Any] else { throw ProviderError.parse("Could not parse ai& usage: invalid logs payload.") }
            for row in page["data"].array {
                if let id = row["id"].string, !seen.insert(id).inserted { continue }
                if let stamp = row["created_at"].string, let date = logDate(stamp) {
                    let input = row["input_tokens"].tokenCount, output = row["output_tokens"].tokenCount
                    let read = row["cached_tokens"].tokenCount, write = row["cache_write_tokens"].tokenCount
                    // Customer-owned connections include both cache reads and writes in the prompt.
                    let cached = row["ownership"].string == "customer" || write != nil ? ProviderTokenDays.sum(read, write) : read
                    let counts = TokenUsageCounts(input: ProviderTokenDays.excluding(cached, from: input),
                                                  output: output, cacheRead: read, cacheWrite: write,
                                                  total: row["total_tokens"].tokenCount ?? ProviderTokenDays.sum(input, output), reportedInput: input)
                    let day = ProviderTokenDays.utcDay.format(date)
                    days.add(day, model: row["model"].string, counts: counts, partial: !complete || day == first || day == last)
                }
                guard let raw = row["cost"].string, let cost = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
                      let code = row["currency"].string?.trimmingCharacters(in: .whitespaces).uppercased() else { continue }
                if currency == nil { currency = code }
                if code == currency { total += cost }
            }
        }
        let cost = currency.map { UsageCost(used: NSDecimalNumber(decimal: total).doubleValue, currency: $0,
                                            period: pages.last?["has_more"].bool == true ? "Last 30 days (partial)" : "Last 30 days") }
        return ProviderUsage(cost: cost, tokenRows: days.rows)
    }

    /// The log timestamp can be PostgreSQL text, e.g. "2026-05-18 12:34:56.123456+00".
    private static func logDate(_ stamp: String) -> Date? {
        var text = stamp.replacingOccurrences(of: " ", with: "T")
        if let sign = text.suffix(3).first, sign == "+" || sign == "-" { text += ":00" }
        return Fmt.iso(text)
    }
}
