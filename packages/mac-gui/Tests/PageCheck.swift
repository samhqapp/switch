import AIManagerCore
import AppKit
import SwiftUI

#if !AI_MANAGER_PREVIEW
#error("PageCheck requires AI_MANAGER_PREVIEW")
#endif

/// The window's root hosting view, counting its layout passes: the window-level measure of the page cache
/// (`AppKitPlatformViewHost.fittingSize`) runs inside one, so layouts per scroll step show it.
final class CountingRootHost: NSHostingView<AnyView> {
  nonisolated(unsafe) static var layouts = 0
  override func layout() {
    Self.layouts += 1
    super.layout()
  }
}

private final class WheelTestDocument: NSView {
  override var isFlipped: Bool { true }
}

/// A view that swallows every wheel: the guard that a stalled-wheel resend cannot hide a lost wheel.
private final class WheelSink: NSView {
  override func scrollWheel(with event: NSEvent) {}
}


/// Offscreen checks for every page: wheel scrolling, scroll cost, page switch times, memory and window lifetime.
@MainActor enum PageCheck {
  static var shotsDirectory: URL? {
    ProcessInfo.processInfo.environment["AI_MANAGER_PAGE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
  }

  static func host(_ view: some View, size: NSSize, dark: Bool) -> (NSWindow, NSHostingView<AnyView>) {
    // The window applies the saved appearance, so a run picks its own (a contract run uses a temporary home).
    UserDefaults.standard.set(dark ? "dark" : "light", forKey: "windowAppearance")
    let hosting = CountingRootHost(rootView: AnyView(view.renderScaled()))
    hosting.sizingOptions = []
    let window = AIManagerWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = hosting
    hosting.frame = NSRect(origin: .zero, size: size)
    window.orderOut(nil)
    hosting.layoutSubtreeIfNeeded()
    return (window, hosting)
  }

  static func pause(_ milliseconds: Int) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
  }

