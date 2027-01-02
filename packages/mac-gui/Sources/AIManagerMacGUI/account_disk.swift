import AIManagerCore
import SwiftUI

/// What the account's tool keeps on this Mac, from the same file scan that Utilities shows. Most tools keep one
/// folder for all their accounts, so only files inside an account's own profile folder count as its own.
struct AccountDisk: Equatable {
  struct Part: Equatable {
    let name: String
    let bytes: Int64
  }

  /// Files in this account's own profile folder. Nil when the tool has no such folder for it.
  let own: Int64?
  /// The rest by kind, largest first.
  let parts: [Part]
  /// How many accounts use these files.
  let accounts: Int

  var total: Int64 { (own ?? 0) + parts.reduce(0) { $0 + $1.bytes } }

  /// The tools whose files Switch can read.
  static func isKnown(_ provider: ProviderID) -> Bool {
    [.codex, .claudeCode, .grokBuild, .droid, .geminiCLI, ProviderID(rawValue: "copilot"),
     ProviderID(rawValue: "opencode")].contains(provider)
  }

  /// `profile` is the account's own folder as a path inside the user's home, the scan's root 1.
  init(categories: [CleanupCategory], profile: String?, accounts: Int) {
    var own: Int64 = 0
    var sizes: [String: Int64] = [:]
    // The pasted-images category lists chats again, so it would count them twice.
    for category in categories where category.id != "images" {
      for item in category.items {
        if let profile, item.root == 1, item.path.hasPrefix(profile + "/") {
          own += item.bytes
        } else {
          sizes[category.title, default: 0] += item.bytes
        }
      }
    }
    let sorted = sizes.filter { $0.value > 0 }.map { Part(name: $0.key, bytes: $0.value) }
      .sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
    let other = sorted.dropFirst(3).reduce(Int64(0)) { $0 + $1.bytes }
    self.own = own > 0 ? own : nil
    self.parts = Array(sorted.prefix(3)) + (other > 0 ? [Part(name: "Other", bytes: other)] : [])
    self.accounts = accounts
  }

  /// The profile folder inside the user's home, nil for the tool's shared folder.
  static func profile(of account: AccountRecord, source: CleanupSource) -> String? {
    let home = account.home.resolvingSymlinksInPath().path
    guard source.extraHomes.contains(where: { $0.resolvingSymlinksInPath().path == home }) else { return nil }
    let user = source.userHome.resolvingSymlinksInPath().path + "/"
    return home.hasPrefix(user) ? String(home.dropFirst(user.count)) : nil
  }

  /// Discover the tool without constructing the backup store on the main thread.
  @MainActor private static func source(for provider: ProviderID, model: AccountViewModel) async -> CleanupSource? {
    #if AI_MANAGER_PREVIEW
    // Preview files belong to the sample drive, never to the Mac's installed tools.
    if model.isDemo { return model.maintenance.cleanupSources.first { $0.providerID == provider } }
    #endif
    let paths = model.paths, accounts = model.status?.accounts ?? []
    return await Task.detached(priority: .utility) {
      CleanupSources.make(paths: paths, accounts: accounts).first {
        !$0.isClaudeProfile && $0.providerID == provider
      }
    }.value
  }

  /// Nil when the tool has no folder on this Mac. The scan runs off the main thread.
  @MainActor static func read(_ account: AccountRecord, model: AccountViewModel) async throws -> AccountDisk? {
    let provider = account.identity.providerID
    guard let source = await source(for: provider, model: model) else { return nil }
    var categories: [CleanupCategory] = []
    for place in source.cleanupLocations {
      try Task.checkCancellation()
      categories += try await model.cleanupScan(place, includeImages: false).categories
    }
    let accounts = model.status?.accounts.filter { $0.identity.providerID == provider }.count ?? 1
    let found = categories
    return await Task.detached(priority: .utility) {
      AccountDisk(categories: found, profile: Self.profile(of: account, source: source), accounts: accounts)
    }.value
  }
}

/// The disk part of the dock: the size on the left, one bar with its kinds on the right.
struct AccountDiskSection: View {
  let account: AccountRecord
  @ObservedObject var model: AccountViewModel
  let color: Color

  private enum Reading: Equatable {
    case waiting, failed, done(AccountDisk?)
  }

  /// Sizes only, so an account opened again does not read its files again within ten minutes.
  @MainActor private static var kept: [UUID: (date: Date, disk: AccountDisk?)] = [:]
  @State private var reading = Reading.waiting

