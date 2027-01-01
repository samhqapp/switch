import AIManagerCore
import SwiftUI

// What the day window lists for a search or a chart focus: totals, accounts, models, and the project
// folder tree with the sessions of each folder.

extension OverviewDayDetail {
  /// One account, model and project mix of the day. `search` holds only text the window may show.
  struct Part: Equatable {
    let account: String
    let model: String?
    let project: String?
    var tokens: Int64
    var cost: Double?
    let search: String
    /// False when another source already holds this usage in the model list, the project list or the cost.
    var inModels = true
    var inProjects = true
    var inCost = true
  }

  /// A focus is the exact key of a chart group: an account key, a model, or a project path. Typed text
  /// matches any shown name instead.
  struct Filter: Equatable {
    var focus: String?
    var query = ""

    var isEmpty: Bool { focus == nil && text.isEmpty }
    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    func matches(account: String, model: String?, project: String?, search: String) -> Bool {
      if let focus { return focus == account || focus == model || focus == project }
      let text = self.text
      return text.isEmpty || search.contains(text)
    }
  }

  struct Folder: Identifiable, Equatable {
    /// The real project path, or a plain name such as "Unknown project".
    let id: String
    var name: String
    var tokens: Int64
    var cost: Double?
    var folders: [Folder] = []
    var sessions: [Session] = []
    var canOpen: Bool { !folders.isEmpty || !sessions.isEmpty }
  }

  struct Result: Equatable {
    let tokens: Int64
    let cost: Double?
    let sessions: Int?
    let accounts: [Slice]
    let models: [Slice]
    let folders: [Folder]
  }

  func result(_ filter: Filter) -> Result {
    var matched = filter.isEmpty ? parts : parts.filter {
      filter.matches(account: $0.account, model: $0.model, project: $0.project, search: $0.search)
    }
    // A chosen model or project counts what its chart counts.
    var costed = Self.kept(matched, \.inCost)
    if let focus = filter.focus {
      if matched.contains(where: { $0.model == focus }) {
        matched = Self.kept(matched, \.inModels)
        costed = matched
      } else if matched.contains(where: { $0.project == focus }) {
        matched = Self.kept(matched, \.inProjects)
        costed = matched
      }
    }
    let found = sessions?.filter {
      filter.matches(account: $0.account, model: $0.model, project: $0.project, search: $0.search)
    }
    let accountTokens = Self.accountTokens(matched)
    let costs = costed.compactMap(\.cost)
    return Result(
      tokens: filter.isEmpty ? tokens : min(accountTokens.values.reduce(0, +), tokens),
      cost: filter.isEmpty ? cost : (costs.isEmpty ? nil : costs.reduce(0, +)),
      sessions: found?.count,
      accounts: Self.weigh(accounts, accountTokens),
      models: Self.weigh(models, Self.modelTokens(Self.kept(matched.filter { $0.model != nil }, \.inModels))),
      folders: Self.tree(Self.kept(matched.filter { $0.project != nil }, \.inProjects), sessions: found ?? []))
  }

  /// The parts without the copies another source covers. When only such copies match, they are the
  /// one record of that usage, so they stay.
  private static func kept(_ parts: [Part], _ counts: KeyPath<Part, Bool>) -> [Part] {
    let own = parts.filter { $0[keyPath: counts] }
    return own.isEmpty ? parts : own
  }

  /// An account's usage report and its transcripts on this Mac cover the same tokens, so the larger counts.
  private static func accountTokens(_ parts: [Part]) -> [String: Int64] {
    var sums: [String: (report: Int64, transcript: Int64)] = [:]
    for part in parts {
      if part.model == nil && part.project == nil {
        sums[part.account, default: (0, 0)].report += part.tokens
      } else {
        sums[part.account, default: (0, 0)].transcript += part.tokens
      }
    }
    return sums.mapValues { max($0.report, $0.transcript) }
  }

  private static func modelTokens(_ parts: [Part]) -> [String: Int64] {
    var sums: [String: Int64] = [:]
    for part in parts {
      if let model = part.model { sums[model, default: 0] += part.tokens }
    }
    return sums
  }

