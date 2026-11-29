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

        public init(title: String, used: Int?, resetsAt: Date?, minutes: Int?) {
            (self.title, self.used, self.resetsAt, self.minutes) = (title, used, resetsAt, minutes)
        }
    }

    /// The window a reminder is about.
    public struct Hit: Equatable, Sendable {
        public let title: String
        public let used: Int?
        public let resetsAt: Date
    }

    /// Weekly or monthly from the window's period word, else from its length. Session and daily windows are neither.
    public static func kind(of window: Window) -> Kind? {
        switch TrayPresentation.windowName(minutes: window.minutes, title: window.title).label {
        case "Weekly": return .weekly
        case "Monthly": return .monthly
        default: break
        }
        switch window.minutes ?? 0 {
        case 10_080: return .weekly
        case 40_320...44_640: return .monthly
        default: return nil
        }
    }

    /// The window that resets soonest among those inside their reminder days and not hidden.
    public static func hit(_ windows: [Window], settings: Settings, now: Date,
                           isHidden: (Hit) -> Bool = { _ in false }) -> Hit? {
        windows.compactMap { window -> Hit? in
            guard let reset = window.resetsAt, reset > now, let kind = kind(of: window),
                  let days = settings.days(for: kind),
                  reset.timeIntervalSince(now) <= TimeInterval(days) * 86_400 else { return nil }
            let hit = Hit(title: window.title, used: window.used, resetsAt: reset)
            return isHidden(hit) ? nil : hit
        }.min { $0.resetsAt < $1.resetsAt }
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

    // MARK: Hide until the next reset

    /// Providers move a reset by seconds or minutes between reads; one hour apart is still the same reset.
    static let resetTolerance: TimeInterval = 3_600

    private static func entryPrefix(provider: String, account: UUID, title: String) -> String {
        "\(provider)|\(account.uuidString)|\(title)|"
    }

    /// Stored entries are "provider|account|window title|reset seconds since 1970".
    public static func isHidden(_ hit: Hit, provider: String, account: UUID, in entries: [String]) -> Bool {
        let prefix = entryPrefix(provider: provider, account: account, title: hit.title)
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
        let entry = entryPrefix(provider: provider, account: account, title: hit.title)
            + String(Int(hit.resetsAt.timeIntervalSince1970))
        return kept.contains(entry) ? kept : kept + [entry]
    }
}
