import Foundation

public enum TrayPresentation {
    public struct WindowName: Equatable, Sendable {
        public var pool: String?
        public var label: String
    }

    private static let amountWords: Set<String> = [
        "credits", "credit", "quota", "limit", "usage", "budget", "allowance", "tokens", "requests", "window"]

    private static func period(in words: [String], at index: Int) -> (name: String, length: Int)? {
        let word = words[index].lowercased()
        switch word {
        case "session", "5-hour", "5-hours", "5h", "5hour": return ("Session", 1)
        case "weekly", "7-day": return ("Weekly", 1)
        case "monthly": return ("Monthly", 1)
        case "daily": return ("Daily", 1)
        default: break
        }
        guard index + 1 < words.count else { return nil }
        let next = words[index + 1].lowercased()
        if word == "5", next.hasPrefix("hour") { return ("Session", 2) }
        if word.range(of: #"^\d+-(day|hour|minute)s?$"#, options: .regularExpression) != nil, next == "window" {
            return ("\(words[index]) window", 2)
        }
        return nil
    }

    /// The period word is the label; the other words (amount words aside) are the pool. "Core 5-hour" is pool Core,
    /// label Session; "Spark credits" is pool Spark, label Credits. A title with no period word keeps its text.
    public static func windowName(minutes: Int?, title: String) -> WindowName {
        let words = title.split(separator: " ").map(String.init)
        for index in words.indices {
            guard let period = period(in: words, at: index) else { continue }
            var rest = words
            rest.removeSubrange(index..<(index + period.length))
            let pool = rest.filter { !amountWords.contains($0.lowercased()) }.joined(separator: " ")
            return WindowName(pool: pool.isEmpty ? nil : pool, label: period.name)
        }
        if words.count > 1, words.last?.lowercased() == "credits" {
            return WindowName(pool: words.dropLast().joined(separator: " "), label: "Credits")
        }
        if title.isEmpty, let minutes { return WindowName(pool: nil, label: periodLabel(minutes: minutes)) }
        return WindowName(pool: nil, label: title)
    }

    /// An untitled window's name from its real length, the same period the reminder classifies:
    /// 300 minutes is Session, 6 to 8 days Weekly, 27 to 31 days Monthly, else "N-day window".
    public static func periodLabel(minutes: Int) -> String {
        if minutes == 300 { return "Session" }
        switch UsageReminder.kind(of: .init(title: "", used: nil, resetsAt: nil, minutes: minutes)) {
        case .weekly: return "Weekly"
        case .monthly: return "Monthly"
        case nil: return minutes % 1_440 == 0 ? "\(minutes / 1_440)-day window" : "\(minutes / 60)-hour window"
        }
    }

    /// A window title as people read it: the 5-hour window is "Session" ("Core 5-hour" reads "Core Session").
    /// Every other title stays as the service reports it.
    public static func displayTitle(_ title: String) -> String {
        let name = windowName(minutes: nil, title: title)
        guard name.label == "Session" else { return title }
        return [name.pool, name.label].compactMap { $0 }.joined(separator: " ")
    }
}
