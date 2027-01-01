import AIManagerCore
import SwiftUI

/// Archived chats of one organization. A chat file that names several organizations is listed under each.
struct SavedChatsGroup: Identifiable, Sendable {
  enum Login: Int, Sendable { case saved, missing, unknown }
  /// The part of one archived batch that belongs to this organization.
  struct Part: Identifiable, Sendable {
    let id: String
    let entry: CleanupTrashEntry
    var chats = 0
    var bytes: Int64 = 0
  }

  /// The organization ID, or an empty text when the chat files name none.
  let id: String
  var login: Login
  var parts: [Part]
  var chats: Int { parts.reduce(0) { $0 + $1.chats } }
  var bytes: Int64 { parts.reduce(0) { $0 + $1.bytes } }

  static func make(_ entries: [CleanupTrashEntry]) -> [SavedChatsGroup] {
    var groups: [String: SavedChatsGroup] = [:]
    for entry in entries {
      var parts: [String: Part] = [:]
      for item in entry.batch.items where item.isSavedConversation {
        let owners = item.organizationIDs ?? []
        for owner in owners.isEmpty ? [""] : owners {
          var part = parts[owner] ?? Part(id: owner + "|" + entry.id, entry: entry)
          part.chats += 1
          part.bytes += item.bytes
          parts[owner] = part
        }
      }
      let unmatched = entry.batch.unmatchedOrganizationIDs
      for (owner, part) in parts {
        let login: Login = owner.isEmpty || unmatched == nil ? .unknown
          : unmatched?.contains(owner) == true ? .missing : .saved
        var group = groups[owner] ?? SavedChatsGroup(id: owner, login: login, parts: [])
        if group.login == .unknown { group.login = login }
        group.parts.append(part)
        groups[owner] = group
      }
    }
    return groups.values.map { group in
      var group = group
      group.parts.sort { $0.entry.batch.createdAt > $1.entry.batch.createdAt }
      return group
    }
    .sorted {
      // Saved logins first; chats that name no organization last.
      if $0.id.isEmpty != $1.id.isEmpty { return $1.id.isEmpty }
      if $0.login != $1.login { return $0.login.rawValue < $1.login.rawValue }
      return $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
    }
  }
}

/// One closed line below the accounts. It opens in place and lists the archived chats by organization.
/// Nothing is read before it opens, and the list is dropped when it closes.
struct SavedChatsCard: View {
  @ObservedObject var model: AccountViewModel
  let openCleanup: () -> Void
  @Environment(\.preparingPage) private var preparingPage
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false
  @State private var open = false
  @State private var hovering = false
  /// Nil until the first read ends.
  @State private var groups: [SavedChatsGroup]?
  @State private var totalBytes: Int64 = 0
  @State private var error: String?
  @State private var restoring: String?

  private static let iconWidth: CGFloat = 24
  private static let chatsWidth: CGFloat = 90
  private static let sizeWidth: CGFloat = 72

  private var motion: Animation? { reduceMotion ? nil : AIMMotion.fade(0.15) }
  private var reads: Bool { open && !preparingPage && model.isMainWindowOpen }

  var body: some View {
    VStack(spacing: 0) {
      header
      if open { content.transition(.opacity) }
    }
    // No card: the line sits on the open page, and its text starts where the account list's does.
    .padding(.horizontal, OverviewOpen.innerInset - AIMTheme.cardInset)
    .task(id: reads) {
      if reads { await load() }
    }
    .onChange(of: model.isMainWindowOpen) { _, shown in
      if !shown { clear() }
    }
  }

