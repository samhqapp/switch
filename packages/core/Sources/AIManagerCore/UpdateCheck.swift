import Foundation

// The query each Sparkle appcast request carries: the platform, the version, the build, and a
// once-a-day (d=1) and once-a-month (m=1) flag.

/// What the app keeps between launches. Day and month change only after the server answered, so a
/// failed check never loses a count.
public struct UpdateCheckState: Codable, Equatable, Sendable {
    public var lastDay: String?    // YYYY-MM-DD, local
    public var lastMonth: String?  // YYYY-MM, local

    public init(lastDay: String? = nil, lastMonth: String? = nil) {
        self.lastDay = lastDay
        self.lastMonth = lastMonth
    }
}

public enum UpdateCheck {
    public static func parameters(
        version: String, build: String, state: UpdateCheckState, now: Date, calendar: Calendar
    ) -> [(String, String)] {
        let (day, month) = keys(now: now, calendar: calendar)
        var items = [("platform", "macos"), ("version", version), ("build", build)]
        if state.lastDay != day { items.append(("d", "1")) }
        if state.lastMonth != month { items.append(("m", "1")) }
        return items
    }

    /// Call after the server answered: the day and month of this check are now counted.
    public static func recordSuccess(_ state: inout UpdateCheckState, now: Date, calendar: Calendar) {
        let (day, month) = keys(now: now, calendar: calendar)
        state.lastDay = day
        state.lastMonth = month
    }

    private static func keys(now: Date, calendar: Calendar) -> (day: String, month: String) {
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        let month = String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
        return ("\(month)-" + String(format: "%02d", c.day ?? 0), month)
    }
}