  private static func weigh(_ names: [Slice], _ tokens: [String: Int64]) -> [Slice] {
    names.compactMap { name in
      guard let value = tokens[name.id], value > 0 else { return nil }
      return Slice(id: name.id, label: name.label, color: name.color, value: Double(value), service: name.service)
    }.sorted { ($1.value, $0.id) < ($0.value, $1.id) }
  }

  // MARK: Folders

  /// A project inside another listed project becomes its subfolder, and the parent's total includes it.
  private static func tree(_ parts: [Part], sessions: [Session]) -> [Folder] {
    var own: [String: (tokens: Int64, cost: Double?)] = [:]
    for part in parts {
      guard let project = part.project else { continue }
      var sum = own[project] ?? (0, nil)
      sum.tokens += part.tokens
      if let cost = part.cost { sum.cost = (sum.cost ?? 0) + cost }
      own[project] = sum
    }
    let listed = Dictionary(grouping: sessions, by: \.project)
    // A project only its sessions know counts all of them.
    for (project, sessions) in listed where own[project] == nil {
      let costs = sessions.compactMap(\.cost)
      own[project] = (sessions.reduce(0) { $0 + $1.tokens }, costs.isEmpty ? nil : costs.reduce(0, +))
    }
    var children: [String: [String]] = [:]
    var roots: [String] = []
    for path in own.keys {
      if let above = listedParent(of: path, in: own) {
        children[above, default: []].append(path)
      } else {
        roots.append(path)
      }
    }
    func folder(_ path: String, under parent: String?) -> Folder {
      let sum = own[path] ?? (0, nil)
      let inside = sorted((children[path] ?? []).map { folder($0, under: path) })
      let costs = ([sum.cost] + inside.map(\.cost)).compactMap { $0 }
      let name = parent.map { String(path.dropFirst($0.count + 1)) } ?? projectLabel(path)
      return Folder(
        id: path, name: EmailPrivacy.display(name), tokens: inside.reduce(sum.tokens) { $0 + $1.tokens },
        cost: costs.isEmpty ? nil : costs.reduce(0, +), folders: inside, sessions: listed[path] ?? [])
    }
    return sorted(roots.map { folder($0, under: nil) })
  }

  private static func sorted(_ folders: [Folder]) -> [Folder] {
    folders.sorted { ($1.tokens, $0.id) < ($0.tokens, $1.id) }
  }

  private static func listedParent(of path: String, in paths: [String: (tokens: Int64, cost: Double?)]) -> String? {
    guard isPath(path) else { return nil }
    var end = path.endIndex
    while let slash = path[..<end].lastIndex(of: "/"), slash > path.startIndex {
      let candidate = String(path[..<slash])
      if paths[candidate] != nil { return candidate }
      end = slash
    }
    return nil
  }

  static func isPath(_ project: String) -> Bool { project.hasPrefix("/") && project.count > 1 }

  /// The path as the window shows it: "~" for the home folder and emails hidden. Nil in Privacy mode
  /// and for a project with no known folder.
  static func shownPath(_ project: String, privacy: Bool = EmailPrivacy.isPrivacyMode()) -> String? {
    guard isPath(project), !privacy else { return nil }
    return EmailPrivacy.display((project as NSString).abbreviatingWithTildeInPath, privacy: false)
  }

  // MARK: Names

  static func searchText(
    account: String, service: String, model: String?, project: String?, privacy: Bool = EmailPrivacy.isPrivacyMode()
  ) -> String {
    var words = [account, providerName(service), toolName(service)]
    if let model { words.append(modelLabel(model)) }
    if let project {
      words.append(EmailPrivacy.display(projectLabel(project)))
      if let path = shownPath(project, privacy: privacy) {
        words.append(path)
        words.append(EmailPrivacy.display(project, privacy: false))
      }
    }
    // One name per line, so a search never matches across two names.
    return words.joined(separator: "\n").lowercased()
  }

  static func modelLabel(_ model: String) -> String { model == "unknown" ? "Unknown model" : model }

  static func accountName(_ key: String, accounts: [AccountRecord]) -> String? {
    if let record = accounts.first(where: { $0.id.uuidString.lowercased() == key }) { return record.identity.accountLabel }
    if key.hasPrefix("service:") { return providerName(String(key.dropFirst("service:".count))) }
    if let shared = sharedName(key) { return shared }
    return UUID(uuidString: key) == nil ? nil : "Removed account"
  }

