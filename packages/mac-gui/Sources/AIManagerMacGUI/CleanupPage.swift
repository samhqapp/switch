import AIManagerCore
import AppKit
import SwiftUI

enum CleanupCheckState { case off, mixed, on }

/// A checkbox with a third "some" state, drawn like the shared checkbox.
struct CleanupCheck: View {
  let state: CleanupCheckState
  let label: String
  var disabled = false
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let box = RoundedRectangle(cornerRadius: 4, style: .continuous)
    // A miss would open or close the row, so the box takes half the gap to its neighbors too.
    AIMSmallButton(grow: AIMTheme.rowSpacing / 2, action: action) {
      ZStack {
        box.fill(state == .off ? AIMTheme.controlFill : AIMTheme.checkedControlFill)
        Color.clear.aimBorder(state == .off ? AIMTheme.controlBorder : Color.clear, in: box)
        if state != .off {
          Image(systemName: state == .on ? "checkmark" : "minus").aimFont(.caption).fontWeight(.bold)
            .foregroundStyle(Color.white)
        }
      }
      .frame(width: 16, height: 16)
    }
    .buttonStyle(.plain)
    .opacity(disabled ? 0.45 : 1)
    .disabled(disabled)
    .animation(reduceMotion ? nil : AIMMotion.fade(AIMMotion.state), value: state)
    .accessibilityLabel(label)
    .accessibilityValue(state == .on ? "Checked" : (state == .mixed ? "Some checked" : "Unchecked"))
    .accessibilityAddTraits(.isToggle)
  }
}

/// How far a row's hover fill sits from the card's edges and the hairline under the title: the same on every side.
private let cleanupHoverInset: CGFloat = 6

/// One row of the cleanup list: a hover fill, then the content on the card's inset.
struct CleanupRowBox<Content: View>: View {
  var indent: CGFloat = 0
  var minHeight: CGFloat = AIMTheme.rowHeight
  @ViewBuilder var content: Content
  @State private var hovering = false

  var body: some View {
    HStack(spacing: AIMTheme.rowSpacing) { content }
      .padding(.leading, AIMTheme.cardInset + indent)
      .padding(.trailing, AIMTheme.cardInset)
      .padding(.vertical, 4)
      .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
      .background {
        RoundedRectangle(cornerRadius: AIMTheme.rowFillRadius, style: .continuous)
          .fill(AIMTheme.rowHover).opacity(hovering ? 1 : 0)
          .padding(.horizontal, cleanupHoverInset).padding(.vertical, AIMTheme.highlightInset)
          .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
          .allowsHitTesting(false)
      }
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
  }
}

/// A reviewed cleanup: exact items and bytes, waiting for one confirmation.
/// "All tools" reviews each tool on its own, so it holds one plan per tool.
struct CleanupReview {
  struct Group: Identifiable {
    let id: String; let kind: String; let source: CleanupSource; let title: String; let count: Int; let bytes: Int64
  }
  let plans: [(source: CleanupSource, plan: ConversationCleanupPlan)]
  let groups: [Group]
  let samples: [CleanupUsageSample]
  var entries: [CleanupEntry] { plans.flatMap { part in part.plan.items.map { CleanupEntry(source: part.source, item: $0) } } }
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

struct CleanupPage: View {
  @Environment(\.preparingPage) private var preparingPage
  @ObservedObject var model: AccountViewModel
  @ObservedObject var store: MaintenanceStore
  @AppStorage(MaintenancePlace.rangeKey) private var rangeRaw = CleanupDateRange.olderMonth.rawValue
  @AppStorage(MaintenancePlace.fromKey) private var fromTime = Date().addingTimeInterval(-30 * 86_400).timeIntervalSince1970
  @AppStorage(MaintenancePlace.throughKey) private var throughTime = Date().timeIntervalSince1970
  @AppStorage(MaintenancePlace.expandedKey) private var expandedRaw = ""
  @AppStorage("cleanupProjects") private var projectsData = Data()
  @AppStorage("cleanupTitle") private var titleQuery = ""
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
  @State private var showReviewItems = false
  @State private var confirming = false
  @State private var removingBatch: CleanupTrashEntry?

