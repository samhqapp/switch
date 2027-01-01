import AIManagerCore
import SwiftUI

/// What the bottom sheet over the storage report shows.
enum StorageSheet: String {
  case cleanup = "Clean up"
  case trash = "Trash"
  case backup = "Backups"
}

/// The bottom sheet's frame: from the sidebar to the right edge, with the close chevron in the
/// middle of its top strip. The caller sets the height.
struct StorageSheetPanel<Accessory: View, Content: View>: View {
  let title: String
  /// The scroll place to remember for this content.
  let scrollName: String?
  let close: () -> Void
  @ViewBuilder var accessory: Accessory
  @ViewBuilder var content: Content

  /// Cleanup names its tool in its own header, so a second title above it would only repeat.
  private var showsTitle: Bool { title != StorageSheet.cleanup.rawValue }

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        HStack {
          if showsTitle { Text(title).aimText(.section) }
          Spacer(minLength: StorageCloseButton.size.width)
          accessory
        }
        .padding(.horizontal, AIMTheme.pageMargin)
        StorageCloseButton(action: close)
      }
      .frame(height: StorageCloseButton.size.height)
      if let scrollName {
        AIMAppKitPage(name: scrollName) {
          content
            .padding([.horizontal, .bottom], AIMTheme.pageMargin)
            .padding(.top, 8)
        }
      } else {
        // The file browser scrolls its columns independently within the available height.
        content
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(AIMTheme.page)
    .clipped()
    // Square and edge to edge: only the top needs a line, the other sides run into the window.
    .overlay(alignment: .top) { AIMHairline().allowsHitTesting(false) }
    .background(Rectangle().fill(AIMTheme.page).shadow(color: .black.opacity(0.14), radius: 14, y: -4))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(title)
  }
}

/// The wide, rounded chevron that closes the sheet. It nudges down twice the first time a sheet
/// opens after launch, to show that it can be pushed down.
struct StorageCloseButton: View {
  static let size = CGSize(width: 160, height: 44)
  @MainActor private static var hasNudged = false

  /// Narrower where other controls share the row.
  var width = StorageCloseButton.size.width
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var nudge = 0

  var body: some View {
    Button(action: action) {
      StorageChevron()
        .stroke(style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
        .frame(width: 44, height: 14)
        .keyframeAnimator(initialValue: CGFloat(0), trigger: nudge) { view, offset in
          view.offset(y: offset)
        } keyframes: { _ in
          KeyframeTrack {
            LinearKeyframe(0, duration: 0.5)
            CubicKeyframe(4, duration: 0.3)
            CubicKeyframe(0, duration: 0.3)
            CubicKeyframe(4, duration: 0.3)
            CubicKeyframe(0, duration: 0.3)
          }
        }
    }
    .buttonStyle(StorageCloseStyle(width: width))
    .keyboardShortcut(.cancelAction)
    .help("Close")
    .accessibilityLabel("Close")
    .onAppear {
      guard AIMMotion.isLive, !reduceMotion, !Self.hasNudged else { return }
      Self.hasNudged = true
      nudge += 1
    }
  }
}

private struct StorageCloseStyle: ButtonStyle {
  let width: CGFloat

  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, width: width) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    let width: CGFloat
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
      let active = hovering || focused || configuration.isPressed
      configuration.label
        .foregroundStyle(Color.secondary)
        .opacity(active ? 1 : 0.55)
        .offset(y: reduceMotion || !active ? 0 : (configuration.isPressed ? 5 : 3))
        .frame(width: width, height: StorageCloseButton.size.height)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(AIMMotion.fade(AIMMotion.hover), value: active)
        .animation(AIMMotion.fade(AIMMotion.hover), value: configuration.isPressed)
    }
  }
}

/// A shallow chevron with a soft middle, drawn in a 44 x 14 box.
private struct StorageChevron: Shape {
  func path(in rect: CGRect) -> Path {
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: rect.minX + x / 44 * rect.width, y: rect.minY + y / 14 * rect.height)
    }
    var path = Path()
    path.move(to: point(5, 4))
    path.addQuadCurve(to: point(22, 9.5), control: point(20, 9.5))
    path.addQuadCurve(to: point(39, 4), control: point(24, 9.5))
    return path
  }
}
