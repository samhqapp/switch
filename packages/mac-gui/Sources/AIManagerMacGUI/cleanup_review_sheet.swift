import AIManagerCore
import SwiftUI

/// "Back up first": runs the real backup of every tool in a review, and proves that the picked files are in it.
@MainActor
enum CleanupBackupFirst {
  /// The Backup checklist row of a cleaned tool. Claude Code's linked projects folder belongs to Claude Code.
  static func checklistSource(_ source: CleanupSource, in store: MaintenanceStore) -> CleanupSource? {
    let id = source.id == "claude-projects" ? "claude" : source.id
    return store.checklistSources.first { $0.id == id }
  }

  /// A backup reads the tool's home only, and only its chosen items. It stores a linked projects folder as a
  /// link without the chats inside, so those never count as saved.
  static func covers(_ path: String, root: Int, source: CleanupSource, set: BackupSet?) -> Bool {
    guard root == 0, source.id != "claude-projects" else { return false }
    let logins = set?.includeLogins == true
    guard logins || !BackupPresets.isLogin(path) else { return false }
    return (set?.items ?? source.backupItems).contains { item in
      (logins || !item.isLogin) && (path == item.path || path.hasPrefix(item.path + "/"))
    }
  }

  private static func backupSet(_ source: CleanupSource, _ store: MaintenanceStore) -> BackupSet? {
    checklistSource(source, in: store).flatMap { store.set(for: $0) }
  }

  /// What a backup of these tools can save, as the paths to look for in the new backup.
  private static func savedPaths(_ review: CleanupReview, _ store: MaintenanceStore) -> [(source: CleanupSource, paths: [String])] {
    review.plans.compactMap { part in
      let set = backupSet(part.source, store)
      let paths = part.plan.items.flatMap { item in
        ([item.path] + item.companions).filter { covers($0, root: item.root, source: part.source, set: set) }
      }
      return paths.isEmpty ? nil : (part.source, paths)
    }
  }

  /// A selection is covered only when the backup includes every companion file too.
  static func uncovered(_ review: CleanupReview, _ store: MaintenanceStore) -> Int {
    review.plans.reduce(0) { total, part in
      let set = backupSet(part.source, store)
      return total + part.plan.items.filter { item in
        ([item.path] + item.companions).contains {
          !covers($0, root: item.root, source: part.source, set: set)
        }
      }.count
    }
  }

  /// Why "Back up first" cannot run now, or nil.
  static func blocked(_ review: CleanupReview, _ store: MaintenanceStore) -> String? {
    if uncovered(review, store) > 0 { return "Some selected files are outside this backup" }
    let parts = savedPaths(review, store)
    if parts.isEmpty { return "Backups do not hold these files" }
    if store.isBackingUp { return "A backup is running" }
    if store.isRestoring { return "A restore is running" }
    for part in parts {
      guard let set = backupSet(part.source, store) else { return "Turn on backup for \(part.source.title) first" }
      if set.promptsOnly { return "Your backups save prompts only" }
      if case .waiting(let volume)? = store.status(for: set)?.state { return "Connect \(volume) first" }
    }
    return nil
  }

  /// Nil only when every tool has a new backup that holds the picked files. Any other answer stops the cleanup.
  static func run(_ review: CleanupReview, _ store: MaintenanceStore) async -> String? {
    let kept = "Nothing moved to the trash."
    if let reason = blocked(review, store) { return "\(reason). \(kept)" }
    for part in savedPaths(review, store) {
      guard let set = backupSet(part.source, store), !store.isBackingUp, !store.isRestoring else {
        return "The backup could not start. \(kept)"
      }
      let started = Date()
      let before = Set(store.status(for: set)?.snapshots.map(\.id) ?? [])
      await store.backUp(set)
      guard let snapshot = store.status(for: set)?.snapshots.first(where: {
        !before.contains($0.id) && !$0.manifest.safety && $0.date >= started
      }) else { return "The backup of \(part.source.title) did not finish. \(kept)" }
      let manifest = snapshot.manifest
      let saved = Set(manifest.entries.filter { $0.kind != .symlink }.map(\.path))
      let missing = part.paths.filter { path in
        !saved.contains(path) || manifest.skipped.contains { $0 == path || $0.hasPrefix(path + "/") }
      }.count
      if manifest.promptsOnly == true || missing > 0 {
        return "The backup missed \(missing.grouped) of the picked files. \(kept)"
      }
    }
    return nil
  }
}

/// The coral action of the review dialog: it moves files, and the trash can give them back.
struct CleanupCoralButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
      let pressed = configuration.isPressed
      let coral = Color(hex: pressed ? 0xA63025 : hovering || focused ? 0xB9382B : 0xCC4133)
      configuration.label
        .aimFont(.body).fontWeight(.medium).lineLimit(1)
        .foregroundStyle(isEnabled ? Color.white : Color.secondary)
        .padding(.horizontal, 12).frame(height: AIMTheme.controlHeight)
        .background(shape.fill(coral.opacity(isEnabled ? 1 : 0.35)))
        .contentShape(shape)
        .uiLint(.control)
        .onHover { hovering = $0 }
        .scaleEffect(AIMMotion.scale(pressed: pressed && isEnabled, reduceMotion: reduceMotion))
        .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
        .animation(AIMMotion.fade(AIMMotion.hover), value: pressed)
    }
  }
}

