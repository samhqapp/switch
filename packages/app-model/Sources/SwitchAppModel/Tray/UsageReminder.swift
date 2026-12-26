import Foundation

/// The unused-limit reminder (owner picks F3 and G1): a weekly (or monthly) usage window that resets within the
/// chosen number of days gets a line in the popover and a dim "· 52h" in the menu bar. There is no usage rule:
/// any window inside its days counts. A hidden reminder stays hidden until that window resets.
public enum UsageReminder {
    public static let scopeKey = "limitReminderWindows"
    public static let weeklyDaysKey = "limitReminderWeeklyDays"
    public static let monthlyDaysKey = "limitReminderMonthlyDays"
    public static let hiddenKey = "limitReminderHidden"
    public static let defaultWeeklyDays = 2
    public static let defaultMonthlyDays = 7
    public static let weeklyDayRange = 1...6
    public static let monthlyDayRange = 1...27

    public enum Scope: String, CaseIterable, Sendable {
        case weekly, weeklyAndMonthly
        public var label: String { self == .weekly ? "Weekly only" : "Weekly and monthly" }
    }

    public enum Kind: Sendable { case weekly, monthly }

    public struct Settings: Equatable, Sendable {
        public var scope: Scope
        public var weeklyDays: Int
        public var monthlyDays: Int

        public init(scope: Scope = .weeklyAndMonthly, weeklyDays: Int = defaultWeeklyDays,
                    monthlyDays: Int = defaultMonthlyDays) {
            (self.scope, self.weeklyDays, self.monthlyDays) = (scope, weeklyDays, monthlyDays)
        }

        public init(defaults: UserDefaults) {
            func days(_ key: String, _ fallback: Int) -> Int {
                defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
            }
            self.init(scope: defaults.string(forKey: scopeKey).flatMap(Scope.init(rawValue:)) ?? .weeklyAndMonthly,
                      weeklyDays: days(weeklyDaysKey, defaultWeeklyDays),
                      monthlyDays: days(monthlyDaysKey, defaultMonthlyDays))
        }

        func days(for kind: Kind) -> Int? {
            switch kind {
            case .weekly: weeklyDays
            case .monthly: scope == .weeklyAndMonthly ? monthlyDays : nil
            }
        }
    }

    /// One usage window as the popover row reports it.
    public struct Window: Equatable, Sendable {
        public let title: String
        public let used: Int?
        public let resetsAt: Date?
        public let minutes: Int?
        /// The provider's window id; the title stands in when there is none.
        public let id: String

        public init(title: String, used: Int?, resetsAt: Date?, minutes: Int?, id: String? = nil) {
            (self.title, self.used, self.resetsAt, self.minutes) = (title, used, resetsAt, minutes)
            self.id = id ?? title
        }
    }

    /// The window a reminder is about.
    public struct Hit: Equatable, Sendable {
        public let id: String
        public let title: String
        public let used: Int?
        public let resetsAt: Date
        public let kind: Kind

        public init(id: String, title: String, used: Int?, resetsAt: Date, kind: Kind) {
            (self.id, self.title, self.used, self.resetsAt, self.kind) = (id, title, used, resetsAt, kind)
        }
    }

    /// Weekly or monthly by the window's real length. Only a window with no length falls back to its title,
    /// and a title with no period word counts as a billing month only when it names credits or extra usage
    /// (Cursor "Extra usage", MiMo "Credits"). Session, daily and other lengths are neither.
    public static func kind(of window: Window) -> Kind? {
        if let minutes = window.minutes, minutes > 0 {
            switch minutes {
            case 8_640...11_520: return .weekly // 6 to 8 days
            case 38_880...44_640: return .monthly // 27 to 31 days
            default: return nil
            }
        }
        switch TrayPresentation.windowName(minutes: nil, title: window.title).label {
        case "Weekly": return .weekly
        case "Monthly": return .monthly
        case "Session", "Daily": return nil
        default:
            let title = window.title.lowercased()
            let billing = ["credit", "extra usage", "on-demand", "budget"].contains { title.contains($0) }
            return billing && window.resetsAt != nil ? .monthly : nil
        }
    }

    /// One window shown twice: the same period, the same reset, and the same used share (Ollama's monthly
    /// allowance is both a window and a cost row). Two MiniMax or Cursor quotas with one reset stay apart.
    static func sameWindow(_ a: Hit, _ b: Hit) -> Bool {
        a.kind == b.kind && a.used == b.used && abs(a.resetsAt.timeIntervalSince(b.resetsAt)) < resetTolerance
    }

