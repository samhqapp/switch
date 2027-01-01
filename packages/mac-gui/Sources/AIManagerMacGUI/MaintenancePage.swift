import AIManagerCore
import AppKit
import SwiftUI

/// The saved place inside Utilities: the storage report (Cleanup opens over it), or the Backups sheet.
enum MaintenanceSection: String, CaseIterable {
  case cleanup = "Cleanup"
  case backup = "Backup"
}

struct MaintenancePage: View {
  @ObservedObject var model: AccountViewModel
  @ObservedObject private var store: MaintenanceStore
  /// `.backup` opens the Backups sheet, so every "Open Backup" request and the saved place still work.
  @Binding var section: MaintenanceSection
  @Environment(\.aimPageHeader) private var header
  @Environment(\.preparingPage) private var preparingPage
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var opened: StorageSheet?
  @State private var usage: [String: StorageUsage] = [:]
  @State private var readsRunning = 0
  /// Tools picked while the cleanup sheet was open: only these are read again when it closes.
  @State private var touched: Set<String> = []
  @State private var filesChanged = false
  @State private var hovered: String?
  @State private var free: Int64?

  private static let sheetShare: CGFloat = 0.7
  private static let listName = "maintenance-storage"
  #if AI_MANAGER_PREVIEW
  static private(set) var fileBrowserVisible = false
  #endif

  init(model: AccountViewModel, section: Binding<MaintenanceSection>) {
    self.model = model
    _store = ObservedObject(wrappedValue: model.maintenance)
    _section = section
  }

