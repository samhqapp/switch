import AIManagerCore
import Foundation

// AccountViewModel.usageDrivesBackgroundWork reads these, so the swiftc Mac GUI gates compile this file too.

/// Settings > Auto switch (specs/product.md, item 7a). Off by default.
enum AutoSwitchPreferences {
  static let enabledKey = "autoSwitchEnabled"
  static let thresholdKey = "autoSwitchThreshold"
  static let runningCLIsKey = "autoSwitchRunningCLIs"
  static let resumeMessageKey = "autoSwitchResumeMessage"
  static var keys: [String] { [enabledKey, thresholdKey, runningCLIsKey, resumeMessageKey] }

  enum RunningCLIs: String, CaseIterable {
    case restart, leave
    var label: String { self == .restart ? "Restart when idle" : "Leave running" }
  }

  static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: enabledKey) }

  /// Percent left; any stored value outside the menu falls back to 1%.
  static func threshold(_ defaults: UserDefaults = .standard) -> Int {
    let value = defaults.object(forKey: thresholdKey) as? Int ?? AutoSwitch.thresholds[0]
    return AutoSwitch.thresholds.contains(value) ? value : AutoSwitch.thresholds[0]
  }

  static func runningCLIs(_ defaults: UserDefaults = .standard) -> RunningCLIs {
    defaults.string(forKey: runningCLIsKey).flatMap(RunningCLIs.init(rawValue:)) ?? .restart
  }

  static func resumeMessage(_ defaults: UserDefaults = .standard) -> String {
    defaults.string(forKey: resumeMessageKey) ?? AutoSwitch.defaultResumeMessage
  }
}

enum UsageRefreshPause {
  static let prefix = "pauseAutomaticUsage.account."
  static func key(_ id: UUID) -> String { prefix + id.uuidString }

  static func isPaused(_ id: UUID, defaults: UserDefaults = .standard) -> Bool {
    defaults.bool(forKey: key(id))
  }
}

enum MenuBarUsagePreferences {
  static let expandedAccountKey = "menuBarExpandedAccount"
  static let defaultKey = "showAccountUsageInMenuBar"
  private static let overridePrefix = "showAccountUsageInMenuBar.account."

  static func explicitValue(for accountID: UUID, defaults: UserDefaults = .standard) -> Bool? {
    let key = overrideKey(for: accountID)
    guard defaults.object(forKey: key) != nil else { return nil }
    return defaults.bool(forKey: key)
  }

  static func showsUsage(for accountID: UUID, defaults: UserDefaults = .standard) -> Bool {
    explicitValue(for: accountID, defaults: defaults)
      ?? (defaults.object(forKey: defaultKey) == nil || defaults.bool(forKey: defaultKey))
  }

  static func setOverride(
    _ showsUsage: Bool,
    for accountID: UUID,
    defaults: UserDefaults = .standard
  ) {
    defaults.set(showsUsage, forKey: overrideKey(for: accountID))
  }

  static func useDefault(for accountID: UUID, defaults: UserDefaults = .standard) {
    defaults.removeObject(forKey: overrideKey(for: accountID))
  }

  static func overrideKey(for accountID: UUID) -> String {
    overridePrefix + accountID.uuidString
  }
}
