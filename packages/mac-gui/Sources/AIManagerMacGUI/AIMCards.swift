import AppKit
import SwiftUI

// The shared parts of the Sequoia-style window: Card, title row, column table, push buttons,
// square icon buttons, menu button, search field, tile, sidebar. Geometry is in points and
// comes from specs/product.md section 4. Every font comes from the five text roles.

extension AIMTheme {
  /// Gap between cards and from a card to its neighbours.
  static let cardGap: CGFloat = 12
  /// Inset of a card's title, column headers, rows, and separators.
  static let cardInset: CGFloat = 16
  static let titleRowHeight: CGFloat = 44
  static let rowHeight: CGFloat = 36
  /// The Accounts table: a provider header row, account rows indented under its name, and a gap
  /// between groups. The tile is 16 pt with an 8 pt gap, so the indent lines up with the name.
  static let groupHeaderHeight: CGFloat = 32
  static let groupIndent: CGFloat = 24
  static let groupGap: CGFloat = 6
  /// Tiles share the card's inset, with a 12 pt gap and a 6 pt radius.
  static let tileInset: CGFloat = 16
  static let tileGap: CGFloat = 12
  static let tileRadius: CGFloat = 6
  /// The fill of a row that spans a card, 6 pt from the card's edges.
  static let rowFillRadius = innerRadius(outer: radius, gap: 6, standard: tileRadius)
  /// The corner of a shape inside a rounded one, `gap` in from its outside edge (border included):
  /// outer minus gap, at least half of the outer. From there it eases back to its own standard
  /// corner, fully at a gap of twice the outer. Rounded to half a point.
  static func innerRadius(outer: CGFloat, gap: CGFloat, standard: CGFloat) -> CGFloat {
    let least = outer / 2
    guard gap > least else { return outer - gap }
    let away = min((gap - least) / (outer * 2 - least), 1)
    return ((least + (standard - least) * away) * 2).rounded() / 2
  }
  /// A row highlight sits this far inside its 36 pt row, above and below.
  static let highlightInset: CGFloat = 2
  /// A titled card puts its first content 14 pt below the top edge, so its last content sits 14 pt
  /// above the bottom edge. Form rows (AIMRows) end with `contentInset`; a table of 22 pt controls
  /// and a list of text-only rows add what their 36 pt rows lack.
  static let contentInset: CGFloat = 14
  static let tableEndInset: CGFloat = 7
  /// A list of text-only rows under a 28 pt header button (Recent backups): the button sits 8 pt
  /// from the top, so the last 36 pt row (text 10 pt from its bottom) takes 2 pt back to end 8 pt
  /// from the bottom edge, as the lint's top and bottom gaps must match.
  static let textRowsEndInset: CGFloat = -2
  /// Form rows under a 28 pt header control (Daily activity's period menu): the control sits 8 pt
  /// from the top, so the rows give back 6 of their 14 pt end inset.
  static let headerControlRowsEndInset: CGFloat = -6
  static let sidebarWidth: CGFloat = 220
  static let topBarHeight: CGFloat = 52
  /// Push button heights: in cards, and in table rows.
  static let controlHeight: CGFloat = 28
  static let rowControlHeight: CGFloat = 22
  /// Width shared by the disabled Default, Switch, Sign in, and Allow buttons.
  static let rowButtonWidth: CGFloat = 64

