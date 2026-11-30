import Foundation
import CryptoKit

extension ProviderCatalog {
    private static let ollamaKey = LiveFile(".ollama/id_ed25519")
    private static let ollamaPublic = LiveFile(".ollama/id_ed25519.pub", optional: true)

    // No login command: Ollama creates the key pair on first run and `ollama signin` only links it to an account,
    // and the sources do not confirm that either step honors a temporary HOME.
    static let agentOllama = ProviderSpec(
        id: "ollama", name: "Ollama", style: .files,
        files: [ollamaKey, ollamaPublic],
        dashboard: "https://ollama.com/settings",
        identify: { credential in
            credential.files[ollamaKey.id].flatMap(OllamaUsage.key).map { CredentialIdentity(key: $0.publicKeyBase64) }
        },
        usage: { credential in
            guard let key = credential.files[ollamaKey.id].flatMap(OllamaUsage.key) else {
                throw ProviderError.missingCredential("Ollama has no usable ~/.ollama/id_ed25519 key. Run ollama signin.")
            }
            let now = Int(Date().timeIntervalSince1970)
            async let account = try? OllamaUsage.send(key, "POST", "/api/me", ts: now)
            async let activity = try? OllamaUsage.send(key, "GET", "/api/usage", ts: now)
            // The day-bucket reply drops `activity` and `limits`, so it is a separate, optional read.
            async let days = try? OllamaUsage.send(key, "GET", "/api/usage", query: OllamaUsage.dailyQuery, ts: now)
            // /api/balance is the documented source (monthly credits, legacy session and weekly limits,
            // purchased credits). /api/usage adds the four-week spend and is the fallback.
            let balance = try await OllamaUsage.send(key, "GET", "/api/balance", ts: now)
            let me = await account.flatMap { $0.status == 200 ? try? $0.json() : nil }
            let spend = await activity.flatMap { $0.status == 200 ? try? $0.json() : nil }
            let history = await days.flatMap { $0.status == 200 ? try? $0.json() : nil }
            if balance.status == 401 || balance.status == 403 {
                throw ProviderError.unauthorized("Not signed in to Ollama Cloud. Run ollama signin.")
            }
            if (200..<300).contains(balance.status), let json = try? balance.json(),
               json["included"].exists || json["purchased"].exists {
                return try OllamaUsage.map(balance: json, usage: spend, account: me, history: history)
            }
            guard let spend else { try HTTP.check(balance); throw ProviderError.parse("Ollama returned no usage limits.") }
            return try OllamaUsage.map(spend, account: me, history: history)
        })
}

enum OllamaUsage {
    struct Key: Equatable {
        var publicKeyBase64: String
        var seed: Data
    }

