import Darwin
import Foundation

/// A background problem notifies at most once for each kind until the Mac restarts.
struct BootOnce {
  static let key = "switch.notifiedThisBoot"
  var defaults: UserDefaults = .standard
  var boot: Int = BootOnce.currentBoot()

  /// True the first time `kind` asks after this boot, false after that.
  func claim(_ kind: String) -> Bool {
    var seen = (defaults.dictionary(forKey: Self.key) as? [String: Int] ?? [:]).filter { $0.value == boot }
    guard seen[kind] == nil else { return false }
    seen[kind] = boot
    defaults.set(seen, forKey: Self.key)
    return true
  }

  /// Seconds of kern.boottime; it changes only when the Mac restarts.
  static func currentBoot() -> Int {
    var time = timeval()
    var size = MemoryLayout<timeval>.size
    return sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 ? time.tv_sec : 0
  }
}

/// A background problem the owner must act on: a short title and a plain one-line fix.
struct ProblemMessage: Equatable, Sendable {
  let kind: String
  let title: String
  let body: String

  static let droidChats = ProblemMessage(kind: "droid.chats", title: "Droid needs you",
    body: "Droid chats could not move to the new account. Open Droid once to fix it.")
}
