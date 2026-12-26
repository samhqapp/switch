import XCTest
@testable import AIManagerTUI

final class UsageTimeoutTests: XCTestCase {
    func testTimeoutCancelsProvider() async {
        let stopped = expectation(description: "Provider cancelled")
        do {
            try await LimitsCommands.withTimeout(0.1) {
                try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } onCancel: { stopped.fulfill() }
            }
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not answer"))
        }
        await fulfillment(of: [stopped], timeout: 1)
    }

    func testCancellingCallerStopsProvider() async {
        let started = expectation(description: "Provider started")
        let stopped = expectation(description: "Provider cancelled")
        let read = Task {
            try await LimitsCommands.withTimeout(5) {
                try await withTaskCancellationHandler {
                    started.fulfill()
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } onCancel: { stopped.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 1)
        read.cancel()
        await fulfillment(of: [stopped], timeout: 1)
        do {
            try await read.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