  static func dynamicColor(light: NSColor, dark: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    }
  }

  static func dynamic(light: NSColor, dark: NSColor) -> Color {
    Color(nsColor: dynamicColor(light: light, dark: dark))
  }

  /// The light grey content background (dark grey in Dark Mode).
  /// A system catalog color (underPageBackgroundColor) resolves by window context: in the installed
  /// app's window it drew a mid grey, and again under the page header a darker top band. The light
  /// page is one opaque #F6F6F6, and the dark page, cards and sidebar are opaque near-blacks.
  static let darkPageColor = NSColor(hex: 0x1A1A1C)
  static let pageColor = dynamicColor(
    light: NSColor(srgbRed: 246 / 255, green: 246 / 255, blue: 246 / 255, alpha: 1), dark: darkPageColor)
  static let page = Color(nsColor: pageColor)
  /// A main sheet: the system window color in light, the page's own color in dark.
  static let sheetColor = dynamicColor(light: .windowBackgroundColor, dark: darkPageColor)
  /// Drawn over the sidebar material: nothing in light, a solid color darker than the page in dark.
  static let sidebarCover = dynamic(light: .clear, dark: NSColor(hex: 0x131315))
  /// Secondary text: the system color in light, stronger than it in dark.
  static let secondaryInk = dynamic(light: .secondaryLabelColor, dark: NSColor(white: 1, alpha: 0.72))
  /// The date labels under a chart: the system tertiary color in light, readable in dark.
  static let axisInk = dynamic(light: .tertiaryLabelColor, dark: NSColor(white: 1, alpha: 0.62))
  static let linkColor = Color(nsColor: .linkColor)
  /// White cards in light; a little lighter than the page in dark.
  static let cardColor = dynamicColor(light: .white, dark: NSColor(hex: 0x232326))
  static let card = Color(nsColor: cardColor)
  /// One device pixel (see `aimPixel`). Dark is half the alpha of light: it keeps the look of the old half-point stroke.
  static let cardBorder = dynamic(light: NSColor(white: 0, alpha: 0.10), dark: NSColor(white: 1, alpha: 0.05))
  static let hairline = Color(nsColor: .separatorColor)
  /// Table separators stay lighter than the card border (light 6% against 10%, dark 4% against 5%).
  static let tableSeparator = dynamic(light: NSColor(white: 0, alpha: 0.06), dark: NSColor(white: 1, alpha: 0.04))
  /// The outline guide line and elbows of a provider group: fainter than a border, still readable.
  static let guideLine = dynamic(light: NSColor(white: 0, alpha: 0.13), dark: NSColor(white: 1, alpha: 0.13))
  /// Pointer hover on a row: fainter than selection.
  static let rowHover = dynamic(light: NSColor(white: 0, alpha: 0.06), dark: NSColor(white: 1, alpha: 0.07))
  static let tileFill = dynamic(light: NSColor(white: 0, alpha: 0.025), dark: NSColor(white: 1, alpha: 0.04))
  static let controlFill = dynamic(light: .white, dark: NSColor(white: 1, alpha: 0.12))
  static let controlPressed = dynamic(light: NSColor(white: 0.93, alpha: 1), dark: NSColor(white: 1, alpha: 0.2))
  /// Light mode keeps a one-pixel rim; Dark Mode controls are flat fills only.
  static let controlBorder = dynamic(light: NSColor(white: 0, alpha: 0.14), dark: .clear)
  static let primaryBorder = dynamic(light: NSColor(white: 0, alpha: 0.12), dark: .clear)
  static let controlShadow = dynamic(light: NSColor(white: 0, alpha: 0.06), dark: .clear)
  /// The track of a segmented control and the fill of its selected segment.
  static let segmentTrack = dynamic(light: NSColor(white: 0, alpha: 0.06), dark: NSColor(white: 1, alpha: 0.08))
  static let switchOff = dynamic(light: NSColor(white: 0, alpha: 0.12), dark: NSColor(white: 1, alpha: 0.18))
  static let segmentSelected = dynamic(light: .white, dark: NSColor(white: 1, alpha: 0.2))
  /// Keyboard focus: a faint fill in the control's own shape.
  static let focusTint = dynamic(light: .controlAccentColor.withAlphaComponent(0.16), dark: NSColor(white: 1, alpha: 0.08))
  static let rowHighlight = dynamic(light: .controlAccentColor.withAlphaComponent(0.12), dark: NSColor(white: 1, alpha: 0.12))
  static let sidebarSelection = dynamic(light: .controlAccentColor.withAlphaComponent(0.18), dark: NSColor(white: 1, alpha: 0.12))
  static let checkboxSelection = dynamic(light: .controlAccentColor.withAlphaComponent(0.22), dark: NSColor(white: 1, alpha: 0.12))
  static let checkedControlFill = dynamic(light: .controlAccentColor, dark: NSColor(white: 1, alpha: 0.2))
  static let passiveIcon = dynamic(light: .controlAccentColor, dark: .labelColor)
}

