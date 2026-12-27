import XCTest
@testable import AIManagerCore
@testable import AIManagerMacGUI

final class ProviderStatusPollerTests: XCTestCase {
    private actor Requests {
        var urls: [String] = []
        func get(_ url: String) -> Data? {
            urls.append(url)
            return urls.count == 1 ? Data("[]".utf8) : nil
        }
    }

    func testGoogleProvidersShareOneGetAndRetainLastSuccessAfterFailure() async {
        let requests = Requests()
        let poller = ProviderStatusPoller { id, page in
            await ProviderStatusFetcher.fetch(ProviderStatusFetcher.feed(id, statusPage: page)) {
                await requests.get($0)
            }
        }
        let ids: [ProviderID] = [.geminiCLI, .init(rawValue: "vertexai"), .antigravityCLI]
        let now = Date()
        let first = await poller.poll(ids, enabled: true, now: now)
        XCTAssertEqual(Set(first.keys), Set(ids))
        for id in ids {
            XCTAssertEqual(first[id], ProviderStatusEntry(incident: .init(indicator: .none), checkedAt: now))
        }
        let subset = await poller.poll([.geminiCLI], enabled: true, now: now.addingTimeInterval(100))
        XCTAssertEqual(Array(subset.keys), [.geminiCLI])
        let cached = await poller.poll(ids, enabled: true, now: now.addingTimeInterval(299))
        XCTAssertEqual(cached, first)
        let before = await requests.urls
        XCTAssertEqual(before, ["https://www.google.com/appsstatus/dashboard/incidents.json"])
        let failed = await poller.poll(ids, enabled: true, now: now.addingTimeInterval(300))
        XCTAssertEqual(failed, first)
        _ = await poller.poll(ids, enabled: true, now: now.addingTimeInterval(599))
        let after = await requests.urls
        XCTAssertEqual(after, before + before)
    }

    func testDisablingStatusChecksStopsQueuedRequests() async {
        let requests = Requests()
        let started = expectation(description: "First batch started")
        let gate = AsyncStream<Void>.makeStream()
        let release = Task { for await _ in gate.stream {} }
        let poller = ProviderStatusPoller { id, _ in
            if await requests.get(id.rawValue) != nil { started.fulfill() }
            await release.value
            return ProviderIncident(indicator: .minor)
        }
        let ids: [ProviderID] = [.codex, .geminiCLI, .claudeCode, .init(rawValue: "cursor"), .init(rawValue: "copilot")]
        let batch = Task { await poller.poll(ids, enabled: true) }
        await fulfillment(of: [started], timeout: 5)
        _ = await poller.poll(ids, enabled: false)
        gate.continuation.finish()
        let results = await batch.value
        let count = await requests.urls.count
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(count, ProviderStatusPoller.maxConcurrent)
    }

    func testOpenAIAndCodexShareOneSource() {
        let codex = ProviderStatusFetcher.feed(.codex, statusPage: nil)
        XCTAssertEqual(codex, .incidentIO)
        XCTAssertEqual(codex, ProviderStatusFetcher.feed(.init(rawValue: "openai"), statusPage: nil))
        XCTAssertNotEqual(codex, ProviderStatusFetcher.feed(.claudeCode, statusPage: nil))
    }
}
