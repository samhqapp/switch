import AIManagerCore
import SwiftUI

/// The trash of every tool, newest first. Each batch goes back where it was, or leaves for good after a confirm.
struct StorageTrashView: View {
  @ObservedObject var model: AccountViewModel
  let entries: [CleanupTrashEntry]
  let reading: Bool
  /// Reads the trash again after a change.
  let reload: () async -> Void
  @State private var removing: CleanupTrashEntry?
  @State private var error: String?

  var body: some View {
    let sorted = entries.sorted { $0.batch.createdAt > $1.batch.createdAt }
    VStack(spacing: AIMTheme.cardGap) {
      if let error {
        AIMSection { Notice(text: error, tone: AIMTheme.amber) }
      }
      if sorted.isEmpty {
        AIMSection { Text(reading ? "Reading the trash…" : "The trash is empty.").aimText(.secondary) }
      } else {
        AIMCard(bottomInset: 0) {
          VStack(spacing: 0) {
            ForEach(Array(sorted.enumerated()), id: \.element.id) { index, entry in
              if index > 0 { AIMRowSeparator() }
              row(entry)
            }
          }
        }
      }
    }
    .sheet(item: $removing) { entry in
      AIMAppSheet(
        icon: .app, title: "Remove these items for good?", actionTitle: "Remove for good", tone: .danger,
        action: {
          removing = nil
          Task { await change { try await model.emptyCleanup(entry.source, entry.batch.id) } }
        },
        cancel: { removing = nil }
      ) {
        AIMSheetMessage(text: "\(items(entry)) (\(MaintenanceStore.size(entry.batch.bytes))) leave the trash. This cannot be undone.")
      }
    }
  }

  private func row(_ entry: CleanupTrashEntry) -> some View {
    let batch = entry.batch
    let date = batch.createdAt.formatted(date: .abbreviated, time: .shortened)
    return HStack(spacing: AIMTheme.sectionSpacing) {
      ProviderMark(providerID: entry.source.providerID, size: 20)
      VStack(alignment: .leading, spacing: 2) {
        Text("\(entry.source.title) · \(items(entry)) · \(MaintenanceStore.size(batch.bytes))").aimText(.body).lineLimit(1)
        Text(batch.savedBytes > 0 ? "Saved \(MaintenanceStore.size(batch.savedBytes)) · \(date)" : "Moved \(date)")
          .aimText(.secondary).monospacedDigit()
        if let count = batch.unmatchedOrganizationIDs?.count, count > 0 {
          Text(count == 1 ? "1 organization without a login" : "\(count) organizations without a login").aimText(.secondary)
        }
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      AIMButton(title: "Restore", icon: .refresh, disabled: model.isBusy) {
        Task { await change { try await model.restoreCleanup(entry.source, batch.id) } }
      }
      AIMButton(title: "Remove for good", icon: .trash, tone: .danger, disabled: model.isBusy) { removing = entry }
    }
    .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 12)
  }

  private func items(_ entry: CleanupTrashEntry) -> String {
    let count = entry.batch.items.count
    return "\(count.grouped) \(count == 1 ? "item" : "items")"
  }

  private func change(_ action: () async throws -> Void) async {
    error = nil
    do { try await action() } catch { self.error = error.localizedDescription }
    await reload()
  }
}
