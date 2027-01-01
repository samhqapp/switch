import AIManagerCore
import SwiftUI

enum CleanupCheckState { case off, mixed, on }

/// The box of a cleanup row, with a third "some" state. The row around it is the button.
struct CleanupCheckBox: View {
  let state: CleanupCheckState
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let box = RoundedRectangle(cornerRadius: 4, style: .continuous)
    ZStack {
      box.fill(state == .off ? AIMTheme.controlFill : AIMTheme.checkedControlFill)
      Color.clear.aimBorder(state == .off ? AIMTheme.controlBorder : Color.clear, in: box)
      if state != .off {
        Image(systemName: state == .on ? "checkmark" : "minus").aimFont(.caption).fontWeight(.bold)
          .foregroundStyle(Color.white)
      }
    }
    .frame(width: 16, height: 16)
    .animation(reduceMotion ? nil : AIMMotion.fade(AIMMotion.state), value: state)
    .accessibilityHidden(true)
  }
}

/// A full-width browser row: selection, hover and keyboard focus are fills, never a ring.
struct CleanupRowStyle: ButtonStyle {
  var selected = false

  func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, selected: selected) }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
      configuration.label
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: CleanupBrowser.rowHeight, alignment: .leading)
        .background {
          ZStack {
            shape.fill(AIMTheme.rowHighlight).opacity(selected ? 1 : 0)
            shape.fill(AIMTheme.focusTint).opacity(focused && isEnabled && !selected ? 1 : 0)
            shape.fill(AIMTheme.rowHover).opacity((hovering || configuration.isPressed) && isEnabled && !selected ? 1 : 0)
          }
          .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
  }
}

enum CleanupBrowser {
  static let rowHeight: CGFloat = 30
  static let sidebarWidth: CGFloat = 270
  static let sizeWidth: CGFloat = 76

  /// The symbol of a category kind from the scanner.
  static func symbol(_ kind: String) -> String {
    switch kind {
    case "conversations": "bubble.left.and.bubble.right"
    case "archived": "archivebox"
    case "agents": "person.crop.circle.badge.checkmark"
    case "images", "generated-images": "photo"
    case "logs": "doc.text"
    case "caches": "internaldrive"
    case "versions": "square.stack"
    case "worktrees": "arrow.triangle.branch"
    case "history", "file-history", "snapshots": "clock.arrow.circlepath"
    case "backups": "doc.on.doc"
    case "claude-vm": "desktopcomputer"
    default: "folder"
    }
  }
}

/// One place in the left list: a category, usage readings, backups, or the trash.
struct CleanupPlaceRow: View {
  let symbol: String
  let title: String
  let value: String
  /// How many items inside are picked; a dot says some are.
  var picked = 0
  let selected: Bool
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 10) {
        Image(systemName: symbol).aimFont(.body).foregroundStyle(.secondary).frame(width: 18)
          .accessibilityHidden(true)
        Text(title).aimText(.body).lineLimit(1).truncationMode(.middle).help(title)
        Spacer(minLength: 4)
        if picked > 0 {
          Circle().fill(AIMTheme.passiveIcon).frame(width: 6, height: 6)
            .help("\(picked.grouped) selected").accessibilityHidden(true)
        }
        Text(value).aimText(.secondary).monospacedDigit().lineLimit(1).help(value)
      }
    }
    .buttonStyle(CleanupRowStyle(selected: selected))
    .accessibilityLabel(title)
    .accessibilityValue(picked > 0 ? "\(value), \(picked.grouped) selected" : value)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// The row above the files: picks or clears everything the category shows.
struct CleanupSelectAllRow: View {
  let title: String
  let detail: String
  let size: String
  let state: CleanupCheckState
  let toggle: () -> Void

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 10) {
        CleanupCheckBox(state: state)
        Text(title).aimText(.body).fontWeight(.medium).monospacedDigit().lineLimit(1).fixedSize().help(title)
        Text(detail).aimText(.secondary).lineLimit(1).help(detail)
        Spacer(minLength: AIMTheme.rowSpacing)
        Text(size).aimText(.body).monospacedDigit().lineLimit(1).help(size)
          .frame(width: CleanupBrowser.sizeWidth, alignment: .trailing)
      }
    }
    .buttonStyle(CleanupRowStyle())
    .accessibilityLabel("\(title). \(detail)")
    .accessibilityValue(state == .on ? "Checked" : (state == .mixed ? "Some checked" : "Unchecked"))
    .accessibilityAddTraits(.isToggle)
  }
}

/// One file or chat, as the scanner lists it.
struct CleanupItemRow: View {
  let entry: CleanupEntry
  let checked: Bool
  let toggle: () -> Void

