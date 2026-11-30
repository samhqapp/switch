import AppKit
import ObjectiveC

/// The one place check code may order a window in or activate the app. Every check that hosts views calls
/// `HiddenHarness.install()` first. After that no window of this process reaches a screen, takes the mouse, or
/// brings the app forward, even when production code orders one in (a SwiftUI sheet, a popover, an alert,
/// `NSApp.runModal`). Views still lay out and render through `cacheDisplay` as usual.
/// `scripts/check-mac-gui-hidden.sh` fails any check code that orders a window or activates outside this file.
@MainActor enum HiddenHarness {
  /// Far below and left of every display. A parked window keeps its size.
  static let parking = NSPoint(x: -60_000, y: -60_000)
  private(set) static var installed = false
  private static var reported = Set<String>()
  /// Modal panels: AppKit moves them before they order in, so every move parks them. Other windows that are
  /// ordered out may move freely (a wheel check puts its window at the screen origin).
  fileprivate static let modal = NSHashTable<NSWindow>.weakObjects()

  static func install() {
    guard !installed else { return }
    installed = true
    let window: AnyClass = NSWindow.self
    swap(window, #selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.hh_orderWindow(_:relativeTo:)))
    swap(window, #selector(NSWindow.orderFront(_:)), #selector(NSWindow.hh_orderFront(_:)))
    swap(window, #selector(NSWindow.orderBack(_:)), #selector(NSWindow.hh_orderBack(_:)))
    swap(window, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.hh_orderFrontRegardless))
    swap(window, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.hh_makeKeyAndOrderFront(_:)))
    swap(window, #selector(NSWindow.setFrame(_:display:)), #selector(NSWindow.hh_setFrame(_:display:)))
    swap(window, #selector(NSWindow.setFrameOrigin(_:)), #selector(NSWindow.hh_setFrameOrigin(_:)))
    swap(window, #selector(NSWindow.center), #selector(NSWindow.hh_center))
    swap(window, #selector(NSWindow.constrainFrameRect(_:to:)), #selector(NSWindow.hh_constrainFrameRect(_:to:)))
    swap(window, #selector(setter: NSWindow.alphaValue), #selector(NSWindow.hh_setAlphaValue(_:)))
    let app: AnyClass = NSApplication.self
    swap(app, #selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.hh_activate(ignoringOtherApps:)))
    swap(app, #selector(NSApplication.activate as (NSApplication) -> () -> Void), #selector(NSApplication.hh_activateNow))
    // A modal panel orders in through private AppKit calls, so it is hidden before its session starts.
    swap(app, #selector(NSApplication.runModal(for:)), #selector(NSApplication.hh_runModal(for:)))
    swap(app, #selector(NSApplication.beginModalSession(for:)), #selector(NSApplication.hh_beginModalSession(for:)))
  }

  /// Puts a window in the window list (a check that needs `isVisible` or window-local events) without showing it.
  static func orderIn(_ window: NSWindow) { window.orderFrontRegardless() }

  /// Brings the app forward. Only the interactive Preview does this; under `install()` it does nothing.
  static func activate() { NSApp.activate(ignoringOtherApps: true) }

  /// See-through, click-through, and off every display.
  fileprivate static func hide(_ window: NSWindow, frame: NSRect? = nil) -> NSRect {
    window.hh_setAlphaValue(0)
    window.ignoresMouseEvents = true
    let rect = frame ?? window.frame
    guard NSScreen.screens.contains(where: { $0.frame.intersects(rect) }) else { return rect }
    let name = String(describing: type(of: window))
    if reported.insert(name).inserted { print("HIDDEN_HARNESS parked \(name)") }
    return NSRect(origin: parking, size: rect.size)
  }

  fileprivate static func park(_ window: NSWindow) {
    let rect = hide(window)
    if rect != window.frame { window.hh_setFrame(rect, display: false) }
  }

  private static func swap(_ type: AnyClass, _ original: Selector, _ replacement: Selector) {
    guard let a = class_getInstanceMethod(type, original), let b = class_getInstanceMethod(type, replacement) else {
      fatalError("HiddenHarness cannot hook \(original)")
    }
    method_exchangeImplementations(a, b)
  }
}

// After `install()` each hh_ name calls the original AppKit method.
extension NSWindow {
  @objc fileprivate func hh_orderWindow(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
    if place != .out { HiddenHarness.park(self) }
    hh_orderWindow(place, relativeTo: other)
  }
  @objc fileprivate func hh_orderFront(_ sender: Any?) { HiddenHarness.park(self); hh_orderFront(sender) }
  @objc fileprivate func hh_orderBack(_ sender: Any?) { HiddenHarness.park(self); hh_orderBack(sender) }
  @objc fileprivate func hh_orderFrontRegardless() { HiddenHarness.park(self); hh_orderFrontRegardless() }
  @objc fileprivate func hh_makeKeyAndOrderFront(_ sender: Any?) { HiddenHarness.park(self); hh_makeKeyAndOrderFront(sender) }
  @objc fileprivate func hh_setFrame(_ rect: NSRect, display: Bool) {
    hh_setFrame(isVisible || HiddenHarness.modal.contains(self) ? HiddenHarness.hide(self, frame: rect) : rect, display: display)
  }
  @objc fileprivate func hh_setFrameOrigin(_ point: NSPoint) {
    guard isVisible || HiddenHarness.modal.contains(self) else { return hh_setFrameOrigin(point) }
    hh_setFrameOrigin(HiddenHarness.hide(self, frame: NSRect(origin: point, size: frame.size)).origin)
  }
  @objc fileprivate func hh_center() { HiddenHarness.park(self) }
  // AppKit pulls a titled window back onto a display when it orders in; a parked window stays parked.
  @objc fileprivate func hh_constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
  @objc fileprivate func hh_setAlphaValue(_ value: CGFloat) { hh_setAlphaValue(0) }
}

extension NSApplication {
  @objc fileprivate func hh_activate(ignoringOtherApps flag: Bool) {}
  @objc fileprivate func hh_activateNow() {}
  @objc fileprivate func hh_runModal(for window: NSWindow) -> NSApplication.ModalResponse {
    HiddenHarness.modal.add(window)
    HiddenHarness.park(window)
    return hh_runModal(for: window)
  }
  @objc fileprivate func hh_beginModalSession(for window: NSWindow) -> NSApplication.ModalSession {
    HiddenHarness.modal.add(window)
    HiddenHarness.park(window)
    return hh_beginModalSession(for: window)
  }
}
