import AppKit
import XCTest
@testable import AIManagerMacGUI

final class AppActivityTests: XCTestCase {
    @MainActor func testLoadsOnceBeforeWatchingWithoutAWindowAndStopsOnQuit() async {
        let app = AIManagerAppDelegate()
        let (loading, finishLoad) = AsyncStream<Void>.makeStream()
        let (activity, finishActivity) = AsyncStream<Void>.makeStream()
        defer { finishLoad.finish(); finishActivity.finish() }
        let loadingStarted = expectation(description: "Loading started")
        let watchingStarted = expectation(description: "Watching started")
        let watchingStopped = expectation(description: "Quit cancelled the watcher")
        var calls: [String] = []

        @MainActor func start() {
            app.startActivity {
                calls.append("load")
                loadingStarted.fulfill()
                for await _ in loading {}
            } watch: {
                calls.append("watch")
                watchingStarted.fulfill()
                for await _ in activity {}
                if Task.isCancelled { watchingStopped.fulfill() }
            }
        }

        start()
        await fulfillment(of: [loadingStarted], timeout: 2)
        start()
        XCTAssertEqual(calls, ["load"])
        finishLoad.finish()
        await fulfillment(of: [watchingStarted], timeout: 2)
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        await fulfillment(of: [watchingStopped], timeout: 2)
        XCTAssertEqual(calls, ["load", "watch"])
    }
}
