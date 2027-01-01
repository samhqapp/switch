import AppKit
import SwiftUI

private struct AIMPageHeaderKey: EnvironmentKey { static let defaultValue = AnyView(EmptyView()) }
private struct AIMCardIDKey: EnvironmentKey { static let defaultValue = "" }

extension View {
  /// Marks the card body content whose leading and trailing edges must line up with the card's
  /// title row (16 inset). Put it on the 16-inset content of a titled card; the lint compares them.
  func aimBodyEdges() -> some View { modifier(AIMBodyEdges()) }
}

private struct AIMBodyEdges: ViewModifier {
  @Environment(\.aimCardID) private var id

  func body(content: Content) -> some View {
    content.uiLint(.align("\(id)-start", .start)).uiLint(.align("\(id)-end", .end))
  }
}

extension EnvironmentValues {
  var aimCardID: String {
    get { self[AIMCardIDKey.self] }
    set { self[AIMCardIDKey.self] = newValue }
  }

  /// The window's top row (Add, More, search) and error bar. A page draws it inside its own
  /// content, so it always has the cards' width, with legacy or overlay scroll bars.
  var aimPageHeader: AnyView {
    get { self[AIMPageHeaderKey.self] }
    set { self[AIMPageHeaderKey.self] = newValue }
  }
}

/// A scrolling page: the header fixed on top, then full-width cards 12 apart in one scroll view,
/// both inset by the same page margin so they share their left and right edges.
/// The cards are an eager VStack in one AppKit scroll view (`AIMAppKitPage`): a lazy stack estimates
/// heights and corrects the content size and offset as cards realize, which moved the page by itself,
/// and a SwiftUI ScrollView made SwiftUI update the whole page on every scroll frame. The header is a
/// plain sibling above the scroll view, so it takes its own clicks.
struct AIMScrollPage<Content: View>: View {
  /// How much of the page's bottom a sheet covers. The cards keep their layout; the page can scroll that
  /// much further, so its last row clears the sheet.
  var cover: CGFloat = 0
  @ViewBuilder var content: Content
  @Environment(\.aimPageHeader) private var header

  @Environment(\.aimPageName) private var pageName
  /// Cards and rows that come or go when this changes (the search text) fade instead of jumping.
  @Environment(\.aimPageFadeKey) private var fadeKey

  var body: some View {
    #if AI_MANAGER_PREVIEW
    let _ = { AIMScrollBodyRuns.count += 1 }()
    #endif
    VStack(spacing: 0) {
      header.frame(maxWidth: .infinity).padding(.horizontal, AIMTheme.pageMargin).background(AIMTheme.page)
      AIMAppKitPage(name: pageName, cover: cover) {
        VStack(spacing: AIMTheme.cardGap) { content }
          .animation(AIMMotion.isLive ? AIMSearchMotion.filter : nil, value: fadeKey)
          .padding([.horizontal, .bottom], AIMTheme.pageMargin)
          .padding(.top, AIMTheme.cardGap)
      }
      .aimAppear()
    }
    // A page (or Maintenance tab) with another name gets its own scroll view and remembered offset.
    .id(pageName)
  }
}

/// The values a page's scroll host takes from the page graph around it. Never pass a whole
/// `EnvironmentValues` read inside a page (`context.environment`, `@Environment(\.self)`): it carries
/// the page graph's dependency tracker, which then records every read the inner graph makes and never
/// drops them. That grew by about 120 KB per model update (352 MB after 19 idle hours). The rest of
/// the environment comes from the page cache (`aimHostedBase`, see `AIMVisitedPageHost`).
struct AIMHostedEnvironment: ViewModifier {
  private let colorScheme: ColorScheme
  private let isEnabled: Bool
  private let displayScale: CGFloat
  private let layoutDirection: LayoutDirection
  private let locale: Locale
  private let lintSuppressed: Bool
  private let pageName: String
  private let pageFadeKey: String
  private let pageHeader: AnyView
  private let controlHeight: CGFloat
  private let copyPath: AIMCopyPath
  private let cancelSheet: () -> Void

  /// The values that can be compared. The closures and the header are new with each window body and
  /// do the same work, so they do not count.
  struct Snapshot: Equatable {
    let colorScheme: ColorScheme
    let isEnabled: Bool
    let displayScale: CGFloat
    let layoutDirection: LayoutDirection
    let locale: Locale
    let lintSuppressed: Bool
    let pageName: String
    let pageFadeKey: String
    let controlHeight: CGFloat
  }

  var snapshot: Snapshot {
    Snapshot(
      colorScheme: colorScheme, isEnabled: isEnabled, displayScale: displayScale,
      layoutDirection: layoutDirection, locale: locale, lintSuppressed: lintSuppressed,
      pageName: pageName, pageFadeKey: pageFadeKey, controlHeight: controlHeight)
  }

  init(_ environment: EnvironmentValues) {
    colorScheme = environment.colorScheme
    isEnabled = environment.isEnabled
    displayScale = environment.displayScale
    layoutDirection = environment.layoutDirection
    locale = environment.locale
    lintSuppressed = environment.uiLintSuppressed
    pageName = environment.aimPageName
    pageFadeKey = environment.aimPageFadeKey
    pageHeader = environment.aimPageHeader
    controlHeight = environment.aimControlHeight
    copyPath = environment.aimCopyPath
    cancelSheet = environment.aimCancelSheet
  }

  func body(content: Content) -> some View {
    content
      .environment(\.colorScheme, colorScheme)
      .environment(\.isEnabled, isEnabled)
      .environment(\.displayScale, displayScale)
      .environment(\.layoutDirection, layoutDirection)
      .environment(\.locale, locale)
      .environment(\.uiLintSuppressed, lintSuppressed)
      .environment(\.aimPageName, pageName)
      .environment(\.aimPageFadeKey, pageFadeKey)
      .environment(\.aimPageHeader, pageHeader)
      .environment(\.aimControlHeight, controlHeight)
      .environment(\.aimCopyPath, copyPath)
      .environment(\.aimCancelSheet, cancelSheet)
      .tint(AIMTheme.passiveIcon)
      .focusEffectDisabled(!AIMFocus.showsSystemRings)
  }
}

