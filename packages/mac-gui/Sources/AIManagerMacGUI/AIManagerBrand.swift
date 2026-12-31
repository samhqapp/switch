import AIManagerCore
import AppKit
import SwiftUI
import SwitchAppModel

@MainActor
enum AIManagerBrand {
  static let displayName = "Switch"
  static let traySize = NSSize(width: 22, height: 22)

  static func bundleDisplayName(in bundle: Bundle = .main) -> String {
    bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? displayName
  }

  /// With no appearance setting, the Dock draws the bundle icon (Assets.car), which follows the
  /// system icon style at the full Dock size. The app's own Light or Dark setting sets the matching
  /// Apple-grid image instead.
  static func installApplicationIcon(dark: Bool? = nil, in bundle: Bundle = .main) {
    guard let dark else {
      NSApp.applicationIconImage = nil
      return
    }
    let treatment = dark ? "AppIconDark" : "AppIconLight"
    if let image = image(named: treatment, extension: "png", bundle: bundle)
      ?? image(named: "AppIcon", extension: "png", bundle: bundle)
    {
      NSApp.applicationIconImage = image
    }
  }

  static func trayImage(in bundle: Bundle = .main) -> NSImage? {
    let key = (bundle.bundleURL.path + "|tray") as NSString
    if let cached = images.object(forKey: key) { return cached }
    let image = NSImage(size: traySize)
    for name in ["TrayTemplate", "TrayTemplate@2x"] {
      guard let url = resourceURL(named: name, extension: "png", bundle: bundle),
        let data = try? Data(contentsOf: url),
        let representation = NSBitmapImageRep(data: data)
      else { continue }
      representation.size = traySize
      image.addRepresentation(representation)
    }
    guard !image.representations.isEmpty else { return nil }
    image.isTemplate = true
    images.setObject(image, forKey: key)
    return image
  }

  // MARK: Official provider brand marks

  /// One provider's brand look. `file` is the brand's own artwork in `Icons/ProviderBrand/<file>.pdf`
  /// (or `.png`); `tile` is the brand's own background color, the same in both appearances; `tint`
  /// recolors a single-color mark, and nil keeps the artwork's own colors. `fillsTile` marks a full
  /// app icon that fills the tile edge to edge; any other mark sits inside the tile padding.
  struct ProviderBrand: Equatable {
    struct Pair: Equatable {
      let light: UInt32
      let dark: UInt32
    }
    let file: String
    let glyph: String?
    let tile: Pair
    let tint: Pair?
    var fillsTile = false

    /// The brand's full icon with its own background `bg`; `glyph` is the official single-color
    /// mark for dense rows, when the source has one.
    static func full(_ file: String, bg: UInt32, glyph: String? = nil) -> Self {
      .init(
        file: file, glyph: glyph, tile: .init(light: bg, dark: bg), tint: nil, fillsTile: true)
    }
    /// Multicolor mark on a fixed tile; the dense-row glyph is the official `<file>-mono` mark
    /// when the source has one.
    static func color(
      _ file: String, tile: UInt32 = 0xFFFFFF, mono: Bool = true, glyph: String? = nil
    ) -> Self {
      .init(
        file: file, glyph: glyph ?? (mono ? file + "-mono" : nil),
        tile: .init(light: tile, dark: tile), tint: nil)
    }
    /// Single-color mark on the brand's own tile color, the same in both appearances.
    static func tinted(_ file: String, mark: UInt32, tile: UInt32) -> Self {
      .init(
        file: file, glyph: file, tile: .init(light: tile, dark: tile),
        tint: .init(light: mark, dark: mark))
    }
    /// Black mark on white.
    static func mono(_ file: String) -> Self { tinted(file, mark: 0x000000, tile: 0xFFFFFF) }
  }

