import AppKit
import SwiftUI

// MARK: - Virtual list

/// A virtualized list of hosted rows. Native scrollers; `onReachEnd` pages long lists.
struct AIMVirtualList<Item: Identifiable & Equatable>: NSViewRepresentable
where Item.ID: Hashable {
  let items: [Item]
  let rowSpacing: CGFloat
  let fixedRowHeight: CGFloat?
  let contentRevision: Int
  let onReachEnd: (() -> Void)?
  /// Names this list's remembered scroll position; nil forgets it.
  let restoreKey: String?
  let rowContent: (Item) -> AnyView
  @Environment(\.aimCopyPath) private var copyPath

  init(
    items: [Item], rowSpacing: CGFloat = 0, fixedRowHeight: CGFloat? = nil,
    contentRevision: Int = 0,
    restoreKey: String? = nil,
    onReachEnd: (() -> Void)? = nil,
    rowContent: @escaping (Item) -> AnyView
  ) {
    self.items = items
    self.rowSpacing = rowSpacing
    self.fixedRowHeight = fixedRowHeight
    self.contentRevision = contentRevision
    self.restoreKey = restoreKey
    self.onReachEnd = onReachEnd
    self.rowContent = rowContent
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> AIMOwnedScrollView {
    let scrollView = AIMOwnedScrollView(frame: .zero)
    scrollView.onReachEnd = onReachEnd
    scrollView.restoreKey = restoreKey
    let tableView = AIMVirtualTableView(frame: .zero)
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("content"))
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)
    tableView.headerView = nil
    tableView.backgroundColor = .clear
    tableView.style = .plain
    tableView.selectionHighlightStyle = .none
    tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    tableView.focusRingType = AIMFocus.ringType
    tableView.delegate = context.coordinator
    tableView.dataSource = context.coordinator
    scrollView.documentView = tableView
    context.coordinator.tableView = tableView
    scrollView.onWidthChange = { [weak coordinator = context.coordinator] width in
      coordinator?.widthChanged(width)
    }
    updateCoordinator(context.coordinator)
    tableView.reloadData()
    return scrollView
  }

  func updateNSView(_ scrollView: AIMOwnedScrollView, context: Context) {
    scrollView.onReachEnd = onReachEnd
    updateCoordinator(context.coordinator)
    context.coordinator.widthChanged(scrollView.contentSize.width)
  }

  private func updateCoordinator(_ coordinator: Coordinator) {
    coordinator.update(
      items: items,
      rowSpacing: rowSpacing,
      fixedRowHeight: fixedRowHeight,
      contentRevision: contentRevision,
      rowContent: { AnyView(rowContent($0).environment(\.aimAnimatesAppearance, false)) },
      copyPath: copyPath)
  }

  @MainActor
  final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    weak var tableView: NSTableView?
    private var items: [Item] = []
    private var fixedRowHeight: CGFloat?
    private var contentRevision = 0
    private var rowContent: ((Item) -> AnyView)?
    private var copyPath = AIMCopyPath.none
    private var width: CGFloat = 0
    /// Measured row heights by item, width, and content revision.
    private var heights: [HeightKey: CGFloat] = [:]
    private let measurer = NSHostingController(rootView: AnyView(EmptyView()))

    private struct HeightKey: Hashable {
      let id: Item.ID
      let width: Int
      let revision: Int
    }

    /// The column follows the scroll view's width; rows that wrap are measured again at the new width.
    func widthChanged(_ next: CGFloat) {
      guard let tableView, next > 0, abs(next - width) > 0.5 else { return }
      width = next
      tableView.tableColumns.first?.width = next
      heights.removeAll(keepingCapacity: true)
      if fixedRowHeight == nil, !items.isEmpty {
        // Row heights jump to the new width at once, never through an animation.
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0
          context.allowsImplicitAnimation = false
          tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count))
        }
      }
      (tableView.enclosingScrollView as? AIMOwnedScrollView)?.restorePosition()
    }

    /// The height of a row at the column width. Auto layout measures a hosted SwiftUI text at its
    /// ideal single-line width, which clips wrapped messages, so the height comes from the hosting
    /// controller at the real width.
    private func measuredHeight(_ item: Item) -> CGFloat {
      guard width > 0 else { return 24 }
      let key = HeightKey(id: item.id, width: Int(width.rounded()), revision: contentRevision)
      if let cached = heights[key] { return cached }
      guard let rowContent else { return 24 }
      if heights.count > 4_000 { heights.removeAll(keepingCapacity: true) }
      measurer.rootView = AnyView(
        rowContent(item).environment(\.aimCopyPath, copyPath).environment(\.uiLintSuppressed, true)
          .foregroundStyle(.primary).id(item.id))
      let size = measurer.sizeThatFits(in: CGSize(width: max(width, 1), height: .greatestFiniteMagnitude))
      let height = max(1, ceil(size.height))
      heights[key] = height
      return height
    }

    func update(
      items nextItems: [Item], rowSpacing: CGFloat, fixedRowHeight: CGFloat?,
      contentRevision nextContentRevision: Int,
      rowContent: @escaping (Item) -> AnyView,
      copyPath: AIMCopyPath
    ) {
      let oldItems = items
      items = nextItems
      self.fixedRowHeight = fixedRowHeight
      self.rowContent = rowContent
      let contentChanged = contentRevision != nextContentRevision
      contentRevision = nextContentRevision
      self.copyPath = copyPath
      guard let tableView else { return }
      tableView.intercellSpacing = NSSize(width: 0, height: rowSpacing)
      tableView.usesAutomaticRowHeights = false
      if let fixedRowHeight { tableView.rowHeight = fixedRowHeight }
      let sameIDs = oldItems.map(\.id) == nextItems.map(\.id)
      if sameIDs {
        var changed = IndexSet(nextItems.indices.filter { oldItems[$0] != nextItems[$0] })
        if contentChanged {
          let visible = tableView.rows(in: tableView.visibleRect)
          if visible.location != NSNotFound, visible.length > 0 {
            let lower = max(0, visible.location)
            let upper = min(nextItems.count, visible.location + visible.length)
            changed.formUnion(IndexSet(integersIn: lower..<upper))
          }
        }
        if !changed.isEmpty {
          tableView.reloadData(
            forRowIndexes: changed,
            columnIndexes: IndexSet(integer: 0))
          tableView.noteHeightOfRows(withIndexesChanged: changed)
        }
      } else {
        tableView.reloadData()
      }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
      if let fixedRowHeight { return fixedRowHeight }
      guard items.indices.contains(row), rowContent != nil else { return 24 }
      return measuredHeight(items[row])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      guard items.indices.contains(row), let rowContent else { return nil }
      let identifier = NSUserInterfaceItemIdentifier("AIMVirtualCell")
      let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? AIMVirtualCell
        ?? AIMVirtualCell(identifier: identifier)
      // The id gives a recycled cell fresh view state for its new item.
      cell.host.rootView = AnyView(
        rowContent(items[row])
          .environment(\.aimCopyPath, copyPath)
          .foregroundStyle(.primary)
          .id(items[row].id))
      return cell
    }
  }
}