    /// `Authorization` value: base64 public key blob, then the base64 Ed25519 signature of "METHOD,uri".
    static func authorization(_ key: Key, method: String, requestURI: String) throws -> String {
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: key.seed)
        let signature = try signer.signature(for: Data("\(method),\(requestURI)".utf8))
        return "\(key.publicKeyBase64):\(signature.base64EncodedString())"
    }

    /// Day buckets for the last 30 days, in the sorted key order Ollama's own client signs (`ts` last).
    static let dailyQuery = "group_by=model&range=30d"

    static func requestURI(_ path: String, query: String?, ts: Int) -> String {
        "\(path)?\(query.map { "\($0)&" } ?? "")ts=\(ts)"
    }

    /// The signature covers the exact URI sent, including the `ts` query that stops replay.
    static func send(_ key: Key, _ method: String, _ path: String, query: String? = nil, ts: Int) async throws -> HTTPResponse {
        let uri = requestURI(path, query: query, ts: ts)
        return try await HTTP.send("https://ollama.com\(uri)", method: method,
                                   headers: ["Authorization": try authorization(key, method: method, requestURI: uri)])
    }

    /// Charts require valid UTC buckets throughout. History also accepts a provider's labeled midnight
    /// and token counts in older responses without request or spend data.
    static func daily(_ usage: JSON, now: Date = Date()) -> (charts: [UsageChart], rows: [TokenUsageRow])? {
        guard usage["granularity"].string == "day" else { return nil }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        var tokens: [String: Double] = [:], spend: [String: Double] = [:]
        var days = ProviderTokenDays()
        var seen = Set<[String]>()
        var validCharts = true
        for bucket in usage["buckets"].array {
            guard let label = bucket["from"].string, let from = Fmt.iso(label),
                  let until = bucket["until"].string.flatMap(Fmt.iso), until > from, until.timeIntervalSince(from) <= 86_400 else {
                validCharts = false
                continue
            }
            let utc = from.timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400) == 0
            let key = utc ? day.string(from: from) : String(label.prefix(10))
            guard utc || (label.dropFirst(10).hasPrefix("T00:00:00") && CodexUsageStatisticsCache.validDay(key)) else {
                validCharts = false
                continue
            }
            guard seen.insert([key, bucket["model"].string ?? ""]).inserted else { continue }
            let values = ["usage_usd", "input_tokens", "output_tokens"].map { bucket[$0].double ?? 0 }
            if utc, let requests = bucket["request_count"].double, requests >= 0,
               values.allSatisfy({ $0 >= 0 && $0.isFinite }) {
                spend[key, default: 0] += values[0]
                tokens[key, default: 0] += values[1] + values[2]
            } else {
                validCharts = false
            }
            let partial = until > now || until.timeIntervalSince(from) < 86_400
            let coverage = utc ? "utc" : "provider-day"
            let aggregate = counts(bucket)
            var models = Set<String>()
            let groups = bucket["groups"].array.compactMap { group -> (model: String?, counts: TokenUsageCounts)? in
                let model = group["model"].string
                if let model, !models.insert(model).inserted { return nil }
                return (model, counts(group))
            }
            // Some servers group requests only. Model rows can replace the aggregate when they explain its token counts.
            let fields: [KeyPath<TokenUsageCounts, Int64?>] = [\.reportedInput, \.output, \.cacheRead, \.total]
            let grouped = !groups.isEmpty && groups.allSatisfy { $0.model != nil && $0.counts != TokenUsageCounts() }
                && fields.allSatisfy { field in
                    guard let expected = aggregate[keyPath: field] else { return true }
                    return groups.reduce(Optional(Int64(0))) { ProviderTokenDays.sum($0, $1.counts[keyPath: field]) } == expected
                }
            if grouped {
                for group in groups { days.add(key, model: group.model, counts: group.counts, partial: partial, coverage: coverage) }
            } else {
                days.add(key, model: bucket["model"].string, counts: aggregate, partial: partial, coverage: coverage)
            }
        }
        let charts = [UsageChart.daily(id: "daily-tokens", title: "Daily tokens", unit: "tokens", values: tokens),
                UsageChart.daily(id: "daily-cost", title: "Daily spend", unit: "USD", values: spend)]
            .compactMap { $0 }.filter { $0.total > 0 }
        return (validCharts ? charts : [], days.rows)
    }

    private static func counts(_ bucket: JSON) -> TokenUsageCounts {
        let input = bucket["input_tokens"].tokenCount, output = bucket["output_tokens"].tokenCount
        let cached = bucket["cached_input_tokens"].tokenCount
        return .init(input: ProviderTokenDays.excluding(cached, from: input), output: output, cacheRead: cached,
                     total: bucket["total_tokens"].tokenCount ?? ProviderTokenDays.sum(input, output), reportedInput: input)
    }

    static func map(balance: JSON, usage: JSON?, account: JSON?, history: JSON? = nil, now: Date = Date()) throws -> ProviderUsage {
        let included = balance["included"]
        var windows: [UsageWindow] = []
        for (id, title, minutes) in [("session", "Session", 300), ("weekly", "Weekly", 10_080)] {
            guard let remaining = included[id]["remaining_percent"].double else { continue }
            let reset = included[id]["resets_at"].date
            windows.append(UsageWindow(id: id, title: title, usedPercent: 100 - remaining, resetsAt: reset,
                                       windowMinutes: reset == nil ? nil : minutes))
        }
        var cost: UsageCost?
        let purchased = balance.at("purchased.balance_usd").double.map { max(0, $0) }
        if let allowance = included["allowance_usd"].double, allowance > 0, let left = included["balance_usd"].double {
            let used = min(allowance, max(0, allowance - left))
            let from = included.at("period.from").date, until = included.at("period.until").date
            let minutes = from.flatMap { start in until.flatMap { Fmt.int($0.timeIntervalSince(start) / 60) } }.flatMap { $0 > 0 ? $0 : nil }
            var monthly = UsageWindow.amounts(id: "monthly", title: "Monthly", used: used, limit: allowance,
                                              resetsAt: until, windowMinutes: minutes ?? 43_200)
            monthly?.detail = "\(Fmt.money(used)) / \(Fmt.money(allowance))"
            windows += monthly.map { [$0] } ?? []
            cost = UsageCost(used: used, limit: allowance, balance: purchased, period: "Monthly credits", resetsAt: until)
        } else if let purchased {
            cost = UsageCost(balance: purchased)
        }
        guard !windows.isEmpty || cost != nil else { throw ProviderError.parse("Ollama returned no usage limits.") }
        var sections: [UsageSection] = []
        if let spend = usage?.at("activity.cost").double {
            sections.append(UsageSection(nil, [UsageRow("Cost, last 4 weeks", Fmt.money(spend))]))
        }
        let plan = (account?["Plan"].string ?? account?["plan"].string)?.capitalized
        let daily = history.flatMap { Self.daily($0, now: now) }
        return ProviderUsage(windows: windows, cost: cost, sections: sections, plan: plan,
                             email: account?["Email"].string ?? account?["email"].string,
                             charts: daily?.charts ?? [], tokenRows: daily?.rows ?? [])
    }

    static func map(_ usage: JSON, account: JSON?, history: JSON? = nil, now: Date = Date()) throws -> ProviderUsage {
        let limits = usage["limits"]
        guard limits.exists else { throw ProviderError.parse("Ollama returned no usage limits.") }
        // `usage` is a fraction of the plan allowance. The API sends no reset time, so none is shown.
        let windows = [("session", "Session", 300), ("weekly", "Weekly", 10080), ("monthly", "Monthly", 0)]
            .compactMap { id, title, minutes -> UsageWindow? in
                limits[id]["usage"].double.map {
                    UsageWindow(id: id, title: title, usedPercent: $0 * 100, windowMinutes: minutes > 0 ? minutes : nil)
                }
            }
        let spend = usage.at("activity.cost").double
        guard !windows.isEmpty || spend != nil else { throw ProviderError.parse("Ollama returned no usage limits.") }
        let plan = (account?["Plan"].string ?? account?["plan"].string)?.capitalized
        let daily = history.flatMap { Self.daily($0, now: now) }
        return ProviderUsage(windows: windows, cost: spend.map { UsageCost(used: $0, period: "Last 4 weeks") },
                             plan: plan, email: account?["Email"].string ?? account?["email"].string,
                             charts: daily?.charts ?? [], tokenRows: daily?.rows ?? [])
    }

    // MARK: OpenSSH key container

    private static let magic = Array("openssh-key-v1\0".utf8)
    private static let keyType = Data("ssh-ed25519".utf8)

    /// Reads an unencrypted OpenSSH `ssh-ed25519` private key, the only kind Ollama writes.
    static func key(_ pem: Data) -> Key? {
        let body = String(decoding: pem, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("-----") }.joined()
        guard let blob = Data(base64Encoded: body), blob.starts(with: magic) else { return nil }
        var reader = Reader(blob, offset: magic.count)
        guard reader.string() == Data("none".utf8), reader.string() == Data("none".utf8), reader.string() != nil,
              reader.uint32() == 1, let publicBlob = reader.string(), let privateSection = reader.string() else { return nil }
        var inner = Reader(privateSection, offset: 0)
        guard inner.uint32() != nil, inner.uint32() != nil, inner.string() == keyType, inner.string() != nil,
              let secret = inner.string(), secret.count == 64,
              let derived = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32)),
              derived.publicKey.rawRepresentation == Data(secret.suffix(32)) else { return nil }
        var declared = Reader(publicBlob, offset: 0)
        guard declared.string() == keyType, declared.string() == derived.publicKey.rawRepresentation else { return nil }
        return Key(publicKeyBase64: publicBlob.base64EncodedString(), seed: Data(secret.prefix(32)))
    }

    /// Bounds-checked cursor over SSH wire format: big-endian uint32 lengths, then payloads.
    private struct Reader {
        let bytes: Data
        var offset: Int

        init(_ bytes: Data, offset: Int) {
            self.bytes = Data(bytes)
            self.offset = offset
        }

        mutating func uint32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            defer { offset += 4 }
            return bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | UInt32($1) }
        }

        mutating func string() -> Data? {
            guard let length = uint32(), offset + Int(length) <= bytes.count else { return nil }
            defer { offset += Int(length) }
            return Data(bytes[offset..<offset + Int(length)])
        }
    }
}