private struct AIMControlHeightKey: EnvironmentKey { static let defaultValue = AIMTheme.controlHeight }

extension EnvironmentValues {
  /// 28 in cards; table rows set 22.
  var aimControlHeight: CGFloat {
    get { self[AIMControlHeightKey.self] }
    set { self[AIMControlHeightKey.self] = newValue }
  }
}

// MARK: - Hairline

/// Every border and rule is exactly one device pixel: 1 pt at 1x, 0.5 pt at 2x. A 0.5 pt line at 1x
/// falls between pixels and smears, darkest at the rounded corners. Read it here and nowhere else.
extension EnvironmentValues {
  var aimPixel: CGFloat { 1 / max(displayScale, 1) }
}

private struct AIMBorder<S: InsettableShape>: ViewModifier {
  @Environment(\.aimPixel) private var pixel
  let color: Color
  let shape: S
  func body(content: Content) -> some View {
    content.overlay(shape.strokeBorder(color, lineWidth: pixel).allowsHitTesting(false))
  }
}

extension View {
  /// A one-pixel border drawn inside `shape`.
  func aimBorder<S: InsettableShape>(_ color: Color, in shape: S) -> some View {
    modifier(AIMBorder(color: color, shape: shape))
  }
}

/// A one-pixel rule: horizontal by default, vertical when `vertical` (give it a height).
struct AIMHairline: View {
  @Environment(\.aimPixel) private var pixel
  var vertical = false
  /// Fainter lines take it in the color: a view `.opacity` gets its own layer in a scroll view, and a
  /// window snapshot blends each such layer over its whole clip (15 ms on History).
  var opacity: Double = 1
  var body: some View {
    Rectangle().fill(AIMTheme.hairline.opacity(opacity))
      .frame(width: vertical ? pixel : nil, height: vertical ? nil : pixel)
      .accessibilityHidden(true)
  }
}

// MARK: - Card

/// The one card: 10 radius, 16 inset, a hairline border. The optional title row is 44 tall, with
/// the Section title on the left and a Secondary count or an accent link on the right.
struct AIMCard<Accessory: View, Content: View>: View {
  var title: String? = nil
  /// A Secondary note after the title, such as "(Claude Code)".
  var note: String? = nil
  /// A hairline between the title row and the content.
  var divider = false
  var edges = AIMCardEdges.both
  /// A well: the title and tile row share the card's 16 pt inset.
  var well = false
  /// The content scrolls to the card's edges (a list), so the even-padding check skips it.
  var scrolls = false
  /// Space under the content. A title puts the first content 14 pt below the top edge, so a card
  /// that ends in rows adds what its last row lacks (see AIMTheme.rowsEndInset and friends).
  var bottomInset: CGFloat = 1
  var accessory: Accessory
  var content: Content
  private let source: (file: StaticString, line: UInt)

  init(
    title: String? = nil, note: String? = nil, divider: Bool = false, edges: AIMCardEdges = .both,
    well: Bool = false, scrolls: Bool = false, bottomInset: CGFloat = 1,
    file: StaticString = #fileID, line: UInt = #line,
    @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.note = note
    self.divider = divider
    self.edges = edges
    self.well = well
    self.scrolls = scrolls
    self.bottomInset = bottomInset
    self.source = (file, line)
    self.accessory = accessory()
    self.content = content()
  }

  /// Names this card's lint groups, so the title row and the body edges are compared per card.
  @State private var cardID = UUID().uuidString.prefix(8).lowercased()

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: AIMTheme.radius, style: .continuous)
    VStack(alignment: .leading, spacing: 0) {
      if let title {
        HStack(spacing: AIMTheme.rowSpacing) {
          Text(title).aimText(.section).help(title).uiLint(.align("\(cardID)-start", .start))
          if let note { Text(note).aimText(.secondary).help(note) }
          Spacer(minLength: AIMTheme.rowSpacing)
          accessory.uiLint(.align("\(cardID)-end", .end))
        }
        .padding(.horizontal, AIMTheme.cardInset)
        .frame(height: AIMTheme.titleRowHeight)
        .accessibilityElement(children: .contain)
        if divider { AIMHairline() }
      }
      content
        .modifier(WellBody(well: well))
    }
    .environment(\.aimCardID, cardID)
    .padding(.bottom, bottomInset)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AIMTheme.card, in: shape)
    .clipShape(shape)
    .aimBorder(AIMTheme.cardBorder, in: shape)
    .uiLint(.card(radius: AIMTheme.radius), fill: AIMTheme.card, file: source.file, line: source.line)
    .modifier(CardScrollTag(scrolls: scrolls))
    .modifier(CardEdgeTags(edges: edges))
    .aimAppear()
  }
}

