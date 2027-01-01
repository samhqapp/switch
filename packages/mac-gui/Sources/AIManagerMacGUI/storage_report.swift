import AIManagerCore
import SwiftUI

/// What one tool uses on this Mac now, from the same file scan that Cleanup shows.
struct StorageUsage {
  var bytes: Int64 = 0
  /// Files the tools make again by themselves (logs, caches, old copies).
  var safeBytes: Int64 = 0
  var trash: [CleanupTrashEntry] = []
  var error: String?
  /// When this read ended. Every read has its own, so a reload counts even when the sizes stay the same.
  var readAt: Date?

  @MainActor static func read(_ source: CleanupSource, model: AccountViewModel) async throws -> StorageUsage {
    var usage = StorageUsage()
    do {
      for place in source.cleanupLocations {
        let scan = try await model.cleanupScan(place, includeImages: false)
        usage.bytes += scan.totalBytes
        usage.safeBytes += await Task.detached(priority: .utility) {
          scan.categories.lazy.filter { $0.risk == .safe }.reduce(Int64(0)) { total, category in
            category.items.lazy.filter { $0.protectedReason == nil }.reduce(total) { $0 + $1.bytes }
          }
        }.value
        usage.trash += try await model.cleanupTrash(place).map { CleanupTrashEntry(source: place, batch: $0) }
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      usage.error = error.localizedDescription
    }
    usage.readAt = Date()
    return usage
  }
}

extension CleanupTool {
  /// The tool's color in the storage chart. Grok Build and opencode have black and white brands,
  /// so they get their own color here: two equal greys side by side would read as one tool.
  var storageColor: Color {
    switch self {
    case .grok: Color(hex: 0xC98A5B)
    case .opencode: Color(hex: 0x7C8694)
    case .codex: brand(.codex)
    case .claude: brand(.claudeCode)
    case .droid: brand(.droid)
    case .gemini: brand(.geminiCLI)
    case .copilot: brand(ProviderID(rawValue: "copilot"))
    }
  }

  /// The name for a tool that is in the history but no longer on this Mac.
  var storageTitle: String {
    switch self {
    case .codex: "Codex CLI"
    case .claude: "Claude Code"
    case .grok: "Grok Build"
    case .droid: "Droid"
    case .gemini: "Gemini CLI"
    case .copilot: "GitHub Copilot CLI"
    case .opencode: "opencode"
    }
  }

  private func brand(_ id: ProviderID) -> Color {
    UsageBarColor.color(usedPercent: 0, providerID: id) ?? UsageBarColor.neutral
  }
}

extension CleanupSource {
  var storageColor: Color { tool.storageColor }
}

/// The fixed top of Utilities: the total, the two actions, and each tool's share of it over time.
/// Until the history has two days, the chart illustrates the present only.
struct StorageReportTop: View {
  /// Changes on every finished read, also when a reload finds the same sizes.
  private struct ReadState: Equatable {
    let reading: Bool
    let dates: [Date?]
  }

  @StateObject private var history = StorageHistoryStore()
  @State private var spot: StorageChartLayout.Spot?
  @ObservedObject var model: AccountViewModel
  @ObservedObject var store: MaintenanceStore
  let usage: [String: StorageUsage]
  let reading: Bool
  @Binding var hovered: String?
  let reload: () -> Void
  let openTool: (String) -> Void
  let openBackup: () -> Void

