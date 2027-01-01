import AIManagerCore
import SwiftUI

// The window a click on a Home chart or heatmap day opens: the day's totals, a search over projects,
// accounts and models, the project folders with their sessions, and the account or model list.
// Everything comes from the stored usage history (UsageHistorySnapshot points,
// UsageHistory.daySessions); nothing new is kept on disk. The search lives in overview_day_search.swift.

/// A tapped chart day; the sheet item.
struct OverviewDayPick: Identifiable, Equatable {
  let day: String
  let tokens: Int64
  /// The key of the tapped chart group: an account key, a model, or a project path. The window opens
  /// searched for it. Nil, and the folded "other" group, show the whole day.
  var focus: String? = nil
  /// Tokens of each day around this one, for the day bars and the previous and next buttons.
  var nearby: [String: Int64] = [:]
  var id: String { focus.map { day + "\n" + $0 } ?? day }
}

struct OverviewDayDetail: Equatable {
  struct Slice: Identifiable, Equatable {
    let id: String
    let label: String
    let color: Color
    /// USD in `byAccount` and `byModel` when `byCost`, else tokens.
    let value: Double
    /// The tool of an account slice (nil for models and Other); drawn as its brand tile.
    var service: String?
  }

  struct Session: Identifiable, Equatable {
    let id: String
    let title: String
    let tool: String
    let start: Date?
    /// The session began on an earlier day, so its start time is not this day's.
    let continued: Bool
    let tokens: Int64
    let cost: Double?
    let account: String
    let model: String?
    let project: String
    /// The names a search matches.
    let search: String
  }

  static let maxSlices = 6

  let day: String
  let tokens: Int64
  let cost: Double?
  /// Nil when the stored statistics hold no per-session data for the day.
  let sessions: [Session]?
  let byAccount: [Slice]
  let byModel: [Slice]
  /// The splits weigh USD; with no priced usage they weigh tokens.
  let byCost: Bool
  /// Every account and model of the day, for the searched lists (`byAccount` and `byModel` fold the tail).
  let accounts: [Slice]
  let models: [Slice]
  let parts: [Part]

