import AIManagerCore
import SwiftUI
import SwitchAppModel
import XCTest
@testable import AIManagerMacGUI

/// The app-wide corner, drag and click-area rules.
@MainActor final class UIRulesTests: XCTestCase {
    func testInnerCornerFollowsTheOuterOne() {
        func inner(_ gap: CGFloat) -> CGFloat { AIMTheme.innerRadius(outer: 10, gap: gap, standard: 8) }
        XCTAssertEqual(inner(0), 10)
        XCTAssertEqual(inner(2), 8)
        XCTAssertEqual(inner(5), 5, "never less than half of the outer corner")
        XCTAssertEqual(inner(6), 5)
        XCTAssertGreaterThan(inner(14), inner(8))
        XCTAssertEqual(inner(20), 8, "the standard corner is back at twice the outer one")
        XCTAssertEqual(inner(60), 8)
        XCTAssertEqual(AIMTheme.innerRadius(outer: 7, gap: 2, standard: 6), 5, "the segmented control")
        XCTAssertEqual(AIMTheme.rowFillRadius, 5)
        XCTAssertEqual(AppSearchDropdown.rowRadius, 4.5)
    }

    func testRubberBandFollowsInsideAndStretchesOutside() {
        XCTAssertEqual(AIMMotion.rubberBand(40, in: 0...100), 40)
        var last: CGFloat = 100
        for position in [CGFloat(105), 120, 200, 2_000] {
            let shown = AIMMotion.rubberBand(position, in: 0...100)
            XCTAssertGreaterThan(shown, last)
            XCTAssertLessThan(shown, min(position, 124))
            XCTAssertEqual(AIMMotion.rubberBand(100 - position, in: 0...100), 100 - shown, accuracy: 0.001)
            last = shown
        }
    }

    func testDraggedServiceStretchesPastTheEndsOnly() throws {
        let suite = "switch-ui-rules-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let providers: [ProviderID] = [.claudeCode, .codex, .droid]
        let drag = ServiceReorderState()
        for (index, provider) in MenuBarServicePreferences.orderedProviders(providers, defaults: defaults).enumerated() {
            drag.frames[provider] = CGRect(x: 0, y: CGFloat(index) * 30, width: 100, height: 20)
        }
        let first = MenuBarServicePreferences.orderedProviders(providers, defaults: defaults)[0]
        func offset(_ translation: CGFloat) -> CGFloat {
            drag.update(first, translation: translation, providers: providers, reduceMotion: true, defaults: defaults)
            return drag.offset(first)
        }
        XCTAssertEqual(offset(45), 45)
        XCTAssertEqual(offset(60), 60)
        XCTAssertGreaterThan(offset(200), 60)
        XCTAssertLessThan(offset(200), 84)
        XCTAssertLessThan(offset(-100), 0)
        XCTAssertGreaterThan(offset(-100), -24)
    }

    /// The clicks themselves are checked in `ServiceInteractionCheck`, which has a window that takes events.
    func testSmallButtonKeepsTheLayout() {
        let icon = AIMSmallButton(grow: 4) {} label: { Color.red.frame(width: 16, height: 16) }.buttonStyle(.plain)
        XCTAssertEqual(NSHostingView(rootView: icon).fittingSize, CGSize(width: 16, height: 16))
    }

    /// Writes 4x renders of the nested corners, Light and Dark, when SWITCH_RENDER_DIR is set.
    func testRenderNestedCorners() throws {
        guard let folder = ProcessInfo.processInfo.environment["SWITCH_RENDER_DIR"] else {
            throw XCTSkip("Set SWITCH_RENDER_DIR to write renders")
        }
        let muted = UserDefaults.standard.string(forKey: UsageReminder.mutedKey)
        defer { UserDefaults.standard.set(muted, forKey: UsageReminder.mutedKey) }
        UserDefaults.standard.set("antigravity-cli|Claude\nclaude-code|\ncodex|", forKey: UsageReminder.mutedKey)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "home/.codex"), sharedRoot: root.appending(path: "home/.codex"),
            orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let model = AccountViewModel(paths: paths, manager: try AccountManager(paths: paths, writerCheck: { _ in .inactive }))
        let settings = SettingsSearch.search("a")
        let views: [(String, AnyView)] = [
            ("card-rows", AnyView(AIMCard(bottomInset: 0) {
                VStack(spacing: 0) {
                    ForEach(0..<3) { row in
                        AIMTableRow(highlighted: row != 1) { Text("Account \(row + 1)"); Spacer() }
                    }
                }
            })),
            ("search-list", AnyView(AppSearchDropdown(
                list: AppSearchList(accounts: [], settings: settings), highlight: 3, hover: { _ in }, choose: { _ in }))),
            ("reminder-groups", AnyView(SettingsPage(model: model, query: "limit groups").frame(height: 260))),
        ]
        for (name, view) in views {
            for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let host = NSHostingView(rootView: view.padding(20).frame(width: 360)
                    .background(Color(nsColor: .windowBackgroundColor)))
                host.appearance = NSAppearance(named: appearance)
                host.frame = CGRect(origin: .zero, size: host.fittingSize)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(1))
                let size = host.bounds.size
                let bitmap = try XCTUnwrap(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width * 4), pixelsHigh: Int(size.height * 4),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = size
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(filePath: folder).appending(path: "\(name)-\(look).png"))
            }
        }
    }
}