final class AIMVirtualTableView: NSTableView {
  /// Never a ring, except with Full Keyboard Access or Increase Contrast.
  override var focusRingType: NSFocusRingType {
    get { AIMFocus.ringType }
    set {}
  }
}

private final class AIMVirtualCell: NSTableCellView {
  let host = AIMHostingView(rootView: AnyView(EmptyView()))

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    focusRingType = .none
    host.translatesAutoresizingMaskIntoConstraints = false
    host.focusRingType = .none
    addSubview(host)
    NSLayoutConstraint.activate([
      host.leadingAnchor.constraint(equalTo: leadingAnchor),
      host.trailingAnchor.constraint(equalTo: trailingAnchor),
      host.topAnchor.constraint(equalTo: topAnchor),
      host.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable) required init?(coder: NSCoder) { nil }
}

/// The thin scroll bar of every AppKit scroll view: a legacy-style scroller with a fixed 10 pt
/// gutter that is always reserved, no slot or border, and a rounded knob in the label color. The knob
/// is hidden at rest: a user scroll (`reveal()`) fades it in at 6 pt, hover or drag widens it to 8 pt
/// and strengthens it, and it fades out 1 s after the last scroll or when the pointer leaves.
final class AIMScroller: NSScroller {
  static let gutter: CGFloat = 10
  @objc dynamic var knobWidth: CGFloat = 4 { didSet { needsDisplay = true } }
  @objc dynamic var knobAlpha: CGFloat = 0 { didSet { needsDisplay = true } }
  private var shown = false
  private var hovering = false
  private var dragging = false
  private var hideWork: DispatchWorkItem?

  override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
    key == "knobWidth" || key == "knobAlpha" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
  }

  /// Fades the knob in (when the content can scroll) and schedules the fade-out.
  func reveal() {
    guard isEnabled, knobProportion < 1 else { return }
    shown = true
    restyle()
    scheduleHide()
  }