private struct CardScrollTag: ViewModifier {
  let scrolls: Bool

  @ViewBuilder func body(content: Content) -> some View {
    if scrolls { content.uiLint(.scrolls) } else { content }
  }
}

/// Which page margin a card touches. A full-width card touches both; the two cards that share a
/// row touch one each. The lint checks the edges.
enum AIMCardEdges { case both, start, end }

private struct WellBody: ViewModifier {
  let well: Bool

  @ViewBuilder func body(content: Content) -> some View {
    if well {
      content.frame(maxWidth: .infinity, alignment: .leading)
        .padding([.horizontal, .bottom], AIMTheme.tileInset)
    } else { content }
  }
}

private struct CardEdgeTags: ViewModifier {
  let edges: AIMCardEdges

  @ViewBuilder func body(content: Content) -> some View {
    switch edges {
    case .both: content.uiLint(.align("cards-start", .start)).uiLint(.align("cards-end", .end))
    case .start: content.uiLint(.align("cards-start", .start))
    case .end: content.uiLint(.align("cards-end", .end))
    }
  }
}

extension AIMCard where Accessory == EmptyView {
  init(
    title: String? = nil, note: String? = nil, divider: Bool = false, edges: AIMCardEdges = .both,
    well: Bool = false, scrolls: Bool = false, bottomInset: CGFloat = 1,
    file: StaticString = #fileID, line: UInt = #line, @ViewBuilder content: () -> Content
  ) {
    self.init(
      title: title, note: note, divider: divider, edges: edges, well: well, scrolls: scrolls,
      bottomInset: bottomInset, file: file, line: line, accessory: { EmptyView() }, content: content)
  }
}

// MARK: - Detail pages

/// An account detail: full-width cards 12 apart. The Accounts page scrolls it with the table.
struct AIMDetailPage<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    VStack(spacing: AIMTheme.cardGap) { content }
  }
}

/// A row of a card: the label (a title with an optional Secondary line) on the left, the control
/// or value on the right.
struct AIMLabeledContentStyle: LabeledContentStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(alignment: .center, spacing: AIMTheme.sectionSpacing) {
      VStack(alignment: .leading, spacing: 2) { configuration.label }
      Spacer(minLength: AIMTheme.rowSpacing)
      configuration.content
    }
  }
}

/// A switch row: the label on the left, the switch on the right.
struct AIMToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(alignment: .center, spacing: AIMTheme.sectionSpacing) {
      VStack(alignment: .leading, spacing: 2) { configuration.label }
      Spacer(minLength: AIMTheme.rowSpacing)
      Button { configuration.isOn.toggle() } label: { Color.clear }
        .buttonStyle(AIMSwitchButtonStyle(isOn: configuration.isOn))
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue(configuration.isOn ? "On" : "Off")
    .accessibilityAddTraits(.isToggle)
  }
}

/// The flat switch: a 38 x 22 capsule track with a white knob. The system switch draws a light
/// rim in Dark Mode; this one is a fill only (the hairline rim and knob shadow are light only).
private struct AIMSwitchButtonStyle: ButtonStyle {
  let isOn: Bool
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.isFocused) private var focused
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    let track = Capsule()
    ZStack(alignment: isOn ? .trailing : .leading) {
      track.fill(isOn ? Color.accentColor : AIMTheme.switchOff)
      Circle().fill(Color.white).frame(width: 18, height: 18).padding(2)
        .shadow(color: AIMTheme.controlShadow, radius: 0.5, y: 0.5)
    }
    .frame(width: 38, height: 22)
    .overlay(track.fill(focused && isEnabled ? AIMTheme.focusTint : Color.clear))
    .aimBorder(AIMTheme.controlBorder, in: track)
    .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
    .animation(reduceMotion ? nil : .easeOut(duration: AIMMotion.state), value: isOn)
    .contentShape(track)
  }
}

