import AIManagerCore
import AppKit
import SwiftUI

/// What the top of an app sheet shows: the account's provider mark, or the Switch icon.
enum AIMSheetIcon {
  case provider(ProviderID)
  case app
}

/// The app's own small dialog (owner pick E1): the icon and name on top, the body (a big field or a
/// message), then Cancel and the action. Return runs the action (Cancel on a danger sheet), Esc cancels. The sheet is at most
/// 90% of the main window's height; the top and the buttons stay, and only the body scrolls.
struct AIMAppSheet<Content: View>: View {
  let icon: AIMSheetIcon
  let title: String
  var subtitle: String? = nil
  var actionTitle: String
  var tone: ButtonTone = .primary
  var actionDisabled = false
  /// Return presses Cancel instead of the action (the Droid confirms keep their safe default).
  var returnCancels = false
  let action: () -> Void
  let cancel: () -> Void
  @ViewBuilder var content: Content

  static var width: CGFloat { 400 }
  /// A danger action (delete, remove for good, reset) never takes Return; Return presses Cancel.
  static func returnPressesCancel(tone: ButtonTone, returnCancels: Bool) -> Bool {
    returnCancels || tone == .danger
  }
  /// 90% of the main window, so the sheet never runs past the window's bottom edge.
  @MainActor static var maxHeight: CGFloat {
    let window = NSApp.windows.first { $0 is AIManagerWindow && $0.isVisible } ?? NSApp.mainWindow
    return (window?.frame.height ?? 800) * 0.9
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        iconView
        VStack(alignment: .leading, spacing: 2) {
          Text(title).aimText(.heading).lineLimit(2).fixedSize(horizontal: false, vertical: true)
          if let subtitle { Text(subtitle).aimText(.help).lineLimit(1) }
        }
      }
      .padding([.horizontal, .top], AIMTheme.pageMargin)
      ViewThatFits(in: .vertical) {
        bodyContent
        AIMScrollView { bodyContent }
      }
      HStack(spacing: AIMTheme.rowSpacing) {
        Spacer()
        if Self.returnPressesCancel(tone: tone, returnCancels: returnCancels) {
          AIMButton(title: "Cancel", action: cancel).keyboardShortcut(.defaultAction)
          AIMButton(title: actionTitle, tone: tone, disabled: actionDisabled, action: action)
        } else {
          AIMButton(title: "Cancel", action: cancel).keyboardShortcut(.cancelAction)
          AIMButton(title: actionTitle, tone: tone, disabled: actionDisabled, action: action)
            .keyboardShortcut(.defaultAction)
        }
      }
      .padding([.horizontal, .bottom], AIMTheme.pageMargin)
    }
    .frame(width: Self.width, alignment: .leading)
    .frame(maxHeight: Self.maxHeight)
    .background(AIMTheme.card)
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .onExitCommand(perform: cancel)
  }

  private var bodyContent: some View {
    VStack(alignment: .leading, spacing: 8) { content }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, AIMTheme.pageMargin)
      .padding(.vertical, AIMTheme.sectionSpacing)
  }

  @ViewBuilder private var iconView: some View {
    switch icon {
    case .provider(let id): ProviderMark(providerID: id, size: 36)
    case .app: Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
    }
  }
}

/// The sheet's message: Body text that wraps.
struct AIMSheetMessage: View {
  let text: String
  var body: some View {
    Text(text).aimText(.body).fixedSize(horizontal: false, vertical: true)
  }
}

/// The sheet's big rounded field: Label text, 34 tall. It takes focus when the sheet opens, with a
/// tint and an accent edge instead of a focus ring. Return submits.
struct AIMSheetField: View {
  let title: String
  @Binding var text: String
  var prompt = ""
  let submit: () -> Void
  @FocusState private var focused: Bool

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    TextField(title, text: $text, prompt: Text(prompt))
      .textFieldStyle(.plain)
      .aimFont(.label)
      .focused($focused)
      .focusEffectDisabled()
      .onSubmit(submit)
      .padding(.horizontal, 10)
      .frame(height: 34)
      .background(AIMTheme.controlFill, in: shape)
      .overlay(shape.fill(focused ? AIMTheme.focusTint : Color.clear).allowsHitTesting(false))
      .overlay(shape.strokeBorder(focused ? Color.accentColor.opacity(0.55) : AIMTheme.controlBorder, lineWidth: 1)
        .allowsHitTesting(false))
      .accessibilityLabel(title)
      // A sheet's field gets no focus by itself on macOS: ask once the sheet is up.
      .task {
        try? await Task.sleep(for: .milliseconds(50))
        focused = true
      }
  }
}

/// The sheet's help line under a field: Help text, darker than Secondary.
struct AIMSheetHelp: View {
  let text: String
  var body: some View {
    Text(text).aimText(.help).fixedSize(horizontal: false, vertical: true)
  }
}

/// Shows an app sheet from code that waits for a yes or no (the Droid confirms run inside account work).
/// It attaches to the visible main window, or to the sheet already on it, such as Add Account.
@MainActor
enum AIMAppSheetPresenter {
  /// Nil when no main window is open; the caller then uses a standard alert.
  static func confirm(message: String, action: String, providerID: ProviderID) async -> Bool? {
    guard var parent = NSApp.windows.first(where: { $0 is AIManagerWindow && $0.isVisible }) else { return nil }
    while let sheet = parent.attachedSheet { parent = sheet }
    return await confirm(on: parent, message: message, action: action, providerID: providerID)
  }

  /// The answer comes back exactly once. Any other way the sheet or its window goes away (⌘W, the window
  /// closing, the sheet ending from outside) answers no, so the waiting account work always resumes.
  static func confirm(on host: NSWindow, message: String, action: String, providerID: ProviderID) async -> Bool {
    await withCheckedContinuation { continuation in
      let state = SheetAnswer(host: host, continuation: continuation)
      let view = AIMAppSheet(
        icon: .provider(providerID), title: providerID.guiName, actionTitle: action, returnCancels: true,
        action: { state.answer(true) }, cancel: { state.answer(false) }
      ) {
        AIMSheetMessage(text: message)
      }
      let controller = NSHostingController(rootView: view)
      controller.sizingOptions = .preferredContentSize
      let window = NSWindow(contentViewController: controller)
      window.styleMask = [.titled, .fullSizeContentView]
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      state.sheet = window
      state.observe()
      host.beginSheet(window)
    }
  }

  @MainActor
  private final class SheetAnswer {
    let host: NSWindow
    var sheet: NSWindow?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var observers: [NSObjectProtocol] = []

    init(host: NSWindow, continuation: CheckedContinuation<Bool, Never>) {
      self.host = host
      self.continuation = continuation
    }

    /// The sheet, its host, or any window under the host (the main window under Add Account) closing
    /// answers no, and so does the sheet ending from outside.
    func observe() {
      let center = NotificationCenter.default
      observers = [
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] note in
          MainActor.assumeIsolated {
            guard let self, let closing = note.object as? NSWindow else { return }
            var window: NSWindow? = self.sheet
            while let current = window {
              if current === closing { return self.answer(false) }
              window = current === self.sheet ? self.host : current.sheetParent
            }
          }
        },
        center.addObserver(forName: NSWindow.didEndSheetNotification, object: host, queue: nil) { [weak self] _ in
          MainActor.assumeIsolated { self?.answer(false) }
        },
      ]
    }

    func answer(_ yes: Bool) {
      guard let continuation else { return }
      self.continuation = nil
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      if let sheet, host.attachedSheet === sheet { host.endSheet(sheet) }
      continuation.resume(returning: yes)
    }
  }
}