/// A page's cards in an AppKit scroll view: the cards are one `AIMHostingView` sized to the clip width
/// and its ideal height, so a scroll frame moves a layer and SwiftUI sees no event. The inner host is
/// a separate hosting graph: it takes the page cache's environment (`aimHostedBase`) with the page's
/// own values (`AIMHostedEnvironment`) on top. Its root is built again only when those change; new
/// content goes through `AIMPageSource`.
struct AIMAppKitPage<Content: View>: NSViewRepresentable {
  let name: String
  var cover: CGFloat = 0
  @ViewBuilder var content: Content

  func makeCoordinator() -> AIMScrollBarModel { AIMScrollBarModel() }

  func makeNSView(context: Context) -> AIMPageScrollView {
    let model = context.coordinator
    model.name = name
    model.gutter = AIMTheme.pageMargin
    let view = AIMConstraintNoticeStop.supported
      ? AIMLocalConstraintScrollView(model: model) : AIMPageScrollView(model: model)
    update(view, context)
    return view
  }

  func updateNSView(_ view: AIMPageScrollView, context: Context) { update(view, context) }

  private func update(_ view: AIMPageScrollView, _ context: Context) {
    view.source.view = AnyView(content)
    view.cover = cover
    let environment = AIMHostedEnvironment(context.environment)
    let base = context.environment.aimHostedBase
    let key = AIMPageScrollView.RootKey(
      environment: environment.snapshot, base: base.map(ObjectIdentifier.init))
    guard view.rootKey != key else { return }
    view.rootKey = key
    let source = view.source
    view.setRoot {
      let page = AnyView(
        AIMPageSourceView(source: source).modifier(environment).environment(\.aimAnimatesAppearance, false))
      return base.map { AnyView(page.environment(\.self, $0.values)) } ?? page
    }
  }

  /// A scroll view takes the space it is offered. Without this SwiftUI measures it with Auto Layout
  /// (`fittingSize`), which lays out the whole page host each time its size is invalidated.
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: AIMPageScrollView, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions()
  }
}

/// The notice a view sends up its superviews when a hosting view below it marks its constraints stale
/// (on every scroll frame, and on each page host update). Left alone it reaches SwiftUI's platform view
/// host, which measures the whole subtree with Auto Layout (a new constraint engine, 17% of the main
/// thread while scrolling Accounts). Neither `fittingSize` nor `intrinsicContentSize` of our view is
/// called by that measure (counted: no call reached an override of either), so a public override
/// cannot cut it. A view whose size never depends on its content overrides the private selector
/// `_informContainerThatSubviewsNeedUpdateConstraints` and calls `run()`: it stops the notice and runs
/// the constraint pass of its own subtree itself, once per run loop turn. The window would run that
/// pass for the hosts below (they update their SwiftUI content in it), so the pass cannot be dropped:
/// without it a Maintenance card that scrolls stayed at a stale size in the lint render.
/// ponytail: overrides a private AppKit selector; the ceiling is a macOS update that renames it or stops
/// the notice from reaching it. Revisit when a macOS update breaks it (the scroll-cost check then shows
/// `stopped/step` at 0 and a measure again), or when a public API for a self-sized platform view exists.
@MainActor final class AIMConstraintNoticeStop {
  // Probe AppKit itself. Our subclasses implement this selector even if AppKit removes it.
  static let supported: Bool = {
    #if AI_MANAGER_PREVIEW
    if CommandLine.arguments.contains("--public-layout-only") { return false }
    #endif
    return NSView.instancesRespond(to: NSSelectorFromString("_informContainerThatSubviewsNeedUpdateConstraints"))
  }()
  #if AI_MANAGER_PREVIEW
  /// Notices stopped, by view class, for the scroll cost check.
  nonisolated(unsafe) static var stopped: [String: Int] = [:]
  #endif
  private weak var view: NSView?
  private var pending = false

  init(_ view: NSView) { self.view = view }

  func run(for baseClass: NSView.Type) {
    #if AI_MANAGER_PREVIEW
    Self.stopped[String(describing: baseClass), default: 0] += 1
    #endif
    guard !pending else { return }
    pending = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        self?.pending = false
        self?.view?.updateConstraintsForSubtreeIfNeeded()
      }
    }
  }
}

private struct AIMPageHeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The page cache's whole environment, for the scroll hosts inside a cached page.
@MainActor final class AIMEnvironmentBox {
  let values: EnvironmentValues
  init(_ values: EnvironmentValues) { self.values = values }
}

private struct AIMHostedBaseKey: EnvironmentKey {
  static let defaultValue: AIMEnvironmentBox? = nil
}

extension EnvironmentValues {
  var aimHostedBase: AIMEnvironmentBox? {
    get { self[AIMHostedBaseKey.self] }
    set { self[AIMHostedBaseKey.self] = newValue }
  }
}

/// A scroll host's content. A new value updates the root that is there; a new root ran every card
/// body again.
@MainActor @Observable final class AIMPageSource {
  var view = AnyView(EmptyView())
}

private struct AIMPageSourceView: View {
  let source: AIMPageSource
  var body: some View { source.view }
}

/// The page scroll view: no system scroller (the model's thin `AIMScroller` overlays the gutter), a
/// flipped document that is the page host, at the clip width and the content's height. The height
/// comes out of the page's own layout pass as a preference: the host does no size tracking of its
/// own, and a hover update that moves no card costs no measure.
class AIMPageScrollView: NSScrollView {
  struct RootKey: Equatable {
    let environment: AIMHostedEnvironment.Snapshot
    let base: ObjectIdentifier?
  }

