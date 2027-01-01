import Foundation
import XCTest
@testable import AIManagerCore

final class CloudStatsTests: XCTestCase {
    func testOptInAndRepeatedWritesLeaveNoPrivateFieldsOrDuplicateTotals() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try CodexUsageStatisticsCache(databaseURL: root.appending(path: "cache/usage.sqlite"),
            activityDatabaseURL: root.appending(path: "activity/daily.sqlite"))
        let account = UUID().uuidString
        for (id, model) in ["m", "m", "/private/file"].enumerated() {
            let row = TokenUsageRow(day: "2026-01-02", model: model, project: "/secret", counts: .init(total: 20))
            try await ledger.replaceTokenUsage(provider: "droid", accountID: account, source: "sensitive-\(id)",
                rows: [row], cursor: .init(size: 1, modified: Date(), offset: 1), replacing: nil, observedAt: Date())
        }
        let records = try await ledger.usageRecords(from: "1970-01-01", through: "9999-12-31", provider: nil)
        let snapshot = try CloudStats(records: records)
        let drive = root.appending(path: "drive")
        let id = UUID()
        XCTAssertFalse(try snapshot.publish(to: drive, installation: id) { false })
        XCTAssertThrowsError(try snapshot.publish(to: drive, installation: id) { true })
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: false)
        XCTAssertTrue(try snapshot.publish(to: drive, installation: id) { true })
        XCTAssertFalse(try snapshot.publish(to: drive, installation: id) { true })
        let file = drive.appending(path: "Switch/usage_\(id.uuidString).json")
        let data = try Data(contentsOf: file)
        let result = try JSONDecoder().decode(CloudStats.self, from: data)
        XCTAssertEqual(result.daily.map(\.tokens).sorted(), [20, 40])
        for value in [account, "secret", "sensitive", "private", "session", "project"] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(value))
        }
        XCTAssertFalse(try CloudStats(records: []).publish(to: drive, installation: id) { true })
        XCTAssertEqual(try Data(contentsOf: file), data)
        let redirect = root.appending(path: "redirect")
        try FileManager.default.createDirectory(at: redirect, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: redirect.appending(path: "Switch"),
                                                    withDestinationURL: drive.appending(path: "Switch"))
        XCTAssertThrowsError(try snapshot.publish(to: redirect, installation: UUID()) { true })
        let another = UUID()
        XCTAssertTrue(try snapshot.publish(to: drive, installation: another) { true })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: drive.appending(path: "Switch").path).count, 2)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