  /// Provider id -> brand look. Marks and sources: `Resources/Icons/ProviderBrand/BRAND-SOURCES.md`.
  /// A provider without an entry has no findable official icon and keeps its template glyph.
  static let providerBrands: [String: ProviderBrand] = [
    // Full app icons on their own background.
    "codex": .full("full-openai", bg: 0xFFFFFF, glyph: "openai"),
    "openai": .full("full-openai", bg: 0xFFFFFF, glyph: "openai"),
    "claude-code": .full("full-claude-code", bg: 0xD96F4C, glyph: "claude-mono"),
    "grok-build": .full("full-grok-build", bg: 0x050505, glyph: "grok"),
    "cursor": .full("full-cursor", bg: 0x000000, glyph: "cursor"),
    "amp": .full("full-amp", bg: 0x2C3A2A, glyph: "amp-mono"),
    "opencodego": .full("full-opencodego", bg: 0x131010, glyph: "opencode"),
    "kilo": .full("full-kilo", bg: 0xFFDD00, glyph: "kilocode"),
    "ollama": .full("full-ollama", bg: 0xFFFFFF, glyph: "ollama"),
    "groq": .full("full-groq", bg: 0xF43E01, glyph: "groq"),
    "vercel": .tinted("vercel", mark: 0xFFFFFF, tile: 0x000000),
    "v0": .full("full-v0", bg: 0x000000, glyph: "v0"),
    "elevenlabs": .full("full-elevenlabs", bg: 0xFFFFFF, glyph: "elevenlabs"),
    "poe": .full("full-poe", bg: 0x000000, glyph: "poe-mono"),
    "warp": .full("full-warp", bg: 0x000000, glyph: "warp"),
    "deepgram": .full("full-deepgram", bg: 0x0C0C0D, glyph: "deepgram-mono"),
    "gitkraken": .full("full-gitkraken", bg: 0x131322, glyph: "gitkraken-mono"),
    "jetbrains": .full("full-jetbrains", bg: 0xFFFFFF, glyph: "jetbrains"),
    "openrouter": .full("full-openrouter", bg: 0x03080A, glyph: "openrouter-mono"),
    "kimi": .full("full-kimi", bg: 0x000000, glyph: "kimi-mono"),
    "kimi-api": .full("full-kimi", bg: 0x000000, glyph: "kimi-mono"),
    "moonshot": .full("full-kimi", bg: 0x000000, glyph: "kimi-mono"),
    "minimax": .full("full-minimax", bg: 0xE3177F, glyph: "minimax-mono"),
    "tavily": .full("full-tavily", bg: 0x1F1E1E, glyph: "tavily-mono"),
    "venice": .full("full-venice", bg: 0xFFFFFF, glyph: "venice-mono"),
    "doubao": .full("full-doubao", bg: 0xCAE4FF, glyph: "doubao-mono"),
    "exa": .full("full-exa", bg: 0x1F40ED, glyph: "exa-mono"),
    "fireworks": .full("full-fireworks", bg: 0xF2F2F2, glyph: "fireworks-mono"),
    "nexus": .full("full-fireworks", bg: 0xF2F2F2, glyph: "fireworks-mono"),
    "nous": .full("full-nous", bg: 0xFFFFFF, glyph: "nousresearch"),
    "mimo": .full("full-mimo", bg: 0x000000, glyph: "xiaomimimo"),
    "devin": .full("full-devin", bg: 0x0E1015, glyph: "devin"),
    "aerostack": .full("full-aerostack", bg: 0xF7F7F7),
    "aiand": .full("full-aiand", bg: 0xFFFFFF),
    "aixy": .full("full-aixy", bg: 0x123650),
    "bifrost": .full("full-bifrost", bg: 0x40DBB6),
    "chutes": .full("full-chutes", bg: 0x121212),
    "codebuff": .full("full-codebuff", bg: 0x000000),
    "linkup": .full("full-linkup", bg: 0xFFFFFF),
    "litellm": .full("full-litellm", bg: 0x0117BE),
    "sofya": .full("full-sofya", bg: 0x0A0806),
    "synthetic": .full("full-synthetic", bg: 0xFFFFFF),
    // The brand's own mark on its tile color: the source ships no full icon, or only a transparent one.
    "azureopenai": .color("azure"), "gemini-cli": .color("gemini"),
    "antigravity-cli": .color("antigravity"), "deepseek": .color("deepseek"),
    "alibaba": .color("alibabacloud"),
    "huggingface": .color("huggingface"),
    "vertexai": .color("vertexai"), "bedrock": .color("bedrock"),
    "deepinfra": .color("deepinfra"),
    "kiro": .color("kiro", tile: 0x9046FF, mono: false),
    "ibmbob": .color("ibmbob", mono: false, glyph: "ibm-mono"),
    "devpass": .color("devpass", tile: 0x09090B, mono: false),
    "neuralwatt": .color("neuralwatt", mono: false), "xkiro": .color("xkiro", mono: false),
    "cosmic": .color("cosmic", mono: false), "pi": .color("pi", mono: false),
    "muse": .color("meta", mono: false),
    "xai": .mono("xai"),
    "zai": .tinted("zai", mark: 0xFFFFFF, tile: 0x2D2D2D), "zenmux": .mono("zenmux"),
    "windsurf": .mono("windsurf"), "copilot": .mono("githubcopilot"), "clinepass": .mono("cline"),
    "atlascloud": .mono("atlascloud"),
    "factory": .tinted("factory", mark: 0xFAFAFA, tile: 0x020202),
    "droid": .tinted("factory", mark: 0xFAFAFA, tile: 0x020202),
  ]