  /// A zero-token day has no sheet.
  static func make(
    day: String, tokens: Int64, input: OverviewDayInput, accounts: [AccountRecord]
  ) -> OverviewDayDetail? {
    guard tokens > 0 else { return nil }
    let points = input.points.filter { $0.day == day }
    // A provider's report and the transcripts on this Mac can hold the same usage; the history marks
    // the copy that a model list, a project list or a cost total leaves out.
    let costs = points.filter { $0.includeCost != false }.compactMap(\.costUSD)
    let cost = costs.isEmpty ? nil : costs.reduce(0, +)
    let byCost = (cost ?? 0) > 0
    // A transcript with no account of its own belongs to the only saved account of its tool.
    var sole: [String: String] = [:]
    for (service, group) in Dictionary(grouping: accounts, by: { $0.identity.providerID.rawValue }) where group.count == 1 {
      sole[service] = group[0].id.uuidString.lowercased()
    }
    func accountKey(_ id: String?, _ service: String) -> String { id ?? sole[service] ?? "service:" + service }

    struct Sum { var service = ""; var account = Int64(0); var transcript = Int64(0); var cost = 0.0 }
    struct Mix: Hashable {
      let account: String, service: String, model: String?, project: String?
      let inModels: Bool, inProjects: Bool, inCost: Bool
    }
    var accountSums: [String: Sum] = [:]
    var modelSums: [String: Sum] = [:]
    var mixes: [Mix: (tokens: Int64, cost: Double?)] = [:]
    for point in points {
      let key = accountKey(point.accountID, point.service)
      var sum = accountSums[key] ?? Sum()
      sum.service = point.service
      let isTranscript = point.model != nil || point.project != nil
      if isTranscript { sum.transcript += point.tokens } else { sum.account += point.tokens }
      if point.includeCost != false { sum.cost += point.costUSD ?? 0 }
      accountSums[key] = sum
      if isTranscript {
        var model = modelSums[point.model ?? "unknown"] ?? Sum()
        model.service = point.service
        if point.modelGroup != false {
          model.transcript += point.tokens
          model.cost += point.costUSD ?? 0
        }
        modelSums[point.model ?? "unknown"] = model
      }
      let mix = Mix(
        account: key, service: point.service, model: isTranscript ? point.model ?? "unknown" : nil, project: point.project,
        inModels: point.modelGroup != false, inProjects: point.projectGroup != false, inCost: point.includeCost != false)
      var total: (tokens: Int64, cost: Double?) = mixes[mix] ?? (0, nil)
      total.tokens += point.tokens
      if let usd = point.costUSD { total.cost = (total.cost ?? 0) + usd }
      mixes[mix] = total
    }

    var ranks: [String: Int] = [:]
    let accountRows = accountSums.map { key, sum in (key, sum, byCost ? sum.cost : Double(max(sum.account, sum.transcript))) }
      .sorted { ($1.2, $0.0) < ($0.2, $1.0) }
    let accountSlices = accountRows.map { key, sum, value in
      let rank = ranks[sum.service, default: 0]
      ranks[sum.service] = rank + 1
      // Already masked by the stored privacy settings.
      return Slice(
        id: key, label: accountName(key, accounts: accounts) ?? "Removed account",
        color: OverviewPalette.account(service: sum.service, rank: rank), value: value,
        service: sum.service.isEmpty ? nil : sum.service)
    }

    var taken = Set<Int>()
    let modelRows = modelSums.map { key, sum in (key, byCost ? sum.cost : Double(sum.transcript)) }
      .sorted { ($1.1, $0.0) < ($0.1, $1.0) }
    let modelSlices = modelRows.map { key, value in
      Slice(id: key, label: modelLabel(key), color: OverviewPalette.color(key, taken: &taken), value: value)
    }

    func search(_ account: String, _ service: String, _ model: String?, _ project: String?) -> String {
      searchText(
        account: accountName(account, accounts: accounts) ?? "Removed account", service: service, model: model,
        project: project)
    }
    let parts = mixes.map { mix, total in
      Part(
        account: mix.account, model: mix.model, project: mix.project, tokens: total.tokens, cost: total.cost,
        search: search(mix.account, mix.service, mix.model, mix.project),
        inModels: mix.inModels, inProjects: mix.inProjects, inCost: mix.inCost)
    }.sorted { ($1.tokens, $0.search) < ($0.tokens, $1.search) }

    var rows: [Session]?
    if let sessions = input.sessions, !sessions.isEmpty {
      let epoch = OverviewDay.epoch(day)
      rows = sessions.map { session in
        let continued = session.start.map { Int(($0.timeIntervalSince1970 / 86_400).rounded(.down)) != epoch } ?? true
        let account = accountKey(session.accountID, session.service)
        return Session(
          id: session.id, title: projectLabel(session.project), tool: toolName(session.service), start: session.start,
          continued: continued, tokens: session.tokens, cost: session.costUSD, account: account, model: session.model,
          project: session.project, search: search(account, session.service, session.model, session.project))
      }
    }
    return OverviewDayDetail(
      day: day, tokens: tokens, cost: cost, sessions: rows, byAccount: slices(accountSlices), byModel: slices(modelSlices),
      byCost: byCost, accounts: accountSlices, models: modelSlices, parts: parts)
  }

  /// The largest slices, then one "Other" for the rest. A group with no value has no slice.
  static func slices(_ all: [Slice]) -> [Slice] {
    let all = all.filter { $0.value > 0 }
    guard all.count > maxSlices else { return all }
    let rest = all.dropFirst(maxSlices)
    return Array(all.prefix(maxSlices)) + [Slice(id: "other", label: "Other", color: OverviewPalette.other, value: rest.reduce(0) { $0 + $1.value })]
  }

  static func providerName(_ service: String) -> String {
    ProviderID(rawValue: service).guiName
  }

  /// "Claude Code (shared)" for a `shared:<service>` group of history points, else nil.
  static func sharedName(_ key: String) -> String? {
    UsageHistory.sharedService(key).map { providerName($0) + " (shared)" }
  }

  static func toolName(_ service: String) -> String {
    switch service {
    case ProviderID.codex.rawValue: "Codex CLI"
    case ProviderID.claudeCode.rawValue: "Claude Code"
    default: providerName(service)
    }
  }

  static func projectLabel(_ project: String) -> String {
    let name = URL(fileURLWithPath: project).lastPathComponent
    return project.hasPrefix("/") && !name.isEmpty ? name : project
  }
}

// MARK: - Sheet

struct OverviewDaySheet: View {
  private enum Split: Hashable { case account, model }