  var body: some View {
    AccountDockSection {
      Text(headline).aimText(.heading).monospacedDigit().lineLimit(1)
      Text("Disk use").aimText(.body).lineLimit(1)
      Text(note).aimText(.secondary).lineLimit(1).help(note)
    } content: {
      if case .done(let disk?) = reading, disk.total > 0 {
        chart(disk)
      }
    }
    .task(id: account.id) { await load() }
  }

  private var headline: String {
    switch reading {
    case .waiting: "Reading…"
    case .failed: "Not available"
    case .done(let disk): MaintenanceStore.size(disk?.total ?? 0)
    }
  }

  private var note: String {
    switch reading {
    case .waiting: "Adding up the files"
    case .failed: "The files could not be read"
    case .done(let disk?) where disk.total > 0:
      disk.accounts > 1 ? "Shared by \(disk.accounts) accounts" : "Only account of this tool"
    case .done: "No files on this Mac"
    }
  }

  private func load() async {
    if let old = Self.kept[account.id], Date().timeIntervalSince(old.date) < 600 {
      reading = .done(old.disk)
      return
    }
    do {
      // Let the selection draw and cancel transient keyboard selections before touching disk.
      try await Task.sleep(for: .milliseconds(80))
      let disk = try await AccountDisk.read(account, model: model)
      guard !Task.isCancelled else { return }
      Self.kept[account.id] = (Date(), disk)
      reading = .done(disk)
    } catch {
      if !Task.isCancelled { reading = .failed }
    }
  }

  private struct Piece: Identifiable {
    let id: Int
    let name: String
    let bytes: Int64
    let color: Color
  }

  private func pieces(_ disk: AccountDisk) -> [Piece] {
    let shades = [0.85, 0.55, 0.34, 0.2]
    // The tool's color means "this account". Shared files stay gray.
    let base = disk.accounts > 1 ? Color.secondary : color
    let own = disk.own.map { [Piece(id: -1, name: "Only this account", bytes: $0, color: color)] } ?? []
    return own + disk.parts.enumerated().map { index, part in
      Piece(id: index, name: part.name, bytes: part.bytes, color: base.opacity(shades[min(index, shades.count - 1)]))
    }
  }

  private func chart(_ disk: AccountDisk) -> some View {
    let pieces = self.pieces(disk)
    return VStack(alignment: .leading, spacing: 8) {
      GeometryReader { geometry in
        let room = max(geometry.size.width - 2 * CGFloat(pieces.count - 1), 1)
        HStack(spacing: 2) {
          ForEach(pieces) { piece in
            Rectangle().fill(piece.color)
              .frame(width: room * CGFloat(Double(piece.bytes) / Double(max(disk.total, 1))))
              .help("\(piece.name): \(MaintenanceStore.size(piece.bytes))")
          }
        }
      }
      .frame(height: 14)
      .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
      ViewThatFits(in: .horizontal) {
        key(pieces)
        key(Array(pieces.prefix(3)))
        key(Array(pieces.prefix(2)))
        key(Array(pieces.prefix(1)))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Disk use by kind")
    .accessibilityValue(pieces.map { "\($0.name) \(MaintenanceStore.size($0.bytes))" }.joined(separator: ", "))
  }

  private func key(_ pieces: [Piece]) -> some View {
    HStack(spacing: 20) {
      ForEach(pieces) { piece in
        HStack(spacing: 6) {
          RoundedRectangle(cornerRadius: 2, style: .continuous).fill(piece.color).frame(width: 8, height: 8)
          Text(piece.name).aimText(.secondary)
          Text(MaintenanceStore.size(piece.bytes)).aimText(.secondary, tint: .primary).monospacedDigit()
        }
        .lineLimit(1).fixedSize()
      }
    }
  }
}

/// One 80 pt part of the dock: what it says on the left, its chart on the right.
struct AccountDockSection<Words: View, Content: View>: View {
  static var height: CGFloat { 80 }
  static var wordsWidth: CGFloat { 168 }
  @ViewBuilder var words: Words
  @ViewBuilder var content: Content

  var body: some View {
    HStack(spacing: 24) {
      VStack(alignment: .leading, spacing: 1) { words }
        .frame(width: Self.wordsWidth, alignment: .leading)
      ZStack { content }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .padding(.horizontal, 24)
    .frame(height: Self.height)
    .overlay(alignment: .top) { AIMHairline() }
  }
}
