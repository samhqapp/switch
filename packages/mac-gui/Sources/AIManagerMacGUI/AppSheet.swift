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
    guard mainWindow() != nil else { return nil }
    // The parent is looked up inside the continuation so this frame never keeps the window alive while it waits.
    return await withCheckedContinuation { continuation in
      guard var parent = mainWindow() else { return continuation.resume(returning: false) }
      while let sheet = parent.attachedSheet { parent = sheet }
      present(on: parent, message: message, action: action, providerID: providerID) {
        continuation.resume(returning: $0)
      }
    }
  }

  private static func mainWindow() -> NSWindow? {
    NSApp.windows.first { $0 is AIManagerWindow && $0.isVisible }
  }

  /// `answered` runs exactly once. The sheet window owns the answer, so however the sheet goes away (⌘W, ⌘M
  /// with Minimize to Menubar, its parent closing or ending) the answer is freed with it and says no.
  static func present(on host: NSWindow, message: String, action: String, providerID: ProviderID,
                      answered: @escaping @Sendable (Bool) -> Void) {
    let window = ConfirmSheetWindow(answer: SheetAnswer(answered))
    let view = AIMAppSheet(
      icon: .provider(providerID), title: providerID.guiName, actionTitle: action, returnCancels: true,
      action: { [weak window] in window?.answer.give(true, closing: window) },
      cancel: { [weak window] in window?.answer.give(false, closing: window) }
    ) {
      AIMSheetMessage(text: message)
    }
    let controller = NSHostingController(rootView: view)
    controller.sizingOptions = .preferredContentSize
    window.contentViewController = controller
    host.beginSheet(window)
  }

  /// The confirm's sheet window; it alone holds the answer strongly. AppKit keeps a sheet alive while it is on
  /// screen, even after its parent closed, so the sheet also answers no when a window it sits on closes or its
  /// main window is hidden. Only its own windows count: another sheet ending on the same parent does nothing.
  private final class ConfirmSheetWindow: NSWindow {
    let answer: SheetAnswer
    private var observers: [NSObjectProtocol] = []

    init(answer: SheetAnswer) {
      self.answer = answer
      super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
      isReleasedWhenClosed = false
      titlebarAppearsTransparent = true
      titleVisibility = .hidden
      let center = NotificationCenter.default
      observers = [NSWindow.willCloseNotification, NSWindow.didChangeOcclusionStateNotification].map { name in
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
          MainActor.assumeIsolated { self?.check(note) }
        }
      }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// The windows this sheet sits on, nearest first: Add Account, then the main window.
    private var parents: [NSWindow] {
      Array(sequence(first: sheetParent) { $0?.sheetParent }.prefix { $0 != nil }.compactMap { $0 })
    }

    private func check(_ note: Notification) {
      guard let window = note.object as? NSWindow, sheetParent != nil else { return }
      let parents = parents
      let closing = note.name == NSWindow.willCloseNotification && (window === self || parents.contains(window))
      let hidden = window === parents.last && !window.isVisible
      guard closing || hidden else { return }
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      answer.give(false, closing: self)
    }
  }

  /// A one-shot answer: the first `give` resumes the caller; freed without one, it resumes with no.
  private final class SheetAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: (@Sendable (Bool) -> Void)?

    init(_ continuation: @escaping @Sendable (Bool) -> Void) { self.continuation = continuation }
    deinit { resume(false) }

    @MainActor func give(_ yes: Bool, closing sheet: NSWindow?) {
      if let sheet { sheet.sheetParent?.endSheet(sheet) }
      resume(yes)
    }

    private func resume(_ yes: Bool) {
      lock.lock()
      let waiting = continuation
      continuation = nil
      lock.unlock()
      waiting?(yes)
    }
  }
}