  /// The search text that stands for a chart group's key.
  static func focusName(_ key: String, accounts: [AccountRecord]) -> String {
    if let name = accountName(key, accounts: accounts) { return name }
    if isPath(key) { return shownPath(key) ?? EmailPrivacy.display(projectLabel(key)) }
    return modelLabel(key)
  }
}

// MARK: - Folder rows

/// One visible line of the tree.
struct OverviewFolderLine: Identifiable {
  enum Content {
    case folder(OverviewDayDetail.Folder, open: Bool)
    case session(OverviewDayDetail.Session)
  }

  let id: String
  let depth: Int
  let content: Content

  static func visible(_ folders: [OverviewDayDetail.Folder], open: Set<String>, depth: Int = 0) -> [OverviewFolderLine] {
    folders.flatMap { folder -> [OverviewFolderLine] in
      let isOpen = folder.canOpen && open.contains(folder.id)
      let line = OverviewFolderLine(id: "folder:" + folder.id, depth: depth, content: .folder(folder, open: isOpen))
      guard isOpen else { return [line] }
      return [line] + visible(folder.folders, open: open, depth: depth + 1)
        + folder.sessions.map { OverviewFolderLine(id: "session:" + $0.id, depth: depth + 1, content: .session($0)) }
    }
  }
}

struct OverviewFolderRow: View {
  static let height: CGFloat = 28
  static let indent: CGFloat = 18

  let folder: OverviewDayDetail.Folder
  let depth: Int
  let open: Bool
  let privacy: Bool
  let toggle: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovering = false

  private var path: String? { OverviewDayDetail.shownPath(folder.id, privacy: privacy) }

  var body: some View {
    HStack(spacing: 4) {
      if folder.canOpen {
        Button(action: toggle) { label }
          .buttonStyle(OverviewRowButtonStyle())
          .accessibilityValue(open ? "Expanded" : "Collapsed")
      } else {
        label.accessibilityElement(children: .combine)
      }
      if OverviewDayDetail.isPath(folder.id) {
        OverviewCopyFolderButton(path: folder.id, shown: path)
      } else {
        Color.clear.frame(width: OverviewCopyFolderButton.side, height: OverviewCopyFolderButton.side)
      }
    }
    .padding(.trailing, 4)
    .frame(height: Self.height)
    .background(hovering ? AIMTheme.rowHover : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    .onHover { hovering = $0 }
    .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
  }

  private var label: some View {
    HStack(spacing: 7) {
      AIMIcon(name: .chevron).aimFont(.caption).foregroundStyle(.secondary)
        .rotationEffect(.degrees(open ? 90 : 0))
        .animation(AIMMotion.move(reduceMotion: reduceMotion), value: open)
        .frame(width: 12)
        .opacity(folder.canOpen ? 1 : 0)
      AIMIcon(name: .folder).aimFont(.body).foregroundStyle(.secondary).frame(width: 16)
      Text(folder.name).aimText(.body).lineLimit(1).truncationMode(.middle).layoutPriority(1)
        .help(path ?? folder.name)
      // A subfolder's name already continues its parent's path.
      if depth == 0, let path {
        Text(path).aimText(.secondary).lineLimit(1).truncationMode(.middle).help(path)
      }
      Spacer(minLength: 8)
      OverviewRowNumbers(tokens: folder.tokens, cost: folder.cost)
    }
    .padding(.leading, 8 + CGFloat(depth) * Self.indent)
    .frame(height: Self.height)
    .contentShape(Rectangle())
  }
}

/// A session under its folder: the tool, the model and the start time.
struct OverviewFolderSessionRow: View {
  let session: OverviewDayDetail.Session
  let depth: Int

  private var title: String {
    ([session.tool] + [session.model.map(OverviewDayDetail.modelLabel)].compactMap { $0 }).joined(separator: " · ")
  }
  private var time: String? {
    session.start.map { session.continued ? "Continued" : $0.formatted(date: .omitted, time: .shortened) }
  }

