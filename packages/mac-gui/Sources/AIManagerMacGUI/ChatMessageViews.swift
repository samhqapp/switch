import AIManagerCore
import AppKit
import SwiftUI

/// Message dates as "Oct 13, 12:56 PM", with the year only when it is not this year.
@MainActor private enum ChatDate {
  static func text(_ date: Date) -> String {
    let current = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
    return date.formatted(current ? .dateTime.month(.abbreviated).day().hour().minute()
      : .dateTime.month(.abbreviated).day().year().hour().minute())
  }
}

// MARK: - Messages

/// One message: a role/date strip above its Markdown sections.
/// Every role shares the leading edge. The row is as tall as its content, so nothing clips.
struct ChatMessageRow: View {
  let message: ChatMessage
  let presentation: ChatMessagePresentation?
  let separated: Bool
  let expanded: Set<Int>
  let fadesIn: Bool
  let toggleBlock: (Int) -> Void
  @State private var shown: Bool

  init(
    message: ChatMessage, presentation: ChatMessagePresentation?, separated: Bool, expanded: Set<Int>,
    fadesIn: Bool, toggleBlock: @escaping (Int) -> Void
  ) {
    self.message = message
    self.presentation = presentation
    self.separated = separated
    self.expanded = expanded
    self.fadesIn = fadesIn
    self.toggleBlock = toggleBlock
    // A message loaded by scrolling fades in once; a recycled row never replays it.
    _shown = State(initialValue: !(fadesIn && AIMMotion.isLive && !ChatFadeLedger.played(message.id)))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      header
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: AIMTheme.radius))
        .aimBorder(AIMTheme.line, in: RoundedRectangle(cornerRadius: AIMTheme.radius))
      ChatMessageBlocks(message: message, presentation: presentation, expanded: expanded, toggleBlock: toggleBlock)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(maxWidth: 820, alignment: .leading)
    // The right side gives the scroll bar gutter back, keeping the reader's 12 pt insets equal.
    .padding(.leading, 12)
    .padding(.trailing, 12 - AIMScroller.gutter)
    .padding(.top, separated ? 12 : 4)
    .padding(.bottom, 4)
    .frame(maxWidth: .infinity, alignment: .leading)
    .opacity(shown ? 1 : AIMMotion.appearOpacity)
    .onAppear {
      guard !shown else { return }
      ChatFadeLedger.mark(message.id)
      withAnimation(AIMMotion.fade(AIMMotion.appear)) { shown = true }
    }
  }

  /// Role, model, and date on their own line. The model is the first to truncate on a narrow window.
  private var header: some View {
    HStack(spacing: 6) {
      Text(message.role.displayName)
        .aimText(.section, tint: .primary)
        .fixedSize()
      if message.role == .assistant, let model = message.model {
        Text("·")
        Text(model).lineLimit(1).truncationMode(.tail).layoutPriority(-1).help(model)
      }
      if let timestamp = message.timestamp {
        Text(ChatDate.text(timestamp)).monospacedDigit().lineLimit(1).fixedSize().padding(.leading, 24)
          .help(ChatDate.text(timestamp))
      }
      Spacer(minLength: 6)
      ChatCopyButton(text: message.text, label: "Copy message", emphasized: true)
    }
    .aimText(.secondary)
    .frame(height: 20)
    .contentShape(Rectangle())
    .contextMenu {
      ChatCopyItem(title: "Copy Message", text: message.text)
      if let model = message.model { ChatCopyItem(title: "Copy Model", text: model) }
      if let timestamp = message.timestamp { ChatCopyItem(title: "Copy Date", text: ChatDate.text(timestamp)) }
    }
  }

}

/// Messages that were already announced as new, so a recycled row does not fade in again.
@MainActor private enum ChatFadeLedger {
  private static var shown = Set<String>()

  static func played(_ id: String) -> Bool { shown.contains(id) }
  static func mark(_ id: String) { shown.insert(id) }
}

