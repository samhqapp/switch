import Foundation
import AIManagerCore

/// The three settings behind every shown email (settings.md 5): `privacyMode` (P), `hideEmailAddresses` (H), and
/// `showEmailDomains` (D).
public struct PrivacySettings: Equatable, Sendable {
    public var privacyMode = false
    public var hideEmails = false
    public var showDomains = false

    /// P off, H off, D on: the real text, for search and sign-in (`realAccountLabel`).
    public static let real = PrivacySettings(showDomains: true)

    public init(privacyMode: Bool = false, hideEmails: Bool = false, showDomains: Bool = false) {
        self.privacyMode = privacyMode
        self.hideEmails = hideEmails
        self.showDomains = showDomains
    }

    init(_ store: any SettingsStore) {
        func on(_ key: String) -> Bool { store.effective(key) == .bool(true) }
        self.init(privacyMode: on("privacyMode"), hideEmails: on("hideEmailAddresses"), showDomains: on("showEmailDomains"))
    }
}

/// Email abbreviation, masking, made-up names, and the account label (settings.md 5.2-5.5). The one copy: the Mac
/// `EmailPrivacy` and `displayLabel`, Qt, the tray, and the CLI all call it.
public enum PrivacyText {
    private static let firstNames = [
        "Jon", "Jane", "Alex", "Sam", "Max", "Mia", "Ben", "Ava", "Leo", "Eva", "Tom", "Zoe",
        "Dan", "Amy", "Ian", "Ivy", "Eli", "Nora", "Luke", "Lucy", "Owen", "Ella", "Finn", "Lily",
    ]
    private static let lastNames = [
        "Doe", "Roe", "Smith", "Park", "Lee", "Hall", "Hill", "Wood", "King", "Gray", "West", "Fox",
        "Reed", "Bell", "Cook", "Cole", "Lane", "Lake", "Stone", "Green", "Young", "Brown", "White", "Hart",
    ]

    /// FNV-1a 64 over the seed's UTF-8 bytes picks a first and a last name.
    public static func fakeName(seed: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "\(firstNames[Int((hash & 0xFFFF_FFFF) % 24)]) \(lastNames[Int((hash >> 32) % 24)])"
    }

    public static func fakeEmail(seed: String) -> String {
        fakeName(seed: seed).lowercased().replacingOccurrences(of: " ", with: ".") + "@example.com"
    }

    /// `a••••@example.com`: four bullets always, so the length is not revealed.
    public static func mask(_ email: String) -> String {
        guard let at = email.lastIndex(of: "@"), at != email.startIndex else { return email }
        return "\(email[email.startIndex])••••\(email[at...])"
    }

    /// Drops the public ending: `ada@mail.co.uk` is `ada@mail`.
    public static func abbreviated(_ email: String) -> String {
        guard let at = email.lastIndex(of: "@") else { return email }
        var host = email[email.index(after: at)...].split(separator: ".")
        guard host.count > 1 else { return email }
        let ending = host.removeLast().lowercased()
        let categories: Set<String> = ["co", "com", "net", "org", "gov", "ac", "edu", "sch", "mil", "ltd", "plc", "id",
                                       "ne", "or", "go"]
        if ending.count == 2, host.count > 1, let category = host.last, categories.contains(category.lowercased()) {
            host.removeLast()
        }
        return String(email[...at]) + host.joined(separator: ".")
    }

    private static let pattern = try? NSRegularExpression(
        // Any non-space local part, so `josé@`, `ada😀@`, and a quoted `"jane.doe"@` are hidden too.
        pattern: #"[^\s@]+@[\p{L}\p{M}\p{N}\-]+(?:\.[\p{L}\p{M}\p{N}\-]+)+"#)

    /// Every email inside `text`, rewritten by the settings. Privacy mode wins over the other two.
    public static func display(_ text: String, _ settings: PrivacySettings) -> String {
        guard settings.privacyMode || settings.hideEmails || !settings.showDomains, text.contains("@"),
              let pattern else { return text }
        var result = text
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let email = String(result[range])
            result.replaceSubrange(range, with: settings.privacyMode ? fakeEmail(seed: email.lowercased())
                : settings.hideEmails ? mask(settings.showDomains ? email : abbreviated(email)) : abbreviated(email))
        }
        return result
    }

    /// A Droid question's text. Its name is shown as a Droid row shows its name: only a full email inside it is
    /// hidden, and Privacy mode swaps it for a made-up name.
    public static func describe(_ error: DroidAccountError, _ settings: PrivacySettings) -> String {
        var plain = settings
        plain.privacyMode = false
        func name(_ text: String) -> String { settings.privacyMode ? fakeName(seed: text) : display(text, plain) }
        switch error {
        case .confirmSignIn(let text): return DroidAccountError.confirmSignIn(name(text)).localizedDescription
        case .duplicateIdentity(let text, let hint):
            // The hint is Droid's own masked email: hidden like any email when hiding is on, else left as Droid wrote it.
            let hint = settings.privacyMode || settings.hideEmails ? display(hint, settings) : hint
            return DroidAccountError.duplicateIdentity(name: name(text), hint: hint).localizedDescription
        default: return error.localizedDescription
        }
    }

    /// The Rename field's start text: the owner's name, or a plain automatic name such as "Droid 1". Never an email
    /// or a made-up Privacy name, so an unchanged Return can never save one as the owner's name.
    public static func renameDraft(_ identity: AccountIdentity, _ settings: PrivacySettings) -> String {
        guard !settings.privacyMode else { return "" }
        if let label = identity.label { return label }
        // A Droid row shows "name · email"; the name part is what the owner typed.
        let shown = identity.providerID == .droid ? identity.accountID ?? ""
            : identity.email == nil ? label(identity, settings) : ""
        // A full email never starts the field; a Droid name such as "Team@HQ" does.
        return pattern?.firstMatch(in: shown, range: NSRange(shown.startIndex..., in: shown)) == nil ? shown : ""
    }

    /// The account label (settings.md 5.5).
    public static func label(_ identity: AccountIdentity, _ settings: PrivacySettings) -> String {
        let privacy = settings.privacyMode
        // The owner's own name is never masked; Privacy mode still swaps it for a made-up name.
        if let label = identity.label { return privacy ? fakeName(seed: label) : label }
        if identity.providerID == .droid, let accountID = identity.accountID {
            // One seed for both parts, so the made-up name and email name the same person.
            if privacy { return fakeName(seed: accountID) + (identity.email == nil ? "" : " · \(fakeEmail(seed: accountID))") }
            var plain = settings
            plain.privacyMode = false
            // The owner typed this name, so only a full email inside it is hidden, never a name like "Team@HQ".
            // A name that ends in "@" ("ada@") is a cut email, so hiding masks it like one.
            let name = plain.hideEmails && accountID.hasSuffix("@") ? mask(accountID) : display(accountID, plain)
            return identity.email.map { "\(name) · \(display($0, plain))" } ?? name
        }
        if let email = identity.email, !email.isEmpty { return display(email, settings) }
        if let accountID = identity.accountID, !accountID.isEmpty { return privacy ? fakeName(seed: accountID) : accountID }
        if let userID = identity.userID, !userID.isEmpty, identity.providerID != .codex {
            return privacy ? fakeName(seed: userID)
                : "\(AccountPresentation.providerName(identity.providerID)) ···\(userID.suffix(4))"
        }
        return "Unresolved account"
    }
}
