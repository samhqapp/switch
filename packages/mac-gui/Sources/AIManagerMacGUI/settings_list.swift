import AppKit
import SwiftUI

// The Settings list: one row per category with its current value. A click opens the category.

enum SettingsCategory: String, CaseIterable {
  case general, appearance, menuBar
  case accounts, autoSwitch, notifications
  case backup, data

  /// Holds the open category; empty shows the list. Older versions saved their chosen tab here.
  static let key = "settingsTab"
  static let groups: [[SettingsCategory]] = [
    [.general, .appearance, .menuBar], [.accounts, .autoSwitch, .notifications], [.backup, .data],
  ]

  init?(stored: String) {
    // "advanced" was the tab that held the data folders and Reset.
    // Backup and cleanup lives in Utilities, so it never opens here.
    guard let category = SettingsCategory(rawValue: stored == "advanced" ? "data" : stored),
          category != .backup else { return nil }
    self = category
  }

  var title: String {
    switch self {
    case .general: "General"
    case .appearance: "Appearance"
    case .menuBar: "Menu bar"
    case .accounts: "Accounts"
    case .autoSwitch: "Auto switch"
    case .notifications: "Notifications"
    case .backup: "Backup and cleanup"
    case .data: "Data folders"
    }
  }

  fileprivate var symbol: String {
    switch self {
    case .general: "slider.horizontal.3"
    case .appearance: "circle.lefthalf.filled"
    case .menuBar: "menubar.rectangle"
    case .accounts: "person.2"
    case .autoSwitch: "arrow.left.arrow.right"
    case .notifications: "bell"
    case .backup: "archivebox"
    case .data: "folder"
    }
  }

  /// The picked "Soft" colors: each original color with 16% gray mixed in, a little deeper in Dark Mode.
  fileprivate var tint: Color {
    let (light, dark): (UInt32, UInt32) = switch self {
    case .general: (0x8c8c90, 0x8a8a8e)
    case .appearance: (0x68686b, 0x666668)
    case .menuBar: (0x2d7eec, 0x2a7ce9)
    case .accounts: (0x469d58, 0x439a56)
    case .autoSwitch: (0xd97634, 0xd67431)
    case .notifications: (0xed5143, 0xeb4e41)
    case .backup: (0x6265d7, 0x6063d4)
    case .data: (0x418ec4, 0x3f8bc1)
    }
    return AIMTheme.dynamic(light: NSColor(hex: light), dark: NSColor(hex: dark))
  }
}

extension View {
  /// The centered Settings column.
  func settingsColumn() -> some View { frame(maxWidth: 720) }
}

struct SettingsCategoryList: View {
  let value: (SettingsCategory) -> String
  let open: (SettingsCategory) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("Settings").aimText(.title)
        .accessibilityAddTraits(.isHeader)
        .padding(.leading, 14)
        .frame(height: 36)
        .padding(.bottom, -6)
      ForEach(SettingsCategory.groups, id: \.self) { group in
        AIMCard(bottomInset: 0) {
          VStack(spacing: 0) {
            ForEach(group, id: \.self) { category in
              SettingsCategoryRow(category: category, value: value(category)) { open(category) }
                .overlay(alignment: .top) {
                  if category != group.first {
                    AIMHairline().padding(.leading, 50).padding(.trailing, 10).allowsHitTesting(false)
                  }
                }
            }
          }
          .padding(SettingsCategoryRow.inset)
        }
      }
    }
  }
}

private struct SettingsCategoryRow: View {
  /// From the card's edge to the row's fill.
  static let inset: CGFloat = 4
  let category: SettingsCategory
  let value: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        SettingsIconTile(category: category)
        Text(category.title).aimText(.label).lineLimit(1)
        Spacer(minLength: 12)
        Text(value).aimText(.help).lineLimit(1).truncationMode(.tail).help(value)
        AIMIcon(name: .chevron).aimFont(.secondary).foregroundStyle(.secondary)
      }
      .padding(.horizontal, 10)
      .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(SettingsRowButtonStyle(
      radius: AIMTheme.innerRadius(outer: AIMTheme.radius, gap: Self.inset, standard: AIMTheme.tileRadius)))
    .accessibilityLabel(category.title)
    .accessibilityValue(value)
  }
}