/// A checkbox row: a 16 pt rounded box and its label. Flat fill in Dark Mode (the system checkbox
/// draws a light rim); the box fills with the accent and a white tick when on.
struct AIMCheckboxToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Button { configuration.isOn.toggle() } label: {
      HStack(spacing: 6) {
        Color.clear.frame(width: 16, height: 16)
        configuration.label
      }
    }
    .buttonStyle(AIMCheckboxButtonStyle(isOn: configuration.isOn))
    .accessibilityValue(configuration.isOn ? "Checked" : "Unchecked")
    .accessibilityAddTraits(.isToggle)
  }
}

private struct AIMCheckboxButtonStyle: ButtonStyle {
  let isOn: Bool
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.isFocused) private var focused

  func makeBody(configuration: Configuration) -> some View {
    let box = RoundedRectangle(cornerRadius: 4, style: .continuous)
    configuration.label
      .overlay(alignment: .leading) {
        ZStack {
          box.fill(isOn ? AIMTheme.checkedControlFill : AIMTheme.controlFill)
          box.fill(focused && isEnabled ? AIMTheme.focusTint : Color.clear)
          Color.clear.aimBorder(isOn ? Color.clear : AIMTheme.controlBorder, in: box)
          if isOn {
            AIMIcon(name: .check).aimFont(.caption).fontWeight(.bold).foregroundStyle(Color.white)
          }
        }
        .frame(width: 16, height: 16)
        .opacity(configuration.isPressed ? 0.8 : 1)
      }
      .opacity(isEnabled ? 1 : 0.45)
      .contentShape(Rectangle())
  }
}

/// Lays its children out as the rows of a card: 16 inset, at least 36 tall, a hairline between.
/// The last row ends `contentInset` above the card's bottom edge whatever it holds, and without a
/// title the first row starts `contentInset` below the top edge, so top and bottom padding match.
private struct AIMRowsRoot: _VariadicView_UnaryViewRoot {
  var titled = true

  func body(children: _VariadicView.Children) -> some View {
    VStack(spacing: 0) {
      // A row keeps its identity when its neighbors come and go, so a hidden row fades out.
      ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
        let first = index == 0 && !titled, last = index == children.count - 1
        if index > 0 { AIMRowSeparator().transition(.opacity) }
        child
          .frame(maxWidth: .infinity, alignment: .leading)
          .aimBodyEdges()
          .padding(.horizontal, AIMTheme.cardInset)
          .padding(.top, first ? AIMTheme.contentInset : AIMTheme.rowSpacing)
          .padding(.bottom, last ? AIMTheme.contentInset : AIMTheme.rowSpacing)
          .frame(maxWidth: .infinity, minHeight: first || last ? 0 : AIMTheme.rowHeight, alignment: .leading)
          .transition(.opacity)
      }
    }
  }
}

struct AIMRows<Content: View>: View {
  var titled = true
  @ViewBuilder var content: Content
  var body: some View { _VariadicView.Tree(AIMRowsRoot(titled: titled)) { content } }
}

/// A titled card of rows (the card replacement for a form Section). The title row holds an
/// optional Secondary accessory on the right.
struct AIMSection<Accessory: View, Content: View>: View {
  var title: String? = nil
  var accessory: Accessory
  var content: Content
  private let source: (file: StaticString, line: UInt)
  private let bottomInset: CGFloat

  init(
    _ title: String? = nil, bottomInset: CGFloat = 0, file: StaticString = #fileID, line: UInt = #line,
    @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.bottomInset = bottomInset
    self.source = (file, line)
    self.accessory = accessory()
    self.content = content()
  }

  var body: some View {
    AIMCard(
      title: title, divider: title != nil, bottomInset: bottomInset,
      file: source.file, line: source.line, accessory: { accessory }
    ) {
      AIMRows(titled: title != nil) { content }
        .labeledContentStyle(AIMLabeledContentStyle())
        .toggleStyle(AIMToggleStyle())
    }
  }
}