/// The one confirmation before a cleanup: the exact files, then "Back up first" (off every time), Cancel, and the move.
struct CleanupReviewSheet: View {
  let review: CleanupReview
  @ObservedObject var store: MaintenanceStore
  /// Gets "Back up first".
  let confirm: (Bool) -> Void
  let cancel: () -> Void
  @State private var backUpFirst = false

  private struct Line: Identifiable, Equatable {
    let id: String
    let title: String
    let path: String?
    let size: String
  }

  private static let rowHeight: CGFloat = 28

  private var lines: [Line] {
    var result: [Line] = []
    for group in review.groups {
      result.append(Line(id: "group|" + group.id, title: "\(group.title) · \(group.count.grouped)", path: nil,
                         size: MaintenanceStore.size(group.bytes)))
      result += group.items.map {
        Line(id: $0.id, title: $0.title, path: $0.path, size: MaintenanceStore.size($0.bytes))
      }
    }
    if !review.samples.isEmpty {
      result.append(Line(id: "samples", title: "Usage readings · \(review.samples.count.grouped)", path: nil,
                         size: MaintenanceStore.size(review.samples.reduce(0) { $0 + $1.bytes })))
    }
    return result
  }

  private var title: String {
    if review.itemCount == 0 { return "Clear \(review.samples.count.grouped) usage readings?" }
    return "Move \(review.itemCount.grouped) \(review.itemCount == 1 ? "item" : "items") to Trash?"
  }

  private var summary: String {
    guard review.itemCount > 0 else { return "They rebuild when needed. Daily totals stay." }
    var text = MaintenanceStore.size(review.bytes)
    if !review.samples.isEmpty { text += " · Usage readings are cleared for good." }
    return text
  }

  /// The facts that only some files need.
  private var note: String? {
    var parts: [String] = []
    if review.groups.contains(where: { $0.kind == "images" }) {
      parts.append("Chats with pasted images keep a copy without them.")
    }
    if review.groups.contains(where: { ["conversations", "archived"].contains($0.kind) }) {
      parts.append("Usage totals stay.")
    }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
  }

  var body: some View {
    let blocked = CleanupBackupFirst.blocked(review, store)
    let uncovered = CleanupBackupFirst.uncovered(review, store)
    let lines = self.lines
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).aimText(.heading).monospacedDigit()
        Text(summary).aimText(.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        if let note { Text(note).aimText(.secondary).fixedSize(horizontal: false, vertical: true) }
      }
      AIMVirtualList(items: lines, fixedRowHeight: Self.rowHeight) { line in AnyView(row(line)) }
        .frame(height: CGFloat(min(lines.count, 9)) * Self.rowHeight)
        .padding(.vertical, 4)
        .background(AIMTheme.container, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      if uncovered > 0 {
        Text("\(uncovered.grouped) outside backup")
          .aimText(.secondary, tint: AIMTheme.amber).monospacedDigit()
          .transition(.opacity)
      }
      HStack(spacing: AIMTheme.rowSpacing) {
        Toggle("Back up first", isOn: $backUpFirst)
          .toggleStyle(AIMCheckboxToggleStyle())
          .disabled(blocked != nil)
          .help(blocked ?? "Nothing moves if the backup fails")
          .accessibilityHint(blocked ?? "Nothing moves if the backup fails")
        Spacer(minLength: AIMTheme.rowSpacing)
        AIMButton(title: "Cancel", action: cancel).keyboardShortcut(.cancelAction)
        Button(review.itemCount == 0 ? "Clear" : "Move to Trash") { confirm(backUpFirst) }
          .buttonStyle(CleanupCoralButtonStyle())
          .disabled(backUpFirst && blocked != nil)
      }
    }
    .padding(AIMTheme.pageMargin)
    .frame(width: 480, alignment: .leading)
    .background(AIMTheme.card)
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .onExitCommand(perform: cancel)
    .environment(\.aimCancelSheet, cancel)
    .animation(AIMMotion.fade(AIMMotion.state), value: uncovered)
  }

  private func row(_ line: Line) -> some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      if let path = line.path {
        Text(line.title).aimText(.body).lineLimit(1).truncationMode(.middle).help(line.title)
          .layoutPriority(1)
        Spacer(minLength: AIMTheme.rowSpacing)
        AIMCopyablePath(path: path).frame(maxWidth: 130, alignment: .trailing)
      } else {
        Text(line.title).aimText(.body).fontWeight(.semibold).lineLimit(1).help(line.title)
          .accessibilityAddTraits(.isHeader)
        Spacer(minLength: AIMTheme.rowSpacing)
      }
      Text(line.size).aimText(.secondary).monospacedDigit().lineLimit(1).help(line.size)
        .frame(width: 68, alignment: .trailing)
    }
    .padding(.horizontal, 10)
    .frame(height: Self.rowHeight)
  }
}
