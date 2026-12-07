import AppKit

/// The one Quit path. AppKit refuses to quit while a sheet is open ("App termination blocked by modal
/// sheet") and never asks the delegate, so a stuck sign-in sheet would trap the user. Menus keep the
/// native `terminate:` action (Cmd-Q) with this object as target: it closes every sheet, then quits.
@MainActor
final class AppQuit: NSObject {
  static let shared = AppQuit()

  @objc func terminate(_ sender: Any?) {
    for window in NSApp.windows {
      while let sheet = window.attachedSheet { window.endSheet(sheet) }
    }
    if NSApp.modalWindow != nil { NSApp.abortModal() }
    DispatchQueue.main.async { NSApp.terminate(sender) }
  }

  /// The Dock's Quit and logout send a quit Apple event; route it through the same path.
  func installQuitEventHandler() {
    NSAppleEventManager.shared().setEventHandler(
      self, andSelector: #selector(handleQuit(_:reply:)),
      forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
  }

  @objc private func handleQuit(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
    terminate(nil)
  }
}
