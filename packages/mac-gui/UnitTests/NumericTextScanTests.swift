import XCTest

/// `.numericText` on a live number leaks: on CoreGraphics layers (the menu bar panel) it rasterizes every digit
/// again at each frame's scale and blur, and CoreGraphics keeps each copy.
final class NumericTextScanTests: XCTestCase {
  static func numericTextUses(in source: String) -> [String] {
    source.components(separatedBy: .newlines).filter { line in
      let code = line.trimmingCharacters(in: .whitespaces)
      return !code.hasPrefix("//") && code.contains(".numericText")
    }
  }

  func testNumericTextScanCatchesBadAndPassesGood() {
    XCTAssertEqual(Self.numericTextUses(in: "Text(cpu).contentTransition(.numericText(value: load))").count, 1)
    XCTAssertEqual(Self.numericTextUses(in: "Text(cpu).aimRolling(cpu)\n// Never `.numericText`: it caches glyphs").count, 0)
  }

  func testNoSourceUsesNumericText() throws {
    let packages = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let files = FileManager.default.enumerator(at: packages, includingPropertiesForKeys: nil)?
      .compactMap { $0 as? URL }
      .filter { $0.pathExtension == "swift" && $0.path.contains("/Sources/") } ?? []
    XCTAssertFalse(files.isEmpty, "found no Swift sources under \(packages.path)")
    for file in files {
      let hits = Self.numericTextUses(in: try String(contentsOf: file, encoding: .utf8))
      XCTAssertEqual(hits, [], "\(file.lastPathComponent) uses .numericText, which leaks glyph bitmaps on the "
        + "menu bar panel. Use `.aimRolling(value)` (opacity and a whole-pixel offset) instead.")
    }
  }
}