private struct ChatMessageBlocks: View {
  let message: ChatMessage
  let presentation: ChatMessagePresentation?
  let expanded: Set<Int>
  let toggleBlock: (Int) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let presentation {
        ForEach(presentation.sections) { section in
          ChatMessageSection(section: section, bare: message.role == .tool, expanded: expanded, toggle: toggleBlock)
        }
        if presentation.sourceWasTruncated {
          Text("This long message is shortened in the reader.")
            .aimText(.secondary, tint: AIMTheme.amber)
        }
      } else {
        Text(message.text)
          .aimText(.body)
          .lineSpacing(4)
          .textSelection(.enabled)
          .padding(12)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct ChatMessageSection: View {
  let section: ChatPresentationSection
  let bare: Bool
  let expanded: Set<Int>
  let toggle: (Int) -> Void

  private var collapsed: Bool { section.isCollapsible && expanded.contains(section.id) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let heading = section.heading, case let .heading(_, _, text) = heading {
        if section.isCollapsible {
          Button { toggle(section.id) } label: {
            headingRow(text)
          }
          .buttonStyle(.plain)
          .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
        } else {
          headingRow(text)
        }
        if !collapsed { AIMHairline().padding(.horizontal, 12) }
      }
      if !collapsed {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(section.blocks) { block in
            ChatPresentationBlockView(block: block, bare: bare,
              expanded: expanded.contains(block.id), toggle: { toggle(block.id) })
          }
        }
        .padding(12)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: AIMTheme.radius))
    .aimBorder(AIMTheme.line, in: RoundedRectangle(cornerRadius: AIMTheme.radius))
  }