  private var header: some View {
    Button {
      withAnimation(motion) {
        open.toggle()
        if !open { clear() }
      }
    } label: {
      HStack(spacing: AIMTheme.rowSpacing) {
        Text("Saved chats").aimText(.section)
        Text(summary).aimText(.secondary).lineLimit(1).help(summary)
        Spacer(minLength: AIMTheme.rowSpacing)
        if let groups, !groups.isEmpty {
          Text(MaintenanceStore.size(totalBytes)).aimText(.body).monospacedDigit().foregroundStyle(.secondary)
        }
        AIMIcon(name: .chevron).aimFont(.secondary).foregroundStyle(.secondary)
          .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
      }
      .padding(.horizontal, AIMTheme.cardInset)
      .frame(height: AIMTheme.titleRowHeight)
      .background {
        RoundedRectangle(cornerRadius: AIMTheme.rowFillRadius, style: .continuous)
          .fill(AIMTheme.rowHover).opacity(hovering ? 1 : 0)
          .padding(6)
          .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focusEffectDisabled()
    .onHover { hovering = $0 }
    .accessibilityLabel("Saved chats")
    .accessibilityValue(open ? "Expanded" : "Collapsed")
  }

  private var summary: String {
    guard let groups, !groups.isEmpty else { return "Archived chats by organization" }
    let named = groups.filter { !$0.id.isEmpty }
    guard !named.isEmpty else { return "No organization recorded" }
    let missing = named.filter { $0.login == .missing }.count
    return "\(named.count.grouped) \(named.count == 1 ? "organization" : "organizations")"
      + (missing > 0 ? ", \(missing.grouped) without a saved login" : "")
  }

  @ViewBuilder private var content: some View {
    if let error {
      AIMRowSeparator()
      Notice(text: error, tone: AIMTheme.amber)
        .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 12)
    }
    if let groups {
      AIMRowSeparator()
      HStack {
        Text("To save chats here, select conversations in Cleanup and move them to trash.").aimText(.secondary)
        Spacer()
        Button("Open Cleanup", action: openCleanup).buttonStyle(AIMPushButtonStyle(width: 128))
      }
      .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 12)
      ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
        AIMRowSeparator()
        organizationRow(group, number: index + 1)
        ForEach(group.parts) { batchRow($0) }
        Color.clear.frame(height: 6)
      }
    } else if error == nil {
      AIMRowSeparator()
      AIMLoadingRows(count: 2)
    }
  }

  private func organizationRow(_ group: SavedChatsGroup, number: Int) -> some View {
    HStack(spacing: 12) {
      Image(systemName: group.login == .saved ? "building.2" : "person.crop.circle.badge.questionmark")
        .aimFont(.body).foregroundStyle(.secondary).frame(width: Self.iconWidth)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(name(group, number: number)).aimText(.body).lineLimit(1)
          .help(group.id.isEmpty || privacyMode ? name(group, number: number) : "Organization ID \(group.id)")
        Text(detail(group)).aimText(.secondary).lineLimit(1).help(detail(group))
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      Text(chats(group.chats)).aimText(.body).monospacedDigit()
        .frame(width: Self.chatsWidth, alignment: .trailing)
      Text(MaintenanceStore.size(group.bytes)).aimText(.body).monospacedDigit().foregroundStyle(.secondary)
        .frame(width: Self.sizeWidth, alignment: .trailing)
    }
    .padding(.horizontal, AIMTheme.cardInset)
    .frame(height: 48)
    .accessibilityElement(children: .combine)
  }

  private func batchRow(_ part: SavedChatsGroup.Part) -> some View {
    let source = part.entry.source, batch = part.entry.batch
    let tool = source.id == "claude-projects" ? "\(source.title) (linked projects)" : source.title
    let title = "\(tool) · \(chats(part.chats)) · \(MaintenanceStore.size(part.bytes))"
    let date = "Archived \(batch.createdAt.formatted(date: .abbreviated, time: .shortened))"
    // Restore always works on the whole batch, so the row says when that is more than it lists.
    let note = batch.items.count > part.chats
      ? "\(date) · Restores all \(batch.items.count.grouped) items in this batch" : date
    return HStack(spacing: 12) {
      ProviderMark(providerID: source.providerID, size: 16).frame(width: Self.iconWidth)
      VStack(alignment: .leading, spacing: 1) {
        Text(title).aimText(.body).monospacedDigit().lineLimit(1).help(title)
        Text(note).aimText(.secondary).monospacedDigit().lineLimit(1).help(note)
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      Button { Task { await restore(part.entry) } } label: {
        Label(restoring == part.entry.id ? "Restoring…" : "Restore batch", systemImage: "arrow.uturn.backward")
      }
      .buttonStyle(AIMPushButtonStyle(width: 128))
      .disabled(model.isBusy || restoring != nil)
      .help("Puts all \(batch.items.count.grouped) items in this batch back where they were")
      .accessibilityLabel("Restore batch, \(title), \(note)")
    }
    .padding(.leading, AIMTheme.cardInset + Self.iconWidth + 12)
    .padding(.trailing, AIMTheme.cardInset)
    .frame(height: 44)
  }

  // MARK: Text

  /// The archive keeps only the organization's ID, never its name. Privacy mode hides the ID too.
  private func name(_ group: SavedChatsGroup, number: Int) -> String {
    if group.id.isEmpty { return "No organization recorded" }
    return privacyMode ? "Organization \(number)" : "Organization ending in \(group.id.suffix(4))"
  }

  private func detail(_ group: SavedChatsGroup) -> String {
    if group.id.isEmpty { return "These chat files do not name an organization." }
    switch group.login {
    case .saved: return "Has a saved login"
    case .missing: return "No saved login. Chats are kept."
    case .unknown: return "Saved login not checked"
    }
  }

  private func chats(_ count: Int) -> String { "\(count.grouped) \(count == 1 ? "chat" : "chats")" }

  // MARK: Data

  private func clear() {
    groups = nil
    totalBytes = 0
    error = nil
  }

  private func load() async {
    var entries: [CleanupTrashEntry] = [], failures: [String] = []
    // The linked Claude projects folder keeps its own trash, so it is a location of its own.
    for source in model.maintenance.cleanupSources.flatMap(\.cleanupLocations) {
      do {
        let batches = try await model.cleanupTrash(source)
        entries += batches.map { CleanupTrashEntry(source: source, batch: $0) }
      } catch is CancellationError {
        return
      } catch {
        failures.append("\(source.title): \(EmailPrivacy.display(error.localizedDescription))")
      }
      guard !Task.isCancelled, reads else { return }
    }
    let found = entries
    let next = await Task.detached(priority: .userInitiated) {
      (groups: SavedChatsGroup.make(found),
       bytes: found.reduce(Int64(0)) { total, entry in
         entry.batch.items.reduce(total) { $1.isSavedConversation ? $0 + $1.bytes : $0 }
       })
    }.value
    guard !Task.isCancelled, reads else { return }
    withAnimation(motion) {
      groups = next.groups
      totalBytes = next.bytes
      error = failures.isEmpty ? nil : failures.joined(separator: " ")
    }
  }

  private func restore(_ entry: CleanupTrashEntry) async {
    guard restoring == nil else { return }
    restoring = entry.id
    defer { restoring = nil }
    var failure: String?
    do { try await model.restoreCleanup(entry.source, entry.batch.id) }
    catch { failure = EmailPrivacy.display(error.localizedDescription) }
    guard reads else { return }
    // A restore that stopped halfway leaves a smaller batch, so the list is read again either way.
    await load()
    if let failure, reads { withAnimation(motion) { error = failure } }
  }
}