  private var shown: StorageSheet? { section == .backup ? .backup : opened }
  private var readKey: String? {
    preparingPage || !model.isMainWindowOpen ? nil : store.cleanupSources.map(\.id).joined(separator: ",")
  }
  private var sheetMotion: Animation? {
    guard AIMMotion.isLive else { return nil }
    return reduceMotion ? AIMMotion.fade(AIMMotion.state) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.24)
  }

  var body: some View {
    GeometryReader { proxy in
      ZStack(alignment: .bottom) {
        VStack(spacing: 0) {
          header.padding(.horizontal, AIMTheme.pageMargin)
          report
        }
        ZStack(alignment: .bottom) {
          if let shown {
            sheet(shown)
              .frame(height: (proxy.size.height * Self.sheetShare).rounded())
              .id(shown)
              .transition(reduceMotion ? .opacity : .move(edge: .bottom))
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(sheetMotion, value: shown)
      }
    }
    .background(AIMTheme.page)
    .clipped()
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .task { store.start() }
    .task(id: readKey) {
      guard readKey != nil else { return }
      await read(store.cleanupSources.filter { usage[$0.id] == nil })
    }
    .task(id: store.folder) {
      let folder = store.folder
      let available = await Task.detached(priority: .utility) {
        folder.flatMap { MaintenanceStore.freeSpace(at: $0) }
      }.value
      guard !Task.isCancelled else { return }
      free = available
    }
    .onAppear {
      consumeRequest()
      #if AI_MANAGER_PREVIEW
      if CommandLine.arguments.contains("--file-browser") {
        openTool(MaintenanceStore.allSourcesID)
      }
      #endif
    }
    .onChange(of: store.wantsBackupTab) { _, _ in consumeRequest() }
    .onChange(of: store.sourceID) { _, id in
      if shown == .cleanup, let id { touched.insert(id) }
    }
    .onChange(of: shown) { old, _ in
      hovered = nil
      if old == .cleanup { readTouched() }
    }
  }

  static func showsSourcePicker(_ section: MaintenanceSection) -> Bool { section == .cleanup }

  // MARK: Report

  private var report: some View {
    VStack(spacing: 0) {
      StorageReportTop(
        model: model, store: store, usage: usage, reading: readsRunning > 0, hovered: $hovered,
        reload: { Task { await read(store.cleanupSources) } }, openTool: openTool, openBackup: openBackup)
      if shown == nil {
        AIMScrollView(name: Self.listName, gutter: AIMTheme.pageMargin) { rows }
          .environment(\.aimAnimatesAppearance, false)
          .transition(.identity)
      } else {
        // The window sends a wheel to the smallest scroll view under the pointer, even one behind
        // the sheet. While a sheet is open the same rows are drawn in place without a scroll view.
        Color.clear
          .overlay(alignment: .top) {
            rows.fixedSize(horizontal: false, vertical: true)
              .offset(y: -(AIMPlace.scroll[Self.listName] ?? 0))
          }
          .clipped()
          .transition(.identity)
      }
    }
    .disabled(shown != nil)
    .accessibilityHidden(shown != nil)
    .overlay {
      ZStack {
        if shown != nil {
          Color.black.opacity(0.1).contentShape(Rectangle())
            .onTapGesture(perform: close)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
      }
      .animation(AIMMotion.isLive ? AIMMotion.fade(0.2) : nil, value: shown != nil)
    }
  }

  private var rows: some View {
    StorageRows(
      model: model, store: store, usage: usage,
      openID: shown == .cleanup && !store.cleanupAll ? store.cleanupSource?.id : nil, free: free,
      hovered: $hovered, openTool: openTool, openTrash: { opened = .trash }, openBackup: openBackup)
  }

  // MARK: Sheet

  @ViewBuilder private func sheet(_ kind: StorageSheet) -> some View {
    switch kind {
    case .cleanup:
      StorageSheetPanel(
        title: kind.rawValue, scrollName: nil, close: close
      ) {
        if Self.showsSourcePicker(.cleanup), touched.contains(MaintenanceStore.allSourcesID) {
          MaintenanceSourcePicker(store: store)
        }
      } content: {
        CleanupPage(model: model, store: store, changed: {
          if shown == .cleanup { filesChanged = true }
          else { Task { await read(store.cleanupSources) } }
        })
          #if AI_MANAGER_PREVIEW
          .onAppear { Self.fileBrowserVisible = true }
          .onDisappear { Self.fileBrowserVisible = false }
          #endif
      }
    case .trash:
      StorageSheetPanel(title: kind.rawValue, scrollName: "maintenance-trash", close: close) {
        EmptyView()
      } content: {
        StorageTrashView(
          model: model, entries: store.cleanupSources.flatMap { usage[$0.id]?.trash ?? [] },
          reading: readsRunning > 0, reload: { await read(store.cleanupSources) })
      }
    case .backup:
      StorageSheetPanel(title: kind.rawValue, scrollName: "maintenance-backup", close: close) {
        EmptyView()
      } content: {
        BackupPage(model: model, store: store)
      }
    }
  }

  /// `id` is a tool, or `MaintenanceStore.allSourcesID` for every tool at once.
  private func openTool(_ id: String) {
    touched = [id]
    filesChanged = false
    store.sourceID = id
    opened = .cleanup
  }

  private func openBackup() {
    opened = nil
    section = .backup
  }

  private func close() {
    opened = nil
    section = .cleanup
  }

  private func consumeRequest() {
    guard store.wantsBackupTab else { return }
    store.wantsBackupTab = false
    openBackup()
  }

  // MARK: Sizes

  /// Reads each tool in turn. The old numbers stay on screen until the new ones are in.
  private func read(_ sources: [CleanupSource]) async {
    readsRunning += 1
    defer { readsRunning -= 1 }
    for source in sources {
      guard !Task.isCancelled, model.isMainWindowOpen,
        let next = try? await StorageUsage.read(source, model: model), !Task.isCancelled else { return }
      usage[source.id] = next
    }
  }

  private func readTouched() {
    let ids = touched
    touched = []
    guard filesChanged else { return }
    filesChanged = false
    let all = ids.contains(MaintenanceStore.allSourcesID)
    let sources = store.cleanupSources.filter { all || ids.contains($0.id) }
    Task { await read(sources) }
  }
}

// MARK: - Source picker

/// The button at the right end of the cleanup sheet's top strip: the chosen source, and a searchable list of the others.
struct MaintenanceSourcePicker: View {
  @ObservedObject var store: MaintenanceStore
  @State private var open = false

  var body: some View {
    Button { open.toggle() } label: {
      HStack(spacing: 8) {
        if store.cleanupAll {
          AllToolsMark(size: 18)
          Text("All tools").lineLimit(1)
        } else if let source = store.cleanupSource {
          ProviderMark(providerID: source.providerID, size: 18)
          Text(source.title).lineLimit(1)
            .help(source.title)
        } else {
          Text(store.isLoaded ? "No source found" : "Loading sources…")
        }
        Image(systemName: "chevron.up.chevron.down").aimFont(.secondary).foregroundStyle(.secondary)
      }
    }
    .buttonStyle(AIMPushButtonStyle())
    .disabled(store.sources.isEmpty)
    .accessibilityLabel("Source")
    .accessibilityValue(store.cleanupAll ? "All tools" : store.cleanupSource?.title ?? "None")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      MaintenanceSourcePanel(store: store) { id in
        store.sourceID = id
        open = false
      }
    }
  }
}

/// The list in the picker: a search field on top, then one row for each source.
struct MaintenanceSourcePanel: View {
  @ObservedObject var store: MaintenanceStore
  /// Gets a source id, or `MaintenanceStore.allSourcesID` for "All tools".
  let pick: (String) -> Void
  @AppStorage(EmailPrivacy.key) private var hideEmails = false
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false
  @State private var query = ""
  @FocusState private var focused: Bool

  static let width: CGFloat = 380
  static let rowHeight: CGFloat = 48

  private var choices: [CleanupSource] { store.cleanupSources }
  private var chosenID: String? { store.cleanupAll ? MaintenanceStore.allSourcesID : store.cleanupSource?.id }
  private var text: String { query.trimmingCharacters(in: .whitespaces).lowercased() }
  private var showsAll: Bool { choices.count > 1 && (text.isEmpty || "all tools".contains(text)) }

  private var shown: [CleanupSource] {
    guard !text.isEmpty else { return choices }
    return choices.filter { source in
      [source.title, source.detail, source.accountEmail ?? ""].contains { $0.lowercased().contains(text) }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").aimFont(.body).foregroundStyle(.secondary).accessibilityHidden(true)
        TextField("Search sources", text: $query).textFieldStyle(.plain).focused($focused)
          .accessibilityLabel("Search sources")
        if !query.isEmpty {
          AIMSmallButton(grow: 6) { query = "" } label: { Image(systemName: "xmark.circle.fill").aimFont(.body) }
            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
        }
      }
      .aimFieldChrome(focused: focused)
      .padding(8)
      AIMHairline()
      let rows = shown.count + (showsAll ? 1 : 0)
      if rows == 0 {
        Text("No source matches.").aimText(.secondary).frame(maxWidth: .infinity, minHeight: Self.rowHeight)
      } else {
        AIMScrollView {
          VStack(spacing: 0) {
            if showsAll { allRow }
            ForEach(shown) { row($0) }
          }.padding(.vertical, 4)
        }
        .frame(height: min(CGFloat(rows), 7) * Self.rowHeight + 8)
      }
    }
    .frame(width: Self.width)
    .background(AIMTheme.page)
    .onAppear { focused = true }
  }

  private var allRow: some View {
    let selected = chosenID == MaintenanceStore.allSourcesID
    return PickerRow(selected: selected) { pick(MaintenanceStore.allSourcesID) } content: {
      AllToolsMark(size: 28)
      VStack(alignment: .leading, spacing: 2) {
        Text("All tools").aimText(.body).lineLimit(1)
        Text("\(choices.count) tools").aimText(.secondary).lineLimit(1)
      }
      Spacer(minLength: 0)
      if selected { AIMIcon(name: .check).aimFont(.body).foregroundStyle(AIMTheme.passiveIcon) }
    }
  }

  private func row(_ source: CleanupSource) -> some View {
    PickerRow(selected: source.id == chosenID) { pick(source.id) } content: {
      ProviderMark(providerID: source.providerID, size: 28)
      VStack(alignment: .leading, spacing: 2) {
        Text(source.title).aimText(.body).lineLimit(1)
          .help(source.title)
        Text(detail(source)).aimText(.secondary).lineLimit(1).truncationMode(.middle)
          .help(detail(source))
      }
      Spacer(minLength: 0)
      if source.id == chosenID { AIMIcon(name: .check).aimFont(.body).foregroundStyle(AIMTheme.passiveIcon) }
    }
  }

  private func detail(_ source: CleanupSource) -> String {
    guard let email = source.accountEmail else { return source.detail }
    return "\(source.detail) · \(EmailPrivacy.display(email, hide: hideEmails, privacy: privacyMode))"
  }
}