  let host = AIMHostingView(rootView: AnyView(EmptyView()))
  let source = AIMPageSource()
  var rootKey: RootKey?
  private var makeRoot: (() -> AnyView)?
  private var width: CGFloat = -1
  private var contentHeight: CGFloat = 0
  private let model: AIMScrollBarModel
  private var attached = false

  init(model: AIMScrollBarModel) {
    self.model = model
    super.init(frame: .zero)
    drawsBackground = false
    borderType = .noBorder
    // The header is a sibling above: AppKit must not add the title bar's safe area as an inset.
    automaticallyAdjustsContentInsets = false
    contentInsets = NSEdgeInsetsZero
    hasVerticalScroller = false
    hasHorizontalScroller = false
    identifier = AIMScrollBarModel.pageScrollID
    host.sizingOptions = []
    // The host moves under the title bar as it scrolls; its safe area must not follow it.
    host.safeAreaRegions = []
    host.focusRingType = .none
    documentView = host
  }

  @available(*, unavailable) required init?(coder: NSCoder) { nil }

  func setRoot(_ make: @escaping () -> AnyView) {
    makeRoot = make
    if width >= 0 { host.rootView = root(make, width) }
    needsLayout = true
  }

  /// The page at the clip width and its ideal height, like a ScrollView's content (a host frame a
  /// little short must not squeeze the rows that can shrink: a last row has no minimum height).
  private func root(_ make: () -> AnyView, _ width: CGFloat) -> AnyView {
    AnyView(
      make()
        .fixedSize(horizontal: false, vertical: true)
        .background(alignment: .top) {
          GeometryReader { Color.clear.preference(key: AIMPageHeightKey.self, value: $0.size.height) }
        }
        .onPreferenceChange(AIMPageHeightKey.self) { [weak self] height in
          MainActor.assumeIsolated { self?.heightChanged(height) }
        }
        // A short page (a search leaves one card) starts at the top of the taller host.
        .frame(width: width, alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top))
  }

  nonisolated(unsafe) static var heightChanges = 0

  private func heightChanged(_ height: CGFloat) {
    guard abs(height - contentHeight) > 0.01 else { return }
    contentHeight = height
    Self.heightChanges += 1
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let next = contentSize.width
    guard next > 0, let makeRoot else { return }
    if next != width {
      width = next
      host.rootView = root(makeRoot, next)
    }
    sizeDocument()
    // Attach once the page is measured, so the remembered offset is restored against its real height.
    if !attached, contentHeight > 0 {
      attached = true
      model.attach(self)
      if cover > 0 || followedRow != nil { settleSoon() }
    }
  }

  private func sizeDocument() {
    guard width > 0 else { return }
    // At least the viewport tall: a hosting view with an empty frame does not lay its content out.
    let size = NSSize(width: width, height: max(contentHeight + room, contentSize.height))
    if host.frame.size != size {
      host.setFrameSize(size)
      reflectScrolledClipView(contentView)
    }
  }

  // MARK: A sheet over the page's bottom

  /// The height a sheet covers now. Clicks, wheels and the pointer there belong to the sheet.
  var cover: CGFloat = 0 {
    didSet {
      guard cover != oldValue else { return }
      room = max(room, cover)
      if cover > 0 { Self.covered = self } else if Self.covered === self { Self.covered = nil }
      model.cover = cover
      needsLayout = true
      settleSoon()
    }
  }
  /// Empty space after the cards. It goes away only once the page has scrolled back out of it, so a
  /// closing sheet never makes the page jump.
  private var room: CGFloat = 0
  /// A row of the document that stays above the sheet.
  private var followedRow: NSRect?
  private var settling = false
  private var following = false
  private var followRun = 0
  private static weak var covered: AIMPageScrollView?

  func covers(_ windowPoint: NSPoint) -> Bool {
    guard cover > 0 else { return false }
    let point = convert(windowPoint, from: nil)
    return bounds.contains(point) && (isFlipped ? bounds.maxY - point.y : point.y - bounds.minY) < cover
  }

  /// The page's cards track the pointer themselves, also behind a sheet.
  static var coversPointer: Bool {
    guard let covered, let window = covered.window else { return false }
    return covered.covers(window.mouseLocationOutsideOfEventStream)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    if cover > 0, let superview, covers(superview.convert(point, to: nil)) { return nil }
    return super.hitTest(point)
  }

  /// Scrolls `row` clear of the sheet, and again when the sheet changes its height.
  func follow(_ row: NSRect?) {
    followedRow = row
    if row != nil { settleSoon() }
  }

  /// The sheet's height and the row can change in one update: one scroll serves both.
  private func settleSoon() {
    guard !settling else { return }
    settling = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated { self?.settle() }
    }
  }

  private func settle() {
    settling = false
    // `layout` asks again once the page is measured.
    guard attached else { return }
    stopFollowing()
    sizeDocument()
    let clip = contentView, viewport = clip.bounds.height
    var y = clip.bounds.minY
    if cover > 0, let followedRow {
      y = max(y, followedRow.maxY + 20 - (viewport - cover))
      y = min(y, followedRow.minY - 24)
    }
    y = min(max(y, 0), max(0, contentHeight + cover - viewport))
    guard abs(y - clip.bounds.minY) > 0.5 else { return dropRoom() }
    // The page moves by itself here: this is no user scroll, so the bar stays hidden.
    model.quiet(for: AIMMotion.slide + 0.1)
    guard AIMMotion.isLive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
      clip.scroll(to: NSPoint(x: 0, y: y))
      reflectScrolledClipView(clip)
      return dropRoom()
    }
    following = true
    let run = followRun
    NSAnimationContext.runAnimationGroup { context in
      context.duration = AIMMotion.slide
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
      clip.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.followRun == run else { return }
        self.following = false
        self.dropRoom()
      }
    }
  }

  /// The user's own scroll wins over one that follows a row. A closing sheet still finishes its short
  /// scroll, or the page would keep empty space at its end.
  func userWillScroll() {
    if cover == room { stopFollowing() }
  }

  /// Ends the scroll where it is.
  private func stopFollowing() {
    guard following else { return }
    following = false
    followRun += 1
    let origin = contentView.bounds.origin
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      contentView.animator().setBoundsOrigin(origin)
    }
    reflectScrolledClipView(contentView)
  }

  private func dropRoom() {
    guard room != cover else { return }
    room = cover
    sizeDocument()
  }
}

