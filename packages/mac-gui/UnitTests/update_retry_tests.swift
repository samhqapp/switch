import Sparkle
import XCTest
@testable import AIManagerMacGUI

@MainActor
final class UpdateRetryTests: XCTestCase {
  /// The error Sparkle 2 reports: its own domain around the system's network error, `depth` layers down.
  private func sparkleError(_ code: URLError.Code, depth: Int) -> NSError {
    (0..<depth).reduce(NSError(domain: NSURLErrorDomain, code: code.rawValue)) { inner, _ in
      NSError(domain: SUSparkleErrorDomain, code: 2001, userInfo: [NSUnderlyingErrorKey: inner])
    }
  }

  func testDroppedDownloadIsCheckedAgainAFewTimes() {
    let feed = UpdateFeed()
    XCTAssertTrue(feed.responds(to: #selector(SPUUpdaterDelegate.updater(_:didFinishUpdateCycleFor:error:))))
    let dropped = sparkleError(.networkConnectionLost, depth: 1)
    let waits = (1...4).map { _ in feed.retryAfterNetworkDrop(dropped) {} }
    XCTAssertEqual(waits, [.seconds(30), .seconds(120), .seconds(600), nil])
    XCTAssertEqual(feed.retryAfterNetworkDrop(sparkleError(.notConnectedToInternet, depth: 2)) {}, .seconds(30))
  }

  func testFinishedCancelledAndOtherFailuresAreNotRetried() {
    let feed = UpdateFeed()
    XCTAssertNil(feed.retryAfterNetworkDrop(nil) {})
    XCTAssertNil(feed.retryAfterNetworkDrop(sparkleError(.cancelled, depth: 1)) {})
    XCTAssertNil(feed.retryAfterNetworkDrop(NSError(domain: SUSparkleErrorDomain, code: 1001)) {})
  }

  func testACheckTheUserStartedIsNotRetried() {
    let feed = UpdateFeed()
    let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    let dropped = sparkleError(.timedOut, depth: 1)
    feed.updater(controller.updater, didFinishUpdateCycleFor: .updates, error: dropped)
    XCTAssertEqual(feed.retryAfterNetworkDrop(dropped) {}, .seconds(30))
  }

  func testTheNewCheckRunsOnceANetworkIsUp() async {
    let feed = UpdateFeed(retryWaits: [.zero])
    let checked = expectation(description: "checked again")
    feed.retryAfterNetworkDrop(sparkleError(.timedOut, depth: 1)) { checked.fulfill() }
    await fulfillment(of: [checked], timeout: 10)
  }
}