  private func headingRow(_ text: AttributedString) -> some View {
    HStack(spacing: 10) {
      Image(systemName: symbol).aimFont(.body).accessibilityHidden(true)
      Text(text).aimText(.section)
      Spacer(minLength: 4)
      if section.isCollapsible {
        Image(systemName: collapsed ? "chevron.right" : "chevron.down").aimFont(.secondary).accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    .padding(.horizontal, 12)
    .contentShape(Rectangle())
    .accessibilityAddTraits(.isHeader)
  }

  private var symbol: String {
    if let heading = section.heading, case let .heading(_, _, text) = heading {
      let title = String(text.characters).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if title == "goal" || title.hasPrefix("goal ") || title.hasPrefix("goal:") { return "clipboard" }
      if title.hasPrefix("repository") { return "folder" }
      if title.hasPrefix("inputs") { return "shippingbox" }
      if title.hasPrefix("rules") || title.hasPrefix("hard rules") { return "exclamationmark.triangle" }
      if title.hasPrefix("steps") { return "list.number" }
    }
    if section.blocks.contains(where: { if case .table = $0 { true } else { false } }) { return "tablecells" }
    if section.blocks.contains(where: { if case .orderedList = $0 { true } else { false } }) { return "list.number" }
    if section.blocks.contains(where: { if case .unorderedList = $0 { true } else { false } }) { return "list.bullet" }
    return "doc.text"
  }
}

struct ChatPresentationBlockView: View {
  let block: ChatPresentationBlock
  let bare: Bool
  let expanded: Bool
  let toggle: () -> Void

  @ViewBuilder var body: some View {
    switch block {
    case let .paragraph(_, text):
      readable(text)
    case let .heading(_, _, text):
      // Markdown heading levels all read in the Section role.
      Text(text)
        .aimText(.section)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    case let .quote(_, text):
      HStack(alignment: .top, spacing: 9) {
        Rectangle().fill(AIMTheme.line).frame(width: 2)
        readable(text).foregroundStyle(.secondary)
      }
    case let .unorderedList(_, items):
      VStack(alignment: .leading, spacing: 5) {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
          HStack(alignment: .firstTextBaseline, spacing: AIMTheme.rowSpacing) {
            Text("•").aimText(.body)
            readable(item)
          }
        }
      }
    case let .orderedList(_, items):
      VStack(alignment: .leading, spacing: 5) {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
          HStack(alignment: .firstTextBaseline, spacing: AIMTheme.rowSpacing) {
            Text("\(index + 1).")
              .aimText(.body).monospacedDigit()
              .frame(width: 24, height: 24)
              .background(AIMTheme.tileFill, in: RoundedRectangle(cornerRadius: 4))
            readable(item)
          }
        }
      }
    case let .code(_, language, preview, expandedText, sourceWasTruncated):
      ChatCodeBlock(
        language: language, preview: preview, expandedText: expandedText,
        sourceWasTruncated: sourceWasTruncated, expanded: expanded, bare: bare, toggle: toggle)
    case let .table(_, headers, rows):
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 0) {
        GridRow {
          ForEach(headers.indices, id: \.self) { column in
            Text(headers[column]).aimText(headers.count == 2 && column > 0 ? .body : .section)
              .fixedSize(horizontal: false, vertical: true)
              .frame(width: headers.count == 2 && column == 0 ? 128 : nil, alignment: .leading)
              .padding(.vertical, 6)
          }
        }
        ForEach(rows.indices, id: \.self) { row in
          AIMHairline().gridCellColumns(headers.count)
          GridRow(alignment: .top) {
            ForEach(headers.indices, id: \.self) { column in
              Text(rows[row][column]).aimText(headers.count == 2 && column == 0 ? .section : .body)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: headers.count == 2 && column == 0 ? 128 : nil, alignment: .leading)
                .frame(maxWidth: headers.count == 2 && column == 0 ? nil : .infinity, alignment: .leading)
                .padding(.vertical, 6)
            }
          }
        }
      }
      .textSelection(.enabled)
      .overlay(alignment: .leading) {
        if headers.count == 2 {
          Rectangle().fill(AIMTheme.line.opacity(0.6)).frame(width: 1).offset(x: 134).allowsHitTesting(false)
        }
      }
    case .divider:
      AIMHairline().padding(.vertical, 2)
    }
  }

  private func readable(_ text: AttributedString) -> some View {
    Text(text)
      .aimText(.body)
      .lineSpacing(4)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A code block wraps long lines, so the conversation scrolls vertically through it and no inner
/// scroll view captures the wheel. It shows every line up to the presenter's bound; past it, an
/// explicit button shows the rest. `bare` is tool output on the message's own surface.
struct ChatCodeBlock: View {
  let language: String?
  let preview: String
  let expandedText: String?
  let sourceWasTruncated: Bool
  var expanded = false
  var bare = false
  var toggle: (() -> Void)?

  private var visibleText: String { expanded ? (expandedText ?? preview) : preview }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if !bare {
        HStack(spacing: AIMTheme.rowSpacing) {
          Text(language?.uppercased() ?? "CODE")
            .aimText(.secondary, monospaced: true)
          Spacer()
          ChatCopyButton(text: expandedText ?? preview, label: "Copy code", emphasized: true)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(AIMTheme.chatOtherSurface)
      }

      Text(visibleText)
        .aimText(.secondary, monospaced: true, tint: .primary)
        .lineSpacing(3)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(bare ? 0 : 12)

      if let expandedText, let toggle {
        Button(action: toggle) {
          Text(expanded ? "Show fewer lines" : "Show all \(lineCount(expandedText).formatted()) lines")
            .aimFont(.body).foregroundStyle(AIMTheme.linkColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, bare ? 0 : 12)
        .padding(.bottom, bare ? 0 : 10)
        .padding(.top, bare ? 6 : 0)
      } else if sourceWasTruncated {
        Text("Code shortened")
          .aimText(.secondary, tint: AIMTheme.amber)
          .padding(.horizontal, bare ? 0 : 12)
          .padding(.bottom, bare ? 0 : 10)
      }
    }
    .background(bare ? Color.clear : AIMTheme.chatCodeSurface)
    .clipShape(RoundedRectangle(cornerRadius: AIMTheme.tileRadius, style: .continuous))
  }

  private func lineCount(_ text: String) -> Int {
    text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
  }
}

private struct ChatCopyButton: View {
  let text: String
  let label: String
  let emphasized: Bool
  @State private var copied = false

  var body: some View {
    Button {
      ChatPasteboard.copy(text)
      withAnimation(AIMMotion.fade(AIMMotion.state)) { copied = true }
      Task { @MainActor in
        try? await Task.sleep(for: .seconds(1.2))
        withAnimation(AIMMotion.fade(AIMMotion.state)) { copied = false }
      }
    } label: {
      // The check fades in over the copy glyph in place, so the button never changes size.
      ZStack {
        AIMIcon(name: .copy).opacity(copied ? 0 : 1)
        AIMIcon(name: .check).opacity(copied ? 1 : 0)
      }
      .aimFont(.secondary)
      .frame(width: 20, height: 20)
      .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .foregroundStyle(copied ? AIMTheme.green : Color.secondary)
    .opacity(emphasized || copied ? 1 : 0.4)
    .animation(AIMMotion.fade(AIMMotion.hover), value: emphasized)
    .help(copied ? "Copied" : label)
    .accessibilityLabel(copied ? "Copied" : label)
  }
}

@MainActor enum ChatPasteboard {
  #if AI_MANAGER_PREVIEW
  static var previewName: NSPasteboard.Name?
  #endif

  static func copy(_ text: String) {
    #if AI_MANAGER_PREVIEW
    guard let previewName else { return }
    let pasteboard = NSPasteboard(name: previewName)
    #else
    let pasteboard = NSPasteboard.general
    #endif
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  }
}