    /// The one rule the menu bar and the popover both use: the window that resets soonest among those inside
    /// their reminder days. Hiding a window also hides its duplicates.
    public static func hit(_ windows: [Window], settings: Settings, now: Date,
                           isHidden: (Hit) -> Bool = { _ in false }) -> Hit? {
        let candidates = windows.compactMap { window -> Hit? in
            guard let reset = window.resetsAt, reset > now, let kind = kind(of: window),
                  let days = settings.days(for: kind),
                  reset.timeIntervalSince(now) <= TimeInterval(days) * 86_400 else { return nil }
            return Hit(id: window.id, title: window.title, used: window.used, resetsAt: reset, kind: kind)
        }
        let hidden = candidates.filter(isHidden)
        return candidates.filter { hit in !hidden.contains { sameWindow($0, hit) } }
            .min { $0.resetsAt < $1.resetsAt }
    }

    /// When the reminder can next change by itself: the hours text dropping a step, a reset passing, or a
    /// window entering its days. The caller rebuilds then, so "52h" never goes stale and a reminder starts on time.
    public static func nextChange(_ windows: [Window], settings: Settings, now: Date) -> Date? {
        windows.compactMap { window -> Date? in
            guard let reset = window.resetsAt, reset > now, let kind = kind(of: window),
                  let days = settings.days(for: kind) else { return nil }
            let start = reset.addingTimeInterval(-TimeInterval(days) * 86_400)
            if start > now { return start }
            let hours = Int(reset.timeIntervalSince(now) / 3_600)
            return hours < 1 ? reset : reset.addingTimeInterval(-TimeInterval(hours) * 3_600)
        }.min().map { $0.addingTimeInterval(1) }
    }

    /// Whole hours left, rounded down: "52h". Under an hour reads "<1h".
    public static func hoursText(until reset: Date, now: Date) -> String {
        let hours = Int(reset.timeIntervalSince(now) / 3_600)
        return hours < 1 ? "<1h" : "\(hours)h"
    }

    /// The popover line: "41% unused, 52h left", or "52h left" when the window reports no share.
    public static func lineText(_ hit: Hit, now: Date) -> String {
        let hours = hoursText(until: hit.resetsAt, now: now) + " left"
        guard let used = hit.used else { return hours }
        return "\(max(0, 100 - used))% unused, \(hours)"
    }

    // MARK: Never remind for a group

    /// Muted limit groups, one per line. A group is the provider plus the window's pool, such as
    /// "antigravity-cli|Claude"; a window with no pool is "claude-code|". Muting stops only the reminder.
    public static let mutedKey = "limitReminderMutedGroups"

    public static func group(provider: String, title: String) -> String {
        let pool = TrayPresentation.windowName(minutes: nil, title: title).pool ?? ""
        if provider == "antigravity-cli", pool == "Claude & GPT" { return "\(provider)|Claude" }
        return "\(provider)|\(pool)"
    }

    public static func mutedGroups(_ defaults: UserDefaults) -> Set<String> {
        Set((defaults.string(forKey: mutedKey) ?? "").split(separator: "\n").map(String.init))
    }

    public static func setMuted(_ group: String, _ muted: Bool, defaults: UserDefaults) {
        var groups = mutedGroups(defaults)
        if muted { groups.insert(group) } else { groups.remove(group) }
        defaults.set(groups.sorted().joined(separator: "\n"), forKey: mutedKey)
    }

    /// The windows that may still get a reminder.
    public static func unmuted(_ windows: [Window], provider: String, muted: Set<String>) -> [Window] {
        windows.filter { !muted.contains(group(provider: provider, title: $0.title)) }
    }

    // MARK: Hide until the next reset

    /// Providers move a reset by seconds or minutes between reads; one hour apart is still the same reset.
    static let resetTolerance: TimeInterval = 3_600

    private static func entryPrefix(provider: String, account: UUID, id: String) -> String {
        "\(provider)|\(account.uuidString)|\(id)|"
    }

    /// Stored entries are "provider|account|window id|reset seconds since 1970".
    public static func isHidden(_ hit: Hit, provider: String, account: UUID, in entries: [String]) -> Bool {
        let prefix = entryPrefix(provider: provider, account: account, id: hit.id)
        return entries.contains { entry in
            guard entry.hasPrefix(prefix), let seconds = Double(entry.dropFirst(prefix.count)) else { return false }
            return abs(seconds - hit.resetsAt.timeIntervalSince1970) < resetTolerance
        }
    }

    /// The entries after hiding `hit`. Entries whose reset has passed are dropped, so the list stays short.
    public static func hiding(_ hit: Hit, provider: String, account: UUID, in entries: [String], now: Date) -> [String] {
        let kept = entries.filter { entry in
            guard let seconds = entry.split(separator: "|").last.flatMap({ Double($0) }) else { return false }
            return seconds + resetTolerance > now.timeIntervalSince1970
        }
        let entry = entryPrefix(provider: provider, account: account, id: hit.id)
            + String(Int(hit.resetsAt.timeIntervalSince1970))
        return kept.contains(entry) ? kept : kept + [entry]
    }
}
