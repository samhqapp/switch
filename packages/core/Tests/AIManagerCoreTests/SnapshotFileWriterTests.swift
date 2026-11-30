import Foundation
import XCTest
@testable import AIManagerCore

final class SnapshotFileWriterTests: XCTestCase {
    func testBurstKeepsOnlyLastSnapshotWhileAnotherFileCanSave() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = home.appending(path: "provider-usage-cache.json")
        let quota = home.appending(path: "quota-notification-state.json")
        let started = expectation(description: "First provider save started")
        let release = DispatchSemaphore(value: 0)
        let firstBatch = SnapshotFileWriter.shared.submit(to: provider) {
            started.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else {
                return XCTFail("Timed out waiting for the burst of provider saves")
            }
            try PrivateFiles.write(Data("0".utf8), to: provider)
        }
        wait(for: [started], timeout: 3)
        for revision in 1..<100 {
            SnapshotFileWriter.shared.submit(to: provider) {
                XCTFail("Superseded provider save \(revision) reached disk")
                try PrivateFiles.write(Data(String(revision).utf8), to: provider)
            }
        }
        let sameProviderFile = home.appending(path: "./provider-usage-cache.json")
        let providerSaved = SnapshotFileWriter.shared.submit(to: sameProviderFile) {
            try PrivateFiles.write(Data("100".utf8), to: sameProviderFile)
        }
        let quotaSaved = SnapshotFileWriter.shared.submit(to: quota) {
            try PrivateFiles.write(Data("1".utf8), to: quota)
        }
        XCTAssertTrue(firstBatch === providerSaved, "Use the same writer for equivalent file URLs")
        XCTAssertEqual(quotaSaved.wait(timeout: .now() + 3), .success)
        release.signal()
        XCTAssertEqual(firstBatch.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(providerSaved.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(try Data(contentsOf: provider), Data("100".utf8))
        XCTAssertEqual(try Data(contentsOf: quota), Data("1".utf8))
    }

    func testFailedWriteLogsTheCodeAndContinuesWithNewestSnapshot() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: "quota-notification-state.json")
        let started = expectation(description: "Failed write started")
        let release = DispatchSemaphore(value: 0)
        SnapshotFileWriter.shared.submit(to: file) {
            started.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else {
                return XCTFail("Timed out waiting for replacement save")
            }
            throw NSError(domain: "synthetic-secret", code: 73, userInfo: [NSLocalizedDescriptionKey: "sample-token"])
        }
        wait(for: [started], timeout: 3)
        let saved = SnapshotFileWriter.shared.submit(to: file) {
            try PrivateFiles.write(Data("2".utf8), to: file)
        }
        release.signal()
        XCTAssertEqual(saved.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(try Data(contentsOf: file), Data("2".utf8))
        let log = try String(contentsOf: home.appending(path: "logs/events.jsonl"), encoding: .utf8)
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(log.utf8)) as? [String: Any])
        XCTAssertEqual(event["event"] as? String, "snapshot_save_failed")
        XCTAssertEqual(event["status"] as? Int, 73)
        XCTAssertFalse(log.contains("synthetic-secret"))
        XCTAssertFalse(log.contains("sample-token"))
    }
}
