import XCTest
@testable import AIManagerCore

/// Synthetic fixtures only. OpenUsage a46661a8: Fireworks Nexus plan limits.
final class NexusUsageTests: XCTestCase {
    private func replies(users: String = #"{"users":[{"name":"accounts/acme/users/dev"}]}"#,
                         account: String = "acme") -> NexusUsage.Send {
        { url, headers in
            XCTAssertEqual(headers["Authorization"], "Bearer synthetic")
            func reply(_ body: String, _ fields: [String: String] = [:]) -> HTTPResponse {
                HTTPResponse(status: 200, data: Data(body.utf8), headers: fields)
            }
            switch url {
            case "https://api.fireworks.ai/verifyApiKey":
                return reply("{}", ["x-fireworks-account-id": account,
                                    "x-fireworks-developer-email": "dev+nexus@example.com"])
            case "https://api.fireworks.ai/v1/accounts/acme/users?filter=email%3D%22dev%2Bnexus%40example%2Ecom%22&pageSize=2":
                return reply(users)
            case "https://api.fireworks.ai/v1/accounts/acme/users/dev/nexusPlanUsage":
                return reply(#"{"rollingWindow":null,"monthly":{"startTime":"2026-12-29T00:00:00Z","endTime":"2027-01-29T00:00:00Z","usedPercent":48.5}}"#)
            case "https://api.fireworks.ai/v1/accounts/acme/nexusPlans":
                return reply(#"{"nexusPlans":[{"state":"ACTIVE","tier":"PRO","level":"MAX"}]}"#)
            default:
                XCTFail("unexpected request \(url)")
                return HTTPResponse(status: 404, data: Data(), headers: [:])
            }
        }
    }

    func testReadsTheKeyOwnersLimitsAndPlan() async throws {
        let usage = try await NexusUsage.fetch(key: "synthetic", send: replies())
        XCTAssertEqual(usage.windows.map(\.title), ["Session", "Monthly"])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [0, 48.5])
        XCTAssertEqual(usage.windows[1].windowMinutes, 31 * 1440)
        XCTAssertEqual(usage.plan, "Max")
    }

    func testRefusesAnAmbiguousUserAndAPathInTheAccountName() async {
        for send in [replies(users: #"{"users":[]}"#), replies(account: "acme/../other")] {
            do {
                _ = try await NexusUsage.fetch(key: "synthetic", send: send)
                XCTFail("expected a failure")
            } catch {
                guard case .unavailable? = error as? ProviderError else { return XCTFail("\(error)") }
            }
        }
    }
}
