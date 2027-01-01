import AIManagerCore
import SwiftUI
import XCTest
@testable import AIManagerMacGUI

@MainActor final class AccountLimitGraphTests: XCTestCase {
    func testResetAndGap() throws {
        let now = Date()
        let readings = [100, 30, 100, 99, 25, 100].enumerated().map { index, left in
            LimitPlot.Reading(date: now.addingTimeInterval(Double(index - 5) * 3600),
                              left: Double(left), reset: nil)
        }
        let plot = try XCTUnwrap(LimitPlot(readings: readings, minutes: 10080, now: now.addingTimeInterval(36000)))
        XCTAssertEqual(plot.cycles.map(\.low.left), [30, 25, 100])
        XCTAssertNil(plot.reading(at: now.addingTimeInterval(18000)))
        XCTAssertEqual(plot.gaps.count, 1)
        XCTAssertNil(LimitPlot(readings: [], minutes: 300, now: now))
        XCTAssertEqual(LimitPlot(readings: [readings[0]], minutes: 300, now: now)?.count, 1)
    }

    func testSheetSizesAndHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ManagerPaths(applicationSupport: root.appending(path: "support"),
            defaultHome: root.appending(path: "home/.codex"), sharedRoot: root.appending(path: "home/.codex"),
            orcaAccountsRoot: root.appending(path: "orca"), isolationRoot: root)
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive })
        let model = AccountViewModel(paths: paths, manager: manager)
        let account = AccountRecord(id: UUID(), identity: .init(providerID: .claudeCode, authMode: .chatGPT),
            home: root, source: root, importedAt: .distantPast,
            verification: .init(state: .imported, detail: ""), credentialDigest: "")
        model.status = ManagerStatus(accounts: [account], defaultAccountID: nil,
            sharedRoot: paths.sharedRoot, pendingRecovery: [])
        let cache = try await manager.usageHistoryCache()
        model.usageCache = cache
        let now = Date()
        for index in 0...64 {
            let date = now.addingTimeInterval(Double(index - 64) * 21600)
            let week = UsageWindow(id: "week", title: "Weekly", usedPercent: Double(index % 28) * 3,
                resetsAt: date.addingTimeInterval(Double(28 - index % 28) * 21600), windowMinutes: 10080)
            let windows = [UsageWindow(id: "session", title: "Session", usedPercent: 13, windowMinutes: 300), week]
            try await cache.recordLimits(accountID: account.id, at: date, windows: windows)
            if index == 64 {
                model.providerUsage[account.id] = .init(usage: ProviderUsage(windows: windows), checkedAt: date)
            }
        }
        let samples = await AccountLimitHistory.load(accountID: account.id, cache: cache)
        XCTAssertEqual(samples.count, 130)
        for (name, width, page, look) in [("light", 760.0, 500.0, NSAppearance.Name.aqua),
                                         ("dark", 980.0, 850.0, NSAppearance.Name.darkAqua)] {
            let height = AccountsDock.height(expanded: false, pageHeight: page)
            XCTAssertGreaterThanOrEqual(page - height, 200)
            let view = AccountsDock(account: account, model: model, showsUsed: false, height: height,
                expanded: .constant(false), order: { [account.id] }, step: { _ in }, close: {}, delete: { _ in })
            let host = NSHostingView(rootView: view.frame(width: width, height: height))
            host.appearance = NSAppearance(named: look)
            host.frame = CGRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, width)
            if let path = ProcessInfo.processInfo.environment["SWITCH_LIMIT_RENDER_DIR"] {
                try await Task.sleep(nanoseconds: 500_000_000)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(filePath: path).appending(path: "limits_\(name).png"))
            }
        }
    }
}