  let pick: OverviewDayPick
  let load: (String) async -> OverviewDayInput
  let accounts: [AccountRecord]
  let hideEmails: Bool
  let close: () -> Void
  /// Loaded by the sheet; a render check passes it ready.
  @State var detail: OverviewDayDetail?
  /// The day on screen after a step or a click on a day bar; nil is the picked day.
  @State private var stepped: String? = nil
  @State private var split = Split.account
  @State private var query = ""
  /// The exact chart group `query` names. Typing drops it, and the text matches any name.
  @State private var focus: String? = nil
  /// The folders the person opened or closed; the largest folder starts open.
  @State private var toggled: Set<String> = []
  @FocusState private var searching: Bool
  @AppStorage(EmailPrivacy.privacyModeKey) private var privacyMode = false

  static let size = CGSize(width: 720, height: 576)
  private static let listWidth: CGFloat = 236

  private var filter: OverviewDayDetail.Filter { .init(focus: focus, query: query) }

  private var nearby: OverviewDayNearby {
    OverviewDayNearby(totals: pick.nearby, day: stepped ?? pick.day, tokens: pick.tokens)
  }

  private struct LoadKey: Equatable {
    let day: String
    let names: [String]
  }

  var body: some View {
    let nearby = self.nearby
    let day = nearby.day
    let tokens = nearby.totals[day] ?? pick.tokens
    // Numbers wait for their own day; the lists stay, dimmed, until the new day is read.
    let current = detail?.day == day
    let listed = detail?.result(filter)
    let result = current ? listed : nil
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        header(nearby)
        totals(result, day: tokens).padding(.top, 16)
        Group {
          if nearby.active.count > 1 {
            OverviewDayTimeline(nearby: nearby) { stepped = $0 }
          } else {
            splitBar(result)
          }
        }
        .padding(.top, 14)
        tools.padding(.top, 14)
      }
      .padding(.horizontal, AIMTheme.pageMargin)
      .padding(.top, 18)
      if let detail, let listed {
        lists(detail, listed)
          .opacity(current ? 1 : 0.45)
          .allowsHitTesting(current)
          .animation(AIMMotion.fade(AIMMotion.state), value: current)
      } else {
        Spacer(minLength: 0)
      }
    }
    .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
    .background(Color(nsColor: .windowBackgroundColor))
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .onExitCommand(perform: close)
    .onAppear(perform: start)
    // Read again for another day, and on any change to how a name shows: a rename, Hide email addresses,
    // or Privacy mode. A newer read cancels this one, and a cancelled read never reaches the screen.
    .task(id: LoadKey(
      day: day, names: [String(privacyMode), String(hideEmails)] + accounts.map(\.identity.accountLabel))
    ) {
      // The field shows a name too, so it follows the same change.
      if let focus { query = OverviewDayDetail.focusName(focus, accounts: accounts) }
      let input = await load(day)
      guard !Task.isCancelled else { return }
      detail = OverviewDayDetail.make(day: day, tokens: tokens, input: input, accounts: accounts)
      // The history can know a key the saved accounts do not, such as a removed account's.
      if let focus, let account = detail?.accounts.first(where: { $0.id == focus }) { query = account.label }
    }
  }

  // MARK: Search

  private func start() {
    guard let key = pick.focus, !key.isEmpty, key != "other", focus == nil, query.isEmpty else { return }
    show(key)
    // An account opens on what it used; a model or a project opens on who used it.
    split = OverviewDayDetail.accountName(key, accounts: accounts) == nil ? .account : .model
  }

  private func show(_ key: String?) {
    focus = key
    query = key.map { OverviewDayDetail.focusName($0, accounts: accounts) } ?? ""
  }

  private var typed: Binding<String> {
    Binding(get: { query }, set: { text in
      // The field also writes its own text back when it gets focus; only an edit drops the exact group.
      guard text != query else { return }
      query = text
      focus = nil
    })
  }

  // MARK: Header

  /// The tool of the account the window is about.
  private var focusService: String? {
    guard let focus else { return nil }
    return detail?.accounts.first { $0.id == focus }?.service
      ?? accounts.first { $0.id.uuidString.lowercased() == focus }?.identity.providerID.rawValue
  }

  private func header(_ nearby: OverviewDayNearby) -> some View {
    let day = OverviewDay.title(nearby.day)
    let title = focus == nil ? day : query
    let note = focus == nil ? "All accounts" : day
    return HStack(spacing: 12) {
      if let focusService { ProviderMark(providerID: ProviderID(rawValue: focusService), size: 28) }
      VStack(alignment: .leading, spacing: 1) {
        Text(title).aimText(.heading).lineLimit(1).truncationMode(.middle).help(title)
          .accessibilityAddTraits(.isHeader)
        Text(note).aimText(.secondary).lineLimit(1).help(note)
      }
      Spacer(minLength: 12)
      if !filter.isEmpty { AIMButton(title: "Show all") { show(nil) } }
      if nearby.active.count > 1 {
        step("Previous day with usage", to: nearby.previous, turned: true)
        step("Next day with usage", to: nearby.next, turned: false)
      }
      AIMIconButton(icon: .close, label: "Close", action: close)
        .frame(width: AIMTheme.controlHeight, height: AIMTheme.controlHeight)
    }
    .frame(height: 38)
  }

  private func step(_ label: String, to day: String?, turned: Bool) -> some View {
    AIMIconButton(icon: .chevron, label: label, disabled: day == nil) { stepped = day ?? stepped }
      .rotationEffect(.degrees(turned ? 180 : 0))
      .opacity(day == nil ? 0.35 : 1)
      .frame(width: AIMTheme.controlHeight, height: AIMTheme.controlHeight)
  }

  // MARK: Totals

  private func totals(_ result: OverviewDayDetail.Result?, day: Int64) -> some View {
    let tokens = result?.tokens ?? (filter.isEmpty ? day : nil)
    return HStack(alignment: .top, spacing: 12) {
      total("Tokens", tokens.map { UsagePresentation.formatTokens($0) })
      total("Estimated cost", result.map { $0.cost.map(UsagePresentation.formatCurrency) ?? "–" })
      total("Sessions", result.map { $0.sessions.map { "\($0)" } ?? "–" })
      if filter.isEmpty {
        total("Active accounts", result.map { "\($0.accounts.count)" })
      } else {
        total("Share of all tokens", result.map { Self.percent(Double($0.tokens), of: Double(day)) })
      }
    }
  }

  private func total(_ label: String, _ value: String?) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(label).aimText(.secondary).lineLimit(1)
        .help(label)
      Text(value ?? " ").aimText(.title).monospacedDigit().lineLimit(1).aimRolling(value)
        .help(value ?? "")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private static func percent(_ value: Double, of total: Double) -> String {
    let share = value / max(total, 1) * 100
    if share <= 0 { return "0%" }
    return share < 1 ? "<1%" : "\(Int(share.rounded()))%"
  }

  @ViewBuilder private func splitBar(_ result: OverviewDayDetail.Result?) -> some View {
    let slices = result.map { OverviewDayDetail.slices(split == .account ? $0.accounts : $0.models) } ?? []
    OverviewDayBar(slices: slices, total: slices.reduce(0) { $0 + $1.value })
  }

  // MARK: Tools

  /// The field and the selected segment are both 28 pt tall, so their top and bottom edges line up.
  private var tools: some View {
    HStack(spacing: 8) {
      HStack(spacing: 6) {
        AIMIcon(name: .search).aimFont(.body).foregroundStyle(.secondary)
        TextField("Search projects, accounts, models", text: typed)
          .textFieldStyle(.plain)
          .focused($searching)
          // Esc clears typed text first. A chart's own search was not typed, so Esc closes the window.
          .onExitCommand { if focus == nil, !query.isEmpty { query = "" } else { close() } }
          .accessibilityLabel("Search projects, accounts and models")
        if !query.isEmpty {
          AIMSmallButton(grow: 6) { show(nil) } label: { Image(systemName: "xmark.circle.fill").aimFont(.body) }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("Clear search").accessibilityLabel("Clear search")
        }
      }
      .aimFieldChrome(focused: searching)
      .contentShape(Rectangle())
      .onTapGesture { searching = true }
      OverviewDaySegments(options: [(Split.account, "Accounts"), (.model, "Models")], selection: $split)
    }
  }

  // MARK: Lists

  private func lists(_ detail: OverviewDayDetail, _ result: OverviewDayDetail.Result) -> some View {
    AIMScrollView(edgeFade: .windowBackgroundColor) {
      HStack(alignment: .top, spacing: 24) {
        folders(result).frame(maxWidth: .infinity, alignment: .topLeading)
        groups(detail, result).frame(width: Self.listWidth, alignment: .topLeading)
      }
      .padding(.horizontal, AIMTheme.pageMargin)
      .padding(.top, 14)
      .padding(.bottom, 20)
    }
    .frame(maxHeight: .infinity)
  }

  @ViewBuilder private func folders(_ result: OverviewDayDetail.Result) -> some View {
    let open = toggled.symmetricDifference(result.folders.first.map { [$0.id] } ?? [])
    VStack(alignment: .leading, spacing: 6) {
      Text("Projects").aimText(.secondary)
      if result.folders.isEmpty {
        // No transcripts on this Mac for the day (removed, or used on another computer).
        Text(filter.isEmpty
          ? "No sessions on this Mac for this day. The totals come from the account's usage report."
          : "No project matches.")
          .aimText(.secondary)
      } else {
        LazyVStack(spacing: 0) {
          ForEach(OverviewFolderLine.visible(result.folders, open: open)) { line in
            switch line.content {
            case .folder(let folder, let isOpen):
              OverviewFolderRow(folder: folder, depth: line.depth, open: isOpen, privacy: privacyMode) {
                toggled.formSymmetricDifference([folder.id])
              }
            case .session(let session):
              OverviewFolderSessionRow(session: session, depth: line.depth)
            }
          }
        }
        // The row highlight starts 8 pt before the text.
        .padding(.horizontal, -8)
      }
    }
  }

  @ViewBuilder private func groups(_ detail: OverviewDayDetail, _ result: OverviewDayDetail.Result) -> some View {
    // The list that holds the chosen group keeps its other rows, so another one is a click away.
    let chosen = (split == .account ? detail.accounts : detail.models).contains { $0.id == focus }
    let source = chosen ? detail.result(.init()) : result
    let rows = split == .account ? source.accounts : source.models
    VStack(alignment: .leading, spacing: 6) {
      Text(split == .account ? "Accounts" : "Models").aimText(.secondary)
      if rows.isEmpty {
        Text(filter.isEmpty ? "No split is available for this day."
          : (split == .account ? "No account matches." : "No model matches."))
          .aimText(.secondary)
      } else {
        LazyVStack(spacing: 2) {
          ForEach(rows) { slice in
            OverviewDayGroupRow(slice: slice, top: rows.first?.value ?? 1, selected: slice.id == focus) {
              show(slice.id == focus ? nil : slice.id)
            }
          }
        }
        .padding(.horizontal, -8)
      }
    }
  }
}