extension AIMSection where Accessory == EmptyView {
  init(
    _ title: String? = nil, file: StaticString = #fileID, line: UInt = #line,
    @ViewBuilder content: () -> Content
  ) {
    self.init(title, file: file, line: line, accessory: { EmptyView() }, content: content)
  }
}

// MARK: - Tile

extension View {
  /// A tile inside a card, with its own readable content inset.
  func aimTile() -> some View {
    let shape = RoundedRectangle(cornerRadius: AIMTheme.tileRadius, style: .continuous)
    return padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(AIMTheme.tileFill, in: shape)
      .aimBorder(AIMTheme.cardBorder, in: shape)
      .uiLint(.item, .tile(radius: AIMTheme.tileRadius))
  }
}

// MARK: - Columns

/// One column of a table. Every row uses the same list, so they share widths. Tables have no
/// header row: the rows explain themselves.
struct AIMColumn: Identifiable {
  let id: String
  /// Nil is the flexible column; a table has exactly one.
  var width: CGFloat? = nil
  var alignment: Alignment = .leading
}

enum AIMColumns {
  static let gap: CGFloat = 12
  /// No Provider column (the group header says it) and no Resets column (the usage cell ends in
  /// the reset time). The account name takes the free width.
  static let accounts: [AIMColumn] = [
    AIMColumn(id: "account"),
    AIMColumn(id: "usage", width: 340),
    AIMColumn(id: "actions", width: AIMTheme.rowButtonWidth + 8 + AIMTheme.rowControlHeight),
  ]
}

extension View {
  /// Gives a cell its column's width and alignment, and tags it for the lint's column groups.
  @ViewBuilder func aimColumn(_ column: AIMColumn, group: String) -> some View {
    if let width = column.width {
      frame(width: width, alignment: column.alignment)
        .uiLint(.align("\(group)-col-\(column.id)", column.alignment == .trailing ? .end : .start))
    } else {
      frame(maxWidth: .infinity, alignment: column.alignment)
        .uiLint(.align("\(group)-col-\(column.id)", column.alignment == .trailing ? .end : .start))
    }
  }
}

/// A neutral placeholder that keeps its frame in both appearances and under Reduce Motion.
struct AIMSkeleton: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.07))
      .overlay {
        if !reduceMotion {
          TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            GeometryReader { geometry in
              let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
              LinearGradient(colors: [.clear, .primary.opacity(0.06), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: geometry.size.width)
                .offset(x: geometry.size.width * (phase * 3 - 1.5))
            }
          }
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 4))
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .uiLint(.item)
  }
}

/// Loading rows inside an `AIMSection`: each line is one section row, so the section's own row
/// insets and separators apply, as they do for the rows that replace them.
struct AIMSectionLoadingRows: View {
  var count = 3

  var body: some View {
    ForEach(0..<count, id: \.self) { _ in
      AIMLoadingLine().accessibilityElement(children: .ignore).accessibilityLabel("Loading")
    }
  }
}

private struct AIMLoadingLine: View {
  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      AIMSkeleton().frame(width: 20, height: 20)
      VStack(alignment: .leading, spacing: 4) {
        AIMSkeleton().frame(maxWidth: 160).frame(height: 10)
        AIMSkeleton().frame(maxWidth: 110).frame(height: 8)
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      AIMSkeleton().frame(width: 70, height: 10)
    }
  }
}

struct AIMLoadingRows: View {
  var count = 3
  var rowHeight = AIMTheme.rowHeight
  var indent: CGFloat = 0