private final class AIMLocalConstraintScrollView: AIMPageScrollView {
  private lazy var noticeStop = AIMConstraintNoticeStop(self)

  @objc(_informContainerThatSubviewsNeedUpdateConstraints)
  func informContainerThatSubviewsNeedUpdateConstraints() { noticeStop.run(for: AIMPageScrollView.self) }
}

private struct AIMPageNameKey: EnvironmentKey { static let defaultValue = "" }

extension EnvironmentValues {
  /// Names the page for its remembered scroll position.
  var aimPageName: String {
    get { self[AIMPageNameKey.self] }
    set { self[AIMPageNameKey.self] = newValue }
  }
}

// MARK: - Scroll bar

/// Drives the AppKit scroll view of a page (`AIMPageScrollView`) or of a SwiftUI ScrollView
/// (`AIMScrollView`): hides the system indicators, reports the offset and sizes, scrolls on request,
/// and remembers the offset by name. `activity` counts user scrolls (offset moves outside the quiet
/// window after attach or a restore), so the hidden-at-rest bar can fade in; content or viewport
/// changes alone never bump it.
/// The thin bar is one AppKit `AIMScroller` placed over the scroll view's trailing `gutter`. Nothing
/// here is observable: a scroll frame never opens a SwiftUI transaction.
@MainActor final class AIMScrollBarModel: NSObject {
  private(set) var activity = 0
  private var quietUntil = Date.distantPast
  private(set) var offset: CGFloat = 0
  private(set) var content: CGFloat = 0
  private(set) var viewport: CGFloat = 0
  var name = ""
  var gutter = AIMScroller.gutter
  /// The color behind the scroll area; set, the content fades into it at each edge with more content.
  var fadeColor: NSColor?
  private lazy var fades: [AIMScrollEdgeFade] = [true, false].map { top in
    let fade = AIMScrollEdgeFade()
    fade.top = top
    fade.alphaValue = 0
    return fade
  }
  let scroller: AIMScroller = {
    let scroller = AIMScroller()
    scroller.scrollerStyle = .legacy
    scroller.autoresizingMask = [.minXMargin, .height]
    scroller.isHidden = true
    return scroller
  }()
  /// Identifies a page's scroll view, so a wheel over the fixed header still scrolls the page.
  static let pageScrollID = NSUserInterfaceItemIdentifier("aim-page-scroll")
  /// Until this time a user scroll is under way: chart hover handlers ignore the pointer.
  static var scrollingUntil = Date.distantPast
  static var isScrolling: Bool { Date() < scrollingUntil }
  private var restored = false
  private weak var scrollView: NSScrollView?
  private var observers: [NSObjectProtocol] = []

  /// The bar ends above a sheet that covers the bottom of the scroll view.
  var cover: CGFloat = 0 { didSet { if cover != oldValue { sync() } } }
  /// Offset moves in the next moments come from the page itself, not from the user.
  func quiet(for seconds: TimeInterval) { quietUntil = max(quietUntil, Date().addingTimeInterval(seconds)) }

  var canScroll: Bool { viewport > 0 && content > viewport + 0.5 }
  var travel: CGFloat { max(0, content - viewport) }

