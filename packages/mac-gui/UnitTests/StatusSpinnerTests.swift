import AIManagerCore
import AppKit
import XCTest
@testable import AIManagerMacGUI

final class StatusSpinnerTests: XCTestCase {
    private let resources = Bundle(path: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources").path)!

    @MainActor private func groups() -> [[MenuBarAccountSnapshot]] {
        func account(_ provider: ProviderID, _ used: Int) -> MenuBarAccountSnapshot {
            MenuBarAccountSnapshot(id: UUID(), identity: "a", detail: "", isVerified: true, isActive: true,
                usage: MenuBarUsageSnapshot(usedPercentage: used), providerID: provider)
        }
        return [[account(.codex, 58)], [account(.droid, 12)]]
    }

    /// The spinner sits in the first icon's place: the menu bar item keeps its width, so nothing shifts.
    @MainActor func testSpinnerKeepsTheMenuBarWidth() throws {
        let rest = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups(), in: resources))
        for phase in 0..<AIManagerBrand.spinnerSpokes {
            let busy = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups(), in: resources, spinner: phase))
            XCTAssertEqual(busy.size, rest.size)
            XCTAssertTrue(busy.isTemplate)
        }
        let tray = try XCTUnwrap(AIManagerBrand.statusImage(groups: [], in: resources))
        XCTAssertEqual(AIManagerBrand.statusImage(groups: [], in: resources, spinner: 3)?.size, tray.size)
    }

    /// Writes 2x renders, Light and Dark, at rest and spinning, when SWITCH_RENDER_DIR is set.
    @MainActor func testRenderMenuBarIcon() throws {
        guard let folder = ProcessInfo.processInfo.environment["SWITCH_RENDER_DIR"] else {
            throw XCTSkip("Set SWITCH_RENDER_DIR to write renders")
        }
        let looks: [(String, NSColor, NSColor)] = [
            ("light", NSColor(white: 0.96, alpha: 1), NSColor(white: 0, alpha: 0.85)),
            ("dark", NSColor(white: 0.17, alpha: 1), NSColor(white: 1, alpha: 0.9)),
        ]
        let states: [(String, [[MenuBarAccountSnapshot]], Int?)] = [
            ("usage-rest", groups(), nil), ("usage-spin0", groups(), 0), ("usage-spin3", groups(), 3),
            ("tray-rest", [], nil), ("tray-spin0", [], 0),
        ]
        for (look, background, ink) in looks {
            for (state, groups, phase) in states {
                let image = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups, in: resources, spinner: phase))
                let size = NSSize(width: image.size.width + 16, height: 24)
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = size
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                background.setFill()
                NSRect(origin: .zero, size: size).fill()
                // A template image takes the menu bar ink, as the status bar draws it.
                let tinted = NSImage(size: image.size, flipped: false) { rect in
                    image.draw(in: rect)
                    ink.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(x: 8, y: 1, width: image.size.width, height: image.size.height))
                NSGraphicsContext.restoreGraphicsState()
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appending(path: "\(state)-\(look)@2x.png"))
            }
        }
    }
}