/// Two segments whose selected fill is as tall as the field beside them. The shared picker insets its
/// fill by 2 pt, which leaves the selected segment shorter than the field.
private struct OverviewDaySegments<Option: Hashable>: View {
  let options: [(Option, String)]
  @Binding var selection: Option
  @Namespace private var indicator
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    HStack(spacing: 0) {
      ForEach(options, id: \.0) { option, title in
        let selected = option == selection
        Button { withAnimation(AIMMotion.move(reduceMotion: reduceMotion)) { selection = option } } label: {
          Text(title).aimText(.body).lineLimit(1).help(title)
            .padding(.horizontal, 12)
            .frame(height: AIMTheme.controlHeight)
            .background {
              if selected {
                shape.fill(AIMTheme.segmentSelected)
                  .aimBorder(AIMTheme.controlBorder, in: shape)
                  .matchedGeometryEffect(id: "selected", in: indicator)
              }
            }
            .contentShape(shape)
        }
        .buttonStyle(OverviewRowButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .frame(height: AIMTheme.controlHeight)
    .background(AIMTheme.segmentTrack, in: shape)
    .uiLint(.control)
    .fixedSize()
    .accessibilityElement(children: .contain)
    .accessibilityLabel("List")
  }
}

/// The stacked bar: one segment for each slice, in its color, with a small gap between them.
private struct OverviewDayBar: View {
  let slices: [OverviewDayDetail.Slice]
  let total: Double

  var body: some View {
    GeometryReader { proxy in
      let gap: CGFloat = 2
      let free = max(proxy.size.width - gap * CGFloat(max(slices.count - 1, 0)), 1)
      HStack(spacing: gap) {
        ForEach(slices) { slice in
          Rectangle().fill(slice.color).frame(width: max(free * slice.value / max(total, 1), 2))
            .help("\(slice.label): \(UsagePresentation.formatTokens(Int64(slice.value)))")
        }
      }
    }
    .frame(height: 10)
    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    .accessibilityHidden(true)
  }
}
