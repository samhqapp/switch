import AIManagerCore
import AppKit
import SwiftUI

/// A reviewed cleanup: exact items and bytes, waiting for one confirmation.
/// "All tools" reviews each tool on its own, so it holds one plan per tool.
struct CleanupReview: Identifiable {
  struct Group: Identifiable {
    let id: String; let kind: String; let source: CleanupSource; let title: String
    let risk: CleanupCategory.Risk; let items: [CleanupEntry]
    var count: Int { items.count }
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
  }
  let id = UUID()
  let plans: [(source: CleanupSource, plan: ConversationCleanupPlan)]
  let groups: [Group]
  let samples: [CleanupUsageSample]
  var itemCount: Int { plans.reduce(0) { $0 + $1.plan.items.count } }
  var bytes: Int64 { plans.reduce(0) { $0 + $1.plan.bytes } }
}

/// One cleanup row with its tool. Item ids are paths inside a tool home, so two tools can share one;
/// the entry id carries the tool too.
@dynamicMemberLookup
struct CleanupEntry: Identifiable, Hashable {
  let source: CleanupSource
  let item: CleanupItem
  var id: String { source.id + "|" + item.id }
  subscript<T>(dynamicMember path: KeyPath<CleanupItem, T>) -> T { item[keyPath: path] }
}

/// A scanned category with its tool. With "All tools" picked, its id and title name the tool.
@dynamicMemberLookup
struct CleanupGroup: Identifiable {
  let source: CleanupSource
  let category: CleanupCategory
  let id: String
  let title: String
  let items: [CleanupEntry]
  let selectable: [CleanupEntry]
  /// The scanner's category id ("logs", "conversations"), the same for every tool.
  var kind: String { category.id }

  init(source: CleanupSource, category: CleanupCategory, labeled: Bool) {
    self.source = source
    self.category = category
    id = labeled ? "\(source.id)/\(category.id)" : category.id
    title = labeled ? "\(source.title) · \(category.title)" : category.title
    items = category.items.map { CleanupEntry(source: source, item: $0) }
    selectable = items.filter { $0.protectedReason == nil }
  }

  subscript<T>(dynamicMember path: KeyPath<CleanupCategory, T>) -> T { category[keyPath: path] }
}

/// A trash batch with the tool whose trash holds it: Restore and Remove act on that tool.
struct CleanupTrashEntry: Identifiable {
  let source: CleanupSource
  let batch: ConversationCleanupBatch
  var id: String { source.id + "|" + batch.id.uuidString }
}

/// Cleanup as a file browser: categories on the left, single files on the right.
/// It fills the height it gets, and each side scrolls by itself.
struct CleanupPage: View {
  @Environment(\.preparingPage) private var preparingPage
  @ObservedObject var model: AccountViewModel
  @ObservedObject var store: MaintenanceStore
  var changed: () -> Void = {}
  @AppStorage(MaintenancePlace.rangeKey) private var rangeRaw = CleanupDateRange.olderMonth.rawValue
  @AppStorage(MaintenancePlace.fromKey) private var fromTime = Date().addingTimeInterval(-30 * 86_400).timeIntervalSince1970
  @AppStorage(MaintenancePlace.throughKey) private var throughTime = Date().timeIntervalSince1970
  @AppStorage("cleanupProjects") private var projectsData = Data()
  @AppStorage("cleanupTitle") private var titleQuery = ""
  /// The open place on the left: a category id, or one of the fixed places below.
  @AppStorage("cleanupPlace") private var place = ""
  @FocusState private var titleFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Nil until the first scan ends.
  @State private var groups: [CleanupGroup]?
  @State private var totalBytes: Int64 = 0
  @State private var untouchedText: String?
  @State private var scannedKey: String?
  @State private var trash: [CleanupTrashEntry] = []
  @State private var samples: [CleanupUsageSample] = []
  @State private var sizes = RebuildableCacheSizes(usageBytes: 0)
  @State private var selection: Set<String> = []
  @State private var selectionRevision = 0
  @State private var useSamples = false
  @State private var anchor = Date()
  @State private var loading = false
  @State private var imagePass: UUID?
  @State private var error: String?
  @State private var review: CleanupReview?
  @State private var removingBatch: CleanupTrashEntry?
  @State private var restoring: BackupRestoreRequest?

