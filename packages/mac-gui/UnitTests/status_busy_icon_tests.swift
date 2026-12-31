import AIManagerCore
import AppKit
import XCTest
@testable import AIManagerMacGUI

final class StatusBusyIconTests: XCTestCase {
    private let resources = Bundle(path: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources").path)!

    @MainActor private func groups() -> [[MenuBarAccountSnapshot]] {
        func account(_ provider: ProviderID, _ used: Int) -> MenuBarAccountSnapshot {
            MenuBarAccountSnapshot(id: UUID(), identity: "a", detail: "", isVerified: true, isActive: true,
                usage: MenuBarUsageSnapshot(usedPercentage: used), providerID: provider)
        }
        return [[account(.codex, 58)], [account(.droid, 12)]]
    }

    @MainActor private func bitmap(_ image: NSImage) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(image.size.width * 2), pixelsHigh: Int(image.size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// Only the refreshing provider's icon changes: the item keeps its width and every other pixel.
    @MainActor func testOnlyTheRefreshingProvidersIconChanges() throws {
        let rest = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups(), in: resources))
        let restPixels = try bitmap(rest)
        for (provider, isFirst) in [(ProviderID.codex, true), (.droid, false)] {
            let busy = try XCTUnwrap(AIManagerBrand.statusImage(
                groups: groups(), in: resources, faded: [provider: 0.4]))
            XCTAssertEqual(busy.size, rest.size)
            XCTAssertTrue(busy.isTemplate)
            let pixels = try bitmap(busy)
            let changed = (0..<pixels.pixelsWide).filter { x in
                (0..<pixels.pixelsHigh).contains { y in pixels.colorAt(x: x, y: y) != restPixels.colorAt(x: x, y: y) }
            }
            XCTAssertFalse(changed.isEmpty)
            // The first icon covers the first 12 points; the second one starts past its label.
            XCTAssertTrue(changed.allSatisfy { isFirst ? $0 < 24 : $0 >= 24 })
            XCTAssertLessThanOrEqual(changed.count, 24)
        }
    }

    @MainActor func testBreathStartsAndEndsAtFullStrength() {
        XCTAssertEqual(AIManagerBrand.breathAlpha(0), 1, accuracy: 0.001)
        XCTAssertEqual(AIManagerBrand.breathAlpha(AIManagerBrand.breathSteps), 1, accuracy: 0.001)
        XCTAssertEqual(AIManagerBrand.breathAlpha(AIManagerBrand.breathSteps / 2), 0.4, accuracy: 0.001)
    }

    /// Writes 2x renders, Light and Dark, at rest and mid-breath, when SWITCH_RENDER_DIR is set.
    @MainActor func testRenderMenuBarIcon() throws {
        guard let folder = ProcessInfo.processInfo.environment["SWITCH_RENDER_DIR"] else {
            throw XCTSkip("Set SWITCH_RENDER_DIR to write renders")
        }
        let looks: [(String, NSColor, NSColor)] = [
            ("light", NSColor(white: 0.96, alpha: 1), NSColor(white: 0, alpha: 0.85)),
            ("dark", NSColor(white: 0.17, alpha: 1), NSColor(white: 1, alpha: 0.9)),
        ]
        let states: [(String, [[MenuBarAccountSnapshot]], [ProviderID: CGFloat])] = [
            ("usage-rest", groups(), [:]), ("usage-codex-low", groups(), [.codex: 0.4]),
            ("usage-all-low", groups(), [.codex: 0.4, .droid: 0.4]), ("usage-still", groups(), [.codex: 0.5]),
            ("tray-rest", [], [:]),
        ]
        for (look, background, ink) in looks {
            for (state, groups, faded) in states {
                let image = try XCTUnwrap(AIManagerBrand.statusImage(groups: groups, in: resources, faded: faded))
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