  private var targets: [CleanupSource] { store.cleanupTargets }
  private var all: Bool { store.cleanupAll }
  private var targetKey: String { targets.map(\.id).joined(separator: ",") }
  private var toolName: String { all ? "All tools" : targets.first?.title ?? "This tool" }
  private var hasCodex: Bool { targets.contains { $0.tool == .codex } }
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
  private var expanded: Set<String> {
    get { Set(expandedRaw.split(separator: "\n").map(String.init)) }
    nonmutating set { expandedRaw = newValue.sorted().joined(separator: "\n") }
  }

  // MARK: Derived data

  private func matches(_ date: Date) -> Bool { range.contains(date, now: anchor, from: from, through: through) }
  /// Old app versions and the like are not dated by use, so every range shows them.
  private func visible(_ category: CleanupGroup) -> [CleanupEntry] {
    let items = category.ageBased ? category.selectable.filter { matches($0.updatedAt) } : category.selectable
    guard ["conversations", "archived", "agents"].contains(category.kind) else { return items }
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
  private var conversations: [CleanupEntry] {
    (groups ?? []).filter { ["conversations", "archived", "agents"].contains($0.kind) }.flatMap(\.items)
  }
  private var matchingConversations: [CleanupEntry] {
    let filter = conversationFilter
    return conversations.filter { matches($0.updatedAt) && filter.matches($0.item) }
  }
  private var visibleSamples: [CleanupUsageSample] { samples.filter { matches($0.fetchedAt) } }
  private var shownCategories: [CleanupGroup] { (groups ?? []).filter { !visible($0).isEmpty } }
  /// A chat picked for removal drops its own pasted-images row, so one file is never handled twice.
  private var selectedItems: [CleanupEntry] {
    let picked = (groups ?? []).flatMap { visible($0) }.filter { selection.contains($0.id) }
    let removed = Set(picked.filter { !$0.isRewrite }.map { $0.source.id + "|" + $0.path })
    return picked.filter { !$0.isRewrite || !removed.contains($0.source.id + "|" + $0.path) }
  }
  private var hasSelection: Bool { !selection.isEmpty || (useSamples && !visibleSamples.isEmpty) }

  var body: some View {
    VStack(spacing: AIMTheme.cardGap) {
      controls
      if targets.isEmpty && (!store.isLoaded || !model.hasLoaded) {
        AIMSection { AIMSectionLoadingRows() }
      } else if targets.isEmpty {
        AIMSection { Text("No supported tool was found on this Mac.").aimText(.secondary) }
      } else if groups == nil && error == nil {
        AIMSection("Files") { AIMSectionLoadingRows() }
      } else if groups == nil {
        EmptyView()
      } else {
        cleanupCards
      }
      errorCard
    }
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
    .sheet(isPresented: $confirming) {
      AIMAppSheet(
        icon: .app, title: "Move \(review?.itemCount.grouped ?? "0") items to the trash?", actionTitle: "Move to trash",
        action: {
          confirming = false
          Task { await apply() }
        },
        cancel: { confirming = false }
      ) {
        AIMSheetMessage(text: "\(MaintenanceStore.size(review?.bytes ?? 0)) (\((review?.bytes ?? 0).grouped) bytes) move to Switch's recoverable trash. Restore brings them back. Nothing is deleted for good.")
      }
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

  // MARK: Controls

  private var controls: some View {
    AIMSection {
      HStack(spacing: AIMTheme.sectionSpacing) {
        CleanupRangeSelect(selection: Binding(get: { range }, set: { range = $0 })).disabled(busy)
        if range == .before {
          AIMDateField(title: "Before", selection: Binding(get: { from }, set: { from = $0 }))
        } else if range == .custom {
          AIMDateField(title: "From", selection: Binding(get: { from }, set: { from = $0 }))
          AIMDateField(title: "Through", selection: Binding(get: { through }, set: { through = $0 }), after: from)
        }
        Spacer(minLength: 0)
        if loading || imagePass != nil { ProgressView().controlSize(.small) }
        AIMButton(title: "Reload", icon: .refresh, disabled: busy) { Task { await reload() } }
      }
    }
  }

  // MARK: Categories

  private var conversationCard: some View {
    let items = matchingConversations
    let choices = Set(conversations.map { $0.project ?? "" }).sorted()
    return AIMSection("Delete conversations by filter", accessory: {
      Text("\(items.count.grouped) conversations · \(MaintenanceStore.size(items.reduce(0) { $0 + $1.bytes }))")
        .aimText(.secondary).monospacedDigit()
    }) {
      HStack(spacing: AIMTheme.rowSpacing) {
        Menu {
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
        } label: { Text(projects.isEmpty ? "All projects" : "\(projects.count) projects") }
        .menuStyle(.borderlessButton).fixedSize()
        Text("Title").aimText(.secondary)
        TextField("Match title text", text: $titleQuery).textFieldStyle(.plain).focused($titleFocused)
          .aimFieldChrome(focused: titleFocused).accessibilityLabel("Conversation title contains")
          .frame(minWidth: 300)
      }
      Text("Use the app picker above and the date range to narrow this list. Active and protected conversations stay untouched.")
        .aimText(.secondary)
      if items.isEmpty {
        Text("No conversations match. Change the filters or choose another app.").aimText(.secondary)
      } else {
        AIMVirtualList(items: items, fixedRowHeight: 48) { item in
          AnyView(HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(item.title).aimText(.body).lineLimit(1)
                .help(item.title)
              let place = all ? "\(item.source.title) · \(item.project ?? "No project")" : item.project ?? "No project"
              Text(place).aimText(.secondary).lineLimit(1).truncationMode(.middle)
                .help(place)
            }
            Spacer()
            Text(item.updatedAt.formatted(date: .abbreviated, time: .shortened)).aimText(.secondary).monospacedDigit()
            sizeColumn(item.bytes)
          }.padding(.horizontal, 4))
        }
        .frame(height: min(CGFloat(items.count), 5) * 48)
      }
      HStack {
        Text("Conversation dates are the last file update.").aimText(.secondary)
        Spacer()
        AIMButton(title: "Review \(items.count.grouped) conversations", disabled: busy || items.isEmpty) {
          selection = Set(items.map(\.id))
          selectionRevision &+= 1
          useSamples = false
          Task { await makeReview() }
        }
      }
    }
    .disabled(busy)
  }

  private func categoryBlock(_ category: CleanupGroup) -> some View {
    let items = visible(category)
    let open = expanded.contains(category.id)
    let tier: CleanupTier = category.risk == .safe ? .safe : .work
    return VStack(spacing: 0) {
      CleanupRowBox(minHeight: 52) {
        disclosure(open: open) { toggleExpanded(category.id) }
        CleanupCheck(state: state(of: items), label: category.title) { toggle(items) }
        Image(systemName: tier.rowSymbol).aimFont(.section).foregroundStyle(tier.color)
          .frame(width: 18).help(tier.title).accessibilityLabel(tier.title)
        if all { ProviderMark(providerID: category.source.providerID, size: 20) }
        VStack(alignment: .leading, spacing: 2) {
          Text(category.title).aimText(.body).lineLimit(1)
            .help(category.title)
          Text(category.detail).aimText(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            .help(category.detail)
        }
        Spacer(minLength: AIMTheme.rowSpacing)
        countColumn(items.count)
        sizeColumn(items.reduce(0) { $0 + $1.bytes })
      }
      .drawingGroup()
      .onTapGesture { toggleExpanded(category.id) }
      if open {
        if category.byProject {
          projectRows(category, items)
        } else {
          itemRows(items, indent: 28, key: category.id)
        }
      }
    }
    // The rows come out from under the row above as the block grows; they never cover the next one.
    .clipped()
  }

  private func projectRows(_ category: CleanupGroup, _ items: [CleanupEntry]) -> some View {
    let groups = Dictionary(grouping: items, by: { $0.project ?? "" })
      .map { (path: $0.key, items: $0.value) }
      .sorted { ($0.items.map(\.updatedAt).max() ?? .distantPast) > ($1.items.map(\.updatedAt).max() ?? .distantPast) }
    return VStack(spacing: 0) {
      ForEach(groups, id: \.path) { group in
        let id = "\(category.id)/\(group.path)"
        let open = expanded.contains(id)
        VStack(spacing: 0) {
          CleanupRowBox(indent: 28) {
            disclosure(open: open) { toggleExpanded(id) }
            CleanupCheck(state: state(of: group.items), label: projectName(group.path)) { toggle(group.items) }
            Text(projectName(group.path)).aimText(.body).lineLimit(1).truncationMode(.middle)
              .help(group.path.isEmpty ? "No project folder" : "\(projectName(group.path))\n\(group.path)")
            if !group.path.isEmpty {
              Text((group.path as NSString).abbreviatingWithTildeInPath).aimText(.secondary, monospaced: true)
                .lineLimit(1).truncationMode(.head)
                .help((group.path as NSString).abbreviatingWithTildeInPath)
            }
            Spacer(minLength: AIMTheme.rowSpacing)
            countColumn(group.items.count)
            sizeColumn(group.items.reduce(0) { $0 + $1.bytes })
          }
          .onTapGesture { toggleExpanded(id) }
          if open { itemRows(group.items, indent: 56, key: id) }
        }
        .clipped()
      }
    }
    .transition(.opacity)
  }

  @ViewBuilder private func itemRows(_ items: [CleanupEntry], indent: CGFloat, key: String) -> some View {
    if items.count <= 12 {
      VStack(spacing: 0) { ForEach(items) { itemRow($0, indent: indent) } }.transition(.opacity)
    } else {
      AIMVirtualList(items: items, fixedRowHeight: AIMTheme.rowHeight, contentRevision: selectionRevision) { item in
        AnyView(itemRow(item, indent: indent))
      }
      .frame(height: min(CGFloat(items.count), 8) * AIMTheme.rowHeight)
      .transition(.opacity)
    }
  }

  private func itemRow(_ item: CleanupEntry, indent: CGFloat) -> some View {
    CleanupRowBox(indent: indent) {
      CleanupCheck(state: selection.contains(item.id) ? .on : .off, label: item.title) { toggle([item]) }
      Text(item.title).aimText(.body).lineLimit(1).truncationMode(.middle).help("\(item.title)\n\(item.path)")
      Spacer(minLength: AIMTheme.rowSpacing)
      Text(item.updatedAt.formatted(date: .abbreviated, time: .omitted)).aimText(.secondary).monospacedDigit()
        .frame(width: Self.countWidth, alignment: .trailing)
        .help(item.updatedAt.formatted(date: .abbreviated, time: .omitted))
      sizeColumn(item.bytes)
    }
  }

  private func disclosure(open: Bool, action: @escaping () -> Void) -> some View {
    AIMSmallButton(grow: AIMTheme.rowSpacing / 2, action: action) {
      AIMIcon(name: .chevron).aimFont(.secondary).foregroundStyle(.secondary)
        .rotationEffect(.degrees(open ? 90 : 0))
        .animation(reduceMotion ? nil : AIMMotion.fade(AIMMotion.slide), value: open)
        .frame(width: 12, height: 16)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(open ? "Collapse" : "Expand")
  }

  private static let countWidth: CGFloat = 96
  private static let sizeWidth: CGFloat = 80

  private func countColumn(_ count: Int) -> some View {
    Text("\(count.grouped) \(count == 1 ? "item" : "items")").aimText(.secondary).monospacedDigit().frame(width: Self.countWidth, alignment: .trailing)
      .help("\(count.grouped) \(count == 1 ? "item" : "items")")
  }
  private func sizeColumn(_ bytes: Int64) -> some View {
    Text(MaintenanceStore.size(bytes)).aimText(.body).monospacedDigit().lineLimit(1)
      .frame(width: Self.sizeWidth, alignment: .trailing)
      .help(MaintenanceStore.size(bytes))
  }
  private func projectName(_ path: String) -> String {
    path.isEmpty ? "No project" : URL(fileURLWithPath: path).lastPathComponent
  }

  // MARK: Switch cache (Codex)

  private var cacheCard: some View {
    AIMSection("Switch's own cache", accessory: {
      Text(MaintenanceStore.size(sizes.usageBytes)).aimText(.secondary).monospacedDigit()
    }) {
      Toggle("Usage readings · \(visibleSamples.count.grouped) in this range", isOn: Binding(
        get: { useSamples && !visibleSamples.isEmpty }, set: { useSamples = $0; review = nil }))
        .toggleStyle(AIMCheckboxToggleStyle()).disabled(visibleSamples.isEmpty)
      Text("These caches rebuild when needed. Daily activity totals stay saved.").aimText(.secondary)
    }
    .disabled(busy)
  }

  // MARK: Selection and review

  private func reviewCard(_ review: CleanupReview) -> some View {
    AIMSection("Review before cleanup") {
      ForEach(review.groups) { group in
        HStack {
          Text(group.title).aimText(.body)
          Spacer()
          countColumn(group.count)
          sizeColumn(group.bytes)
        }
      }
      if !review.samples.isEmpty {
        HStack {
          Text("Usage readings").aimText(.body)
          Spacer()
          countColumn(review.samples.count)
          sizeColumn(review.samples.reduce(0) { $0 + $1.bytes })
        }
      }
      HStack {
        Text("Total").aimText(.body).fontWeight(.semibold)
        Spacer()
        countColumn(review.itemCount)
        Text(MaintenanceStore.size(review.bytes)).aimText(.body).fontWeight(.semibold).monospacedDigit()
          .frame(width: Self.sizeWidth, alignment: .trailing)
          .help(MaintenanceStore.size(review.bytes))
      }
      if !review.plans.isEmpty {
        AIMSmallButton(grow: 6) {
          withAnimation(AIMMotion.move(reduceMotion: reduceMotion)) { showReviewItems.toggle() }
        } label: {
          HStack(spacing: 6) {
            AIMIcon(name: .chevron).aimFont(.secondary).rotationEffect(.degrees(showReviewItems ? 90 : 0))
            Text(showReviewItems ? "Hide the exact items" : "Show the exact \(review.itemCount.grouped) items")
          }
          .aimText(.body).foregroundStyle(AIMTheme.linkColor)
        }
        .buttonStyle(.plain)
        if showReviewItems {
          let entries = review.entries
          AIMVirtualList(items: entries, fixedRowHeight: 30) { item in
            AnyView(HStack {
              AIMCopyablePath(path: item.path).help(all ? "\(item.source.title) · \(item.title)" : item.title)
              Spacer()
              Text(MaintenanceStore.size(item.bytes)).aimText(.secondary).monospacedDigit()
            }.padding(.horizontal, 4))
          }
          .frame(height: min(CGFloat(entries.count), 8) * 30)
          .transition(.opacity)
        }
      }
      Text(reviewNote(review)).aimText(.secondary)
      HStack {
        AIMButton(title: "Cancel") { self.review = nil }
        Spacer()
        AIMButton(title: "Move to trash", icon: .trash, tone: .primary, disabled: busy) { confirming = true }
      }
    }
    .transition(.opacity)
  }

  private func reviewNote(_ review: CleanupReview) -> String {
    var note = "Switch compresses conversations in recoverable trash when it saves space. Restore brings them back. Remove for good deletes the archived copy too."
    if review.groups.contains(where: { $0.kind == "images" }) {
      note += " A chat that loses its pasted images keeps a copy without them; the original waits in the trash."
    }
    if review.groups.contains(where: { ["conversations", "archived"].contains($0.kind) }) {
      note += " Switch keeps its own copy of usage stats, so removed chats keep their totals."
    }
    return note
  }

  @ViewBuilder private var errorCard: some View {
    if let error {
      AIMSection { Notice(text: error, tone: AIMTheme.amber) }
        .transition(.opacity)
    }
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
    review = nil
  }

  private func toggleExpanded(_ id: String) {
    withAnimation(AIMMotion.move(reduceMotion: reduceMotion)) {
      var next = expanded
      if next.contains(id) { next.remove(id) } else { next.insert(id) }
      expanded = next
    }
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
        nextGroups += scan.categories.map { CleanupGroup(source: source, category: $0, labeled: labeled) }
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
      let items = selectedItems
      // Each tool reviews its own items against its own home, the same as when it is picked alone.
      var plans: [(source: CleanupSource, plan: ConversationCleanupPlan)] = []
      for source in targets {
        let mine = items.filter { $0.source.id == source.id }.map(\.item)
        if !mine.isEmpty { plans.append((source, try await model.reviewCleanup(source, mine))) }
      }
      let byID = Dictionary((groups ?? []).flatMap { group in group.items.map { ($0.id, group) } }, uniquingKeysWith: { a, _ in a })
      let reviewGroups = Dictionary(grouping: items, by: { byID[$0.id]?.id ?? "" }).compactMap { key, values -> CleanupReview.Group? in
        guard let group = (groups ?? []).first(where: { $0.id == key }) else { return nil }
        return CleanupReview.Group(id: key, kind: group.kind, source: group.source, title: group.title, count: values.count,
                                   bytes: values.reduce(0) { $0 + $1.bytes })
      }.sorted { $0.bytes > $1.bytes }
      showReviewItems = false
      review = CleanupReview(
        plans: plans, groups: reviewGroups, samples: useSamples ? visibleSamples : [])
    } catch { self.error = error.localizedDescription }
  }

  private func apply() async {
    guard let review else { return }
    // Usage readings belong to Codex, so they go with the Codex part (or alone when no Codex file was picked).
    var sources = review.plans.map(\.source)
    if !review.samples.isEmpty, let codex = targets.first(where: { $0.tool == .codex }), !sources.contains(codex) {
      sources.append(codex)
    }
    do {
      for source in sources {
        try await model.applyCleanup(source, plan: review.plans.first { $0.source == source }?.plan,
                                     samples: source.tool == .codex ? review.samples : [])
      }
      if sources.count > 1 { model.announceCleanup(Self.notice(review)) }
      self.review = nil
      await reload()
    } catch {
      self.review = nil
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
    do { try await model.restoreCleanup(entry.source, entry.batch.id); await reload() }
    catch { self.error = error.localizedDescription }
  }

  private func remove(_ entry: CleanupTrashEntry) async {
    removingBatch = nil
    do { try await model.emptyCleanup(entry.source, entry.batch.id); await reload() }
    catch { self.error = error.localizedDescription }
  }
}

// MARK: - Risk tiers

/// How much a cleanup costs you: safe files come back by themselves, your work waits in the
/// trash, and removing the trash is final.
enum CleanupTier {
  case safe, work, trash

  var color: Color {
    switch self {
    case .safe: AIMTheme.green
    case .work: AIMTheme.amber
    case .trash: AIMTheme.red
    }
  }
  var symbol: String {
    switch self {
    case .safe: "checkmark.shield.fill"
    case .work: "exclamationmark.triangle.fill"
    case .trash: "trash.fill"
    }
  }
  var rowSymbol: String { self == .safe ? "checkmark.circle.fill" : symbol }
  var title: String {
    switch self {
    case .safe: "Safe to clear"
    case .work: "Your work, check first"
    case .trash: "In the trash"
    }
  }
  var note: String {
    switch self {
    case .safe: "Logs, caches and old copies. The tools make them again when needed."
    case .work: "Chats and files you made. They go to the trash first, so you can bring them back."
    case .trash: "Restore brings items back. Remove for good frees the space and cannot be undone."
    }
  }
}

/// The tinted head of a risk group: the tier's glyph and name, what it means, and its size.
struct CleanupTierHeader: View {
  let tier: CleanupTier
  let size: String
  let detail: String

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: tier.symbol).aimFont(.section).imageScale(.large).foregroundStyle(tier.color)
        .frame(width: 22).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(tier.title).aimText(.section)
        Text(tier.note).aimText(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: AIMTheme.rowSpacing)
      VStack(alignment: .trailing, spacing: 2) {
        Text(size).aimText(.section).monospacedDigit()
        Text(detail).aimText(.secondary).monospacedDigit()
      }
    }
    .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(tier.color.opacity(0.10))
    .accessibilityElement(children: .combine)
  }
}

/// A thin bar of what the tool uses, split by tier.
struct CleanupTierBar: View {
  let parts: [(CleanupTier?, Int64)]