/// The "All tools" tile: drawn like a provider mark, with a stack glyph.
struct AllToolsMark: View {
  var size: CGFloat = 24

  var body: some View {
    let tile = RoundedRectangle(cornerRadius: size * 0.22)
    Image(systemName: "square.stack.3d.up.fill").resizable().scaledToFit().padding(size * 0.22)
      .frame(width: size, height: size)
      .foregroundStyle(.primary)
      .background(AIMTheme.chatOtherSurface)
      .clipShape(tile)
      .aimBorder(AIMTheme.line, in: tile)
      .uiLint(.item)
      .accessibilityHidden(true)
  }
}

private struct PickerRow<Content: View>: View {
  let selected: Bool
  let action: () -> Void
  @ViewBuilder var content: Content
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) { content }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: MaintenanceSourcePanel.rowHeight, alignment: .leading)
        .background {
          RoundedRectangle(cornerRadius: AIMTheme.tileRadius, style: .continuous)
            .fill(selected ? AIMTheme.rowHighlight : (hovering ? AIMTheme.rowHover : Color.clear))
            .padding(.horizontal, 4).padding(.vertical, AIMTheme.highlightInset)
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

// MARK: - Time range

/// The Cleanup time range: a native pop-up button.
struct CleanupRangeSelect: View {
  @Binding var selection: CleanupDateRange

  var body: some View {
    AIMPopUp(
      options: CleanupDateRange.allCases, selection: $selection, accessibilityLabel: "Time range",
      separatorAfter: [.month, .olderYear], label: \.rawValue)
      .accessibilityIdentifier("cleanup-time-range")
  }
}

enum CleanupDateRange: String, CaseIterable, Identifiable {
  case hour = "Last hour", day = "Last 24 hours", week = "Last 7 days", month = "Last 4 weeks"
  case olderWeek = "Older than 7 days", olderMonth = "Older than 30 days", olderQuarter = "Older than 90 days", olderYear = "Older than 1 year"
  case all = "All time", before = "Before a date", custom = "Custom dates"
  var id: String { rawValue }
  func contains(_ date: Date, now: Date, from: Date, through: Date) -> Bool {
    if self == .all { return true }
    if self == .before { return date < Calendar.current.startOfDay(for: from) }
    if self == .custom {
      let start = Calendar.current.startOfDay(for: from)
      let end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: through)) ?? through
      return start <= date && date < end
    }
    let seconds: TimeInterval
    switch self {
    case .hour: seconds = 3_600
    case .day: seconds = 86_400
    case .week, .olderWeek: seconds = 7 * 86_400
    case .month: seconds = 28 * 86_400
    case .olderMonth: seconds = 30 * 86_400
    case .olderQuarter: seconds = 90 * 86_400
    case .olderYear: seconds = 365 * 86_400
    case .all, .before, .custom: return false
    }
    let cutoff = now.addingTimeInterval(-seconds)
    return [.olderWeek, .olderMonth, .olderQuarter, .olderYear].contains(self) ? date < cutoff : cutoff <= date && date <= now
  }

  /// What the card says when the range hides everything, with what the tool uses in total.
  /// Example: "Nothing older than 30 days. Codex CLI uses 11.7 GB; choose a shorter range to see it."
  func nothingText(tool: String, total: Int64) -> String {
    let size = MaintenanceStore.size(total)
    if total == 0 { return "Nothing to clear. \(tool) has no files that Cleanup lists." }
    switch self {
    case .all: return "Nothing to clear. \(tool) uses \(size), but every item is in use or owned by another app."
    case .olderWeek, .olderMonth, .olderQuarter, .olderYear:
      return "Nothing \(rawValue.lowercased()). \(tool) uses \(size); choose a shorter range to see it."
    case .before, .custom: return "Nothing in these dates. \(tool) uses \(size); choose other dates to see it."
    case .hour, .day, .week, .month:
      return "Nothing in the \(rawValue.lowercased()). \(tool) uses \(size); choose a longer range to see it."
    }
  }
}