  private func scheduleHide() {
    hideWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, !self.hovering, !self.dragging else { return }
      self.shown = false
      self.restyle()
    }
    hideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
  }

  private func restyle() {
    let hot = hovering || dragging
    let alpha: CGFloat = !shown && !hot ? 0 : hot ? 0.4 : 0.25
    let width: CGFloat = !shown && !hot ? 4 : hot ? 8 : 6
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      knobWidth = hot ? 8 : 6
      NSAnimationContext.runAnimationGroup { context in
        context.duration = alpha > 0 ? 0.15 : 0.3
        animator().knobAlpha = alpha
      }
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = alpha > 0 ? 0.15 : 0.3
      context.timingFunction = CAMediaTimingFunction(name: alpha > 0 ? .easeOut : .easeIn)
      animator().knobAlpha = alpha
      animator().knobWidth = width
    }
  }

  override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
    gutter
  }

  override var focusRingType: NSFocusRingType { get { .none } set {} }

  override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

  override func draw(_ dirtyRect: NSRect) { drawKnob() }

  override func drawKnob() {
    guard isEnabled, knobProportion < 1, knobAlpha > 0 else { return }
    let knob = rect(for: .knob)
    guard knob.height > 0 else { return }
    let bar = NSRect(x: knob.midX - knobWidth / 2, y: knob.minY + 1, width: knobWidth, height: max(0, knob.height - 2))
    NSColor.labelColor.withAlphaComponent(knobAlpha).setFill()
    NSBezierPath(roundedRect: bar, xRadius: knobWidth / 2, yRadius: knobWidth / 2).fill()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(
      rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }

  override func mouseEntered(with event: NSEvent) { hovering = true; reveal() }
  override func mouseExited(with event: NSEvent) { hovering = false; restyle(); scheduleHide() }

  override func scrollWheel(with event: NSEvent) {
    if let scroll = enclosingScrollView { scroll.scrollWheel(with: event) }
    else { super.scrollWheel(with: event) }
  }

  override func mouseDown(with event: NSEvent) {
    dragging = true
    restyle()
    super.mouseDown(with: event)
    dragging = false
    restyle()
    scheduleHide()
  }
}

/// An NSHostingView swallows a wheel event it receives itself, which happens wherever SwiftUI claims
/// the point (a gesture or hover area: the scroll bar gutter, a chat message). This one hands the event
/// to the smallest scroll view under the pointer, else the enclosing one, else up the responder chain,
/// so a mouse wheel scrolls from every point of a page, list row, or message.
/// The target is chosen once when a gesture begins and kept through its momentum: content moves under
/// a still pointer while it scrolls, and a nested scroll view must not take the gesture over.
final class AIMHostingView: NSHostingView<AnyView> {
  private var forwarding = false
  private weak var wheelTarget: NSScrollView?
  private var wheelIsCovered = false
  #if AI_MANAGER_PREVIEW
  /// Layout passes of every page host, for the scroll cost measurement.
  nonisolated(unsafe) static var layoutCalls = 0
  /// Times the host was told its constraints are stale (each scroll frame, through the geometry notice).
  nonisolated(unsafe) static var constraintInvalidations = 0
  /// The same two counts for the page cache's own host (not the document view of a scroll view).
  nonisolated(unsafe) static var cacheHostInvalidations = 0
  nonisolated(unsafe) static var cacheHostLayouts = 0
  override var needsUpdateConstraints: Bool {
    get { super.needsUpdateConstraints }
    set {
      if newValue {
        Self.constraintInvalidations += 1
        if !(superview is NSClipView) { Self.cacheHostInvalidations += 1 }
      }
      super.needsUpdateConstraints = newValue
    }
  }
  override func layout() {
    Self.layoutCalls += 1
    if !(superview is NSClipView) { Self.cacheHostLayouts += 1 }
    super.layout()
  }
  #endif

  /// A gesture starts at a legacy wheel click (no phase) or at `began`; `changed` and every momentum
  /// event continue the current one.
  static func startsWheelGesture(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase) -> Bool {
    momentumPhase.isEmpty && (phase.isEmpty || !phase.isDisjoint(with: [.began, .mayBegin]))
  }

  /// The smallest scroll view under a window point.
  static func smallestScrollView(in view: NSView, at windowPoint: NSPoint) -> NSScrollView? {
    var best = (view as? NSScrollView).flatMap { $0.bounds.contains($0.convert(windowPoint, from: nil)) ? $0 : nil }
    for sub in view.subviews where !sub.isHidden {
      if let found = smallestScrollView(in: sub, at: windowPoint),
         found.frame.width * found.frame.height < (best.map { $0.frame.width * $0.frame.height } ?? .infinity) {
        best = found
      }
    }
    return best
  }