  func attach(_ next: NSScrollView) {
    guard scrollView !== next else { return }
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    scrollView = next
    next.hasVerticalScroller = false
    next.hasHorizontalScroller = false
    scroller.target = self
    scroller.action = #selector(scrollerMoved)
    scroller.removeFromSuperview()
    let clip = next.contentView
    clip.postsBoundsChangedNotifications = true
    var watched: [NSView] = [clip]
    if let document = next.documentView {
      document.postsFrameChangedNotifications = true
      watched.append(document)
    }
    for view in watched {
      for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: view, queue: .main) {
          [weak self] _ in MainActor.assumeIsolated { self?.sync() }
        })
      }
    }
    quietUntil = Date().addingTimeInterval(0.3)
    // The binder attaches after layout, so the eager page content is already measured. Restore
    // once per model here, never from scroll, size, environment, or window notifications.
    if !restored, !name.isEmpty {
      restored = true
      if let saved = AIMPlace.scroll[name] { scroll(to: saved) }
    }
    sync()
  }

  private func sync() {
    guard let scrollView, let document = scrollView.documentView else { return }
    let clip = scrollView.contentView
    let next = (clip.bounds.minY, document.frame.height, clip.bounds.height)
    var user = false
    if abs(next.0 - offset) > 0.5, Date() >= quietUntil {
      user = true
      activity &+= 1
      // A user scroll ends chart hovers once per gesture and blocks new ones until it stops.
      if !Self.isScrolling { NotificationCenter.default.post(name: OverviewHover.endAll, object: nil) }
      Self.scrollingUntil = Date().addingTimeInterval(0.15)
    }
    if abs(next.0 - offset) > 0.1 { offset = next.0 }
    if abs(next.1 - content) > 0.1 { content = next.1 }
    if abs(next.2 - viewport) > 0.1 { viewport = next.2 }
    if !name.isEmpty { AIMPlace.scroll[name] = next.0 }
    syncScroller(in: scrollView)
    syncFades(in: scrollView)
    if user { scroller.reveal() }
  }

  /// Keeps the bar over the trailing gutter and its knob on the offset. SwiftUI can rebuild the scroll
  /// view's subviews, so the frame and parent are checked each time.
  private func syncScroller(in scrollView: NSScrollView) {
    if scroller.superview !== scrollView { scrollView.addSubview(scroller, positioned: .above, relativeTo: nil) }
    let frame = NSRect(
      x: scrollView.bounds.maxX - gutter, y: scrollView.isFlipped ? 0 : cover, width: gutter,
      height: max(scrollView.bounds.height - cover, 0))
    if scroller.frame != frame { scroller.frame = frame }
    let enabled = canScroll
    if scroller.isHidden == enabled { scroller.isHidden = !enabled }
    if scroller.isEnabled != enabled { scroller.isEnabled = enabled }
    let proportion = enabled ? min(1, viewport / content) : 1
    if abs(scroller.knobProportion - proportion) > 0.0001 { scroller.knobProportion = proportion }
    let value = travel > 0 ? min(max(offset / travel, 0), 1) : 0
    if abs(scroller.doubleValue - value) > 0.0001 { scroller.doubleValue = value }
  }

  /// Shows the top fade once the content scrolled down, and the bottom fade until it reaches the end.
  private func syncFades(in scrollView: NSScrollView) {
    guard let fadeColor else { return }
    let height = AIMScrollEdgeFade.depth
    let shows = [canScroll && offset > 0.5, canScroll && offset < travel - 0.5]
    for (fade, show) in zip(fades, shows) {
      if fade.superview !== scrollView { scrollView.addSubview(fade, positioned: .below, relativeTo: scroller) }
      if fade.color != fadeColor { fade.color = fadeColor }
      let atMinY = fade.top == scrollView.isFlipped
      let frame = NSRect(x: 0, y: atMinY ? 0 : scrollView.bounds.height - height,
                         width: scrollView.bounds.width, height: height)
      if fade.frame != frame { fade.frame = frame }
      let alpha: CGFloat = show ? 1 : 0
      guard fade.alphaValue != alpha else { continue }
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !AIMMotion.isLive {
        fade.alphaValue = alpha
      } else {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; fade.animator().alphaValue = alpha }
      }
    }
  }

  /// The bar was dragged (or its track clicked): scroll there. A click on the track jumps to the click.
  @objc private func scrollerMoved(_ sender: NSScroller) {
    switch sender.hitPart {
    case .decrementPage, .incrementPage, .knobSlot:
      guard let point = sender.window?.currentEvent?.locationInWindow else { return }
      let slot = sender.rect(for: .knobSlot)
      let free = max(1, slot.height - sender.rect(for: .knob).height)
      var fraction = (sender.convert(point, from: nil).y - slot.minY - sender.rect(for: .knob).height / 2) / free
      if !sender.isFlipped { fraction = 1 - fraction }
      scroll(to: min(max(fraction, 0), 1) * travel)
    default:
      scroll(to: sender.doubleValue * travel)
    }
  }

  func scroll(to y: CGFloat) {
    guard let scrollView, let document = scrollView.documentView else { return }
    let measuredTravel = max(0, document.frame.height - scrollView.contentView.bounds.height)
    scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, 0), measuredTravel)))
    scrollView.reflectScrolledClipView(scrollView.contentView)
  }
}

private struct AIMScrollBinder: NSViewRepresentable {
  let model: AIMScrollBarModel
  let name: String
  let gutter: CGFloat
  var fade: NSColor? = nil

  func makeNSView(context: Context) -> Probe {
    model.name = name
    model.gutter = gutter
    model.fadeColor = fade
    let view = Probe()
    view.model = model
    return view
  }

  func updateNSView(_ view: Probe, context: Context) { view.model = model }

  // A background takes its content's size; never ask Auto Layout to measure the probe.
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Probe, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions(by: .zero)
  }

  final class Probe: NSView {
    var model: AIMScrollBarModel?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      attachSoon()
    }

    // SwiftUI can place the probe under its scroll view after the window attach; attach is idempotent.
    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      attachSoon()
    }

    private func attachSoon() {
      guard window != nil else { return }
      // The scroll view exists once SwiftUI has placed the content. A run-loop block, not a
      // dispatch block, so a nested run loop (the contract checks) also runs it.
      RunLoop.main.perform(inModes: [.default, .common]) { [weak self] in
        guard let self, let scroll = self.enclosingScrollView else { return }
        MainActor.assumeIsolated { self.model?.attach(scroll) }
      }
    }
  }
}

#if AI_MANAGER_PREVIEW
/// AIMScrollView body evaluations, for the contract check that scrolling does not re-run it.
@MainActor enum AIMScrollBodyRuns { static var count = 0 }
#endif

/// A vertical scroll view without system indicators. The thin bar sits in a trailing gutter of
/// `gutter` points that is always reserved (the bar itself is hidden at rest): the caller's content
/// already leaves that margin, so the content width never changes when the bar shows or hides.
struct AIMScrollView<Content: View>: View {
  var name = ""
  var gutter: CGFloat = AIMScroller.gutter
  /// The color behind the scroll area: content fades into it over 20 pt at each edge with more content.
  var edgeFade: NSColor? = nil
  @ViewBuilder var content: Content
  // The model is not observable: this view must not re-run its body on a scroll tick.
  @State private var model = AIMScrollBarModel()
  @State private var lintClip: CGRect?
  var body: some View {
    #if AI_MANAGER_PREVIEW
    let _ = { AIMScrollBodyRuns.count += 1 }()
    #endif
    ScrollView(.vertical) {
      content.environment(\.aimAnimatesAppearance, false).environment(\.uiLintClip, lintClip)
        .environment(\.aimScrollGutter, gutter)
        .background(AIMScrollBinder(model: model, name: name, gutter: gutter, fade: edgeFade))
    }
    .uiLint(.scrollGutter(gutter))
    // `.hidden` still reserves a 17 pt legacy scroller strip beside the page; `.never` reserves none.
    .scrollIndicators(.never)
    .modifier(UILintClipReader(clip: $lintClip))
    .aimAppear()
  }
}