  static func providerBrand(for providerID: ProviderID) -> ProviderBrand? {
    providerBrands[providerID.rawValue]
  }

  private static let images = NSCache<NSString, NSImage>()

  /// What memory pressure does to the shared cache; the contract calls it.
  static func dropReclaimableImages() { images.removeAllObjects() }

  private static func decoded(_ url: URL, template: Bool) -> NSImage? {
    let key = (url.path + (template ? "|template" : "|color")) as NSString
    if let image = images.object(forKey: key) { return image }
    guard let image = NSImage(contentsOf: url) else { return nil }
    image.isTemplate = template
    images.setObject(image, forKey: key)
    return image
  }

  private static func brandPDF(_ name: String, template: Bool, in bundle: Bundle) -> NSImage? {
    // A mark whose SVG uses mask or blur filters ships as a 384-pixel PNG, since PDF export drops them.
    guard let url = ["pdf", "png"].lazy.compactMap({
      bundle.url(forResource: name, withExtension: $0, subdirectory: "Icons/ProviderBrand")
    }).first else { return nil }
    return decoded(url, template: template)
  }

  /// The official brand mark: a template for single-color marks (the tile tints it), full color
  /// otherwise. Read from disk once; lists redraw it on every selection.
  static func providerImage(for providerID: ProviderID, in bundle: Bundle = .main) -> NSImage? {
    guard let brand = providerBrand(for: providerID) else { return nil }
    return brandPDF(brand.file, template: brand.tint != nil, in: bundle)
  }

  static let providerGlyphNames: [String: String] = [
    "codex": "codex", "claude-code": "claudecode", "gemini-cli": "gemini",
    "antigravity-cli": "antigravity", "openai": "openai", "claude": "claude",
    "grok-build": "grok", "xai": "xai", "cursor": "cursor",
    "github-copilot": "githubcopilot", "copilot": "copilot", "cline": "cline",
    "windsurf": "windsurf", "opencode": "opencode", "amp": "amp", "goose": "goose",
    "deepseek": "deepseek", "qwen": "qwen", "mistral": "mistral",
    "ollama": "ollama", "perplexity": "perplexity",
  ]

  static func providerGlyph(for providerID: ProviderID, in bundle: Bundle = .main) -> NSImage? {
    guard let name = providerGlyphNames[providerID.rawValue] else { return nil }
    guard let url = bundle.url(
      forResource: name, withExtension: "png", subdirectory: "Icons/ProviderGlyphs") else { return nil }
    return decoded(url, template: true)
  }

  // MARK: Provider icons for every generic provider

  /// Provider id -> `ProviderIcon-<name>.svg` when the two differ. Other ids use their own name.
  static let providerIconAliases: [String: String] = [
    "gemini-cli": "gemini", "antigravity-cli": "antigravity", "grok-build": "grok",
    "claude-code": "claude", "github-copilot": "copilot",
    "droid": "factory",
    "kimi-api": "kimi", "moonshot": "kimi", "azureopenai": "openai",
  ]

  static func providerIconName(for providerID: ProviderID) -> String {
    providerIconAliases[providerID.rawValue] ?? providerID.rawValue
  }

  // Kept for the app's life: about 80 small icons. The reclaimable `images` cache drops every
  // entry under memory pressure, and rows would then decode from disk on each redraw.
  private static var providerIcons: [String: NSImage] = [:]