  var body: some View {
    VStack(spacing: 0) {
      ForEach(0..<count, id: \.self) { _ in
        AIMLoadingLine()
          .padding(.leading, AIMTheme.cardInset + indent)
          .padding(.trailing, AIMTheme.cardInset)
          .frame(height: rowHeight)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Loading")
  }
}

/// One 36 pt table row on the card's 16 inset. A highlight sits 6 in from the card edge, so its
/// corner follows the card's (`rowFillRadius`). Selection, hover, and keyboard focus are fills that fade in and out, never outlines.
struct AIMTableRow<Content: View>: View {
  var highlighted = false
  /// Keyboard focus: a fainter fill in the same shape. Selection is a fill, never an outline.
  var focused = false
  /// Draws the hover fill without a pointer, for Preview screenshots.
  var previewHovering = false
  /// Extra leading space for rows under a group header. The highlight then starts 8 pt left of the
  /// content and ends 8 pt right of it, instead of 6 pt from the card edges.
  var indent: CGFloat = 0
  /// The account this row shows. The table owns the pointer (`AccountsRowHover`), so a row has no
  /// hover site of its own; its fill reads the hovered id in a tiny view.
  var hoverID: UUID? = nil
  @ViewBuilder var content: Content
  @Environment(\.aimScrollGutter) private var scrollGutter

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: AIMTheme.rowFillRadius, style: .continuous)
    let wash = indent > 0 ? AIMTheme.cardInset - 8 : 6
    // In a scroll area the fill ends 6 pt before the overlay bar strip; the content moves in with it.
    let trailingWash = scrollGutter > 0 ? max(wash, scrollGutter + 6) : wash
    HStack(spacing: AIMColumns.gap) { content }
      .padding(.leading, AIMTheme.cardInset + indent)
      .padding(.trailing, AIMTheme.cardInset + trailingWash - wash)
      .frame(height: AIMTheme.rowHeight)
      .frame(maxWidth: .infinity)
      .background(alignment: .center) {
        ZStack {
          AIMRowHoverFill(id: hoverID, preview: previewHovering, highlighted: highlighted)
          shape.fill(AIMTheme.focusTint).opacity(focused && !highlighted ? 1 : 0)
          shape.fill(AIMTheme.rowHighlight).opacity(highlighted ? 1 : 0)
        }
        .uiLint(.highlight)
        .padding(.leading, wash + indent)
        .padding(.trailing, trailingWash)
        .padding(.vertical, AIMTheme.highlightInset)
        .animation(AIMMotion.fade(AIMMotion.hover), value: highlighted)
        .allowsHitTesting(false)
      }
      .contentShape(Rectangle())
      .environment(\.aimControlHeight, AIMTheme.rowControlHeight)
  }
}

/// The hover fill of a table row: on while the table's pointer is over this row.
private struct AIMRowHoverFill: View {
  let id: UUID?
  let preview: Bool
  let highlighted: Bool
  @Environment(AccountsRowHover.self) private var hover: AccountsRowHover?

  var body: some View {
    let hovering = preview || (id != nil && hover?.hoveredID == id)
    RoundedRectangle(cornerRadius: AIMTheme.rowFillRadius, style: .continuous)
      .fill(AIMTheme.rowHover).opacity(hovering && !highlighted ? 1 : 0)
      .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
  }
}

/// A lighter-than-border rule between rows, on the 16 inset (`indent` moves its start in).
struct AIMRowSeparator: View {
  @Environment(\.aimPixel) private var pixel
  var indent: CGFloat = 0
  var body: some View {
    Rectangle().fill(AIMTheme.tableSeparator).frame(height: pixel)
      .padding(.leading, AIMTheme.cardInset + indent)
      .padding(.trailing, AIMTheme.cardInset)
      .accessibilityHidden(true)
  }
}

// MARK: - Buttons

/// The Sequoia push button: a 28 pt tall (22 in table rows) rounded rectangle with Body text.
/// Prominent is the accent fill.
struct AIMPushButtonStyle: ButtonStyle {
  var prominent = false
  /// A destructive action: red text on the normal face.
  var danger = false
  var square = false
  /// A fixed width, so a table row's Switch button matches the disabled Default button.
  var width: CGFloat? = nil

  func makeBody(configuration: Configuration) -> some View {
    AIMPushButtonFace(configuration: configuration, prominent: prominent, danger: danger, square: square, width: width)
  }
}