/// One row of items from edge to edge that scrolls sideways when there are more than fit. It takes its
/// height from the caller, shows no bar, and fades into `fill` on each side with more items.
struct AIMSideScroll<Content: View>: View {
  let fill: Color
  /// The content gets the visible width, so a short row can spread over it.
  @ViewBuilder var content: (CGFloat) -> Content
  @State private var more = (leading: false, trailing: false)
  @State private var lintClip: CGRect?

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      let space = "aim-side-scroll"
      ScrollView(.horizontal) {
        content(width)
          .frame(minWidth: width, minHeight: geometry.size.height, alignment: .leading)
          .environment(\.uiLintClip, lintClip)
          .onGeometryChange(for: [Bool].self) { proxy in
            let frame = proxy.frame(in: .named(space))
            return [frame.minX < -0.5, frame.maxX > width + 0.5]
          } action: { more = ($0[0], $0[1]) }
      }
      .coordinateSpace(.named(space))
      .scrollIndicators(.never)
      .modifier(UILintClipReader(clip: $lintClip))
      .overlay(alignment: .leading) { fade(more.leading, from: .leading, to: .trailing) }
      .overlay(alignment: .trailing) { fade(more.trailing, from: .trailing, to: .leading) }
    }
  }

  private func fade(_ shown: Bool, from: UnitPoint, to: UnitPoint) -> some View {
    LinearGradient(colors: [fill, fill.opacity(0)], startPoint: from, endPoint: to)
      .frame(width: AIMScrollEdgeFade.depth)
      .opacity(shown ? 1 : 0)
      .animation(AIMMotion.isLive ? AIMMotion.fade(0.15) : nil, value: shown)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

/// A 20 pt fade into the color behind a scroll area, on an edge with more content past it. An AppKit view
/// over the scroll view, like the bar, so it sits above the content and takes no clicks or layout space.
final class AIMScrollEdgeFade: NSView {
  static let depth: CGFloat = 20
  var color: NSColor = .clear { didSet { needsDisplay = true } }
  /// True for the top edge: the solid color sits at the top.
  var top = true { didSet { needsDisplay = true } }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) {
    let ends = [color, color.withAlphaComponent(0)]
    NSGradient(colors: top ? ends : ends.reversed())?.draw(in: bounds, angle: 90)
  }
}

/// Sheet forms share the page scroll policy; the footer remains outside the scroll host.
struct AIMSheetForm<Content: View>: View {
  @ViewBuilder var content: Content
  var body: some View {
    AIMScrollView {
      VStack(alignment: .leading, spacing: AIMTheme.sectionSpacing) { content }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AIMTheme.pageMargin)
    }
    .textFieldStyle(AIMSheetTextFieldStyle())
    .buttonStyle(AIMPushButtonStyle())
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
  }
}

struct AIMSheetTextFieldStyle: TextFieldStyle {
  @FocusState private var focused: Bool
  func _body(configuration: TextField<Self._Label>) -> some View {
    configuration.textFieldStyle(.plain).focused($focused).aimFieldChrome(focused: focused)
  }
}

// MARK: - Search field

/// The 300 pt "Search accounts…" field with a ⌘K hint.
struct AIMSearchField: View {
  @Binding var text: String
  var focus: FocusState<Bool>.Binding
  let prompt: String
  /// The VoiceOver name; it follows the prompt ("Search settings").
  var label = "Search accounts"
  /// Arrow keys: +1 for Down, -1 for Up. Without it the keys move the caret as usual.
  var onMove: ((Int) -> Void)? = nil
  var onSubmit: (() -> Void)? = nil

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").aimFont(.body).foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField(prompt, text: $text)
        .textFieldStyle(.plain)
        .aimFont(.body)
        .focused(focus)
        .onExitCommand { text = ""; focus.wrappedValue = false }
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        .onSubmit { onSubmit?() }
        .accessibilityLabel(label)
        .accessibilityIdentifier("toolbar-search")
      if text.isEmpty {
        Text("⌘K").aimText(.secondary)
          .padding(.horizontal, 6)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
          .accessibilityHidden(true).allowsHitTesting(false)
      } else {
        AIMSmallButton(grow: 6) { text = "" } label: { Image(systemName: "xmark.circle.fill").aimFont(.body) }
          .buttonStyle(.plain).foregroundStyle(.secondary)
          .help("Clear search").accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 8)
    .frame(width: AIMTheme.toolbarSearchWidth, height: AIMTheme.controlHeight)
    .background(AIMTheme.controlFill, in: shape)
    .overlay(shape.fill(focus.wrappedValue ? AIMTheme.focusTint : Color.clear).allowsHitTesting(false))
    .aimBorder(AIMTheme.controlBorder, in: shape)
    .contentShape(shape)
    // Clicking the icon, the hint, or the padding focuses the field.
    .onTapGesture { focus.wrappedValue = true }
    .uiLint(.control)
    .uiLint(.align("cards-end", .end))
  }

  private func move(_ step: Int) -> KeyPress.Result {
    guard let onMove else { return .ignored }
    onMove(step)
    return .handled
  }
}