  /// Monochrome template icon for any provider id. The official mono brand mark wins, then the
  /// older glyphs, the packaged CodexBar SVG, and a monogram. Loaded once per id; callers never
  /// touch the disk on redraw.
  static func providerIcon(for providerID: ProviderID, in bundle: Bundle = .main) -> NSImage {
    let key = bundle.bundleURL.path + "|" + providerID.rawValue
    if let image = providerIcons[key] { return image }
    let name = providerIconName(for: providerID)
    let image = providerBrand(for: providerID)?.glyph.flatMap { brandPDF($0, template: true, in: bundle) }
      ?? providerGlyph(for: providerID, in: bundle)
      ?? providerGlyph(for: ProviderID(rawValue: name), in: bundle)
      ?? providerSVG(named: name, in: bundle)
      ?? monogram(for: providerID)
    providerIcons[key] = image
    return image
  }

  private static func providerSVGURL(named name: String, in bundle: Bundle) -> URL? {
    bundle.url(
      forResource: "ProviderIcon-\(name)", withExtension: "svg",
      subdirectory: "Icons/ProviderIcons")
  }

  private static func providerSVG(named name: String, in bundle: Bundle) -> NSImage? {
    guard let url = providerSVGURL(named: name, in: bundle) else { return nil }
    return decoded(url, template: true)
  }

  /// First letter in a small rounded square, drawn as a template at the glyph size.
  static func monogram(for providerID: ProviderID) -> NSImage {
    let letter = String(
      (ProviderCatalog.spec(providerID)?.name ?? providerID.rawValue).first.map { Character($0.uppercased()) }
        ?? "?")
    let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
      let box = rect.insetBy(dx: 1, dy: 1)
      let path = NSBezierPath(roundedRect: box, xRadius: 3.5, yRadius: 3.5)
      path.lineWidth = 1.2
      NSColor.black.setStroke()
      path.stroke()
      let text = NSAttributedString(
        string: letter,
        attributes: [
          .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
          .foregroundColor: NSColor.black,
        ])
      let size = text.size()
      text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
      return true
    }
    image.isTemplate = true
    return image
  }

  /// Steps of one slow breath of a refreshing provider's icon, at ten steps a second.
  static let breathSteps = 24

  /// The icon's strength at a step of the breath: full at the start and end, under half in the middle.
  static func breathAlpha(_ step: Int) -> CGFloat {
    0.7 + 0.3 * cos(2 * .pi * CGFloat(step % breathSteps) / CGFloat(breathSteps))
  }

  /// `faded` holds the icon strength of each provider being refreshed; only that icon changes.
  static func statusImage(
    groups: [[MenuBarAccountSnapshot]], showsUsed: Bool = false, in bundle: Bundle = .main,
    faded: [ProviderID: CGFloat] = [:]
  ) -> NSImage? {
    guard !groups.isEmpty else { return trayImage(in: bundle) }
    let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    let now = Date()
    let labels = groups.map { group in group.map { account in
      let label = NSMutableAttributedString(
        string: account.displayedPercentage(showsUsed: showsUsed).map { "\($0)%" } ?? "–",
        attributes: [.font: font, .foregroundColor: NSColor.black])
      // The unused-limit reminder: a half-strength " · 52h" in the same template ink.
      if let hit = account.reminder {
        label.append(NSAttributedString(
          string: " · " + UsageReminder.hoursText(until: hit.resetsAt, now: now),
          attributes: [.font: font, .foregroundColor: NSColor.black.withAlphaComponent(0.5)]))
      }
      return label
    } }
    let glyphs = groups.map { providerIcon(for: $0[0].providerID, in: bundle) }
    let strengths = groups.map { faded[$0[0].providerID] ?? 1 }
    let widths = labels.map { group in
      16 + group.reduce(0) { $0 + ceil($1.size().width) } + CGFloat(group.count - 1) * 5
    }
    let width = widths.reduce(0, +) + CGFloat(groups.count - 1) * 10
    let image = NSImage(size: NSSize(width: width, height: 22), flipped: false) { _ in
      var x: CGFloat = 0
      for index in labels.indices {
        glyphs[index].draw(in: NSRect(x: x, y: 5, width: 12, height: 12), from: .zero,
                           operation: .sourceOver, fraction: strengths[index])
        x += 16
        for label in labels[index] {
          label.draw(at: NSPoint(x: x, y: floor((22 - label.size().height) / 2)))
          x += ceil(label.size().width) + 5
        }
        x += 5
      }
      return true
    }
    image.isTemplate = true
    return image
  }

  static func acceptanceFailures(in bundle: Bundle = .main) -> [String] {
    var failures: [String] = []
    for (name, fileExtension) in [
      ("AppIcon", "icns"), ("AppIcon", "car"), ("AppIcon", "png"),
      ("AppIconLight", "png"), ("AppIconDark", "png"),
      ("SwitchMarkPixelTrace", "svg"), ("SwitchMarkMenubar", "svg"),
      ("TrayTemplate", "png"), ("TrayTemplate@2x", "png"),
    ] where resourceURL(named: name, extension: fileExtension, bundle: bundle) == nil {
      failures.append("Brand asset \(name).\(fileExtension) is unavailable")
    }
    for id in providerBrands.keys.sorted() {
      let providerID = ProviderID(rawValue: id)
      guard let brand = providerBrand(for: providerID),
        let mark = providerImage(for: providerID, in: bundle),
        mark.size.width > 0, mark.isTemplate == (brand.tint != nil)
      else {
        failures.append("Provider brand mark \(id) did not load")
        continue
      }
      if brand.fillsTile, mark.size.width != mark.size.height {
        failures.append("Provider brand icon \(id) is not square, so it cannot fill its tile")
      }
      if let glyph = brand.glyph, brandPDF(glyph, template: true, in: bundle) == nil {
        failures.append("Provider brand glyph \(glyph) for \(id) did not load")
      }
    }
    for id in providerGlyphNames.keys.sorted() {
      if providerGlyph(for: ProviderID(rawValue: id), in: bundle) == nil {
        failures.append("Provider menu glyph \(id) did not load")
      }
    }
    for name in ["AppIcon", "AppIconLight", "AppIconDark"] {
      guard let url = resourceURL(named: name, extension: "png", bundle: bundle),
        let data = try? Data(contentsOf: url),
        let representation = NSBitmapImageRep(data: data),
        representation.pixelsWide == 1024,
        representation.pixelsHigh == 1024
      else {
        failures.append("Dock brand asset \(name).png is not 1024 by 1024")
        continue
      }
    }
    guard let tray = trayImage(in: bundle) else {
      failures.append("Menu-bar brand mark did not load")
      return failures
    }
    if !tray.isTemplate { failures.append("Menu-bar brand mark is not a template image") }
    if tray.size != traySize { failures.append("Menu-bar brand mark is not 22 points") }
    let pixelWidths = Set(tray.representations.compactMap { ($0 as? NSBitmapImageRep)?.pixelsWide })
    if !pixelWidths.isSuperset(of: [22, 44]) {
      failures.append("Menu-bar brand mark is missing its native 1x or 2x representation")
    }
    return failures
  }

  private static func image(
    named name: String, extension fileExtension: String, bundle: Bundle
  ) -> NSImage? {
    guard let url = resourceURL(named: name, extension: fileExtension, bundle: bundle) else {
      return nil
    }
    return NSImage(contentsOf: url)
  }

  private static func resourceURL(
    named name: String, extension fileExtension: String, bundle: Bundle
  ) -> URL? {
    bundle.url(forResource: name, withExtension: fileExtension, subdirectory: "Icons")
      ?? bundle.url(forResource: name, withExtension: fileExtension)
  }
}