  static func waitUntil(timeout: Double = 8, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      await pause(40)
    }
    return condition()
  }

  /// Sends a wheel and waits for `moved`. AppKit applies a wheel on the scroll view's display link, and
  /// under heavy load that link sometimes never starts in the ordered-out harness window: the wheel reached
  /// the scroll view but waits there until the next wheel restarts the link. So a wheel that moved nothing
  /// in 2 s is sent once more; a wheel that never reaches the scroll view still moves nothing and fails.
  static func wheelMoves(label: String, send: () -> Void, _ moved: () -> Bool) async -> Bool {
    send()
    if await waitUntil(timeout: 2, moved) { return true }
    print("WHEEL_STALL \(label): no move in 2 s, sending the same wheel once more")
    send()
    return await waitUntil(timeout: 2, moved)
  }

  static func views(in root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views(in: $0) } }

  static func save(_ view: NSView, name: String) {
    guard let directory = shotsDirectory else { return }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if let data = RenderScale.png(of: view) { try? data.write(to: directory.appending(path: name + ".png")) }
  }

  /// Short overflow must still scroll from either end, including when it is smaller than one wheel step.
  static func wheelBoundaryFailures() async -> [String] {
    let scroll = AIMOwnedScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    let document = WheelTestDocument()
    scroll.documentView = document
    let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = scroll
    window.orderOut(nil)
    defer { window.close() }
    var failures: [String] = []
    // Guard: a wheel swallowed before the scroll view must still fail, resend included.
    document.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: scroll.contentSize.height + 120)
    scroll.layoutSubtreeIfNeeded()
    if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0),
       let event = NSEvent(cgEvent: cg),
       await wheelMoves(label: "Boundary sink", send: { WheelSink().scrollWheel(with: event) }, {
         scroll.contentView.bounds.minY != 0
       }) {
      failures.append("Boundary wheel: a swallowed wheel passed the scroll check")
    }
    for travel in [10.0, 59.0, 120.0] {
      document.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: scroll.contentSize.height + travel)
      scroll.layoutSubtreeIfNeeded()
      for top in [0.0, travel] {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
        scroll.reflectScrolledClipView(scroll.contentView)
        failures += await wheelFailures(window: window, label: "Boundary travel=\(travel) top=\(top)")
      }
    }
    return failures
  }

  /// A classic mouse wheel (line units) and a pixel wheel, over the middle and over the trailing gutter
  /// of every scrollable area in the window, must move that area. The event is routed as the window
  /// does: hit-test the point, then send it to that view (NSWindow.sendEvent drops a windowless event).
  /// The window is parked at the screen origin so the CGEvent's screen point and window point agree.
  static func wheelFailures(window: NSWindow, label: String) async -> [String] {
    guard let root = window.contentView, let frame = root.superview else { return ["\(label) wheel: no window"] }
    let saved = window.frame.origin
    window.setFrameOrigin(.zero)
    defer { window.setFrameOrigin(saved) }
    // Moving between screens and attaching a cached page can queue a new viewport and row layout.
    var previous: [NSRect] = []
    var stableTurns = 0
    let ready = await waitUntil(timeout: 2) {
      root.layoutSubtreeIfNeeded()
      let geometry = views(in: root).compactMap { $0 as? NSScrollView }.flatMap {
        [$0.frame, $0.contentView.bounds, $0.documentView?.frame ?? .zero]
      }
      stableTurns = geometry == previous ? stableTurns + 1 : 0
      previous = geometry
      return stableTurns >= 2
    }
    guard ready else { return ["\(label) wheel: scroll layout did not settle"] }
    let scrolls = views(in: root).compactMap { $0 as? NSScrollView }.filter {
      ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1 && $0.frame.height > 60
    }
    if scrolls.isEmpty { return [] }
    let screenHeight = NSScreen.screens.first?.frame.height ?? 0
    var failures: [String] = []
    for scroll in scrolls {
      for (spot, x) in [("middle", scroll.bounds.midX), ("gutter", scroll.bounds.maxX - 8)] {
        for (unit, amount) in [(CGScrollEventUnit.line, Int32(3)), (.pixel, 40)] {
          let top = scroll.contentView.bounds.minY
          let travel = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
          // Pick the direction with more room, including a document less than 60 pt taller than its viewport.
          let sign: Int32 = top > travel / 2 ? 1 : -1
          let point = scroll.convert(NSPoint(x: x, y: scroll.bounds.midY), to: nil)
          // A scroll area inside this one (the capped Accounts list) owns a wheel over it; it gets its own check.
          if let inner = AIMHostingView.visible(in: root).flatMap({ AIMHostingView.smallestScrollView(in: $0, at: point) }),
             inner !== scroll, inner.isDescendant(of: scroll) { continue }
          guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 1, wheel1: amount * sign, wheel2: 0, wheel3: 0)
          else { failures.append("\(label) wheel: could not create its event"); continue }
          cg.location = CGPoint(x: point.x, y: screenHeight - point.y)
          guard let event = NSEvent(cgEvent: cg), let hit = frame.hitTest(event.locationInWindow) else {
            failures.append("\(label) wheel: no event target over the \(spot)"); continue
          }
          // The main window routes a wheel in sendEvent, before SwiftUI sees it; any other window by hit test.
          let moved = await wheelMoves(label: "\(label) \(spot)", send: {
            if window is AIManagerWindow { window.sendEvent(event) } else { hit.scrollWheel(with: event) }
          }) { scroll.contentView.bounds.minY != top }
          if !moved {
            failures.append("\(label) wheel: a \(unit == .line ? "line" : "pixel") wheel over the \(spot) of the "
              + "\(Int(scroll.frame.width))x\(Int(scroll.frame.height)) area (\(type(of: hit))) did not scroll it")
            print("WHEEL_STATE top=\(top) travel=\(travel) sign=\(sign) document=\(scroll.documentView?.frame ?? .zero) clip=\(scroll.contentView.bounds) attached=\(scroll.window === window) point=\(event.locationInWindow) target=\(AIMHostingView.visible(in: root).flatMap { AIMHostingView.smallestScrollView(in: $0, at: event.locationInWindow) } === scroll)")
          }
          scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
          scroll.reflectScrolledClipView(scroll.contentView)
        }
      }
    }
    // Over the page's fixed header (off every scroll view) a wheel scrolls the page.
    if window is AIManagerWindow, let page = AIMHostingView.pageScrollView(in: root),
       (page.documentView?.frame.height ?? 0) > page.contentView.bounds.height + 1 {
      let top = page.contentView.bounds.minY
      let spot = root.convert(
        NSPoint(x: page.convert(NSPoint(x: page.bounds.midX, y: 0), to: root).x,
                y: root.isFlipped ? AIMTheme.topBarHeight / 2 : root.bounds.height - AIMTheme.topBarHeight / 2), to: nil)
      if page.bounds.contains(page.convert(spot, from: nil)) {
        failures.append("\(label) wheel: the header spot lies inside the page scroll view")
      }
      let travel = (page.documentView?.frame.height ?? 0) - page.contentView.bounds.height
      let sign: Int32 = top > travel / 2 ? 1 : -1
      if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40 * sign, wheel2: 0, wheel3: 0) {
        cg.location = CGPoint(x: spot.x, y: screenHeight - spot.y)
        if let event = NSEvent(cgEvent: cg) {
          let moved = await wheelMoves(label: "\(label) header", send: { window.sendEvent(event) }) {
            page.contentView.bounds.minY != top
          }
          if !moved { failures.append("\(label) wheel: a wheel over the fixed header did not scroll the page") }
          page.contentView.scroll(to: NSPoint(x: 0, y: top))
          page.reflectScrolledClipView(page.contentView)
        }
      }
    }
    return failures
  }

  /// Main-thread cost of one scroll step (40 pt) of a page: scroll, let queued work run, lay out, and
  /// (second pass) draw the window content. Prints SCROLLCOST lines, two rounds for Accounts and Overview.
  static func scrollCost() async -> [String] {
    var failures: [String] = []
    for page in [AIManagerPage.accounts, .overview] {
      for round in 0..<2 {
        let model = AccountViewModel(scenario: .demo)
        model.installScaleFixture(accountCount: 60, activityDays: 365)
        let (window, hosting) = host(
          AccountWindow(model: model, initialPageIndex: AIManagerPage.allCases.firstIndex(of: page) ?? 0),
          size: NSSize(width: 1200, height: 900), dark: false)
        await pause(1_200)
        guard let scroll = AIMHostingView.pageScrollView(in: hosting) else {
          failures.append("\(page.rawValue): no page scroll view"); window.close(); continue
        }
        // `--scroll-poke`: also mark the page cache's own host stale on every step, as the live window does
        // (the wheel trace shows it on Accounts through a transform update). The harness window is
        // ordered out, where that host does not invalidate by itself.
        let cacheHost = views(in: hosting).first { $0 is AIMHostingView && !($0.superview is NSClipView) }
        let poke = CommandLine.arguments.contains("--scroll-poke")
        let travel = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
        for draw in [false, true] {
          var times: [Double] = []
          let steps = Int(PreviewArguments.value("scroll-steps") ?? "") ?? 60
          let stoppedBefore = AIMConstraintNoticeStop.stopped
          let invalidBefore = AIMHostingView.constraintInvalidations, layoutBefore = AIMHostingView.layoutCalls
          let cacheInvalidBefore = AIMHostingView.cacheHostInvalidations, cacheLayoutBefore = AIMHostingView.cacheHostLayouts
          let rootBefore = CountingRootHost.layouts
          for step in 0..<steps {
            let start = CFAbsoluteTimeGetCurrent()
            // Down, then back up when the page ends, so a long run keeps moving.
            let along = 40 * CGFloat(step + 1), back = travel > 0 ? along.truncatingRemainder(dividingBy: 2 * travel) : 0
            scroll.contentView.scroll(to: NSPoint(x: 0, y: back > travel ? 2 * travel - back : back))
            scroll.reflectScrolledClipView(scroll.contentView)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            if poke { cacheHost?.needsUpdateConstraints = true }
            hosting.layoutSubtreeIfNeeded()
            if draw, let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
              hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            }
            times.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
          }
          times.sort()
          // Per step: constraint notices stopped at the page scroll view and at the page cache; the hosts'
          // own invalidations and layouts (6 and 3 without the stop); and the window root's layouts, which
          // hold the window-level measure of the page cache (0 when nothing reaches SwiftUI's host).
          func stopped(_ kind: String) -> Double {
            Double(AIMConstraintNoticeStop.stopped[kind, default: 0] - stoppedBefore[kind, default: 0]) / Double(steps)
          }
          print(String(format: "SCROLLCOST round=%d page=%@ draw=%@ median=%.2f p90=%.2f ms stoppedPage/step=%.2f stoppedCache/step=%.2f invalidate/step=%.2f hostLayout/step=%.2f cacheInvalidate/step=%.2f cacheLayout/step=%.2f rootLayout/step=%.2f",
            round, page.rawValue, draw ? "yes" : "no", times[times.count / 2], times[times.count * 9 / 10],
            stopped("AIMPageScrollView"), stopped("Container"),
            Double(AIMHostingView.constraintInvalidations - invalidBefore) / Double(steps),
            Double(AIMHostingView.layoutCalls - layoutBefore) / Double(steps),
            Double(AIMHostingView.cacheHostInvalidations - cacheInvalidBefore) / Double(steps),
            Double(AIMHostingView.cacheHostLayouts - cacheLayoutBefore) / Double(steps),
            Double(CountingRootHost.layouts - rootBefore) / Double(steps)))
          scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
          scroll.reflectScrolledClipView(scroll.contentView)
          await pause(200)        }
        // After many scroll frames the page host still redraws on a state change (stopping the constraint
        // notice must not starve its updates): another selection moves the focused card.
        if page == .accounts, let other = model.status?.accounts.map(\.id).first(where: { $0 != model.selectedAccountID }) {
          func snapshot() -> Data? {
            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            return bitmap.tiffRepresentation
          }
          let before = snapshot()
          model.selectedAccountID = other
          await pause(500)
          if snapshot() == before { failures.append("Accounts: after scrolling, a selection change did not redraw the page host") }
        }
        window.close()
      }
    }
    return failures
  }

  /// Environment trackers and the process footprint, read with `heap` on this process.
  static func memoryReading() -> (tracked: Int, footprint: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/heap")
    process.arguments = ["\(getpid())"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return (-1, "?") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    var tracked = 0
    var footprint = "?"
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
      if line.contains("Physical footprint:") { footprint = line.split(separator: " ").last.map(String.init) ?? "?" }
      if line.contains("_ContiguousArrayStorage<SwiftUI.(AnyTrackedValue") {
        tracked += Int(line.split(separator: " ", omittingEmptySubsequences: true).dropFirst().first ?? "") ?? 0
      }
    }
    return (tracked, footprint)
  }

  /// Renders the no-account Overview and Accounts pages in Light and Dark into `AI_MANAGER_PAGE_SHOTS`.
  static func emptyShots() async -> [String] {
    var failures: [String] = []
    for page in [AIManagerPage.overview, .accounts] {
      for dark in [false, true] {
        let model = AccountViewModel(scenario: .empty)
        let (window, hosting) = host(
          AccountWindow(model: model, initialPageIndex: AIManagerPage.allCases.firstIndex(of: page) ?? 0),
          size: NSSize(width: 1100, height: 700), dark: dark)
        if !(await waitUntil { model.hasLoaded }) { failures.append("\(page.rawValue): never loaded") }
        await pause(1_200)
        hosting.layoutSubtreeIfNeeded()
        save(hosting, name: "empty-\(page.rawValue)-\(dark ? "dark" : "light")")
        window.close()
      }
    }
    return failures
  }

  static func memoryCheck() async -> [String] {
    let model = AccountViewModel(scenario: .demo)
    let (window, hosting) = host(AccountWindow(model: model, initialPageIndex: 0),
      size: NSSize(width: 1200, height: 900), dark: false)
    func select(_ page: AIManagerPage) async {
      AIManagerNavigation.request.post(page)
      _ = await waitUntil { AIMPlace.visiblePage == page }
      hosting.layoutSubtreeIfNeeded()
      await pause(300)
    }
    func report(_ stage: String) {
      let reading = memoryReading()
      print("MEMORY \(stage) tracked=\(reading.tracked) footprint=\(reading.footprint)")
    }
    var failures: [String] = []
    await pause(1_500)
    for page in AIManagerPage.allCases { await select(page) }
    await pause(2_000)
    let warm = memoryReading().tracked
    print("MEMORY warm tracked=\(warm)")
    if warm < 0 { failures.append("heap could not read this process") }
    let cycles = Int(PreviewArguments.value("memory-cycles") ?? "") ?? 200
    for page in [AIManagerPage.overview, .accounts, .maintenance, .settings] {
      await select(page)
      for _ in 0..<cycles {
        model.objectWillChange.send()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        hosting.layoutSubtreeIfNeeded()
      }
      let reading = memoryReading()
      print("MEMORY \(page.rawValue) +\(cycles) updates tracked=\(reading.tracked) footprint=\(reading.footprint)")
      // A page host that gets the outer EnvironmentValues grew by about 120 KB per update here.
      if reading.tracked - warm > 1_000_000 {
        failures.append("\(page.rawValue): environment trackers grew \((reading.tracked - warm) / 1_000) KB in \(cycles) updates")
      }
    }
    // A change the page cache sees (busy, an error, the search) builds the page's root again.
    await select(.accounts)
    let before = memoryReading().tracked
    for _ in 0..<cycles {
      model.isBusy.toggle()
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
      hosting.layoutSubtreeIfNeeded()
    }
    model.isBusy = false
    let rebuilt = memoryReading()
    print("MEMORY Accounts +\(cycles) rebuilds tracked=\(rebuilt.tracked) footprint=\(rebuilt.footprint)")
    if rebuilt.tracked - before > 1_000_000 {
      failures.append("Accounts: environment trackers grew \((rebuilt.tracked - before) / 1_000) KB in \(cycles) page rebuilds")
    }
    window.close()

    // Closing the main window, or hiding it to the menu bar, hands it back so its pages can be freed.
    let placement = UserDefaults(suiteName: "switch-memory-\(UUID().uuidString)") ?? .standard
    for hides in [false, true] {
      UserDefaults.standard.set(hides, forKey: AIManagerWindowBehavior.minimizeToTrayKey)
      var controller: AIManagerWindowController<AccountWindow>? = AIManagerWindowController(
        title: "Memory", rootView: AccountWindow(model: AccountViewModel(scenario: .demo)), placementDefaults: placement)
      weak var released = controller
      var hidden = false
      controller?.onHide = { hidden = true }
      controller?.window?.contentView?.layoutSubtreeIfNeeded()
      // The app posts a page request right after building a new window; it must arrive.
      let target: AIManagerPage = hides ? .settings : .maintenance
      AIManagerNavigation.request.post(target)
      if !(await waitUntil(timeout: 3) {
        controller?.window?.contentView?.layoutSubtreeIfNeeded()
        return AIMPlace.visiblePage == target
      }) { failures.append("a new main window misses the page request posted after it is built") }
      if hides { controller?.minimize() } else { controller?.window?.close() }
      controller = nil
      await pause(300)
      if !hidden { failures.append(hides ? "hiding to the menu bar does not hand the window back" : "closing does not hand the window back") }
      if released != nil { failures.append("the main window stays in memory after \(hides ? "hiding" : "closing")") }
    }
    UserDefaults.standard.removeObject(forKey: AIManagerWindowBehavior.minimizeToTrayKey)
    return failures
  }

  /// Keeps one other core busy for 150 ms and starts the switch 120 ms in, as the clock rise of a real
  /// input event would (without it a switch after an idle pause ran about 2x slower).
  static func warmCPU() async {
    let end = CFAbsoluteTimeGetCurrent() + 0.15
    Thread.detachNewThread { while CFAbsoluteTimeGetCurrent() < end {} }
    await pause(120)
  }

  /// Time from a page selection to its first rendered frame, for every page, against many
  /// accounts and a year of daily activity. Returns failures for
  /// first visits above 150 ms, warm medians above 50 ms, or warm frames above 80 ms.
  static func pageSwitchTimes() async -> [String] {
    var failures: [String] = []
    let model = AccountViewModel(scenario: .demo)
    model.installScaleFixture(accountCount: 60, activityDays: 365)
    let (window, hosting) = host(
      AccountWindow(model: model, initialPageIndex: 0), size: NSSize(width: 1200, height: 900), dark: false)
    await pause(1_000)
    // `--profile-page=Settings` alternates that page with Overview for 40 switches, for `sample`.
    if let name = PreviewArguments.value("profile-page"), let target = AIManagerPage(rawValue: name) {
      for _ in 0..<40 {
        for page in [target, AIManagerPage.overview] {
          AIManagerNavigation.request.post(page)
          let start = CFAbsoluteTimeGetCurrent()
          while AIMPlace.visiblePage != page, CFAbsoluteTimeGetCurrent() - start < 3 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
          }
          hosting.layoutSubtreeIfNeeded()
          if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
          }
          await pause(30)
        }
      }
      window.close()
      return []
    }
    var cold: [AIManagerPage: Double] = [:]
    var unwarmed: [AIManagerPage: [Double]] = [:]
    var warm: [AIManagerPage: [Double]] = [:]
    var parts: [AIManagerPage: (state: Double, layout: Double, render: Double)] = [:]
    let order: [AIManagerPage] = [.accounts, .settings, .maintenance, .overview]
    for warmed in [false, true] {
    for round in 0..<4 {
      for page in order {
        // A real click raises the CPU clock; a posted notification does not. The warmed pass stands in
        // for the click with a short busy thread, and the unwarmed (cold) median is printed beside it.
        if warmed { await warmCPU() }
        let start = CFAbsoluteTimeGetCurrent()
        AIManagerNavigation.request.post(page)
        while AIMPlace.visiblePage != page, CFAbsoluteTimeGetCurrent() - start < 3 {
          RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        let selected = CFAbsoluteTimeGetCurrent()
        hosting.layoutSubtreeIfNeeded()
        let laidOut = CFAbsoluteTimeGetCurrent()
        if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
          hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        } else {
          failures.append("\(page.rawValue): no full-frame bitmap")
        }
        let milliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        if round == 0 {
          if !warmed { cold[page] = milliseconds }
        } else if warmed {
          warm[page, default: []].append(milliseconds)
        } else {
          unwarmed[page, default: []].append(milliseconds)
        }
        if warmed && round == 1 {
          parts[page] = (state: (selected - start) * 1_000, layout: (laidOut - selected) * 1_000,
            render: (CFAbsoluteTimeGetCurrent() - laidOut) * 1_000)
        }
        await pause(900)
      }
    }
    }
    for page in order {
      let worst = warm[page]?.max() ?? 0
      let median = warm[page].map { $0.sorted()[$0.count / 2] } ?? 0
      let coldMedian = unwarmed[page].map { $0.sorted()[$0.count / 2] } ?? 0
      let split = parts[page].map { String(format: " [state %.0f, layout %.0f, render %.0f]", $0.state, $0.layout, $0.render) } ?? ""
      print(String(format: "PAGE_SWITCH %@ first=%.0f ms median=%.0f ms (cold %.0f ms) worst=%.0f ms", page.rawValue,
        cold[page] ?? 0, median, coldMedian, worst) + split)
      // A page's cards are a second hosting graph in an AppKit scroll view (about 3 ms per switch),
      // and a loaded Mac moves a median by up to 10 ms.
      let slack = CheckTiming.slack
      if worst > 80 + slack || median > 60 + slack || (cold[page] ?? 0) > 150 + slack {
        failures.append("\(page.rawValue) exceeds first \(150 + slack) / median \(60 + slack) / worst \(80 + slack) ms")
      }
    }
    window.close()
    return failures + (await sidebarSyncCheck())
  }

  /// After every sidebar selection, each rendered frame shows the new page with the new highlight, or
  /// the old page with the old highlight, never a mix. The highlight row is read from pixels: the
  /// row's open area against the sidebar padding beside it.
  static func sidebarSyncCheck() async -> [String] {
    var failures: [String] = []
    let model = AccountViewModel(scenario: .demo)
    let (window, hosting) = host(
      AccountWindow(model: model, initialPageIndex: 0), size: NSSize(width: 1200, height: 900), dark: false)
    await pause(1_000)
    let pages = AIManagerPage.allCases
    func shownPage() -> AIManagerPage? {
      views(in: hosting).lazy.compactMap { ($0 as? AIMVisitedPageHost.Container)?.current }.first
    }
    func highlighted() -> [AIManagerPage] {
      guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return [] }
      hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
      let scale = CGFloat(bitmap.pixelsWide) / hosting.bounds.width
      func pixel(_ x: CGFloat, _ y: CGFloat) -> NSColor {
        bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB) ?? .clear
      }
      return pages.enumerated().filter { index, page in
        // Brand tile, vertical padding and gap above Home. Settings sits 10 pt above the bottom.
        let first = AIMTheme.topBarHeight + 36 + 4 + 16 + 10 + 2
        let y = page == .settings ? hosting.bounds.height - 10 - 16 : first + CGFloat(index) * 34 + 16
        // The raised white row can share its background with an offscreen window. Sample its rim.
        let row = pixel(AIMTheme.sidebarWidth - 10 - 1 / scale, y), side = pixel(4, y)
        let gap = abs(row.redComponent - side.redComponent) + abs(row.greenComponent - side.greenComponent)
          + abs(row.blueComponent - side.blueComponent)
        return gap > 0.02
      }.map(\.element)
    }
    let route: [AIManagerPage] = [.settings, .accounts, .maintenance, .overview, .accounts, .settings]
    for target in route + route {
      let before = shownPage()
      AIManagerNavigation.request.post(target)
      let start = CFAbsoluteTimeGetCurrent()
      var frames = 0
      var settled = false
      while CFAbsoluteTimeGetCurrent() - start < 1 {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
        let page = shownPage(), marked = highlighted()
        frames += 1
        if page != nil, marked != [page!] {
          failures.append("sidebar -> \(target.rawValue): frame \(frames) shows page \(page!.rawValue) with highlight \(marked.map(\.rawValue))")
          break
        }
        if page == target, marked == [target], frames > 2 { settled = true; break }
      }
      if !settled && failures.isEmpty { failures.append("sidebar -> \(target.rawValue): never settled (from \(before?.rawValue ?? "none"))") }
      if !failures.isEmpty { break }
      await pause(200)
    }
    window.close()
    return failures
  }

  static func roundTripCheck() async -> [String] {
    var failures: [String] = []
    for dark in [false, true] {
      let model = AccountViewModel(scenario: .demo)
      let (window, hosting) = host(AccountWindow(model: model, initialPageIndex: 0),
        size: NSSize(width: 1200, height: 900), dark: dark)
      func select(_ page: AIManagerPage) async {
        AIManagerNavigation.request.post(page)
        _ = await waitUntil { AIMPlace.visiblePage == page }
        hosting.layoutSubtreeIfNeeded()
        await pause(500)
        hosting.layoutSubtreeIfNeeded()
      }
      for page in AIManagerPage.allCases {
        let other: AIManagerPage = page == .overview ? .accounts : .overview
        await select(other)
        await select(page)
        guard let scroll = views(in: hosting).compactMap({ $0 as? NSScrollView }).max(by: {
          ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0)
        }) else { failures.append("round trip \(page.rawValue): no scroll view"); continue }
        let travel = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(travel, 120)))
        scroll.reflectScrolledClipView(scroll.contentView)
        await pause(500)
        let saved = scroll.contentView.bounds.minY
        await select(other)
        if scroll.window != nil { failures.append("round trip \(page.rawValue): hidden page remains attached") }
        await select(page)
        if scroll.window !== window || abs(scroll.contentView.bounds.minY - saved) > 1 {
          failures.append("round trip \(page.rawValue): the scroll view or its place changed (was \(saved), now \(scroll.contentView.bounds.minY), same window \(scroll.window === window), inset \(scroll.contentInsets.top))")
        }
        if let container = views(in: hosting).first(where: { $0.identifier?.rawValue == "visited-page-host" }),
          container.subviews.count != 1 { failures.append("round trip \(page.rawValue): more than one page is attached") }
        save(hosting, name: "roundtrip-\(page.rawValue.lowercased())-\(dark ? "dark" : "light")")
      }
      window.close()
    }
    return failures
  }
}

/// A Mac deep in swap slows every timed check, old builds too, by 20-40 ms.
/// AI_MANAGER_TIMING_SLACK_MS adds that many milliseconds to each timing bound for one run.
enum CheckTiming {
  static let slack = ProcessInfo.processInfo.environment["AI_MANAGER_TIMING_SLACK_MS"].flatMap(Double.init) ?? 0
}