  private var focused: CleanupSource? { store.cleanupSources.first { $0.id == hovered } }
  private var caption: String { focused?.title ?? "Used by your AI tools" }
  private var total: Int64? {
    let sources = focused.map { [$0] } ?? store.cleanupSources
    let sizes = sources.compactMap { source -> Int64? in
      guard let result = usage[source.id], result.error == nil else { return nil }
      return result.bytes
    }
    return sizes.isEmpty ? nil : sizes.reduce(0, +)
  }
  private var readCount: Int { store.cleanupSources.filter { usage[$0.id] != nil }.count }
  private var waiting: Bool {
    store.checkedSets.contains { set in
      if case .waiting? = store.status(for: set)?.state { return true }
      return false
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 2) {
        Text(caption).aimText(.secondary).lineLimit(1).accessibilityHidden(true)
        // The total, the spinner and the buttons share one center line.
        HStack(alignment: .center, spacing: AIMTheme.rowSpacing) {
          Group {
            if let total {
              Text(MaintenanceStore.size(total)).aimText(.title).monospacedDigit().aimRolling(total)
            } else {
              Text(reading ? "Reading…" : "—").aimText(.title)
            }
          }
          .lineLimit(1)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(caption)
          .accessibilityValue(total.map { MaintenanceStore.size($0) } ?? (reading ? "Reading" : "Unknown"))
          Spacer(minLength: AIMTheme.sectionSpacing)
          if reading {
            ProgressView().controlSize(.small).frame(width: 16, height: 16).accessibilityLabel("Reading storage")
          }
          AIMButton(title: "Reload", icon: .refresh, disabled: reading || store.cleanupSources.isEmpty, action: reload)
          backupButton
          AIMButton(title: "Clean up all tools", icon: .cleanup, tone: .primary,
                    disabled: store.cleanupSources.isEmpty) { openTool(MaintenanceStore.allSourcesID) }
        }
      }
      .padding(.horizontal, AIMTheme.pageMargin)
      .frame(height: 64)
      StorageChart(
        sources: store.cleanupSources, usage: usage, days: history.days, hovered: $hovered, spot: $spot, open: openTool)
        .padding(.top, AIMTheme.cardGap)
      Text(note).aimText(.secondary).monospacedDigit().lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, AIMTheme.pageMargin).padding(.top, 8)
    }
    .onAppear(perform: keepToday)
    .onChange(of: ReadState(reading: reading, dates: store.cleanupSources.map { usage[$0.id]?.readAt })) { _, _ in
      keepToday()
    }
  }

  /// Adds today to the history once every tool is read. Demo models have no manager and keep nothing.
  private func keepToday() {
    guard !reading, store.isLoaded, model.hasLoaded, model.manager != nil else { return }
    history.record(store.cleanupSources, usage: usage)
  }

  private var note: String {
    if let spot, let day = spot.day, let date = day.date {
      return "\(spot.tool.storageTitle) on \(date.formatted(StorageChart.dayStyle.year())): \(MaintenanceStore.size(day.bytes(of: spot.tool)))"
    }
    let count = store.cleanupSources.count
    if count == 0 { return store.isLoaded && model.hasLoaded ? "No supported tool was found on this Mac." : "Looking for your tools…" }
    if readCount < count { return "Reading your tools: \(readCount.grouped) of \(count.grouped) done." }
    let failed = store.cleanupSources.filter { usage[$0.id]?.error != nil }.count
    if failed == count { return "Storage could not be read. Try Reload." }
    if failed > 0 { return "Showing storage for \(count - failed) of \(count) tools." }
    return history.days.count > 1 ? "Each color is one tool's share over time."
      : "The curve is an illustration. Only the sizes at Now are measured. History starts on the second day."
  }

  @ViewBuilder private var backupButton: some View {
    if store.isBackingUp {
      AIMButton(title: "Cancel backup") { store.cancelBackup() }
    } else if store.folder == nil || store.checkedSets.isEmpty {
      AIMButton(title: "Set up backups", icon: .backup, action: openBackup)
    } else {
      AIMButton(title: BackupChecklistText.button(store.checkedSets.count), icon: .backup,
                disabled: waiting || store.isRestoring) { store.backUpNow(store.checkedSets) }
    }
  }
}

