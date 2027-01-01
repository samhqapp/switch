import AIManagerCore
import Combine
import Foundation

/// What every tool used on one local day. Only tool kinds and sizes: never a path, a name or an account.
struct StorageDay: Codable, Equatable {
  /// The local date as "2027-01-31", so the text order is the date order.
  let day: String
  /// Bytes by `CleanupTool.rawValue`.
  let bytes: [String: Int64]

  func bytes(of tool: CleanupTool) -> Int64 { max(0, bytes[tool.rawValue] ?? 0) }

  /// The start of this day in GMT: for distances between days and for labels only.
  var date: Date? { Self.date(day) }

  static func text(_ date: Date, timeZone: TimeZone = .current) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  static func date(_ day: String) -> Date? {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return gmt.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
  }

  /// The day `count` days before this text's day.
  static func text(_ day: String, minus count: Int) -> String? {
    guard let date = date(day), let past = gmt.date(byAdding: .day, value: -count, to: date) else { return nil }
    return text(past, timeZone: .gmt)
  }

  private static let gmt: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
  }()
}

/// One size snapshot for each local day, oldest first, kept in this Mac's preferences.
final class StorageHistoryStore: ObservableObject {
  static let key = "storageHistory"
  static let maxDays = 365
  /// A full year of every tool is about 75 KB.
  static let maxBytes = 128 * 1024

  @Published private(set) var days: [StorageDay]
  private let defaults: UserDefaults?

  /// Without `defaults` nothing is read or kept.
  init(defaults: UserDefaults? = StorageHistoryStore.appDefaults) {
    self.defaults = defaults
    days = Self.load(from: defaults)
  }

  /// Only the installed app on the real home keeps history: not the preview, a test, or an isolated run.
  static var appDefaults: UserDefaults? {
    #if AI_MANAGER_PREVIEW
    return nil
    #else
    guard AIMMotion.isLive, Bundle.main.bundleIdentifier == AIManagerSingleInstance.productionBundleIdentifier,
      ManagerPaths.environment().isolationRoot == nil else { return nil }
    return .standard
    #endif
  }

  /// Keeps today's sizes, in place of an earlier read today. Skipped unless every tool was read in full today.
  func record(_ sources: [CleanupSource], usage: [String: StorageUsage], now: Date = Date(),
              timeZone: TimeZone = .current) {
    guard let defaults,
      let next = Self.snapshot(sources, usage: usage, now: now, timeZone: timeZone) else { return }
    let kept = Self.bounded(days.filter { $0.day != next.day } + [next], today: next.day)
    guard kept != days, let data = try? JSONEncoder().encode(kept) else { return }
    defaults.set(data, forKey: Self.key)
    days = kept
  }

  /// One total for each tool kind, or nil when a size is missing, failed, or from another day.
  static func snapshot(_ sources: [CleanupSource], usage: [String: StorageUsage], now: Date,
                       timeZone: TimeZone = .current) -> StorageDay? {
    guard !sources.isEmpty else { return nil }
    let today = StorageDay.text(now, timeZone: timeZone)
    var bytes: [String: Int64] = [:]
    for source in sources {
      guard let mine = usage[source.id], mine.error == nil, let readAt = mine.readAt,
        StorageDay.text(readAt, timeZone: timeZone) == today else { return nil }
      bytes[source.tool.rawValue, default: 0] += max(0, mine.bytes)
    }
    return StorageDay(day: today, bytes: bytes)
  }

  /// The last year up to today, and then only as many of the newest days as fit in `maxBytes`.
  static func bounded(_ days: [StorageDay], today: String, maxBytes: Int = StorageHistoryStore.maxBytes) -> [StorageDay] {
    let first = StorageDay.text(today, minus: maxDays - 1) ?? today
    let sorted = days.filter { $0.day >= first && $0.day <= today }.sorted { $0.day < $1.day }
    var size = 2
    var kept: [StorageDay] = []
    for day in sorted.reversed() {
      guard let data = try? JSONEncoder().encode(day) else { continue }
      size += data.count + 1
      if size > maxBytes { break }
      kept.append(day)
    }
    return kept.reversed()
  }

  private static func load(from defaults: UserDefaults?) -> [StorageDay] {
    guard let data = defaults?.data(forKey: key), data.count <= maxBytes,
      let days = try? JSONDecoder().decode([StorageDay].self, from: data) else { return [] }
    return days.filter { $0.date != nil }.sorted { $0.day < $1.day }
  }
}

/// The geometry of the stacked chart: each tool's band over the days, and what is under a point.
struct StorageChartLayout: Equatable {
  struct Spot: Equatable {
    let tool: CleanupTool
    /// The nearest day, or nil while the chart shows the present only.
    let day: StorageDay?
  }

  let tools: [CleanupTool]
  /// True with two days or more: only then does the width mean time.
  let showsTime: Bool
  /// Places from 0 (left) to 1 (right), one for each sample.
  let positions: [Double]
  private let samples: [StorageDay]
  private let peak: Double

  /// `now` is drawn as level bands until there are two real days to draw between.
  init(days: [StorageDay], now: StorageDay) {
    let dated = days.compactMap { day in day.date.map { (day, $0.timeIntervalSinceReferenceDate) } }
    let drawn: [StorageDay]
    if let start = dated.first?.1, let end = dated.last?.1, end > start {
      showsTime = true
      drawn = dated.map(\.0)
      positions = dated.map { ($0.1 - start) / (end - start) }
    } else {
      showsTime = false
      drawn = [now, now]
      positions = [0, 1]
    }
    samples = drawn
    tools = CleanupTool.allCases.filter { tool in drawn.contains { $0.bytes(of: tool) > 0 } }
    peak = drawn.map { day in CleanupTool.allCases.reduce(0.0) { $0 + Double(day.bytes(of: $1)) } }.max() ?? 0
  }

  /// The top and bottom of a band at every sample, as shares of the height measured from the bottom.
  func edges(of tool: CleanupTool) -> [(bottom: Double, top: Double)] {
    guard peak > 0, let index = tools.firstIndex(of: tool) else { return [] }
    return samples.map { day in
      let bottom = tools[..<index].reduce(0.0) { $0 + Double(day.bytes(of: $1)) }
      return (bottom / peak, (bottom + Double(day.bytes(of: tool))) / peak)
    }
  }

  /// The band at `x` and `height` (shares from the left and from the bottom), or nil above the bands.
  func spot(x: Double, height: Double) -> Spot? {
    guard let next = positions.firstIndex(where: { $0 >= x }) ?? positions.indices.last else { return nil }
    let last = max(0, next - 1), span = positions[next] - positions[last]
    let share = span > 0 ? min(max((x - positions[last]) / span, 0), 1) : 0
    let tool = tools.first { tool in
      let edges = edges(of: tool)
      guard !edges.isEmpty else { return false }
      let bottom = edges[last].bottom + (edges[next].bottom - edges[last].bottom) * share
      let top = edges[last].top + (edges[next].top - edges[last].top) * share
      return height >= bottom && height < top
    }
    return tool.map { Spot(tool: $0, day: showsTime ? samples[share < 0.5 ? last : next] : nil) }
  }

  /// The first and the last day, with up to three days between them once there is room for them in time.
  var labels: [Date] {
    guard showsTime, let start = samples.first?.date, let end = samples.last?.date else { return [] }
    let days = Int((end.timeIntervalSince(start) / 86_400).rounded())
    let steps = days >= 8 ? 4 : 1
    return (0...steps).map { start.addingTimeInterval(Double(days * $0 / steps) * 86_400) }
  }
}
