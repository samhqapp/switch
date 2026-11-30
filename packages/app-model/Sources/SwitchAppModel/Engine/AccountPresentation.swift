import Foundation
import AIManagerCore

public struct ProviderUsageState: Equatable, Sendable {
    public var usage: ProviderUsage?
    public var needsSignIn = false

    public init() {}
}

public enum AccountPresentation {
    /// The catalog name ("OpenRouter") except for the four built-in tools.
    public static func providerName(_ provider: ProviderID) -> String {
        [ProviderID.codex, .grokBuild, .droid, .claudeCode].contains(provider)
            ? provider.displayName : (ProviderCatalog.spec(provider)?.name ?? provider.displayName)
    }

    /// Codex: the default bucket, then the others by name, each window once, duplicate titles prefixed with the
    /// bucket name. Other providers: the provider's windows. Nothing while the account needs a new sign-in.
    public static func windows(_ account: AccountRecord, codex: CodexAccountUsageSnapshot?,
                               provider: ProviderUsageState?, hidden: Set<String> = []) -> [UsageWindow] {
        if account.verification.state == .needsSignIn { return [] }
        guard account.identity.providerID == .codex else {
            guard let provider, !provider.needsSignIn, let usage = provider.usage else { return [] }
            return usage.windows.filter { !hidden.contains($0.id) }
        }
        guard let limits = codex?.rateLimits else { return [] }
        var seen = Set<String>()
        var result: [(window: UsageWindow, bucket: String)] = []
        func append(_ bucket: CodexRateLimitBucketSnapshot, key: String) {
            guard seen.insert(bucket.id ?? key).inserted else { return }
            let name = CodexBucketNaming.title(id: bucket.id, name: bucket.name, model: bucket.model, fallback: key)
            for row in bucket.windowRows(idPrefix: "\(key)/") where !hidden.contains(row.usage.id) {
                result.append((row.usage, name))
            }
        }
        if let bucket = limits.defaultBucket { append(bucket, key: bucket.id ?? "default") }
        for (key, bucket) in limits.buckets.sorted(by: {
            $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }) { append(bucket, key: key) }
        let titles = result.map(\.window.title)
        return result.map { item in
            var window = item.window
            if titles.filter({ $0 == window.title }).count > 1 { window.title = "\(item.bucket) · \(window.title)" }
            return window
        }
    }
}