@MainActor
final class AIManagerStatusItemController: NSObject {
  var isPresent: Bool { statusItem.button?.image?.isTemplate == true }
  var isPopoverShown: Bool { popover.isShown }
  var usesPopover: Bool { statusItem.menu == nil && popover.behavior == .transient }
  var popoverContentSize: NSSize { popover.contentSize }
  var statusTitle: String {
    store.snapshot.statusAccounts.map {
      $0.displayedPercentage(showsUsed: showsUsed).map { "\($0)%" } ?? "–"
    }
      .joined(separator: " ")
  }
  var statusAccessibilityLabel: String { statusItem.button?.accessibilityLabel() ?? "" }
  /// True only while the popover shows: the SwiftUI host is made on show and freed on close.
  var hasPopoverHost: Bool { popover.contentViewController != nil }

  private let statusItem: NSStatusItem
  private let popover = NSPopover()
  private let store: MenuBarPopoverStore
  private let bundle: Bundle
  private let defaults: UserDefaults
  private var appearance: NSAppearance?
  /// What the status item last drew; an unchanged label skips the image and tooltip rebuild.
  private var statusLabelKey: String?
  private var statusGroups: [[MenuBarAccountSnapshot]] = []
  private var busyProviders: Set<ProviderID> = []
  /// Providers whose icon is breathing, with the step each one started on.
  private var breathing: [ProviderID: Int] = [:]
  private var breathStep = 0
  private var breathTimer: Timer?
  private var showsUsed: Bool { UsagePercentagePreferences.showsUsed(defaults: defaults) }
  private var dismissal: MenuBarPopoverDismissal?
  private var closeRequested = false
  private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