/// One stacked area from edge to edge: each tool is a band, over the days that were really read.
/// Before the second day the bands rise from zero to the present sizes: paler, under a dashed line and
/// without dates, so nobody takes the curve for measured history.
struct StorageChart: View {
  let sources: [CleanupSource]
  let usage: [String: StorageUsage]
  let days: [StorageDay]
  @Binding var hovered: String?
  @Binding var spot: StorageChartLayout.Spot?
  let open: (String) -> Void

  /// The same with and without dates, so the rows below never move.
  static let height: CGFloat = 180
  private static let axisHeight: CGFloat = 20
  /// The days are stored as dates without a time, so their labels never shift with the time zone.
  static let dayStyle = Date.FormatStyle(timeZone: .gmt).month(.abbreviated).day()

  private var now: StorageDay {
    let sizes = sources.map { ($0.tool.rawValue, usage[$0.id]?.bytes ?? 0) }
    return StorageDay(day: "", bytes: Dictionary(sizes, uniquingKeysWith: +))
  }
  private var active: CleanupTool? { spot?.tool ?? sources.first { $0.id == hovered }?.tool }

  var body: some View {
    let layout = StorageChartLayout(days: days, now: now)
    let active = active
    VStack(spacing: 0) {
      GeometryReader { proxy in
        ZStack {
          if layout.tools.isEmpty { Rectangle().fill(AIMTheme.tileFill) }
          ForEach(layout.tools, id: \.self) { tool in
            StorageBand(layout: layout, tool: tool).fill(tool.storageColor)
              .opacity(active == nil || active == tool ? (layout.showsTime ? 0.86 : 0.6) : 0.2)
          }
          if !layout.showsTime, let top = layout.tools.last {
            StorageBand(layout: layout, tool: top, topLineOnly: true)
              .stroke(Color.secondary, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
          }
        }
        .clipped()
        .animation(AIMMotion.fade(AIMMotion.hover), value: active)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
          switch phase {
          case .active(let point): pick(layout.spot(point, in: proxy.size))
          case .ended: pick(nil)
          }
        }
        .onTapGesture { point in
          guard let tool = layout.spot(point, in: proxy.size)?.tool,
            let source = sources.first(where: { $0.tool == tool }) else { return }
          open(source.id)
        }
      }
      axis(layout.showsTime ? layout.labels.map { $0.formatted(Self.dayStyle) }
        : layout.tools.isEmpty ? [] : ["Illustration from zero", "Now"])
    }
    .frame(height: Self.height)
    // A sheet or a row took over: the chart's own pick must not stay lit.
    .onChange(of: hovered) { _, id in
      if let spot, let source = sources.first(where: { $0.tool == spot.tool }), source.id != id { self.spot = nil }
    }
    .onDisappear { spot = nil }
    // The rows below hold the same tools as real buttons, so the chart reads as one picture.
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isImage)
    .accessibilityLabel(layout.showsTime ? "Storage used by each tool over time" : "Storage used by each tool now")
    .accessibilityValue(spoken(layout))
  }

  private func pick(_ next: StorageChartLayout.Spot?) {
    guard next != spot else { return }
    let old = spot.flatMap { spot in sources.first { $0.tool == spot.tool }?.id }
    spot = next
    if let next {
      hovered = sources.first { $0.tool == next.tool }?.id
    } else if hovered == old {
      hovered = nil
    }
  }

  private func axis(_ labels: [String]) -> some View {
    HStack(spacing: 0) {
      ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
        if index > 0 { Spacer(minLength: 8) }
        Text(label).aimText(.secondary).monospacedDigit().lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, AIMTheme.pageMargin)
    .frame(height: Self.axisHeight, alignment: .bottom)
  }

  private func spoken(_ layout: StorageChartLayout) -> String {
    let sizes = sources.compactMap { source -> String? in
      guard let bytes = usage[source.id]?.bytes, bytes > 0 else { return nil }
      return "\(source.title) \(MaintenanceStore.size(bytes))"
    }.joined(separator: ", ")
    guard layout.showsTime, let first = days.first, let last = days.last,
      let start = first.date, let end = last.date else { return sizes }
    func total(_ day: StorageDay) -> String {
      MaintenanceStore.size(CleanupTool.allCases.reduce(0) { $0 + day.bytes(of: $1) })
    }
    let change = "From \(total(first)) on \(start.formatted(Self.dayStyle.year())) to \(total(last)) on \(end.formatted(Self.dayStyle.year()))"
    return sizes.isEmpty ? change : "\(change). Now: \(sizes)"
  }
}