/// The 28 pt text field of cards and sheets: a flat fill (hairline rim in light mode only), 8 pt
/// side padding, keyboard focus as a tint. Use with `.textFieldStyle(.plain)`.
struct AIMFieldChrome: ViewModifier {
  var focused = false
  var width: CGFloat? = nil

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    content
      .aimFont(.body)
      .padding(.horizontal, 8)
      .frame(width: width, height: AIMTheme.controlHeight)
      .background(AIMTheme.controlFill, in: shape)
      .overlay(shape.fill(focused ? AIMTheme.focusTint : Color.clear).allowsHitTesting(false))
      .aimBorder(AIMTheme.controlBorder, in: shape)
      .uiLint(.control)
  }
}

extension View {
  func aimFieldChrome(focused: Bool = false, width: CGFloat? = nil) -> some View {
    modifier(AIMFieldChrome(focused: focused, width: width))
  }
}

/// A pop-up menu button in the push-button look (the system pop-up draws a light rim in Dark Mode).
struct AIMPopUp<Option: Hashable>: View {
  let options: [Option]
  @Binding var selection: Option
  let accessibilityLabel: String
  /// A divider follows these options.
  var separatorAfter: Set<Option> = []
  let label: (Option) -> String

  var body: some View {
    Menu {
      ForEach(options, id: \.self) { option in
        Button { selection = option } label: {
          if option == selection {
            Label(label(option), systemImage: AIMIcon.Name.check.symbol)
          } else {
            Text(label(option))
          }
        }
        if separatorAfter.contains(option) { Divider() }
      }
    } label: {
      HStack(spacing: 6) {
        Text(label(selection))
          .help(label(selection))
        Image(systemName: "chevron.up.chevron.down").aimFont(.secondary).foregroundStyle(.secondary)
      }
    }
    .menuStyle(.button)
    .buttonStyle(AIMPushButtonStyle())
    .menuIndicator(.hidden)
    .fixedSize()
    .accessibilityLabel(accessibilityLabel)
  }
}

/// A date field in the push-button look (the system date field draws a light rim in Dark Mode).
/// It opens a calendar popover. `after` is the earliest date allowed.
struct AIMDateField: View {
  let title: String
  @Binding var selection: Date
  var after: Date? = nil
  @State private var open = false

  var body: some View {
    HStack(spacing: 6) {
      Text(title).aimText(.body).help(title)
      Button { open.toggle() } label: {
        Text(selection.formatted(date: .abbreviated, time: .omitted)).monospacedDigit()
          .help(selection.formatted(date: .long, time: .omitted))
      }
      .buttonStyle(AIMPushButtonStyle())
      .accessibilityLabel(title)
      .accessibilityValue(selection.formatted(date: .long, time: .omitted))
      .popover(isPresented: $open, arrowEdge: .bottom) {
        DatePicker(title, selection: $selection, in: (after ?? .distantPast)..., displayedComponents: .date)
          .datePickerStyle(.graphical).labelsHidden().padding(8)
      }
    }
  }
}

// MARK: - Sidebar

struct AIMVisualEffect: NSViewRepresentable {
  var material: NSVisualEffectView.Material

  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = material
    view.blendingMode = .behindWindow
    view.state = .followsWindowActiveState
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
}

/// The translucent 220 pt sidebar: the app's icon and name below the traffic lights, one row per page, and
/// Settings at the bottom. The selected page sits on a small raised card.
struct AIMSidebar: View {
  let selection: AIManagerPage
  let select: (AIManagerPage) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      brand
        .padding(.top, AIMTheme.topBarHeight)
        .padding(.bottom, 10)
      ForEach(AIManagerPage.allCases.filter { $0 != .settings }, id: \.self) { page in
        row(page)
      }
      Spacer(minLength: 0)
      row(.settings)
        .overlay(alignment: .top) { fadingLine.offset(y: -11) }
    }
    .padding([.horizontal, .bottom], 10)
    .frame(width: AIMTheme.sidebarWidth)
    .frame(maxHeight: .infinity, alignment: .top)
    .background {
      ZStack {
        AIMTheme.page
        AIMVisualEffect(material: .sidebar)
        AIMTheme.sidebarCover
      }
    }
    .overlay(alignment: .trailing) {
      AIMHairline(vertical: true)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Sidebar")
  }

  /// The traffic lights, the app icon and the page icons share one left edge, 20 pt from the window's.
  private var brand: some View {
    HStack(spacing: 10) {
      // The icon artwork has a tenth of clear space on each side: drawn larger, its tile is 36 pt.
      Image(nsImage: SwitchAbout.icon).resizable().interpolation(.high)
        .frame(width: 45, height: 45).padding(-4.5)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text("Switch").aimText(.heading)
        Text("Know your limits").aimText(.secondary)
      }
      .lineLimit(1)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 10)
    .padding(.top, 4)
    .padding(.bottom, 16)
    .overlay(alignment: .bottom) { fadingLine }
    .accessibilityElement(children: .combine)
  }

  private var fadingLine: some View {
    AIMHairline().mask {
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0), .init(color: .black, location: 0.18),
          .init(color: .black, location: 0.82), .init(color: .clear, location: 1),
        ], startPoint: .leading, endPoint: .trailing)
    }
    .allowsHitTesting(false)
  }

  private func row(_ page: AIManagerPage) -> some View {
    let selected = page == selection
    return Button { select(page) } label: {
      HStack(spacing: 10) {
        Image(systemName: page.icon.symbol).aimFont(.body)
          .foregroundStyle(selected ? AnyShapeStyle(AIMTheme.passiveIcon) : AnyShapeStyle(AIMTheme.secondaryInk))
          .frame(width: 20)
        Text(page.title).aimText(.body)
        Spacer(minLength: 0)
      }
    }
    .buttonStyle(AIMSidebarRowStyle(selected: selected))
    .accessibilityIdentifier("sidebar-\(page.rawValue)")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// A sidebar row: selection is a raised card, keyboard focus a faint fill, never an outline.
private struct AIMSidebarRowStyle: ButtonStyle {
  let selected: Bool

  func makeBody(configuration: Configuration) -> some View {
    AIMSidebarRowFace(configuration: configuration, selected: selected)
  }
}

private struct AIMSidebarRowFace: View {
  let configuration: ButtonStyleConfiguration
  let selected: Bool
  @Environment(\.isFocused) private var focused
  @State private var hovering = false

  private static let card = AIMTheme.dynamic(light: .white, dark: NSColor(hex: 0x2C2C2F))
  private static let cardEdge = AIMTheme.dynamic(
    light: NSColor(white: 0, alpha: 0.07), dark: NSColor(white: 1, alpha: 0.09))

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
    configuration.label
      .padding(.horizontal, 10)
      .frame(height: 32)
      .background {
        ZStack {
          if selected {
            shape.fill(Self.card.shadow(.drop(color: .black.opacity(0.12), radius: 1.25, y: 1)))
              .aimBorder(Self.cardEdge, in: shape)
              .transition(.identity)
          }
          shape.fill(AIMTheme.rowHover).opacity(hovering && !selected ? 1 : 0)
          shape.fill(AIMTheme.focusTint).opacity(focused ? 1 : 0)
        }
        // Only hover fades. The page swaps in one frame, so the selection fill must too; a fade
        // keeps the old row lit for the first frame of the new page.
        .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
      }
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
  }
}