  init(
    bundle: Bundle = .main,
    snapshot: MenuBarSnapshot = .empty,
    defaults: UserDefaults = .standard,
    actions: MenuBarPopoverActions
  ) {
    self.bundle = bundle
    self.defaults = defaults
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    store = MenuBarPopoverStore(snapshot: snapshot, actions: actions)
    super.init()
    MenuBarBarsDialog.store = store

    popover.behavior = .transient
    popover.animates = false
    popover.delegate = self
    resizePopover()

    store.didSwitch = { [weak self] in self?.closePopover() }
    store.didRequestDismissal = { [weak self] in self?.closePopover() }
    store.didChangeLayout = { [weak self] in self?.resizePopover() }
    configureButton()
    update(snapshot: snapshot)
  }

  deinit {
    let item = statusItem
    Task { @MainActor in NSStatusBar.system.removeStatusItem(item) }
  }

  func update(snapshot: MenuBarSnapshot) {
    if snapshot != store.snapshot { store.update(snapshot: snapshot) }
    updateStatusLabel(snapshot)
    if popover.isShown {
      resizePopover()
    }
  }

  func updateAppearance(_ appearance: NSAppearance?) {
    self.appearance = appearance
    popover.appearance = appearance
    popover.contentViewController?.view.appearance = appearance
  }

  static func contentSize(
    accounts: [MenuBarAccountSnapshot],
    visibleScreenHeight: CGFloat,
    expandedID: UUID? = nil
  ) -> NSSize {
    let listHeight: CGFloat
    if !accounts.contains(where: \.showsUsage) {
      listHeight = MenuBarPopover.minimumHeight - MenuBarPopover.footerHeight
    } else {
      listHeight = MenuBarPresentation.listHeight(accounts, expandedID: expandedID)
    }
    let idealHeight = MenuBarPopover.footerHeight + listHeight
    let screenMaximum = max(MenuBarPopover.minimumHeight, floor(visibleScreenHeight * 0.80))
    let height = min(max(idealHeight, MenuBarPopover.minimumHeight), screenMaximum)
    return NSSize(width: MenuBarPopover.width, height: height)
  }

  private static let fallbackScreenHeight: CGFloat = 900
  private func resizePopover() {
    let screen = (popover.isShown ? popover.contentViewController?.view.window?.screen : nil)
      ?? statusItem.button?.window?.screen ?? NSScreen.main
    store.update(visibleScreenHeight: screen?.visibleFrame.height ?? Self.fallbackScreenHeight)
    let size = NSSize(width: MenuBarPopover.width, height: store.contentHeight)
    if popover.contentSize != size { popover.contentSize = size }
    popover.contentViewController?.view.layoutSubtreeIfNeeded()
  }

  private func configureButton() {
    guard let button = statusItem.button else { return }
    button.image = AIManagerBrand.trayImage(in: bundle)
    button.imagePosition = .imageOnly
    button.target = self
    button.action = #selector(statusItemClicked)
    button.sendAction(on: [.leftMouseUp, .rightMouseUp])
  }