extension StorageChartLayout {
  func spot(_ point: CGPoint, in size: CGSize) -> Spot? {
    guard size.width > 0, size.height > 0 else { return nil }
    return spot(x: point.x / size.width, height: 1 - point.y / size.height)
  }
}

/// One tool's band, with straight lines between the real days: a curve would show sizes nobody measured.
/// The first illustration has enough samples to look like a smooth curve.
private struct StorageBand: Shape {
  let layout: StorageChartLayout
  let tool: CleanupTool
  /// Only the band's upper edge, for a stroke.
  var topLineOnly = false

  func path(in rect: CGRect) -> Path {
    let edges = layout.edges(of: tool)
    guard !edges.isEmpty else { return Path() }
    func point(_ index: Int, _ height: Double) -> CGPoint {
      CGPoint(x: rect.minX + rect.width * layout.positions[index], y: rect.maxY - rect.height * height)
    }
    var path = Path()
    if topLineOnly {
      path.addLines(edges.indices.map { point($0, edges[$0].top) })
      return path
    }
    path.addLines(edges.indices.map { point($0, edges[$0].top) } + edges.indices.reversed().map { point($0, edges[$0].bottom) })
    path.closeSubpath()
    return path
  }
}

/// The part that scrolls: one row for each tool, then the trash and the backups.
struct StorageRows: View {
  @ObservedObject var model: AccountViewModel
  @ObservedObject var store: MaintenanceStore
  let usage: [String: StorageUsage]
  /// The tool whose sheet is open.
  let openID: String?
  /// Free space on the backup folder's disk.
  let free: Int64?
  @Binding var hovered: String?
  let openTool: (String) -> Void
  let openTrash: () -> Void
  let openBackup: () -> Void

  private static let safeWidth: CGFloat = 170
  private static let backupWidth: CGFloat = 220
  private static let sizeWidth: CGFloat = 84

  private var trash: [CleanupTrashEntry] { store.cleanupSources.flatMap { usage[$0.id]?.trash ?? [] } }
  private var interrupted: Int { model.status?.pendingRecovery.count ?? 0 }

  var body: some View {
    VStack(spacing: 0) {
      ForEach(store.cleanupSources) { toolRow($0) }
      trashRow.padding(.top, 6)
      backupRow
    }
    .padding(.horizontal, AIMTheme.pageMargin - StorageRowStyle.inset)
    .padding(.top, 6).padding(.bottom, AIMTheme.pageMargin)
  }

  private func toolRow(_ source: CleanupSource) -> some View {
    let mine = usage[source.id]
    return Button { openTool(source.id) } label: {
      HStack(spacing: 12) {
        Circle().fill(source.storageColor).frame(width: 8, height: 8).accessibilityHidden(true)
        ProviderMark(providerID: source.providerID, size: 20)
        Text(source.title).aimText(.body).lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text(safeText(mine)).aimText(.secondary, tint: mine?.error == nil ? nil : AIMTheme.amber).monospacedDigit().lineLimit(1)
          .frame(width: Self.safeWidth, alignment: .leading)
          .help(mine?.error ?? safeText(mine))
        Text(backupText(source)).aimText(.secondary).monospacedDigit().lineLimit(1)
          .frame(width: Self.backupWidth, alignment: .leading)
          .help(backupText(source))
        sizeText(mine.map { $0.error == nil ? MaintenanceStore.size($0.bytes) : "Unknown" } ?? "…")
        chevron
      }
    }
    .buttonStyle(StorageRowStyle(selected: openID == source.id))
    .onHover { inside in
      if inside, !AIMScrollBarModel.isScrolling { hovered = source.id } else if hovered == source.id { hovered = nil }
    }
    .accessibilityHint("Opens what this tool keeps and what you can clear")
  }