  // A category can be named "backups" too, so the fixed places carry a prefix.
  private static let usagePlace = "place:usage"
  private static let backupsPlace = "place:backups"
  private static let trashPlace = "place:trash"
  private static let conversationKinds: Set<String> = ["conversations", "archived", "agents"]

  /// A category with the items that the filters leave, worked out once for each draw.
  private struct Shown: Identifiable {
    let group: CleanupGroup
    let items: [CleanupEntry]
    var id: String { group.id }
    var safe: Bool { group.risk == .safe }
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
  }

  private var targets: [CleanupSource] { store.cleanupTargets }
  private var all: Bool { store.cleanupAll }
  private var targetKey: String { targets.map(\.id).joined(separator: ",") }
  private var toolName: String { all ? "All tools" : targets.first?.title ?? "This tool" }
  private var busy: Bool { loading || model.isBusy }
  private var range: CleanupDateRange {
    get { CleanupDateRange(rawValue: rangeRaw) ?? .olderMonth }
    nonmutating set { rangeRaw = newValue.rawValue }
  }
  private var from: Date {
    get { Date(timeIntervalSince1970: fromTime) }
    nonmutating set { fromTime = newValue.timeIntervalSince1970 }
  }
  private var through: Date {
    get { Date(timeIntervalSince1970: throughTime) }
    nonmutating set { throughTime = newValue.timeIntervalSince1970 }
  }

  // MARK: Derived data

  private func matches(_ date: Date) -> Bool { range.contains(date, now: anchor, from: from, through: through) }
  /// Old app versions and the like are not dated by use, so every range shows them.
  private func visible(_ category: CleanupGroup) -> [CleanupEntry] {
    let items = category.ageBased ? category.selectable.filter { matches($0.updatedAt) } : category.selectable
    guard Self.conversationKinds.contains(category.kind) else { return items }
    let filter = conversationFilter
    return items.filter { filter.matches($0.item) }
  }
  private var projects: Set<String> {
    get { Set((try? JSONDecoder().decode([String].self, from: projectsData)) ?? []) }
    nonmutating set { projectsData = (try? JSONEncoder().encode(newValue.sorted())) ?? Data() }
  }
  private var conversationFilter: ConversationCleanupFilter {
    ConversationCleanupFilter(projects: projects, title: titleQuery)
  }
  private var hasConversationFilter: Bool { !projects.isEmpty || !titleQuery.isEmpty }
  private var conversations: [CleanupEntry] {
    (groups ?? []).filter { Self.conversationKinds.contains($0.kind) }.flatMap(\.items)
  }
  private var visibleSamples: [CleanupUsageSample] { samples.filter { matches($0.fetchedAt) } }
  /// Safe files first, then the owner's work. Conversations stay listed while a filter hides all of them.
  private var shownCategories: [Shown] {
    let list = (groups ?? []).map { Shown(group: $0, items: visible($0)) }.filter {
      !$0.items.isEmpty || (hasConversationFilter && Self.conversationKinds.contains($0.group.kind))
    }
    return list.filter(\.safe) + list.filter { !$0.safe }
  }
  /// A chat picked for removal drops its own pasted-images row, so one file is never handled twice.
  private func selectedItems(_ shown: [Shown]) -> [CleanupEntry] {
    let picked = shown.flatMap(\.items).filter { selection.contains($0.id) }
    let removed = Set(picked.filter { !$0.isRewrite }.map { $0.source.id + "|" + $0.path })
    return picked.filter { !$0.isRewrite || !removed.contains($0.source.id + "|" + $0.path) }
  }
  private var picksSamples: Bool { useSamples && !visibleSamples.isEmpty }

  /// The Backup checklist rows of the open tools, each once.
  private var backupSources: [CleanupSource] {
    var seen: Set<String> = []
    return targets.compactMap { CleanupBackupFirst.checklistSource($0, in: store) }.filter { seen.insert($0.id).inserted }
  }
  private var backupSets: [BackupSet] { backupSources.compactMap { store.set(for: $0) } }
  private var backups: [BackupHistoryRow] {
    let keys = Set(backupSources.map(\.id))
    return store.history.filter { keys.contains($0.set.toolKey) }
  }
  private func isWaiting(_ set: BackupSet) -> Bool {
    if case .waiting? = store.status(for: set)?.state { return true }
    return false
  }