  /// Right-click menu of the status item: open the app, refresh, Settings, About, Quit.
  func makeContextMenu() -> NSMenu {
    let name = AIManagerBrand.bundleDisplayName(in: bundle)
    let menu = NSMenu(title: name)
    let items: [(String, Selector, String)] = [
      ("Open \(name)", #selector(contextOpen), ""),
      ("Refresh Usage", #selector(contextRefresh), ""),
      ("Settings…", #selector(contextSettings), ","),
      ("About \(name)", #selector(contextAbout), ""),
    ]
    for (title, action, key) in items {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.target = self
      menu.addItem(item)
    }
    menu.addItem(.separator())
    let quit = NSMenuItem(title: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    quit.target = AppQuit.shared
    menu.addItem(quit)
    return menu
  }

  @objc private func contextOpen() { store.openMainWindow() }
  @objc private func contextRefresh() { Task { await store.refreshUsage() } }
  @objc private func contextSettings() { store.actions.openSettings() }
  @objc private func contextAbout() { SwitchAbout.show() }

  @objc private func statusItemClicked() {
    guard NSApp.currentEvent?.type == .rightMouseUp else {
      togglePopover()
      return
    }
    if popover.isShown { closePopover() }
    // A menu on the item makes the next click open it; remove it again right away.
    statusItem.menu = makeContextMenu()
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  /// The global shortcut opens or closes the popover like a click on the status item.
  func togglePopoverFromShortcut() { togglePopover() }

  private func updateStatusLabel(_ snapshot: MenuBarSnapshot) {
    guard let button = statusItem.button else { return }
    let applicationName = AIManagerBrand.bundleDisplayName(in: bundle)
    let accounts = snapshot.statusAccounts
    button.title = ""
    button.imagePosition = .imageOnly
    let shownServices = Set(accounts.map(\.providerID))
    let omitted = snapshot.orderedAccounts.filter {
      $0.showsUsage && snapshot.showsInTray($0)
        && (!$0.isVerified || ($0.remainingPercentage == nil && $0.reminder == nil))
        && !(snapshot.onePerService && shownServices.contains($0.providerID))
    }
    let now = Date()
    let description = (accounts + omitted).map { account in
      let quota = account.quotaUsedPercentage.map {
        UsagePercentagePreferences.label(forUsed: $0, showsUsed: showsUsed)
      } ?? (account.isVerified ? "no usage yet" : "needs sign-in")
      if !account.isVerified { return "\(account.providerID.guiName), \(account.identity), needs sign-in" }
      let reminder = account.reminder.map { ", reminder: " + UsageReminder.lineText($0, now: now) } ?? ""
      return "\(account.providerID.guiName), \(account.identity), \(quota)\(reminder)"
    }.joined(separator: "\n")
    let key = snapshot.statusAccountGroups.map { group in group.map { account in
      "\(account.providerID.rawValue) \(account.displayedPercentage(showsUsed: showsUsed).map(String.init) ?? "-") "
        + (account.reminder.map { UsageReminder.hoursText(until: $0.resetsAt, now: now) } ?? "")
    }.joined(separator: ",") }.joined(separator: "|") + "\n" + description
    guard key != statusLabelKey else { return }
    statusLabelKey = key
    statusGroups = snapshot.statusAccountGroups
    drawStatusImage()
    button.setAccessibilityLabel(
      description.isEmpty ? applicationName : applicationName + ", " + description)
  }

  private func drawStatusImage() {
    let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    statusItem.button?.image = AIManagerBrand.statusImage(
      groups: statusGroups, showsUsed: showsUsed, in: bundle,
      faded: breathing.mapValues { still ? 0.5 : AIManagerBrand.breathAlpha(breathStep - $0) })
  }

  /// Background work shows only here: the icon of the provider being refreshed fades slowly, never a
  /// window. Work shorter than 0.4 s shows nothing; Reduce Motion dims the icon and keeps it still.
  func setBusy(_ providers: Set<ProviderID>) {
    let started = providers.subtracting(busyProviders)
    busyProviders = providers
    // With no timer running, nothing else would bring a finished icon back.
    if breathTimer == nil, breathing.keys.contains(where: { !providers.contains($0) }) {
      breathing = breathing.filter { providers.contains($0.key) }
      drawStatusImage()
    }
    guard !started.isEmpty else { return }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      self?.breathe(started)
    }
  }

  private func breathe(_ providers: Set<ProviderID>) {
    let shown = Set(statusGroups.compactMap { $0.first?.providerID })
    let joining = providers.intersection(busyProviders).intersection(shown).subtracting(breathing.keys)
    guard !joining.isEmpty else { return }
    for id in joining { breathing[id] = breathStep }
    drawStatusImage()
    guard breathTimer == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.stepBreath() }
    }
    RunLoop.main.add(timer, forMode: .common)
    breathTimer = timer
  }

  /// A finished icon completes its breath first, so it never jumps back to full.
  private func stepBreath() {
    breathStep += 1
    breathing = breathing.filter {
      busyProviders.contains($0.key) || (breathStep - $0.value) % AIManagerBrand.breathSteps != 0
    }
    if breathing.isEmpty {
      breathTimer?.invalidate()
      breathTimer = nil
    }
    drawStatusImage()
  }

  #if AI_MANAGER_PREVIEW
  /// Opens the popover without a click, for Preview screenshots.
  func showPopoverForPreview() {
    if !popover.isShown { togglePopover() }
  }
  #endif

  @objc private func togglePopover() {
    if popover.isShown {
      closePopover()
      return
    }
    guard let button = statusItem.button else { return }
    installPopoverHost()
    resizePopover()
    dismissal = MenuBarPopoverDismissal(
      openedAt: ProcessInfo.processInfo.systemUptime, display: button.window?.screen?.frame)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    // On every Space, so the display that becomes active on the opening click does not drop it.
    popover.contentViewController?.view.window?.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle,
    ]
    followStatusItem()
    resizePopover()
    if PopoverRefreshPreference.isEnabled(defaults: defaults) { Task { await store.refreshUsage(automatic: true) } }
  }

  private func closePopover() {
    closeRequested = true
    popover.performClose(nil)
    closeRequested = false
  }

  /// NSPopover stays at the edge of the old display when its status item moves to another one.
  private func followStatusItem() {
    guard let anchor = statusItem.button?.window else { return }
    observe(.default, NSWindow.didMoveNotification, anchor) { controller in
      guard let button = controller.statusItem.button, let dismissal = controller.dismissal else { return }
      let display = button.window?.screen?.frame
      switch dismissal.itemMoved(to: display, at: ProcessInfo.processInfo.systemUptime) {
      case .follow:
        controller.dismissal?.display = display
        controller.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        controller.resizePopover()
      case .close: controller.closePopover()
      case .stay: break
      }
    }
    observe(
      NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification, nil
    ) { controller in
      if controller.dismissal?.isSettling(at: ProcessInfo.processInfo.systemUptime) == false {
        controller.closePopover()
      }
    }
  }

  private func observe(
    _ center: NotificationCenter, _ name: Notification.Name, _ object: Any?,
    _ run: @escaping @MainActor (AIManagerStatusItemController) -> Void
  ) {
    observers.append((center, center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if let self, self.popover.isShown { run(self) } }
    }))
  }

