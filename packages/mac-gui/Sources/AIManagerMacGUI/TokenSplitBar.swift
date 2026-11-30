import AIManagerCore
import SwiftUI

// The input, output, cache read, and cache write split: one color per type, shared by the split bar
// and the stacked daily bars of every activity card.

enum TokenKind: String, CaseIterable, Identifiable {
  case input = "Input", output = "Output", cacheRead = "Cache read", cacheWrite = "Cache write"

  var id: String { rawValue }

  var color: Color {
    switch self {
    case .input: Color(nsColor: .systemBlue)
    case .output: Color(nsColor: .systemPurple)
    case .cacheRead: Color(nsColor: .systemTeal)
    case .cacheWrite: Color(nsColor: .systemOrange)
    }
  }

  /// Nil when the source does not report this type.
  func value(_ counts: TokenUsageCounts) -> Int64? {
    switch self {
    case .input: counts.input
    case .output: counts.output
    case .cacheRead: counts.cacheRead
    case .cacheWrite: counts.cacheWrite
    }
  }

  /// True when at least one type is reported.
  static func isSplit(_ counts: TokenUsageCounts?) -> Bool {
    guard let counts else { return false }
    return allCases.contains { $0.value(counts) != nil }
  }

  /// "Input 1.2M, output 200K, cache read N/A, cache write N/A".
  static func detail(_ counts: TokenUsageCounts) -> String {
    allCases.map { kind in
      "\(kind.rawValue) \(kind.value(counts).map { UsagePresentation.exactTokens($0) } ?? "N/A")"
    }.joined(separator: ", ")
  }

  /// One day's stacked parts. Tokens the source reports only as a total stay gray.
  static func segments(_ counts: TokenUsageCounts?, total: Double) -> [(id: String, value: Double, color: Color)] {
    let known = counts.map { c in allCases.compactMap { k in k.value(c).map { (k.rawValue, Double($0), k.color) } } } ?? []
    let rest = total - known.reduce(0) { $0 + $1.1 }
    return known.filter { $0.1 > 0 }.map { (id: $0.0, value: $0.1, color: $0.2) }
      + (rest > 0.5 ? [(id: "Total only", value: rest, color: AIMTheme.track)] : [])
  }
}

/// The macOS Storage style split bar: a 14 pt bar of the reported types, a legend with amounts, and an
/// N/A note for the types the source does not report.
struct TokenSplitBar: View {
  let title: String
  let counts: TokenUsageCounts

  private var known: Int64 { TokenKind.allCases.compactMap { $0.value(counts) }.reduce(0, +) }
  private var missing: [TokenKind] { TokenKind.allCases.filter { $0.value(counts) == nil } }

  private var bar: some View {
    GeometryReader { proxy in
      let shown = TokenKind.allCases.filter { ($0.value(counts) ?? 0) > 0 }
      let width = proxy.size.width - CGFloat(max(shown.count - 1, 0))
      HStack(spacing: 1) {
        ForEach(shown) { kind in
          Rectangle().fill(kind.color)
            .frame(width: max(2, width * CGFloat(kind.value(counts) ?? 0) / CGFloat(max(known, 1))))
        }
      }
      .frame(width: proxy.size.width, alignment: .leading)
      .background(AIMTheme.track.opacity(0.5))
      .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
    .frame(height: 14)
  }

  private func item(_ kind: TokenKind) -> some View {
    HStack(spacing: 6) {
      Circle().fill(kind.value(counts) == nil ? AIMTheme.track : kind.color).frame(width: 8, height: 8)
      Text(kind.rawValue).aimText(.body)
      Text(kind.value(counts).map { UsagePresentation.formatTokens($0) } ?? "N/A").aimText(.secondary).monospacedDigit()
    }
    .fixedSize()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
      HStack(alignment: .firstTextBaseline, spacing: AIMTheme.rowSpacing) {
        Text(title).aimText(.body).lineLimit(1).help(title)
        Spacer(minLength: AIMTheme.rowSpacing)
        Text("\(UsagePresentation.formatTokens(known)) tokens").aimText(.secondary).monospacedDigit()
      }
      bar
      // Four items fit one line in the usual detail width; a narrow window wraps them to two.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: AIMTheme.sectionSpacing + 4) {
          ForEach(TokenKind.allCases) { item($0) }
          Spacer(minLength: 0)
        }
        Grid(alignment: .leading, horizontalSpacing: AIMTheme.sectionSpacing + 4, verticalSpacing: 4) {
          GridRow { item(.input); item(.output) }
          GridRow { item(.cacheRead); item(.cacheWrite) }
        }
      }
      if !missing.isEmpty {
        Text("N/A: \(Self.list(missing.map { $0.rawValue.lowercased() })) \(missing.count == 1 ? "is" : "are") not reported.")
          .aimText(.secondary)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(title)
    .accessibilityValue(TokenKind.detail(counts))
    .help(TokenKind.detail(counts))
  }

  /// "a", "a and b", "a, b, and c".
  static func list(_ items: [String]) -> String {
    items.count <= 2 ? items.joined(separator: " and ") : items.dropLast().joined(separator: ", ") + ", and " + items.last!
  }
}