/// The button's face. It owns the hover state, so the fill fades in and out and a press dims and
/// shrinks it a little (the shrink is skipped with Reduce Motion).
private struct AIMPushButtonFace: View {
  let configuration: ButtonStyleConfiguration
  let prominent: Bool
  let danger: Bool
  let square: Bool
  let width: CGFloat?
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.isFocused) private var focused
  @Environment(\.aimControlHeight) private var height
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovering = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    let pressed = configuration.isPressed
    // A disabled button dims each part, not the whole face: a group opacity makes Core Animation
    // draw the face through an offscreen layer as large as the card (9 rows cost about 40 ms).
    let dim = isEnabled ? 1.0 : 0.45
    configuration.label
      .labelStyle(AIMButtonLabelStyle())
      .aimFont(.body)
      .foregroundStyle((prominent ? Color.white : danger ? AIMTheme.red : Color.primary).opacity(dim))
      .lineLimit(1)
      .padding(.horizontal, square ? 0 : (height < AIMTheme.controlHeight ? 10 : 12))
      .frame(width: square ? height : width, height: height)
      .background(shape.fill(fill(pressed: pressed).opacity(dim)))
      .overlay(shape.fill(focused && isEnabled ? AIMTheme.focusTint : Color.clear))
      .overlay(shape.fill(hovering && isEnabled && !pressed ? hoverTint : Color.clear))
      // The rim is light-mode only; Dark Mode controls are flat fills. No drop shadow: a half-point
      // blur falls between pixels at 1x and smears the edge.
      .aimBorder((prominent ? AIMTheme.primaryBorder : AIMTheme.controlBorder).opacity(dim), in: shape)
      .contentShape(shape)
      .uiLint(.control)
      .onHover { hovering = $0 }
      .scaleEffect(AIMMotion.scale(pressed: pressed && isEnabled, reduceMotion: reduceMotion))
      .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
      .animation(AIMMotion.fade(AIMMotion.hover), value: pressed)
  }

  private var hoverTint: Color { prominent ? Color.white.opacity(0.14) : AIMTheme.rowHover }

  private func fill(pressed: Bool) -> Color {
    if prominent { return Color.accentColor.opacity(pressed ? 0.8 : 1) }
    return pressed ? AIMTheme.controlPressed : AIMTheme.controlFill
  }
}

extension View {
  /// A borderless icon-only button: a faint fill fades in on hover, and a press dims and shrinks it.
  /// The whole fill takes the click. It reaches past the icon, and the padding that keeps the layout
  /// comes off outside the button, because a button takes no clicks outside its label's own frame.
  func aimIconButton() -> some View {
    buttonStyle(AIMIconButtonStyle()).padding(-AIMIconButtonStyle.reach)
  }
}

private struct AIMIconButtonStyle: ButtonStyle {
  /// How far the fill reaches past the icon on each side.
  static let reach: CGFloat = 4

  func makeBody(configuration: Configuration) -> some View {
    AIMIconButtonFace(configuration: configuration)
  }
}

private struct AIMIconButtonFace: View {
  let configuration: ButtonStyleConfiguration
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.isFocused) private var focused
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovering = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    let pressed = configuration.isPressed
    configuration.label
      .padding(AIMIconButtonStyle.reach)
      .background(shape.fill(hovering && isEnabled ? AIMTheme.rowHover : (focused && isEnabled ? AIMTheme.focusTint : Color.clear)))
      .opacity(pressed ? 0.7 : 1)
      .contentShape(shape)
      .onHover { hovering = $0 }
      .scaleEffect(AIMMotion.scale(pressed: pressed && isEnabled, reduceMotion: reduceMotion))
      .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
      .animation(AIMMotion.fade(AIMMotion.hover), value: pressed)
  }
}

/// An icon and a title 6 pt apart, the same in every button.
struct AIMButtonLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 6) {
      configuration.icon
      configuration.title
    }
  }
}

/// A square icon-only menu button.
struct AIMIconMenu<Items: View>: View {
  let icon: AIMIcon.Name
  let label: String
  @ViewBuilder var items: Items

  var body: some View {
    Menu { items } label: { AIMIcon(name: icon) }
      .menuStyle(.button)
      .buttonStyle(AIMPushButtonStyle(square: true))
      .menuIndicator(.hidden)
      .fixedSize()
      .help(label)
      .accessibilityLabel(label)
  }
}