  // MARK: Body

  var body: some View {
    let shown = shownCategories
    let picked = selectedItems(shown)
    VStack(spacing: 0) {
      header(picked)
      AIMHairline()
      if let error {
        Notice(text: error, tone: AIMTheme.amber)
          .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 10)
          .transition(.opacity)
        AIMHairline()
      }
      if targets.isEmpty && (!store.isLoaded || !model.hasLoaded) {
        AIMLoadingRows().padding(.top, 8)
      } else if targets.isEmpty {
        message("No supported tool was found on this Mac.")
      } else if groups == nil && error == nil {
        AIMLoadingRows().padding(.top, 8)
      } else {
        browser(shown).disabled(busy)
      }
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .animation(reduceMotion ? nil : AIMMotion.fade(AIMMotion.state), value: error)
    .task(id: preparingPage || !model.isMainWindowOpen ? nil : targetKey) {
      guard !preparingPage, model.isMainWindowOpen, !Task.isCancelled else { return }
      if groups == nil || scannedKey != targetKey { await reload() }
    }
    .task(id: preparingPage || !model.isMainWindowOpen ? nil : imagePass) {
      guard !preparingPage, model.isMainWindowOpen, let pass = imagePass else { return }
      await loadImages(pass)
    }
    .onChange(of: rangeRaw) { _, _ in resetSelection() }
    .onChange(of: fromTime) { _, _ in resetSelection() }
    .onChange(of: throughTime) { _, _ in resetSelection() }
    .onChange(of: projectsData) { _, _ in resetSelection() }
    .onChange(of: titleQuery) { _, _ in resetSelection() }
    .sheet(item: $review) { request in
      CleanupReviewSheet(
        review: request, store: store,
        confirm: { first in
          review = nil
          Task { await apply(request, backUpFirst: first) }
        },
        cancel: { review = nil })
        .environment(\.aimCopyPath, model.copyPathAction)
        .tint(AIMTheme.passiveIcon)
    }
    .sheet(item: $restoring) { request in
      BackupRestoreSheet(request: request, store: store) { restoring = nil }
        .environment(\.aimCopyPath, model.copyPathAction)
        .tint(AIMTheme.passiveIcon)
    }
    .sheet(item: $removingBatch) { batch in
      AIMAppSheet(
        icon: .app, title: "Remove these items for good?", actionTitle: "Remove for good", tone: .danger,
        action: {
          removingBatch = nil
          Task { await remove(batch) }
        },
        cancel: { removingBatch = nil }
      ) {
        AIMSheetMessage(text: "\(batch.batch.items.count.grouped) items (\(MaintenanceStore.size(batch.batch.bytes))) leave the trash. This cannot be undone.")
      }
    }
  }

  // MARK: Header