  private func safeText(_ usage: StorageUsage?) -> String {
    guard let usage else { return "Reading…" }
    if usage.error != nil { return "Could not be read" }
    return usage.safeBytes > 0 ? "\(MaintenanceStore.size(usage.safeBytes)) safe to clear" : "Nothing safe to clear"
  }

  private func backupText(_ source: CleanupSource) -> String {
    guard source.backupService != nil else { return "No backup support yet" }
    if let set = store.set(for: source), store.runningSetID == set.id { return "Backing up…" }
    guard let date = store.lastBackup(of: source) else { return store.isLoaded ? "Never backed up" : "" }
    return "Backed up \(date.formatted(date: .abbreviated, time: .shortened))"
  }

  private var trashRow: some View {
    let trash = trash
    return Button(action: openTrash) {
      HStack(spacing: 12) {
        rowIcon(.trash)
        Text("Trash").aimText(.body)
        Text(trash.isEmpty ? "Empty" : "Put files back or remove them for good").aimText(.secondary).lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
        sizeText(MaintenanceStore.size(trash.reduce(0) { $0 + $1.batch.bytes }))
        chevron
      }
    }
    .buttonStyle(StorageRowStyle())
  }

  private var backupRow: some View {
    Button(action: openBackup) {
      HStack(spacing: 12) {
        rowIcon(.backup)
        Text("Backups").aimText(.body)
        Text(backupDetail).aimText(.secondary).lineLimit(1).truncationMode(.middle)
          .frame(maxWidth: .infinity, alignment: .leading)
          .help(backupDetail)
        if interrupted > 0 { Badge(text: "\(interrupted) interrupted", tint: AIMTheme.amber) }
        if store.folder != nil, let free {
          Text("\(MaintenanceStore.size(free)) free").aimText(.secondary).monospacedDigit()
        }
        chevron
      }
    }
    .buttonStyle(StorageRowStyle())
  }

  private var backupDetail: String {
    guard let folder = store.folder else { return "Choose a folder, a schedule and the tools to copy" }
    let schedule = switch store.shared.schedule {
    case .off: "only when you choose"
    case .daily: "every day"
    case .weekly: "every week"
    }
    return "Backs up \(schedule) to \(store.displayPath(folder))"
  }

  /// As wide as a tool row's dot and mark together, so every name starts on one line.
  private func rowIcon(_ name: AIMIcon.Name) -> some View {
    AIMIcon(name: name).aimFont(.body).foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
  }

  private func sizeText(_ text: String) -> some View {
    Text(text).aimText(.body).fontWeight(.semibold).monospacedDigit().lineLimit(1)
      .frame(width: Self.sizeWidth, alignment: .trailing)
  }

  private var chevron: some View {
    AIMIcon(name: .chevron).aimFont(.secondary).foregroundStyle(.secondary).frame(width: 14)
  }
}

/// A full-width row button. Hover, press, keyboard focus and the open row are fills, never outlines.
struct StorageRowStyle: ButtonStyle {
  static let inset: CGFloat = 12
  var selected = false

  func makeBody(configuration: Configuration) -> some View {
    Face(configuration: configuration, selected: selected)
  }

  private struct Face: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: AIMTheme.radius, style: .continuous)
      configuration.label
        .padding(.horizontal, StorageRowStyle.inset)
        .frame(maxWidth: .infinity, minHeight: 42)
        .background {
          ZStack {
            shape.fill(AIMTheme.rowHover).opacity(hovering || configuration.isPressed || selected ? 1 : 0)
            shape.fill(AIMTheme.focusTint).opacity(focused ? 1 : 0)
          }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
    }
  }
}
