import AIManagerCore
import SwiftUI
import XCTest
@testable import AIManagerMacGUI

@MainActor final class OverviewProgressTestsLayout: XCTestCase {
    func testResetPagingKeepsActivityInPlace() async throws {
        let now = Date()
        let ids = (0..<14).map { _ in UUID() }
        let providers: [ProviderID] = [.codex, .claudeCode, .grokBuild, .droid]
        for (mode, width, look) in [("dark", 980.0, NSAppearance.Name.darkAqua), ("light", 760.0, .aqua)] {
            var height: CGFloat?
            for n in [0, 2, 6, 14] {
                let entries = ids.prefix(n).enumerated().map { index, id in
                    (id, [UsageWindow(id: "weekly", title: "Weekly", usedPercent: 25,
                        resetsAt: now.addingTimeInterval(Double(index + 1) * 18000))])
                }
                let timeline = ResetTimeline(entries, now: now)
                let lines = timeline.rows.enumerated().map { index, row in
                    OverviewResetLine(row: row, providerID: providers[index % providers.count],
                                      name: "sample\(index)@example.org")
                }
                let view = OverviewResetTimeline(lines: lines, timeline: timeline, exact: false,
                                                 hasLoaded: true, highlight: OverviewHighlight())
                let host = NSHostingView(rootView: view.frame(width: width).environment(\.colorScheme, mode == "dark" ? .dark : .light))
                host.appearance = NSAppearance(named: look)
                host.frame.size = host.fittingSize
                host.layoutSubtreeIfNeeded()
                if let height { XCTAssertEqual(host.frame.height, height) }
                height = host.frame.height
                if let path = ProcessInfo.processInfo.environment["SWITCH_LIMIT_RENDER_DIR"] {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        .write(to: URL(filePath: path).appending(path: "resets_\(mode)_\(n).png"))
                }
            }
        }
    }

    func testMenuLayoutWithTenRows() throws {
        guard let path = ProcessInfo.processInfo.environment["SWITCH_LIMIT_RENDER_DIR"] else { return }
        let accounts = (0..<10).map { index in
            MenuBarAccountSnapshot(id: UUID(), identity: "sample\(index)@example.org", detail: "",
                isVerified: true, isActive: index == 0, usage: MenuBarUsageSnapshot(usedPercentage: 40), showsUsage: true)
        }
        let store = MenuBarPopoverStore(snapshot: MenuBarSnapshot(accounts: accounts),
            actions: MenuBarPopoverActions(openMainWindow: {}, switchAccount: { _ in }), visibleScreenHeight: 1200)
        var times: [Double] = []
        for _ in 0..<5 {
            let start = ProcessInfo.processInfo.systemUptime
            let host = NSHostingController(rootView: MenuBarPopover(store: store))
            host.sizingOptions = []
            host.view.frame.size = NSSize(width: MenuBarPopover.width, height: store.contentHeight)
            host.view.layoutSubtreeIfNeeded()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        try JSONEncoder().encode(times).write(to: URL(filePath: path).appending(path: "layout_ms.json"))
    }
}