struct AIMSegmentedPicker<Option: Hashable>: View {
  let options: [Option]
  @Binding var selection: Option
  let accessibilityLabel: String
  let label: (Option) -> String
  /// A fixed segment width, and a 14 pt icon before each title. Icons use the label color.
  var segmentWidth: CGFloat? = nil
  var icon: ((Option) -> AIMIcon.Name)? = nil
  @Namespace private var indicator
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// A flat segmented control for compact mutually exclusive choices: a 28 pt track with a filled
  /// selected segment (the system control draws a light rim in Dark Mode). The selected fill slides
  /// between segments; with Reduce Motion it just fades.
  var body: some View {
    let track = RoundedRectangle(cornerRadius: 7, style: .continuous)
    let segment = RoundedRectangle(cornerRadius: 5, style: .continuous)
    HStack(spacing: 2) {
      ForEach(options, id: \.self) { option in
        let selected = option == selection
        Button { withAnimation(AIMMotion.move(reduceMotion: reduceMotion)) { selection = option } } label: {
          HStack(spacing: 6) {
            if let icon {
              AIMIcon(name: icon(option)).aimFont(.body).foregroundStyle(Color.primary)
                .frame(width: 14, height: 14)
            }
            Text(label(option)).aimFont(.body).lineLimit(1).help(label(option))
          }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, segmentWidth == nil ? 12 : 0)
            .frame(width: segmentWidth, height: AIMTheme.controlHeight - 4)
            .background {
              if selected {
                segment.fill(AIMTheme.segmentSelected)
                  .aimBorder(AIMTheme.controlBorder, in: segment)
                  .matchedGeometryEffect(id: "selected", in: indicator)
              }
            }
            .contentShape(segment)
        }
        .buttonStyle(AIMSegmentFocusStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .padding(2)
    .frame(height: AIMTheme.controlHeight)
    .background(AIMTheme.segmentTrack, in: track)
    .uiLint(.control)
    .fixedSize()
    .accessibilityElement(children: .contain)
    .accessibilityLabel(accessibilityLabel)
  }
}

/// A number stepper in the field look: "−", the value with its unit, "+", split by hairlines. One 28 pt control
/// with the field fill and rim; each end dims at its limit. The value column is fixed so the control never resizes.
struct AIMStepper: View {
  @Binding var value: Int
  let range: ClosedRange<Int>
  let accessibilityLabel: String
  let label: (Int) -> String
  var valueWidth: CGFloat = 64

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    HStack(spacing: 0) {
      end("minus", "Decrease", enabled: value > range.lowerBound) { value -= 1 }
      divider
      Text(label(value)).aimFont(.body).monospacedDigit().lineLimit(1)
        .contentTransition(.numericText()).animation(AIMMotion.fade(AIMMotion.state), value: value)
        .frame(width: valueWidth).help(label(value))
      divider
      end("plus", "Increase", enabled: value < range.upperBound) { value += 1 }
    }
    .frame(height: AIMTheme.controlHeight)
    .background(AIMTheme.controlFill, in: shape)
    .aimBorder(AIMTheme.controlBorder, in: shape)
    .uiLint(.control)
    .fixedSize()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
    .accessibilityValue(label(value))
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: if value < range.upperBound { value += 1 }
      case .decrement: if value > range.lowerBound { value -= 1 }
      @unknown default: break
      }
    }
  }

  private var divider: some View {
    Rectangle().fill(AIMTheme.line).frame(width: 1, height: 16)
  }

  private func end(_ symbol: String, _ help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).aimFont(.secondary).fontWeight(.medium)
        .foregroundStyle(Color.primary.opacity(enabled ? 1 : 0.3))
        .frame(width: 30, height: AIMTheme.controlHeight).contentShape(Rectangle())
    }
    .buttonStyle(AIMSegmentFocusStyle(radius: 6)).focusEffectDisabled()
    .disabled(!enabled).help(help)
  }
}

private struct AIMSegmentFocusStyle: ButtonStyle {
  /// The corner of the shape the tint fills: a segment's, or the stepper's own edge.
  var radius: CGFloat = 5
  @Environment(\.isFocused) private var focused
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.overlay {
      RoundedRectangle(cornerRadius: radius, style: .continuous).fill(focused ? AIMTheme.focusTint : Color.clear)
        .allowsHitTesting(false)
    }
  }
}
