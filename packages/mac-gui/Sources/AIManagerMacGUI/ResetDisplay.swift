import Foundation

// How reset times read. Foundation only, so the scroll check can compile it with the design file.

enum HourFormat: String, CaseIterable, Sendable {
  case auto
  case twelve = "12h"
  case twentyFour = "24h"

  var label: String {
    switch self {
    case .auto: "Auto"
    case .twelve: "12-hour"
    case .twentyFour: "24-hour"
    }
  }
}

/// "Resets in 2h 5m" (countdown, the default) or "Resets 5:30 PM" (exact time).
enum ResetDisplay {
  static let exactKey = "resetTimesExact"
  static let hourFormatKey = "timeFormat"

  static func isExact(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: exactKey) }

  static func hourFormat(defaults: UserDefaults = .standard) -> HourFormat {
    defaults.string(forKey: hourFormatKey).flatMap(HourFormat.init(rawValue:)) ?? .auto
  }

  /// A reset time that has passed. "Not started" while the window is unused, else "Resetting…".
  /// Never "now": the service has not reported the new window yet.
  static func pastText(usedPercent: Double?) -> String {
    (usedPercent ?? 0).rounded() <= 0 ? "Not started" : "Resetting…"
  }

  static func clockText(
    _ reset: Date, hourFormat: HourFormat, timeZone: TimeZone, includeWeekday: Bool = false
  ) -> String {
    let formatter = DateFormatter()
    formatter.locale = hourFormat == .auto ? .current : Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    let pattern: String
    switch hourFormat {
    case .twelve: pattern = "h:mm a"
    case .twentyFour: pattern = "HH:mm"
    case .auto:
      pattern = DateFormatter.dateFormat(fromTemplate: "j:mm", options: 0, locale: .current) ?? "h:mm a"
    }
    formatter.dateFormat = (includeWeekday ? "EEE, " : "") + pattern
    return formatter.string(from: reset)
  }

  /// "Resets 5:30 PM" today, "Resets tomorrow 5:30 PM", "Resets Thu 5:30 PM" inside a week,
  /// otherwise "Resets Oct 14, 5:30 PM". `pastText` once the time has passed.
  static func exactText(
    _ reset: Date, now: Date = Date(), hourFormat: HourFormat = .auto,
    timeZone: TimeZone = .current, usedPercent: Double? = nil
  ) -> String {
    guard reset > now else { return pastText(usedPercent: usedPercent) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    func format(_ pattern: String) -> String {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat = pattern
      return formatter.string(from: reset)
    }
    let clock = clockText(reset, hourFormat: hourFormat, timeZone: timeZone)
    let days = calendar.dateComponents(
      [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: reset)).day ?? 0
    switch days {
    case ..<1: return "Resets \(clock)"
    case 1: return "Resets tomorrow \(clock)"
    case 2..<7: return "Resets \(format("EEE")) \(clock)"
    default: return "Resets \(format("MMM d")), \(clock)"
    }
  }
}

