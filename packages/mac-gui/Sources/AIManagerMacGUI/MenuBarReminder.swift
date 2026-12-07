import AIManagerCore
import Foundation
import SwitchAppModel

/// Glue between the popover snapshot and the shared `UsageReminder` rule: which windows a row reports, the
/// reminder it gets, and the × that hides it until that window resets.
enum MenuBarReminder {
  /// Groups by service, in first-seen order: ["claude-code|", "codex|", "claude-code|Opus"] gives
  /// claude-code with two groups, then codex.
  static func byService(_ groups: [String]) -> [(service: ProviderID, groups: [String])] {
    var result: [(service: ProviderID, groups: [String])] = []
    for group in groups {
      let service = ProviderID(rawValue: String(group.prefix { $0 != "|" }))
      if let index = result.firstIndex(where: { $0.service == service }) {
        result[index].groups.append(group)
      } else { result.append((service, [group])) }
    }
    return result
  }

  /// "Claude" for "antigravity-cli|Claude"; "All models" for "claude-code|", a window with no pool.
  static func poolTitle(_ group: String) -> String {
    let pool = group.drop { $0 != "|" }.dropFirst()
    return pool.isEmpty ? "All models" : String(pool)
  }

  /// The groups Settings lists: every weekly or monthly group in the popover, then muted groups that are not
  /// there now, so a mute can always be undone.
  @MainActor static func groups(muted: Set<String>) -> [String] {
    var found: [String] = []
    for account in MenuBarBarsDialog.store?.snapshot.orderedAccounts ?? [] {
      guard let usage = account.usage else { continue }
      for window in windows(usage) where UsageReminder.kind(of: window) != nil {
        let key = UsageReminder.group(provider: account.providerID.rawValue, title: window.title)
        if !found.contains(key) { found.append(key) }
      }
    }
    return found + muted.subtracting(found).sorted()
  }

  /// The row's windows minus muted groups.
  static func remindable(_ account: MenuBarAccountSnapshot, _ usage: MenuBarUsageSnapshot,
                         defaults: UserDefaults) -> [UsageReminder.Window] {
    UsageReminder.unmuted(windows(usage), provider: account.providerID.rawValue,
                          muted: UsageReminder.mutedGroups(defaults))
  }

  static func mute(_ account: MenuBarAccountSnapshot, defaults: UserDefaults = .standard) {
    guard let hit = account.reminder else { return }
    UsageReminder.setMuted(UsageReminder.group(provider: account.providerID.rawValue, title: hit.title), true,
                           defaults: defaults)
  }

  /// "Claude in Antigravity CLI", or the service name when the window has no pool.
  static func muteTitle(_ account: MenuBarAccountSnapshot, _ hit: UsageReminder.Hit) -> String {
    let service = account.providerID.guiName
    guard let pool = TrayPresentation.windowName(minutes: nil, title: hit.title).pool else { return service }
    return "\(pool) in \(service)"
  }

  static func windows(_ usage: MenuBarUsageSnapshot) -> [UsageReminder.Window] {
    if let windows = usage.providerWindows, !windows.isEmpty {
      return windows.map {
        .init(title: $0.title, used: $0.used, resetsAt: $0.resetsAt, minutes: $0.minutes, id: $0.id)
      }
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
    return UsageReminder.hit(remindable(account, usage, defaults: defaults), settings: .init(defaults: defaults),
                             now: now) {
      UsageReminder.isHidden($0, provider: account.providerID.rawValue, account: account.id, in: hidden)
    }
  }

  /// The soonest time any account's reminder changes by itself; the app rebuilds the snapshot then.
  static func nextChange(_ accounts: [MenuBarAccountSnapshot], defaults: UserDefaults = .standard,
                         now: Date = Date()) -> Date? {
    let settings = UsageReminder.Settings(defaults: defaults)
    return accounts.filter(\.isVerified).compactMap { account in
      account.usage.flatMap {
        UsageReminder.nextChange(remindable(account, $0, defaults: defaults), settings: settings, now: now)
      }
    }.min()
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