  /// The SwiftUI host lives only while the popover shows, so tray updates and countdown ticks
  /// lay out no hidden MenuBarRow views.
  private func installPopoverHost() {
    guard popover.contentViewController == nil else { return }
    let hostingController = NSHostingController(rootView: MenuBarPopover(store: store))
    // The store supplies the size; automatic min/ideal/max probes repeat layout on every frame.
    hostingController.sizingOptions = []
    hostingController.view.appearance = appearance
    popover.contentViewController = hostingController
    store.clockView = hostingController.view
  }
}

/// When the popover stays, follows its status item, or closes. A click in the menu bar of the display that is
/// not active makes that display active: macOS moves the item's window there and changes the Space just after
/// the popover opened, and a transient popover closed on that at once (samhqapp/sam-ui#53).
struct MenuBarPopoverDismissal {
  enum Move { case stay, follow, close }
  static let settleTime: TimeInterval = 0.5

  let openedAt: TimeInterval
  var display: CGRect?

  func isSettling(at now: TimeInterval) -> Bool { now - openedAt < Self.settleTime }

  /// `requested`: the app itself closes it. `userActs`: Esc, or a mouse button that is down outside the item.
  func mayClose(at now: TimeInterval, requested: Bool, userActs: Bool) -> Bool {
    requested || userActs || !isSettling(at: now)
  }

  /// `display` is nil while the item's window is between two displays.
  func itemMoved(to display: CGRect?, at now: TimeInterval) -> Move {
    guard let display else { return .stay }
    if isSettling(at: now) { return .follow }
    // On the same display, another app's icon came, went, or changed its width.
    return display == self.display ? .stay : .close
  }
}

extension AIManagerStatusItemController: NSPopoverDelegate {
  func popoverShouldClose(_ popover: NSPopover) -> Bool {
    guard let dismissal else { return true }
    let button = statusItem.button
    let item = button.flatMap { button in
      button.window?.convertToScreen(button.convert(button.bounds, to: nil))
    }
    let clicksOutside = NSEvent.pressedMouseButtons != 0
      && item.map { NSMouseInRect(NSEvent.mouseLocation, $0, false) } != true
    return dismissal.mayClose(
      at: ProcessInfo.processInfo.systemUptime, requested: closeRequested,
      userActs: clicksOutside || NSApp.currentEvent?.type == .keyDown)
  }

  func popoverDidClose(_ notification: Notification) {
    observers.forEach { $0.center.removeObserver($0.token) }
    observers = []
    dismissal = nil
    store.clockView = nil
    popover.contentViewController = nil
  }
}