// MARK: - Overview card

/// The Overview's Maintenance card: the last three backups across all sets, or a way to start one.
struct RecentBackupsCard: View {
  @ObservedObject var model: AccountViewModel
  @ObservedObject private var store: MaintenanceStore
  let openBackup: (() -> Void)?

  init(model: AccountViewModel, openBackup: (() -> Void)? = nil) {
    self.model = model
    _store = ObservedObject(wrappedValue: model.maintenance)
    self.openBackup = openBackup
  }

  private var pending: Int { model.status?.pendingRecovery.count ?? 0 }
  private static let sizeWidth: CGFloat = 88
  private static let stateWidth: CGFloat = 96

  var body: some View {
    let recent = store.recent
    AIMCard(title: "Recent backups", divider: true, bottomInset: recent.isEmpty ? 0 : AIMTheme.textRowsEndInset, accessory: {
      if pending > 0 {
        Badge(text: "\(pending) interrupted", tint: AIMTheme.amber)
      }
      AIMButton(title: "Open Backup", icon: .database, action: open)
    }) {
      if !store.isLoaded && recent.isEmpty {
        AIMLoadingRows().padding(.bottom, AIMTheme.textRowsEndInset)
      } else if recent.isEmpty {
        HStack(spacing: AIMTheme.sectionSpacing) {
          VStack(alignment: .leading, spacing: 2) {
            Text("No backups yet").aimText(.body)
            Text("Copy your chats and settings to a drive or folder you choose.").aimText(.secondary)
          }
          Spacer(minLength: AIMTheme.rowSpacing)
          AIMButton(title: "Set up a backup", tone: .primary, action: open)
        }
        // Ends 8 pt from the bottom, matching the header button's 8 pt from the top (see textRowsEndInset).
        .padding(.horizontal, AIMTheme.cardInset).padding(.top, AIMTheme.contentInset).padding(.bottom, 8)
      } else {
        VStack(spacing: 0) {
          ForEach(Array(recent.enumerated()), id: \.element.id) { index, backup in
            if index > 0 { AIMRowSeparator() }
            AIMTableRow {
              Text(backup.date.formatted(date: .abbreviated, time: .shortened)).aimText(.body).monospacedDigit()
                .frame(width: 170, alignment: .leading)
                .help(backup.date.formatted(date: .abbreviated, time: .shortened))
              Text(backup.source).aimText(.body).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .help(backup.source)
              Text(MaintenanceStore.size(backup.bytes)).aimText(.body).monospacedDigit()
                .frame(width: Self.sizeWidth, alignment: .trailing)
                .help(MaintenanceStore.size(backup.bytes))
              Badge(text: backup.state, tint: backup.isSafety || backup.state != "Complete" ? AIMTheme.amber : AIMTheme.green)
                .frame(width: Self.stateWidth, alignment: .trailing)
            }
            .transition(.opacity)
          }
        }
      }
    }
    .task { store.start() }
  }

  private func open() {
    if let openBackup { openBackup(); return }
    store.wantsBackupTab = true
    AIManagerNavigation.request.post(.maintenance)
  }
}