  var body: some View {
    let total = max(parts.reduce(0) { $0 + $1.1 }, 1)
    GeometryReader { proxy in
      HStack(spacing: 2) {
        ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
          if part.1 > 0 {
            Capsule().fill(part.0?.color ?? AIMTheme.track)
              .frame(width: max(4, (proxy.size.width - 4) * CGFloat(part.1) / CGFloat(total)))
          }
        }
      }
    }
    .frame(height: 8)
    .accessibilityHidden(true)
  }
}

extension CleanupPage {
  private func bytes(_ categories: [CleanupGroup]) -> Int64 {
    // A pasted-images row shrinks a chat that its Conversations row already counts, so totals skip it.
    categories.filter { $0.kind != "images" }.flatMap { visible($0) }.reduce(0) { $0 + $1.bytes }
  }
  private func categories(_ tier: CleanupTier) -> [CleanupGroup] {
    shownCategories.filter { tier == .safe ? $0.risk == .safe : $0.risk != .safe }
  }
  private var trashBytes: Int64 { trash.reduce(0) { $0 + $1.batch.bytes } }
  private func items(_ count: Int) -> String { "\(count.grouped) \(count == 1 ? "item" : "items")" }

  /// The trash as the last, red group: Restore stays plain, Remove for good is the red action.
  private var trashGroup: some View {
    AIMCard(bottomInset: 0) {
      VStack(spacing: 0) {
        CleanupTierHeader(tier: .trash, size: MaintenanceStore.size(trashBytes),
                          detail: "\(trash.count.grouped) \(trash.count == 1 ? "batch" : "batches")")
        AIMHairline()
        if trash.isEmpty {
          Text("The trash is empty.").aimText(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 12)
        }
        ForEach(Array(trash.enumerated()), id: \.element.id) { index, entry in
          let batch = entry.batch
          if index > 0 { AIMRowSeparator() }
          HStack(spacing: AIMTheme.sectionSpacing) {
            if all { ProviderMark(providerID: entry.source.providerID, size: 20) }
            VStack(alignment: .leading, spacing: 2) {
              Text("\(all ? entry.source.title + " · " : "")\(items(batch.items.count)) · \(MaintenanceStore.size(batch.bytes))").aimText(.body)
              Text(batch.savedBytes > 0
                ? "Saved \(MaintenanceStore.size(batch.savedBytes)) · \(batch.createdAt.formatted(date: .abbreviated, time: .shortened))"
                : "Moved \(batch.createdAt.formatted(date: .abbreviated, time: .shortened))").aimText(.secondary).monospacedDigit()
              if let count = batch.unmatchedOrganizationIDs?.count, count > 0 {
                Text(count == 1 ? "1 organization without a login" : "\(count) organizations without a login").aimText(.secondary)
              }
            }
            Spacer()
            AIMButton(title: "Restore", icon: .refresh, disabled: busy) { Task { await restore(entry) } }
            Button(role: .destructive) { removingBatch = entry } label: {
              Label("Remove for good", systemImage: "trash").foregroundStyle(AIMTheme.red)
            }
            .buttonStyle(AIMPushButtonStyle()).disabled(busy)
          }
          // 12 pt, the same as the tinted header above, so the card's top and bottom padding match.
          .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 12)
        }
      }
    }
    .transition(.opacity)
  }

  /// The selection line split by tier, so the cost of the cleanup shows before Review.
  private var tierSelectionCard: some View {
    let risk = Dictionary((groups ?? []).flatMap { c in c.items.map { ($0.id, c.risk) } }, uniquingKeysWith: { a, _ in a })
    let picked = selectedItems
    let safe = picked.filter { risk[$0.id] == .safe }.reduce(0) { $0 + $1.bytes }
    let work = picked.filter { risk[$0.id] != .safe }.reduce(0) { $0 + $1.bytes }
    return AIMSection {
      if let untouched = untouchedText {
        HStack(spacing: 6) { AIMIcon(name: .info); Text(untouched) }.aimText(.secondary)
      }
      HStack(spacing: 16) {
        Text(hasSelection ? "\(picked.count.grouped) items selected" : "Nothing selected").aimText(.body)
        dot(.safe, "\(MaintenanceStore.size(safe)) safe")
        dot(.work, "\(MaintenanceStore.size(work)) of your work")
        Spacer()
        AIMButton(title: "Review", tone: .primary, disabled: busy || !hasSelection) { Task { await makeReview() } }
      }
    }
  }

  private func dot(_ tier: CleanupTier, _ text: String) -> some View {
    HStack(spacing: 6) {
      Circle().fill(tier.color).frame(width: 8, height: 8)
      Text(text).aimText(.secondary).monospacedDigit()
    }
  }

  // MARK: Summary first

  /// One answer at the top ("1.2 GB can be freed safely") with one button, then every row with its risk glyph.
  @ViewBuilder var cleanupCards: some View {
    let safeList = categories(.safe)
    let safeBytes = bytes(safeList)
    let workBytes = bytes(categories(.work))
    let total = totalBytes
    AIMCard(bottomInset: 0) {
      HStack(alignment: .center, spacing: AIMTheme.sectionSpacing) {
        VStack(alignment: .leading, spacing: 8) {
          Text("\(MaintenanceStore.size(safeBytes)) can be freed safely").aimText(.title).monospacedDigit()
          Text("\(all ? "\(targets.count) tools use" : "\(toolName) uses") \(MaintenanceStore.size(total)). Logs, caches and old copies come back by themselves.")
            .aimText(.secondary)
          CleanupTierBar(parts: [(.safe, safeBytes), (.work, workBytes), (nil, max(0, total - safeBytes - workBytes))])
            .padding(.top, 2)
          HStack(spacing: 16) {
            dot(.safe, "Safe \(MaintenanceStore.size(safeBytes))")
            dot(.work, "Your work \(MaintenanceStore.size(workBytes))")
            HStack(spacing: 6) {
              Circle().fill(AIMTheme.track).frame(width: 8, height: 8)
              Text("In use or kept \(MaintenanceStore.size(max(0, total - safeBytes - workBytes)))").aimText(.secondary).monospacedDigit()
            }
          }
        }
        Spacer(minLength: AIMTheme.sectionSpacing)
        AIMButton(title: "Clear \(MaintenanceStore.size(safeBytes)) safely", icon: .cleanup, tone: .primary,
                  disabled: busy || safeBytes == 0) {
          selection = Set(safeList.flatMap { visible($0) }.map(\.id))
          selectionRevision &+= 1
          useSamples = false
          Task { await makeReview() }
        }
      }
      .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, 18)
    }
    if let review { reviewCard(review) }
    AIMCard(title: "Everything Cleanup found", divider: true, bottomInset: 4.5, accessory: {
      HStack(spacing: 16) {
        dot(.safe, "Safe")
        dot(.work, "Check first")
      }
    }) {
      if shownCategories.isEmpty {
        HStack {
          Text(range.nothingText(tool: all ? "All tools together" : toolName, total: total)).aimText(.secondary)
          Spacer()
          if range != .all { AIMButton(title: "Show all time") { range = .all } }
        }
        .padding(.horizontal, AIMTheme.cardInset).padding(.vertical, AIMTheme.contentInset)
      } else {
        VStack(spacing: 0) {
          ForEach(Array((categories(.safe) + categories(.work)).enumerated()), id: \.element.id) { index, category in
            if index > 0 { AIMRowSeparator() }
            categoryBlock(category)
          }
        }
        .padding(.top, cleanupHoverInset - AIMTheme.highlightInset)
      }
    }
    .disabled(busy)
    conversationCard
    if hasCodex, !samples.isEmpty { cacheCard }
    tierSelectionCard
    if !trash.isEmpty { trashGroup }
  }
}