/// The title row of an open category: back on the left, the name in the center.
struct SettingsCategoryHeader: View {
  let title: String
  let back: () -> Void

  var body: some View {
    ZStack {
      Text(title).aimText(.title).lineLimit(1).accessibilityAddTraits(.isHeader)
      HStack {
        Button(action: back) {
          HStack(spacing: 5) {
            Image(systemName: "chevron.left").aimFont(.body).fontWeight(.medium).accessibilityHidden(true)
            Text("Settings").aimFont(.label)
          }
          .foregroundStyle(AIMTheme.blue)
          .padding(.leading, 6)
          .padding(.trailing, 10)
          .frame(height: 28)
        }
        .buttonStyle(SettingsRowButtonStyle())
        .accessibilityLabel("Back to Settings")
        Spacer()
      }
    }
    .frame(height: 36)
  }
}

/// A soft fill for hover, press, and keyboard focus.
private struct SettingsRowButtonStyle: ButtonStyle {
  var radius: CGFloat = 7

  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, radius: radius) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    let radius: CGFloat
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
      configuration.label
        .background {
          ZStack {
            shape.fill(focused ? AIMTheme.focusTint : Color.clear)
            shape.fill(hovering || configuration.isPressed ? AIMTheme.rowHover : Color.clear)
            shape.fill(configuration.isPressed ? AIMTheme.rowHover : Color.clear)
          }
        }
        .contentShape(shape)
        .background { AIMCopyCursor(enabled: true).allowsHitTesting(false) }
        .onHover { hovering = $0 }
        .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
        .focusEffectDisabled()
    }
  }
}

/// The 28 pt icon: a soft color, light from the top, faint film grain, and a clean white glyph above the grain.
private struct SettingsIconTile: View {
  let category: SettingsCategory
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
    ZStack {
      shape.fill(category.tint)
      shape.fill(LinearGradient(
        stops: [
          .init(color: .white.opacity(0.10), location: 0),
          .init(color: .white.opacity(0), location: 0.55),
          .init(color: .black.opacity(0.05), location: 1),
        ],
        startPoint: .top, endPoint: .bottom))
      if let grain = Self.grain {
        Image(decorative: grain, scale: 2).clipShape(shape).blendMode(.softLight).opacity(0.10)
      }
      Image(systemName: category.symbol).aimFont(.label).fontWeight(.medium).foregroundStyle(Color.white)
    }
    .frame(width: 28, height: 28)
    .compositingGroup()
    .aimBorder(Color.white.opacity(scheme == .dark ? 0.10 : 0), in: shape)
    .accessibilityHidden(true)
  }

  /// Low-contrast gray noise at 2x, drawn once from a fixed seed and shared by every tile.
  private static let grain: CGImage? = {
    let side = 56
    var seed: UInt32 = 4
    func next() -> Int {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      return Int(seed >> 24)
    }
    let pixels = (0..<side * side).map { _ in UInt8((next() + next() + next()) / 3) }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(
      width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }()
}

/// Returns the page to its top when `place` changes. The list and its categories share one scroll view,
/// because a new one would rebuild the search field above it and drop its focus.
struct SettingsScrollReset: NSViewRepresentable {
  let place: String

  final class ResetView: NSView {
    var place: String?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  func makeNSView(context: Context) -> ResetView {
    let view = ResetView()
    view.place = place
    return view
  }

  func updateNSView(_ view: ResetView, context: Context) {
    guard view.place != place else { return }
    view.place = place
    // After this update, so the page already has its new height.
    DispatchQueue.main.async { [weak view] in
      guard let scroll = view?.enclosingScrollView, let page = scroll.documentView else { return }
      let clip = scroll.contentView
      let top = page.isFlipped ? 0 : max(0, page.frame.height - clip.bounds.height)
      clip.scroll(to: NSPoint(x: clip.bounds.minX, y: top))
      scroll.reflectScrolledClipView(clip)
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ResetView, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions(by: .zero)
  }
}
