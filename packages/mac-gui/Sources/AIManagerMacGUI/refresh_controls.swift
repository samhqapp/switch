import AIManagerCore
import SwiftUI

/// The top row's Refresh on Home and Accounts: the icon refreshes usage and the changed chat files, and
/// the arrow beside it opens Full Refresh. The other pages show nothing here.
struct RefreshSplitButton: View {
  let model: AccountViewModel
  @ObservedObject var store: ManualRefreshStore
  let disabled: Bool
  /// The page that draws this row. A cached page keeps its own name, whatever page the window shows.
  @Environment(\.aimPageName) private var pageName
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private static let pages = [AIManagerPage.overview.rawValue, AIManagerPage.accounts.rawValue]
  private static let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

  var body: some View {
    if Self.pages.contains(pageName) {
      HStack(spacing: 0) {
        Button { Task { await model.refreshEverything() } } label: {
          // Both keep their place, so the button never changes its size.
          ZStack {
            AIMIcon(name: .refresh).aimFont(.body).opacity(store.isRunning ? 0 : 1)
              .blur(radius: store.isRunning && !reduceMotion ? 3 : 0)
            if store.isRunning { ProgressView().controlSize(.small).transition(.opacity) }
          }
          .frame(width: 16, height: 16)
          .animation(AIMMotion.isLive ? AIMMotion.fade(0.18) : nil, value: store.isRunning)
        }
        .buttonStyle(RefreshSegmentStyle(width: 34))
        .disabled(disabled || store.isRefreshingUsage)
        .help(help)
        .accessibilityLabel("Refresh")
        .accessibilityValue(store.isRunning ? "In progress" : "")
        AIMHairline(vertical: true).frame(height: 16)
        Menu {
          Button("Full Refresh") { Task { await model.refreshEverything(fullIndex: true) } }
            .disabled(disabled || store.scanning != nil)
            .help("Refresh usage and look for chat files in known locations on this Mac and connected drives")
        } label: {
          Image(systemName: "chevron.down").aimFont(.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(RefreshSegmentStyle(width: 26))
        .menuIndicator(.hidden)
        .help("More refresh options")
        .accessibilityLabel("More refresh options")
      }
      .background(Self.shape.fill(AIMTheme.controlFill))
      .aimBorder(AIMTheme.controlBorder, in: Self.shape)
      .fixedSize()
      .uiLint(.control)
    }
  }

  private var help: String {
    if store.scanning != nil || store.failure != nil { return store.summary }
    return store.isRefreshingUsage ? "Refreshing usage…" : "Refresh usage and changed chat files"
  }
}

/// One half of the split button. The whole half takes the click; the hover fill sits inside the rim.
private struct RefreshSegmentStyle: ButtonStyle {
  let width: CGFloat

  func makeBody(configuration: Configuration) -> some View {
    RefreshSegmentFace(configuration: configuration, width: width)
  }
}

private struct RefreshSegmentFace: View {
  let configuration: ButtonStyleConfiguration
  let width: CGFloat
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.isFocused) private var focused
  @State private var hovering = false

  private var fill: Color {
    guard isEnabled else { return .clear }
    if configuration.isPressed { return AIMTheme.controlPressed }
    return hovering ? AIMTheme.rowHover : focused ? AIMTheme.focusTint : .clear
  }

  var body: some View {
    configuration.label
      // A running refresh disables its button, and its spinner stays clear.
      .foregroundStyle(Color.primary.opacity(isEnabled ? 1 : 0.45))
      .frame(width: width, height: AIMTheme.controlHeight)
      .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(fill).padding(2))
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
      .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
      .animation(AIMMotion.fade(AIMMotion.hover), value: configuration.isPressed)
  }
}

/// One quiet line above Saved chats: how many chat files the last good scan found, and when. It shows
/// with no archives too. It only reads the saved counts; a scan starts from a Refresh.
struct ChatIndexLine: View {
  @ObservedObject var store: ManualRefreshStore
  @Environment(\.preparingPage) private var preparingPage

  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      Text("Chat index").aimText(.section)
      Text(store.summary).aimText(.secondary).monospacedDigit().lineLimit(1)
      Spacer(minLength: AIMTheme.rowSpacing)
      // The width of the Saved chats arrow, so the two lines share one right edge.
      ZStack {
        if store.scanning != nil {
          ProgressView().controlSize(.small)
        } else if store.needsAttention {
          AIMIcon(name: .warning).aimFont(.secondary).foregroundStyle(AIMTheme.amber)
        }
      }
      .frame(width: 12, height: 16)
    }
    .padding(.horizontal, AIMTheme.cardInset)
    .frame(height: AIMTheme.titleRowHeight)
    .contentShape(Rectangle())
    .help(store.detail)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Chat index")
    .accessibilityValue(store.summary)
    .padding(.horizontal, OverviewOpen.innerInset - AIMTheme.cardInset)
    .task(id: preparingPage) {
      if !preparingPage { await store.loadStatus() }
    }
  }
}