  /// The page host of a window: the first hosting view of this class below `view`.
  static func visible(in view: NSView) -> AIMHostingView? {
    for sub in view.subviews where !sub.isHidden {
      if let host = sub as? AIMHostingView ?? visible(in: sub) { return host }
    }
    return nil
  }

  static func pageScrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView, scroll.identifier == AIMScrollBarModel.pageScrollID { return scroll }
    for sub in view.subviews where !sub.isHidden {
      if let found = pageScrollView(in: sub) { return found }
    }
    return nil
  }

  override func scrollWheel(with event: NSEvent) {
    guard !forwarding else { nextResponder?.scrollWheel(with: event); return }
    forwarding = true
    defer { forwarding = false }
    routeWheel(event, at: event.locationInWindow)
  }

  func routeWheel(_ event: NSEvent, at windowPoint: NSPoint) {
    if Self.startsWheelGesture(phase: event.phase, momentumPhase: event.momentumPhase) || wheelTarget?.window == nil {
      // Off every scroll view (the page's fixed header), a page scrolls its own scroll view.
      wheelTarget = Self.smallestScrollView(in: self, at: windowPoint) ?? Self.pageScrollView(in: self)
        ?? enclosingScrollView
      let page = wheelTarget as? AIMPageScrollView
      page?.userWillScroll()
      // A wheel over a sheet never moves the page behind it.
      wheelIsCovered = page?.covers(windowPoint) == true
    }
    guard !wheelIsCovered else { return }
    if let scroll = wheelTarget {
      if !Self.scrollSideways(scroll, with: event) { scroll.scrollWheel(with: event) }
    } else { nextResponder?.scrollWheel(with: event) }
  }

  /// A plain mouse wheel turns only up and down, so it moves a sideways strip along its one axis.
  private static func scrollSideways(_ scroll: NSScrollView, with event: NSEvent) -> Bool {
    guard !event.hasPreciseScrollingDeltas, abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
      let document = scroll.documentView else { return false }
    let clip = scroll.contentView
    let travel = document.frame.width - clip.bounds.width
    guard travel > 0.5, document.frame.height <= clip.bounds.height + 0.5 else { return false }
    let x = min(max(clip.bounds.minX - event.scrollingDeltaY * max(scroll.horizontalLineScroll, 10), 0), travel)
    clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
    scroll.reflectScrolledClipView(clip)
    return true
  }
}

/// The scroll view of the virtual lists, with the thin hidden-at-rest scroller in a fixed gutter.
/// A wheel or trackpad scroll fades the scroller in; programmatic pins and restores do not.
/// `onReachEnd` fires near the bottom so long conversations page in.
final class AIMOwnedScrollView: NSScrollView {
  var onReachEnd: (() -> Void)?
  var onWidthChange: ((CGFloat) -> Void)?
  /// Names the remembered scroll position; nil forgets it.
  var restoreKey: String?
  private var restored = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    drawsBackground = false
    borderType = .noBorder
    hasHorizontalScroller = false
    scrollerStyle = .legacy
    verticalScroller = AIMScroller()
    hasVerticalScroller = true
    autohidesScrollers = false
  }

  @available(*, unavailable) required init?(coder: NSCoder) { nil }

  override func scrollWheel(with event: NSEvent) {
    super.scrollWheel(with: event)
    (verticalScroller as? AIMScroller)?.reveal()
  }

  override func layout() {
    super.layout()
    onWidthChange?(contentSize.width)
  }

  /// Puts a remembered offset back once, after the first measured layout.
  func restorePosition() {
    guard !restored else { return }
    restored = true
    guard let restoreKey, let saved = AIMPlace.scroll[restoreKey], let documentView else { return }
    let travel = max(0, documentView.frame.height - contentView.bounds.height)
    contentView.scroll(to: NSPoint(x: 0, y: min(max(saved, 0), travel)))
    reflectScrolledClipView(contentView)
  }

  override func reflectScrolledClipView(_ clipView: NSClipView) {
    super.reflectScrolledClipView(clipView)
    if restored, let restoreKey { AIMPlace.scroll[restoreKey] = clipView.bounds.minY }
    guard let documentView, documentView.isFlipped,
          documentView.frame.height > 0, clipView.bounds.height > 0,
          documentView.frame.height - clipView.bounds.maxY < 180 else { return }
    onReachEnd?()
  }
}