  var body: some View {
    HStack(spacing: 7) {
      Text(title).aimText(.body).lineLimit(1).truncationMode(.middle).help(title)
      if let time { Text(time).aimText(.secondary).lineLimit(1).fixedSize().help(time) }
      Spacer(minLength: 8)
      OverviewRowNumbers(tokens: session.tokens, cost: session.cost)
    }
    // Under the folder's name: past the chevron and the folder icon.
    .padding(.leading, 8 + CGFloat(depth) * OverviewFolderRow.indent + 19)
    .padding(.trailing, 4 + 4 + OverviewCopyFolderButton.side)
    .frame(height: OverviewFolderRow.height)
    .accessibilityElement(children: .combine)
  }
}

private struct OverviewRowNumbers: View {
  let tokens: Int64
  let cost: Double?

  var body: some View {
    let price = cost.map(UsagePresentation.formatCurrency) ?? "–"
    HStack(spacing: 8) {
      Text(UsagePresentation.formatTokens(tokens)).aimText(.secondary).monospacedDigit()
        .frame(minWidth: 44, alignment: .trailing)
      Text(price).aimText(.secondary).monospacedDigit()
        .frame(minWidth: 52, alignment: .trailing)
    }
    .lineLimit(1).fixedSize()
  }
}

/// Copies the real folder path. Privacy mode turns it off, because the path would leave the app.
private struct OverviewCopyFolderButton: View {
  static let side: CGFloat = 24

  let path: String
  let shown: String?
  @Environment(\.aimCopyPath) private var copyPath
  @State private var copied = false
  @State private var feedback: Task<Void, Never>?

  private var hint: String {
    guard let shown else { return "Turn off Privacy mode to copy this path" }
    return copied ? "Copied" : "Copy \(shown)"
  }

  var body: some View {
    Button(action: copy) {
      AIMSwapIcon(symbol: (copied ? AIMIcon.Name.check : .copy).symbol)
        .aimFont(.secondary).foregroundStyle(.secondary)
        .frame(width: Self.side - 8, height: Self.side - 8)
    }
    .buttonStyle(AIMIconButtonStyle())
    .frame(width: Self.side, height: Self.side)
    .opacity(shown == nil ? 0.35 : 1)
    .disabled(shown == nil)
    .background { AIMCopyCursor(enabled: shown != nil).allowsHitTesting(false) }
    .help(hint)
    .accessibilityLabel(shown.map { "Copy path \($0)" } ?? hint)
    .onDisappear { feedback?.cancel() }
  }

  private func copy() {
    guard copyPath(path) else { return }
    feedback?.cancel()
    copied = true
    feedback = Task { @MainActor in
      do { try await Task.sleep(for: .milliseconds(1_300)) } catch { return }
      copied = false
    }
  }
}

/// A plain row button: keyboard focus is a faint fill, never a ring.
struct OverviewRowButtonStyle: ButtonStyle {
  @Environment(\.isFocused) private var focused

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(configuration.isPressed ? 0.7 : 1)
      .aimKeyboardTint(focused)
  }
}

// MARK: - Account and model rows

/// An account or model with its bar. A click shows only its usage; a second click shows everything.
struct OverviewDayGroupRow: View {
  let slice: OverviewDayDetail.Slice
  /// The largest value of the list, a full bar.
  let top: Double
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let tokens = UsagePresentation.formatTokens(Int64(slice.value))
    Button(action: action) {
      VStack(spacing: 6) {
        HStack(spacing: 7) {
          if let service = slice.service {
            OverviewServiceTile(service: service)
          } else {
            Circle().fill(slice.color).frame(width: 8, height: 8)
          }
          Text(slice.label).aimText(.body).lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 8)
          Text(tokens).aimText(.secondary).monospacedDigit().lineLimit(1).fixedSize()
        }
        GeometryReader { proxy in
          ZStack(alignment: .leading) {
            Capsule().fill(AIMTheme.track)
            Capsule().fill(slice.color).frame(width: max(proxy.size.width * slice.value / max(top, 1), 3))
          }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
      }
      .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 8)
      .contentShape(Rectangle())
    }
    .buttonStyle(OverviewRowButtonStyle())
    .background(
      selected ? AIMTheme.sidebarSelection : (hovering ? AIMTheme.rowHover : .clear),
      in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    .onHover { hovering = $0 }
    .animation(AIMMotion.fade(AIMMotion.hover), value: hovering)
    .help(selected ? "Show everything again" : "Show only \(slice.label)")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
