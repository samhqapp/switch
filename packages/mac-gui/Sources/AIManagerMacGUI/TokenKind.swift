import AIManagerCore
import Foundation

// The input, output, cache read, and cache write split. Foundation-only so the model checks compile
// it; the colors and the split bar live in TokenSplitBar.swift.

enum TokenKind: String, CaseIterable, Identifiable {
  case input = "Input", output = "Output", cacheRead = "Cache read", cacheWrite = "Cache write"

  var id: String { rawValue }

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
}