  private func header(_ picked: [CleanupEntry]) -> some View {
    let sets = backupSets
    let last = backupSources.compactMap { store.lastBackup(of: $0) }.max()
    let used = groups == nil ? "Reading files…" : "\(MaintenanceStore.size(totalBytes)) used"
    let detail = last.map { "\(used) · backed up \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "\(used) · never backed up"
    return HStack(spacing: AIMTheme.rowSpacing) {
      if all { AllToolsMark(size: 28) }
      else if let source = targets.first { ProviderMark(providerID: source.providerID, size: 28) }
      VStack(alignment: .leading, spacing: 2) {
        Text(toolName).aimText(.section).lineLimit(1).help(toolName)
        Text(detail).aimText(.secondary).monospacedDigit().lineLimit(1).help(detail)
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      if store.isBackingUp {
        ProgressView().controlSize(.small).accessibilityLabel("Backing up")
        Text("Backing up · \((store.progress?.files ?? 0).grouped) files").aimText(.secondary).monospacedDigit()
        AIMButton(title: "Stop backup") { store.cancelBackup() }
      } else {
        Text(selectedText(picked)).aimText(.secondary).monospacedDigit().lineLimit(1).help(selectedText(picked))
        AIMButton(title: "Back up now", disabled: busy || sets.isEmpty || sets.contains(where: isWaiting) || store.isRestoring) {
          store.backUpNow(sets)
        }
        .help(sets.isEmpty ? "Turn on backup for \(all ? "a tool" : toolName) first"
          : sets.contains(where: isWaiting) ? "The backup drive is not connected" : "Back up \(toolName)")
      }
      AIMButton(title: "Review", tone: .primary, disabled: busy || (picked.isEmpty && !picksSamples)) {
        Task { await makeReview() }
      }
    }
    .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 10)
  }

  private func selectedText(_ picked: [CleanupEntry]) -> String {
    if picked.isEmpty { return picksSamples ? "Usage readings selected" : "Nothing selected" }
    return "\(MaintenanceStore.size(picked.reduce(0) { $0 + $1.bytes })) selected"
  }

  // MARK: Browser

  private func browser(_ shown: [Shown]) -> some View {
    let fixed = [Self.backupsPlace, Self.trashPlace] + (samples.isEmpty ? [] : [Self.usagePlace])
    let open = fixed.contains(place) || shown.contains { $0.id == place } ? place : shown.first?.id ?? ""
    return HStack(spacing: 0) {
      sidebar(shown, open: open).frame(width: CleanupBrowser.sidebarWidth)
      AIMHairline(vertical: true)
      VStack(spacing: 0) {
        if open != Self.backupsPlace && open != Self.trashPlace {
          filters(conversations: shown.contains { $0.id == open && Self.conversationKinds.contains($0.group.kind) })
        }
        pane(shown, open: open).id(open).transition(.opacity)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .animation(reduceMotion ? nil : AIMMotion.fade(AIMMotion.state), value: open)
    }
    .frame(maxHeight: .infinity)
  }

  private func sidebar(_ shown: [Shown], open: String) -> some View {
    // A pasted-images row shrinks a chat that its Conversations row already counts, so safe totals skip it.
    let safe = shown.filter { $0.safe && $0.group.kind != "images" }
    let safeBytes = safe.reduce(0) { $0 + $1.bytes }
    return VStack(spacing: 0) {
      AIMScrollView {
        VStack(spacing: 2) {
          ForEach(shown) { category in
            CleanupPlaceRow(
              symbol: CleanupBrowser.symbol(category.group.kind), title: category.group.title,
              value: MaintenanceStore.size(category.bytes),
              picked: category.items.reduce(0) { $0 + (selection.contains($1.id) ? 1 : 0) },
              selected: open == category.id) { place = category.id }
          }
          if !samples.isEmpty {
            CleanupPlaceRow(
              symbol: "chart.bar", title: "Usage readings", value: MaintenanceStore.size(sizes.usageBytes),
              picked: picksSamples ? visibleSamples.count : 0, selected: open == Self.usagePlace) { place = Self.usagePlace }
          }
          CleanupPlaceRow(
            symbol: "externaldrive", title: "Backups", value: backups.count.grouped,
            selected: open == Self.backupsPlace) { place = Self.backupsPlace }
          CleanupPlaceRow(
            symbol: "trash", title: "Trash", value: MaintenanceStore.size(trash.reduce(0) { $0 + $1.batch.bytes }),
            selected: open == Self.trashPlace) { place = Self.trashPlace }
        }
        .padding(8)
      }
      AIMHairline()
      VStack(alignment: .leading, spacing: 8) {
        AIMButton(title: safeBytes > 0 ? "Clear \(MaintenanceStore.size(safeBytes)) safely" : "Nothing safe to clear",
                  icon: .cleanup, disabled: busy || safeBytes == 0) {
          selection = Set(safe.flatMap(\.items).map(\.id))
          selectionRevision &+= 1
          useSamples = false
          Task { await makeReview() }
        }
        .help("Logs, caches and old copies. The tools make them again when needed.")
        if let untouchedText {
          Text(untouchedText).aimText(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(untouchedText)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12).padding(.vertical, 10)
    }
  }

  private func filters(conversations showsConversationFilter: Bool) -> some View {
    HStack(spacing: AIMTheme.rowSpacing) {
      CleanupRangeSelect(selection: Binding(get: { range }, set: { range = $0 }))
      if range == .before {
        AIMDateField(title: "Before", selection: Binding(get: { from }, set: { from = $0 }))
      } else if range == .custom {
        AIMDateField(title: "From", selection: Binding(get: { from }, set: { from = $0 }))
        AIMDateField(title: "Through", selection: Binding(get: { through }, set: { through = $0 }), after: from)
      }
      if showsConversationFilter {
        projectMenu
        TextField("Title contains", text: $titleQuery).textFieldStyle(.plain).focused($titleFocused)
          .aimFieldChrome(focused: titleFocused).accessibilityLabel("Conversation title contains")
          .frame(minWidth: 90, maxWidth: 220)
      }
      Spacer(minLength: 0)
      if loading || imagePass != nil { ProgressView().controlSize(.small).accessibilityLabel("Reading files") }
      AIMIconButton(icon: .refresh, label: "Reload", disabled: busy) { Task { await reload() } }
    }
    .padding(.horizontal, AIMTheme.cardInset).padding(.top, 10).padding(.bottom, 6)
  }

  private var projectMenu: some View {
    let choices = Set(conversations.map { $0.project ?? "" }).sorted()
    let title = projects.isEmpty ? "All projects" : "\(projects.count) \(projects.count == 1 ? "project" : "projects")"
    return Menu {
      Button("All projects") { projects = [] }
      ForEach(choices, id: \.self) { path in
        Button {
          var next = projects
          if !next.insert(path).inserted { next.remove(path) }
          projects = next
        } label: {
          Label(path.isEmpty ? "No project" : path, systemImage: projects.contains(path) ? "checkmark" : "folder")
        }
      }
    } label: {
      HStack(spacing: 6) {
        Text(title).help(title)
        Image(systemName: "chevron.up.chevron.down").aimFont(.secondary).foregroundStyle(.secondary)
      }
    }
    .menuStyle(.button).buttonStyle(AIMPushButtonStyle()).menuIndicator(.hidden).fixedSize()
    .accessibilityLabel("Projects").accessibilityValue(title)
  }

  @ViewBuilder private func pane(_ shown: [Shown], open: String) -> some View {
    if open == Self.backupsPlace {
      backupList
    } else if open == Self.trashPlace {
      trashList
    } else if open == Self.usagePlace {
      usageReadings
    } else if let category = shown.first(where: { $0.id == open }) {
      files(category)
    } else if groups != nil {
      VStack(alignment: .leading, spacing: 10) {
        Text(range.nothingText(tool: all ? "All tools together" : toolName, total: totalBytes)).aimText(.secondary)
        if range != .all { AIMButton(title: "Show all time") { range = .all } }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(AIMTheme.cardInset)
    }
  }

  @ViewBuilder private func files(_ category: Shown) -> some View {
    let items = category.items
    if items.isEmpty {
      message("No conversations match. Change the filters.")
    } else {
      VStack(spacing: 0) {
        CleanupSelectAllRow(
          title: items.count == 1 ? "Select the item" : "Select all \(items.count.grouped)",
          detail: category.safe ? category.group.detail : "Your work. \(category.group.detail)",
          size: MaintenanceStore.size(category.bytes), state: state(of: items)) { toggle(items) }
        AIMVirtualList(items: items, fixedRowHeight: CleanupBrowser.rowHeight, contentRevision: selectionRevision) { item in
          AnyView(CleanupItemRow(entry: item, checked: selection.contains(item.id)) { toggle([item]) })
        }
        .frame(maxHeight: .infinity)
      }
      .padding(.horizontal, 8).padding(.bottom, 8)
    }
  }

  /// Switch's own usage samples (Codex only).
  private var usageReadings: some View {
    VStack(alignment: .leading, spacing: 6) {
      Toggle("Usage readings · \(visibleSamples.count.grouped) in this range", isOn: Binding(
        get: { picksSamples }, set: { useSamples = $0 }))
        .toggleStyle(AIMCheckboxToggleStyle()).disabled(visibleSamples.isEmpty)
      Text("Switch's own cache. It rebuilds when needed, and daily totals stay saved.").aimText(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 18).padding(.vertical, 8)
  }

  @ViewBuilder private var backupList: some View {
    let rows = backups
    if rows.isEmpty {
      message(backupSets.contains(where: isWaiting) ? "Backups appear again when the drive is connected." : "No backups yet.")
    } else {
      AIMScrollView {
        LazyVStack(spacing: 0) {
          ForEach(rows) { row in
            CleanupBackupRow(
              row: row, showsTool: all,
              disabled: store.isBackingUp || store.isRestoring || isWaiting(row.set)) {
                restoring = BackupRestoreRequest(snapshot: row.snapshot, set: row.set)
              }
          }
        }
        .padding(8)
      }
    }
  }

  @ViewBuilder private var trashList: some View {
    if trash.isEmpty {
      message("The trash is empty.")
    } else {
      AIMScrollView {
        LazyVStack(spacing: 0) {
          ForEach(trash) { entry in
            CleanupTrashRow(
              entry: entry, showsTool: all, disabled: busy,
              restore: { Task { await restore(entry) } }, remove: { removingBatch = entry })
          }
        }
        .padding(8)
      }
    }
  }

  private func message(_ text: String) -> some View {
    Text(text).aimText(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(AIMTheme.cardInset)
  }

  // MARK: Selection helpers

  private func state(of items: [CleanupEntry]) -> CleanupCheckState {
    let count = items.reduce(0) { $0 + (selection.contains($1.id) ? 1 : 0) }
    return count == 0 ? .off : (count == items.count ? .on : .mixed)
  }

  private func toggle(_ items: [CleanupEntry]) {
    let ids = items.map(\.id)
    if state(of: items) == .on { selection.subtract(ids) } else { selection.formUnion(ids) }
    selectionRevision &+= 1
  }

  private func defaultSelection() -> Set<String> {
    Set((groups ?? []).filter(\.preselected).flatMap { visible($0) }.map(\.id))
  }

  private func resetSelection() {
    selection = defaultSelection()
    selectionRevision &+= 1
    useSamples = false
    review = nil
  }

  // MARK: Actions

  /// Scans each picked tool with its own scanner. With "All tools", one tool that fails to scan
  /// shows its error and the others still list.
  private func reload() async {
    let sources = targets, key = targetKey, labeled = all
    guard !sources.isEmpty else { return }
    imagePass = nil
    loading = true
    defer { loading = false }
    error = nil
    review = nil
    var nextGroups: [CleanupGroup] = [], nextTrash: [CleanupTrashEntry] = [], total: Int64 = 0
    var notes: [String] = [], failures: [String] = [], scanned = 0
    for source in sources {
      guard !Task.isCancelled, model.isMainWindowOpen else { return }
      do {
        let scan = try await model.cleanupScan(source, includeImages: false)
        let batches = try await model.cleanupTrash(source)
        scanned += 1
        nextGroups += await Task.detached(priority: .userInitiated) {
          scan.categories.map { CleanupGroup(source: source, category: $0, labeled: labeled) }
        }.value
        nextTrash += batches.map { CleanupTrashEntry(source: source, batch: $0) }
        total += scan.totalBytes
        if let text = scan.untouchedText { notes.append(labeled ? "\(source.title): \(text)" : text) }
      } catch is CancellationError {
        return
      } catch {
        failures.append(labeled ? "\(source.title): \(error.localizedDescription)" : error.localizedDescription)
      }
    }
    do {
      let codex = sources.contains { $0.tool == .codex }
      samples = codex ? try await model.cleanupSamples() : []
      sizes = codex ? await model.rebuildableCacheSizes() : RebuildableCacheSizes(usageBytes: 0)
    } catch { failures.append(error.localizedDescription) }
    // The pick changed while this scan ran; the scan for the new pick owns the page now.
    guard key == targetKey else { return }
    if !failures.isEmpty { self.error = failures.joined(separator: " ") }
    // Every tool failed: keep what the page showed before, as a single tool's failed scan always did.
    guard scanned > 0 else { return }
    if labeled { nextTrash.sort { $0.batch.createdAt > $1.batch.createdAt } }
    anchor = Date()
    groups = nextGroups
    trash = nextTrash
    totalBytes = total
    untouchedText = notes.isEmpty ? nil : notes.joined(separator: " ")
    scannedKey = key
    resetSelection()
    if sources.contains(where: { [.claude, .codex].contains($0.tool) }) { imagePass = UUID() }
  }

  /// Measuring embedded pictures reads entire transcripts. Let the first pass be usable
  /// while this runs, and never reset a selection made during the scan.
  private func loadImages(_ pass: UUID) async {
    let key = targetKey
    for source in targets where [.codex, .claude].contains(source.tool) {
      let chats = conversations.filter { $0.source.id == source.id }.map(\.item)
      guard !chats.isEmpty else { continue }
      let job = Task.detached(priority: .utility) { AccountManager.cleanupImages(source, transcripts: chats) }
      let category = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
      guard !Task.isCancelled, model.isMainWindowOpen, pass == imagePass, key == targetKey else { return }
      if let category {
        let group = CleanupGroup(source: source, category: category, labeled: all)
        if groups?.contains(where: { $0.id == group.id }) == false { groups?.append(group) }
      }
    }
    if pass == imagePass { imagePass = nil }
  }

  private func makeReview() async {
    guard !targets.isEmpty else { return }
    loading = true
    defer { loading = false }
    error = nil
    do {
      let shown = shownCategories
      let items = selectedItems(shown)
      let picks = Set(items.map(\.id))
      let usage = useSamples ? visibleSamples : []
      // Each tool reviews its own items against its own home, the same as when it is picked alone.
      var plans: [(source: CleanupSource, plan: ConversationCleanupPlan)] = []
      for source in targets {
        let mine = items.filter { $0.source.id == source.id }.map(\.item)
        if !mine.isEmpty { plans.append((source, try await model.reviewCleanup(source, mine))) }
      }
      guard !plans.isEmpty || !usage.isEmpty else { return }
      let reviewGroups = shown.compactMap { category -> CleanupReview.Group? in
        let mine = category.items.filter { picks.contains($0.id) }
        guard !mine.isEmpty else { return nil }
        return CleanupReview.Group(
          id: category.id, kind: category.group.kind, source: category.group.source, title: category.group.title,
          risk: category.group.risk, items: mine)
      }.sorted { $0.bytes > $1.bytes }
      review = CleanupReview(plans: plans, groups: reviewGroups, samples: usage)
    } catch { self.error = error.localizedDescription }
  }

  /// Moves exactly what the review listed. With "Back up first", a backup that fails, stops, or misses a
  /// picked file ends here and nothing moves.
  private func apply(_ review: CleanupReview, backUpFirst: Bool) async {
    guard !busy else { return }
    if backUpFirst {
      loading = true
      let failure = await CleanupBackupFirst.run(review, store)
      loading = false
      if let failure {
        error = failure
        // The sheet may be closed by now, so the window says it too. The store already names its own errors.
        if model.errorMessage == nil { model.errorMessage = failure }
        return
      }
    }
    // Usage readings belong to Codex, so they go with the Codex part (or alone when no Codex file was picked).
    var sources = review.plans.map(\.source)
    if !review.samples.isEmpty, let codex = targets.first(where: { $0.tool == .codex }), !sources.contains(codex) {
      sources.append(codex)
    }
    do {
      defer { changed() }
      for source in sources {
        try await model.applyCleanup(source, plan: review.plans.first { $0.source == source }?.plan,
                                     samples: source.tool == .codex ? review.samples : [])
      }
      if sources.count > 1 { model.announceCleanup(Self.notice(review)) }
      await reload()
    } catch {
      await reload()
      self.error = "\(error.localizedDescription) Review again. Items already in the trash can be restored."
    }
  }

  /// One notice for a cleanup across tools; each tool's own call would only name its part.
  static func notice(_ review: CleanupReview) -> String {
    let count = review.itemCount
    var text = "\(count.grouped) \(count == 1 ? "item" : "items") (\(MaintenanceStore.size(review.bytes))) moved to the trash"
    if !review.samples.isEmpty { text += "; \(review.samples.count.grouped) usage samples cleared" }
    return text + "."
  }

  private func restore(_ entry: CleanupTrashEntry) async {
    do { try await model.restoreCleanup(entry.source, entry.batch.id); changed(); await reload() }
    catch { self.error = error.localizedDescription }
  }

  private func remove(_ entry: CleanupTrashEntry) async {
    removingBatch = nil
    do { try await model.emptyCleanup(entry.source, entry.batch.id); changed(); await reload() }
    catch { self.error = error.localizedDescription }
  }
}