  private var project: String {
    entry.project.map { $0.isEmpty ? "" : URL(fileURLWithPath: $0).lastPathComponent } ?? ""
  }

  var body: some View {
    let date = entry.updatedAt.formatted(date: .abbreviated, time: .omitted)
    let size = MaintenanceStore.size(entry.bytes)
    Button(action: toggle) {
      HStack(spacing: 10) {
        CleanupCheckBox(state: checked ? .on : .off)
        Text(entry.title).aimText(.body).lineLimit(1).truncationMode(.middle)
          .help("\(entry.title)\n\(entry.path)")
        Spacer(minLength: AIMTheme.rowSpacing)
        if !project.isEmpty {
          Text(project).aimText(.secondary).lineLimit(1).truncationMode(.middle).help(entry.project ?? project)
            .frame(width: 120, alignment: .leading)
        }
        Text(date).aimText(.secondary).monospacedDigit().lineLimit(1)
          .help(entry.updatedAt.formatted(date: .abbreviated, time: .shortened))
          .frame(width: 92, alignment: .trailing)
        Text(size).aimText(.body).monospacedDigit().lineLimit(1).help(size)
          .frame(width: CleanupBrowser.sizeWidth, alignment: .trailing)
      }
    }
    .buttonStyle(CleanupRowStyle())
    .accessibilityLabel([entry.title, project, date, size].filter { !$0.isEmpty }.joined(separator: ", "))
    .accessibilityValue(checked ? "Checked" : "Unchecked")
    .accessibilityAddTraits(.isToggle)
  }
}

/// One backup of the open tool, with Restore.
struct CleanupBackupRow: View {
  let row: BackupHistoryRow
  let showsTool: Bool
  let disabled: Bool
  let restore: () -> Void

  private var state: String? {
    let manifest = row.snapshot.manifest
    if manifest.safety { return "Safety copy" }
    if row.snapshot.state != "Complete" { return "Some skipped" }
    return manifest.promptsOnly == true ? "Prompts only" : nil
  }

  var body: some View {
    let date = row.snapshot.date.formatted(date: .abbreviated, time: .shortened)
    let size = MaintenanceStore.size(row.snapshot.totalBytes)
    HStack(spacing: 10) {
      if showsTool, let source = row.source { ProviderMark(providerID: source.providerID, size: 18) }
      Text(date).aimText(.body).monospacedDigit().lineLimit(1).help(date)
      if let state { Badge(text: state, tint: state == "Prompts only" ? AIMTheme.green : AIMTheme.amber) }
      Spacer(minLength: AIMTheme.rowSpacing)
      Text("\(row.snapshot.files.grouped) files").aimText(.secondary).monospacedDigit()
      Text(size).aimText(.body).monospacedDigit().lineLimit(1).help(size)
        .frame(width: CleanupBrowser.sizeWidth, alignment: .trailing)
      AIMButton(title: "Restore", disabled: disabled, action: restore)
        .accessibilityLabel("Restore the backup from \(date)")
    }
    .padding(.horizontal, 10)
    .frame(minHeight: 40)
  }
}

/// One move to the trash, with Restore and Remove for good.
struct CleanupTrashRow: View {
  let entry: CleanupTrashEntry
  let showsTool: Bool
  let disabled: Bool
  let restore: () -> Void
  let remove: () -> Void

  var body: some View {
    let batch = entry.batch
    HStack(spacing: 10) {
      if showsTool { ProviderMark(providerID: entry.source.providerID, size: 20) }
      VStack(alignment: .leading, spacing: 2) {
        Text("\(showsTool ? entry.source.title + " · " : "")\(batch.items.count.grouped) \(batch.items.count == 1 ? "item" : "items") · \(MaintenanceStore.size(batch.bytes))")
          .aimText(.body).monospacedDigit()
          .help(batch.items.prefix(12).map(\.title).joined(separator: "\n"))
        Text("Moved \(batch.createdAt.formatted(date: .abbreviated, time: .shortened))"
          + (batch.savedBytes > 0 ? " · saved \(MaintenanceStore.size(batch.savedBytes))" : ""))
          .aimText(.secondary).monospacedDigit()
        if let count = batch.unmatchedOrganizationIDs?.count, count > 0 {
          Text(count == 1 ? "1 organization without a login" : "\(count) organizations without a login").aimText(.secondary)
        }
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      AIMButton(title: "Restore", icon: .refresh, disabled: disabled, action: restore)
      AIMButton(title: "Remove for good", icon: .trash, tone: .danger, disabled: disabled, action: remove)
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
  }
}
