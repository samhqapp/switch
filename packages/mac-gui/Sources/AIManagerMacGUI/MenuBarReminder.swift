import AIManagerCore
import Foundation
import SwitchAppModel

/// Glue between the popover snapshot and the shared `UsageReminder` rule: which windows a row reports, the
/// reminder it gets, and the × that hides it until that window resets.
enum MenuBarReminder {
  static func windows(_ usage: MenuBarUsageSnapshot) -> [UsageReminder.Window] {
    if let windows = usage.providerWindows, !windows.isEmpty {
      return windows.map { .init(title: $0.title, used: $0.used, resetsAt: $0.resetsAt, minutes: $0.minutes) }
    }
    return [
      .init(title: usage.primaryLabel, used: usage.usedPercentage, resetsAt: usage.resetsAt,
            minutes: usage.primaryMinutes),
      .init(title: usage.secondaryLabel, used: usage.secondaryUsedPercentage, resetsAt: usage.secondaryResetsAt,
            minutes: usage.secondaryMinutes),
    ]
  }

  static func hit(_ account: MenuBarAccountSnapshot, defaults: UserDefaults = .standard,
                  now: Date = Date()) -> UsageReminder.Hit? {
    guard account.isVerified, let usage = account.usage else { return nil }
    let hidden = defaults.stringArray(forKey: UsageReminder.hiddenKey) ?? []
    return UsageReminder.hit(windows(usage), settings: .init(defaults: defaults), now: now) {
      UsageReminder.isHidden($0, provider: account.providerID.rawValue, account: account.id, in: hidden)
    }
  }

  /// Saving the list rebuilds the snapshot, so the line and the menu bar "· 52h" go away together.
  static func hide(_ account: MenuBarAccountSnapshot, defaults: UserDefaults = .standard, now: Date = Date()) {
    guard let hit = account.reminder else { return }
    let entries = UsageReminder.hiding(
      hit, provider: account.providerID.rawValue, account: account.id,
      in: defaults.stringArray(forKey: UsageReminder.hiddenKey) ?? [], now: now)
    defaults.set(entries, forKey: UsageReminder.hiddenKey)
  }
}
