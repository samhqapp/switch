import AIManagerCore
import AppKit
import Network
import Sparkle

/// Sparkle 2 updates from the EdDSA-signed appcast on api.samhq.app (`SUFeedURL` in Info.plist).
/// Acceptance and lint builds compile without Sparkle, so only AIManagerApp.swift calls this.
@MainActor
enum Updates {
  static let feed = UpdateFeed()
  static let controller = SPUStandardUpdaterController(
    startingUpdater: true, updaterDelegate: feed, userDriverDelegate: nil)
  private static var observers: [NSObjectProtocol] = []

  /// The check always runs: once now and then daily (Sparkle's default interval). No setting turns it off;
  /// "Skip This Version" hides only that version's prompt, and nothing downloads unless the user allowed it.
  static func start() {
    hideSparkleFocusRing()
    let updater = controller.updater
    updater.automaticallyChecksForUpdates = true
    if updater.canCheckForUpdates { updater.checkForUpdatesInBackground() }
  }

  static func checkForUpdates() { controller.checkForUpdates(nil) }

  /// Same as Sam UI's `SamFocusPolicy.configureSparkleWindows()`; Switch does not link Sam UI.
  private static func hideSparkleFocusRing() {
    for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
        let window = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let window, let controller = window.windowController,
            Bundle(for: type(of: controller)).bundleIdentifier == "org.sparkle-project.Sparkle"
          else { return }
          window.initialFirstResponder = nil
          if !(window.firstResponder is NSTextView) { window.makeFirstResponder(nil) }
          removeRings(window.contentView)
          hideAutoInstallRow(controller)
        }
      })
    }
  }

  /// The update alert never shows the auto-install checkbox; Settings > General has it. Sparkle hides this row
  /// the same way when automatic updates are not allowed, so no gap is left. Nil if Sparkle renames it.
  private static func hideAutoInstallRow(_ controller: NSWindowController) {
    guard NSStringFromClass(type(of: controller)) == "SUUpdateAlert",
      let ivar = class_getInstanceVariable(type(of: controller), "_automaticallyInstallUpdatesButton"),
      let box = object_getIvar(controller, ivar) as? NSButton
    else { return }
    box.superview?.isHidden = true
  }

  private static func removeRings(_ view: NSView?) {
    guard let view else { return }
    view.focusRingType = .none
    view.subviews.forEach { removeRings($0) }
  }
}

/// Each appcast request carries the version and basic check parameters as query params.
final class UpdateFeed: NSObject, SPUUpdaterDelegate {
  private static let stateKey = "updateCheckState"
  private static let networkDrops: Set<URLError.Code> = [
    .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
    .notConnectedToInternet,
  ]
  private let retryWaits: [Duration]
  private var retries = 0
  private var retry: Task<Void, Never>?

  init(retryWaits: [Duration] = [.seconds(30), .seconds(120), .seconds(600)]) {
    self.retryWaits = retryWaits
  }

  /// Sparkle alone waits for the next daily check after a dropped download. A check the user started is not
  /// retried: they already saw its error, and a background retry hides a skipped version.
  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
    retryAfterNetworkDrop(updateCheck == .updatesInBackground ? error : nil) { [weak updater] in
      if let updater, !updater.sessionInProgress { updater.checkForUpdatesInBackground() }
    }
  }

  /// After a network drop: wait, wait for a network, then run `check`. Returns the wait, or nil for no retry.
  @discardableResult
  func retryAfterNetworkDrop(_ error: (any Error)?, check: @escaping @MainActor () -> Void) -> Duration? {
    retry?.cancel()
    guard Self.isNetworkDrop(error), retries < retryWaits.count else {
      retries = 0
      return nil
    }
    let wait = retryWaits[retries]
    retries += 1
    retry = Task { @MainActor in
      do { try await Task.sleep(for: wait) } catch { return }
      for await path in NWPathMonitor() where path.status == .satisfied { break }
      if !Task.isCancelled { check() }
    }
    return wait
  }

  /// Sparkle wraps the system's network error one or two levels deep.
  private static func isNetworkDrop(_ error: (any Error)?) -> Bool {
    var next = error as NSError?
    while let current = next {
      if current.domain == NSURLErrorDomain { return networkDrops.contains(URLError.Code(rawValue: current.code)) }
      next = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return false
  }

  func feedParameters(for updater: SPUUpdater, sendingSystemProfile: Bool) -> [[String: String]] {
    let info = Bundle.main.infoDictionary ?? [:]
    return UpdateCheck.parameters(
      version: info["CFBundleShortVersionString"] as? String ?? "0", build: info["CFBundleVersion"] as? String ?? "0",
      state: Self.state, now: Date(), calendar: .current
    ).map { ["key": $0.0, "value": $0.1] }
  }

  func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
    var state = Self.state
    UpdateCheck.recordSuccess(&state, now: Date(), calendar: .current)
    UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey: Self.stateKey)
  }

  private static var state: UpdateCheckState {
    UserDefaults.standard.data(forKey: stateKey)
      .flatMap { try? JSONDecoder().decode(UpdateCheckState.self, from: $0) } ?? UpdateCheckState()
  }
}
