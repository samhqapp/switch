import XCTest
@testable import AIManagerCore

/// Synthetic fixtures for the Antigravity Argon bucket, and Google refresh failures.
final class UpstreamFixesAntigravityGoogleTests: XCTestCase {
    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }

    /// Maps `groups` as `agy -p "/usage" --output-format json` wraps them.
    private func map(_ groups: String) throws -> [UsageWindow] {
        try AntigravityCLIUsage.map(
            cli: json(#"{"status":"SUCCESS","command":{"data":{"groups":[\#(groups)]}}}"#), email: nil).windows
    }

    private let shared = """
    {"name":"Gemini Models","buckets":[
      {"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2026-07-02T16:00:00Z"},
      {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.9}]},
    {"name":"Claude and GPT models","buckets":[
      {"id":"3p-5h","window":"5h","remaining_fraction":0.4},{"id":"3p-weekly","window":"weekly","remaining_fraction":1}]}
    """
    private let argon = """
    {"name":"Gemini 4 Argon","buckets":[
      {"id":"argon-w","window":"weekly","remaining_fraction":0.355,"reset_time":"2026-07-06T07:00:00Z"}]}
    """

    // MARK: Antigravity

    func testArgonWeeklyBucketAppearsBeforeClaudeAndPercentIsUnrounded() throws {
        let windows = try map("\(shared),\(argon)")
        XCTAssertEqual(windows.map(\.id), ["session", "weekly", "argon-weekly", "claude-session", "claude-weekly"])
        let argonWindow = try XCTUnwrap(windows.first { $0.id == "argon-weekly" })
        XCTAssertEqual(argonWindow.usedPercent ?? -1, 64.5, accuracy: 1e-9)
        XCTAssertEqual(argonWindow.windowMinutes, 10_080)
        XCTAssertEqual(argonWindow.resetsAt, Fmt.iso("2026-07-06T07:00:00Z"))
    }

    func testArgonBucketIsDroppedWhenAmbiguousDisabledOrNotWeekly() throws {
        func ids(_ group: String) throws -> [String] { try map("\(shared),\(group)").map(\.id) }
        let base = ["session", "weekly", "claude-session", "claude-weekly"]
        let two = #"{"name":"Gemini 4 Argon","buckets":[{"id":"a","window":"weekly","remaining_fraction":0.5},{"id":"b","window":"weekly","remaining_fraction":0.5}]}"#
        XCTAssertEqual(try ids(two), base)
        let disabled = #"{"name":"Gemini 4 Argon","buckets":[{"id":"a","window":"weekly","disabled":true,"remaining_fraction":0.5}]}"#
        XCTAssertEqual(try ids(disabled), base)
        let badFlag = #"{"name":"Gemini 4 Argon","buckets":[{"id":"a","window":"weekly","disabled":{},"remaining_fraction":0.5}]}"#
        XCTAssertEqual(try ids(badFlag), base)
        let daily = #"{"name":"Gemini 4 Argon","buckets":[{"id":"a","window":"daily","remaining_fraction":0.5}]}"#
        XCTAssertEqual(try ids(daily), base)
        // An Argon bucket that borrows a shared pool id cannot override that pool.
        let clash = #"{"name":"Gemini 4 Argon","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0}]}"#
        let windows = try map("\(shared),\(clash)")
        XCTAssertEqual(windows.map(\.id), base)
        XCTAssertEqual(windows[1].usedPercent ?? -1, 10, accuracy: 1e-9)
    }

    func testShapeWithoutArgonMapsAsBefore() throws {
        let windows = try map(shared)
        XCTAssertEqual(windows.map(\.id), ["session", "weekly", "claude-session", "claude-weekly"])
        XCTAssertEqual(windows[0].usedPercent ?? -1, 20, accuracy: 1e-9)
    }

    // MARK: Google refresh

    private func reply(_ status: Int, _ body: String) -> HTTPResponse {
        HTTPResponse(status: status, data: Data(body.utf8), headers: [:])
    }

    func testInvalidGrantMeansSignInNeeded() {
        for status in [400, 401, 403] {
            XCTAssertThrowsError(try IDEAuth.refreshed(reply(status, #"{"error":"invalid_grant"}"#))) { error in
                XCTAssertEqual((error as? ProviderError)?.needsSignIn, true, "status \(status)")
            }
        }
    }

    func testOtherRefreshRepliesAreFailuresNotSignOuts() {
        let cases: [(Int, String)] = [
            (400, #"{"error":"invalid_request"}"#), (400, "not json"),
            (401, #"{"error":"unauthorized_client"}"#), (401, ""), (403, #"{"error":"access_denied"}"#),
        ]
        for (status, body) in cases {
            XCTAssertThrowsError(try IDEAuth.refreshed(reply(status, body))) { error in
                let failure = error as? ProviderError
                XCTAssertNotNil(failure, "status \(status)")
                XCTAssertEqual(failure?.needsSignIn, false, "status \(status)")
            }
        }
        XCTAssertThrowsError(try IDEAuth.refreshed(reply(503, "{}"))) { XCTAssertEqual(($0 as? ProviderError)?.needsSignIn, false) }
        XCTAssertThrowsError(try IDEAuth.refreshed(reply(429, "{}"))) { XCTAssertEqual(($0 as? ProviderError)?.needsSignIn, false) }
    }

    func testInvalidClientStillTriesTheNextSecret() {
        XCTAssertThrowsError(try IDEAuth.refreshed(reply(401, #"{"error":"invalid_client"}"#))) { error in
            guard case IDEAuth.RefreshFailure.invalidClient = error else { return XCTFail("\(error)") }
        }
    }

    func testSuccessfulRefreshReturnsTokens() throws {
        let fresh = try IDEAuth.refreshed(reply(200, #"{"access_token":"new","id_token":"id","expires_in":1800}"#))
        XCTAssertEqual(fresh.accessToken, "new")
        XCTAssertEqual(fresh.idToken, "id")
        XCTAssertEqual(fresh.expiresIn, 1800)
        XCTAssertThrowsError(try IDEAuth.refreshed(reply(200, "{}")))
    }
}
