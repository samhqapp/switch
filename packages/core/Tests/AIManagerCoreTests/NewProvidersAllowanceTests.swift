import Foundation
import XCTest
@testable import AIManagerCore

/// Sakana Code, Mistral, Capy, Morse, Meshy, Google AI Ultra and Higgsfield. Synthetic replies, fake CLIs and
/// temporary homes only: no network, no real login.
final class NewProvidersAllowanceTests: XCTestCase {
    private typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse

    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }

    /// Fetches once against a fake server that checks the URL and the credential headers.
    private func checkRequest(_ url: String, _ headers: [String: String], body: String, windows: Int,
                              file: StaticString = #filePath, line: UInt = #line,
                              _ fetch: (@escaping Send) async throws -> ProviderUsage) async throws {
        func server(_ status: Int, _ replyHeaders: [String: String] = [:]) -> Send {
            { sentURL, sentHeaders in
                XCTAssertEqual(sentURL, url, file: file, line: line)
                XCTAssertEqual(sentHeaders, headers, file: file, line: line)
                return HTTPResponse(status: status, data: Data(body.utf8), headers: replyHeaders)
            }
        }
        let usage = try await fetch(server(200))
        XCTAssertEqual(usage.windows.count, windows, file: file, line: line)
        for (status, retry) in [(401, false), (403, false), (403, true), (429, false), (500, false), (204, false)] {
            do {
                _ = try await fetch(server(status, retry ? ["retry-after": "60"] : [:]))
                XCTFail("HTTP \(status) returned usage", file: file, line: line)
            } catch let error as ProviderError {
                XCTAssertEqual(error.needsSignIn, [401, 403].contains(status) && !retry, "\(status)", file: file, line: line)
                if case .rateLimited = error { XCTAssertTrue(status == 429 || retry, file: file, line: line) }
                else { XCTAssertFalse(status == 429 || retry, "\(error)", file: file, line: line) }
            }
        }
    }

    private func assertParseError(_ body: String, _ map: (JSON) throws -> ProviderUsage,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertThrowsError(try map(json(body)), body, file: file, line: line) { error in
            guard case .parse? = error as? ProviderError else { return XCTFail("\(error)", file: file, line: line) }
        }
    }

    func testEveryNewProviderIsInTheAddAccountListAndTakesNoCookie() {
        for id in ["sakana", "mistral", "capy", "morse", "meshy", "google-ai-ultra", "higgsfield"] {
            XCTAssertEqual(ProviderCatalog.addable.filter { $0.id.rawValue == id }.count, 1, id)
        }
        XCTAssertTrue(ProviderCatalog.googleAIUltra.fields.isEmpty)
    }

    // MARK: Sakana Code

    private let sakanaBody = #"""
    {"billing_mode":"subscription_then_payasyougo",
     "window_usage":{"usage_percent":12.5,"reset_at":"2026-12-26T15:00:00Z"},
     "weekly_usage":{"usage_percent":40,"reset_at":"2026-12-30T00:00:00Z"},
     "pay_as_you_go":{"available_amount_micro_usd":7250000}}
    """#

    func testSakanaRequestAndRejectedKey() async throws {
        try await checkRequest("https://api.sakana.ai/v1/usage", ["Authorization": "Bearer synthetic"],
                               body: sakanaBody, windows: 2) { try await SakanaUsage.fetch(key: "synthetic", send: $0) }
    }

    func testSakanaKeepsPayAsYouGoOutOfTheSubscriptionWindows() throws {
        let usage = try SakanaUsage.map(json(sakanaBody))
        XCTAssertEqual(usage.windows.map(\.id), ["session", "weekly"])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [12.5, 40])
        XCTAssertEqual(usage.windows.map(\.windowMinutes), [300, 10_080])
        XCTAssertEqual(usage.windows[0].resetsAt, Fmt.iso("2026-12-26T15:00:00Z"))
        XCTAssertEqual(usage.cost, UsageCost(balance: 7.25, period: "Pay-as-you-go"))
        XCTAssertEqual(usage.plan, "Subscription, then pay-as-you-go")
        // Without a subscription the windows mean nothing, even when the server sends them.
        let paid = try SakanaUsage.map(json(#"{"billing_mode":"payasyougo","window_usage":{"usage_percent":0},"pay_as_you_go":{"available_amount_micro_usd":0}}"#))
        XCTAssertTrue(paid.windows.isEmpty)
        XCTAssertEqual(paid.cost?.balance, 0, "A reported zero is a real zero")
    }

    func testSakanaMissingFieldsNeverBecomeZero() throws {
        let weekly = try SakanaUsage.map(json(#"{"billing_mode":"subscription","window_usage":null,"weekly_usage":{"usage_percent":3}}"#))
        XCTAssertEqual(weekly.windows.map(\.id), ["weekly"])
        XCTAssertNil(weekly.cost)
        XCTAssertNil(try SakanaUsage.map(json(#"{"billing_mode":"postpaid_invoice"}"#)).cost)
        for bad in ["{}", "[]", #"{"billing_mode":"subscription"}"#, #"{"billing_mode":"payasyougo"}"#,
                    #"{"billing_mode":"subscription","window_usage":{}}"#,
                    #"{"billing_mode":"subscription","window_usage":{"usage_percent":"5"}}"#,
                    #"{"billing_mode":"subscription","window_usage":{"usage_percent":-1}}"#,
                    #"{"billing_mode":"payasyougo","pay_as_you_go":{}}"#,
                    #"{"billing_mode":"payasyougo","pay_as_you_go":{"available_amount_micro_usd":1.5}}"#] {
            try assertParseError(bad, SakanaUsage.map)
        }
    }

    // MARK: Mistral API & Vibe

    private let mistralBody = #"""
    {"api_budget":{"initial_budget":30,"usage_percentage":20,"currency":"EUR","reset_at":"2027-01-01T00:00:00Z"},
     "vibe_budget":{"initial_budget":50,"usage_percentage":75.5,"currency":"usd","reset_at":null},"billed_spend":999}
    """#

    func testMistralRequestAndRejectedKey() async throws {
        try await checkRequest("https://api.mistral.ai/v1/billing/budget", ["x-api-key": "synthetic"],
                               body: mistralBody, windows: 2) { try await MistralUsage.fetch(key: "synthetic", send: $0) }
        do {
            _ = try await MistralUsage.fetch(key: "synthetic") { _, _ in HTTPResponse(status: 403, data: Data(), headers: [:]) }
            XCTFail("expected a rejected key")
        } catch { XCTAssertTrue(error.localizedDescription.contains("see_org_inference_usage")) }
    }

    func testMistralBudgetsAreSeparateAndCarryNoSpend() throws {
        let usage = try MistralUsage.map(json(mistralBody))
        XCTAssertEqual(usage.windows.map(\.id), ["api", "vibe"])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [20, 75.5])
        XCTAssertEqual(usage.windows.map(\.detail), ["€6.00 / €30.00", "$37.75 / $50.00"])
        XCTAssertEqual(usage.windows[0].resetsAt, Fmt.iso("2027-01-01T00:00:00Z"))
        XCTAssertNil(usage.windows[1].resetsAt)
        XCTAssertNil(usage.cost)
    }

    func testMistralUnreadableBudgetStaysUnknown() throws {
        let valid = #"{"initial_budget":50,"usage_percentage":10,"currency":"USD"}"#
        for bad in ["{}", #"{"initial_budget":0,"usage_percentage":0,"currency":"USD"}"#,
                    #"{"initial_budget":30,"currency":"EUR"}"#, #"{"initial_budget":30,"usage_percentage":0}"#,
                    #"{"initial_budget":30,"usage_percentage":"0","currency":"EUR"}"#] {
            let usage = try MistralUsage.map(json(#"{"api_budget":\#(bad),"vibe_budget":\#(valid)}"#))
            XCTAssertEqual(usage.windows.map(\.usedPercent), [nil, 10], bad)
            XCTAssertEqual(usage.windows[0].detail, "Unavailable")
            try assertParseError(#"{"api_budget":\#(bad)}"#, MistralUsage.map)
        }
        XCTAssertEqual(try MistralUsage.map(json(#"{"api_budget":null,"vibe_budget":\#(valid)}"#)).windows.map(\.id), ["vibe"])
        try assertParseError("{}", MistralUsage.map)
    }

    // MARK: Capy

    private func capy(_ dollars: String, included: String = "[]") -> String {
        #"{"organization":{"id":"o","name":"Example Org"},\#(dollars),"included":\#(included)}"#
    }
    private let capyDollars = #""grantedDollars":320,"usedDollars":208,"remainingDollars":112,"resetsAt":"2027-01-01T00:00:00Z","unlimited":false"#
    private let capyFeatures = #"""
    [{"feature":"review_credits","unit":"credits","granted":100,"used":25,"remaining":75,"resetsAt":"2027-01-02T00:00:00Z"},
     {"feature":"machine_minutes","unit":"minutes","granted":1000,"used":250,"remaining":750,"resetsAt":"2027-01-03T00:00:00Z"},
     {"feature":"other","unit":"tokens","granted":1,"remaining":1}]
    """#

    func testCapyRequestAndRejectedKey() async throws {
        try await checkRequest("https://api.capy.ai/api/v1/usage/balance", ["Authorization": "Bearer synthetic"],
                               body: capy(capyDollars, included: capyFeatures), windows: 3) {
            try await CapyUsage.fetch(key: "synthetic", send: $0)
        }
    }

    func testCapyKeepsUnitsAndResetsApart() throws {
        let usage = try CapyUsage.map(json(capy(capyDollars, included: capyFeatures)))
        XCTAssertEqual(usage.windows.map(\.id), ["credits", "reviews", "machine-minutes"])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [65, 25, 25])
        XCTAssertEqual(usage.windows.map(\.detail), ["$208.00 / $320.00", "25 / 100", "250 / 1,000"])
        XCTAssertEqual(usage.windows.map(\.resetsAt), ["01", "02", "03"].map { Fmt.iso("2027-01-\($0)T00:00:00Z") })
        XCTAssertEqual(usage.organization, "Example Org")
        // A feature in a unit Switch does not know is left out, never converted.
        let odd = capyFeatures.replacingOccurrences(of: #""unit":"minutes""#, with: #""unit":"hours""#)
        XCTAssertEqual(try CapyUsage.map(json(capy(capyDollars, included: odd))).windows.map(\.id), ["credits", "reviews"])
    }

    func testCapyUnlimitedOverdrawnAndMissingAmounts() throws {
        let unlimited = try CapyUsage.map(json(capy(#""unlimited":true"#, included: capyFeatures)))
        XCTAssertEqual(unlimited.windows[0].detail, "Unlimited")
        XCTAssertEqual(unlimited.windows[1].usedPercent, 25, "Unlimited dollars do not lift the review limit")
        let debt = try CapyUsage.map(json(capy(#""grantedDollars":100,"remainingDollars":-5,"unlimited":false"#)))
        XCTAssertEqual(debt.windows[0].usedPercent, 105)
        XCTAssertEqual(debt.windows[0].detail, "$105.00 / $100.00")
        let noGrant = try CapyUsage.map(json(capy(#""remainingDollars":5,"unlimited":false"#)))
        XCTAssertNil(noGrant.windows[0].usedPercent)
        XCTAssertEqual(noGrant.windows[0].detail, "$5.00 left")
        let missing = try CapyUsage.map(json(capy(#""grantedDollars":100,"unlimited":false"#, included: capyFeatures)))
        XCTAssertNil(missing.windows[0].usedPercent)
        XCTAssertEqual(missing.windows[0].detail, "Unavailable")
        for bad in ["{}", capy(#""remainingDollars":5"#), capy(#""unlimited":false"#), capy(#""unlimited":"no","remainingDollars":5"#),
                    capy(#""unlimited":false,"grantedDollars":10,"remainingDollars":"5""#),
                    capy(#""unlimited":true"#, included: "{}"), capy(#""unlimited":true"#, included: "[{}]"),
                    capy(#""unlimited":true"#, included: #"[{"feature":"review_credits"},{"feature":"review_credits"}]"#)] {
            try assertParseError(bad, CapyUsage.map)
        }
    }

    // MARK: Morse

    private func morse(_ limit: String, spent: String, remaining: String, reset: String = "monthly") -> String {
        #"{"account":{"balance_micros":2500000},"spend_limit":{"limit_micros":\#(limit),"spent_micros":\#(spent),"#
            + #""reset":"\#(reset)","resets_at":"2027-01-01T00:00:00Z"},"spend_remaining":{"micros":\#(remaining)}}"#
    }

    func testMorseRequestAndRejectedKey() async throws {
        try await checkRequest("https://inference.trymorse.ai/v1/key", ["Authorization": "Bearer synthetic"],
                               body: morse("5000000", spent: "1250000", remaining: "3750000"), windows: 1) {
            try await MorseUsage.fetch(key: "synthetic", send: $0)
        }
    }

    func testMorseSignedBalanceAndKeyLimit() throws {
        let debt = try MorseUsage.map(json(#"{"account":{"balance_micros":-1250000},"spend_limit":null}"#))
        XCTAssertEqual(debt.cost, UsageCost(balance: -1.25))
        XCTAssertTrue(debt.windows.isEmpty)
        let limited = try MorseUsage.map(json(morse("5000000", spent: "1250000", remaining: "3750000")))
        XCTAssertEqual(limited.windows.map(\.usedPercent), [25])
        XCTAssertEqual(limited.windows[0].detail, "$1.25 / $5.00")
        XCTAssertEqual(limited.windows[0].resetsAt, Fmt.iso("2027-01-01T00:00:00Z"))
        XCTAssertEqual(limited.sections[0].rows.map(\.value), ["$3.75", "$5.00"])
        XCTAssertEqual(limited.cost?.balance, 2.5)
        XCTAssertNil(try MorseUsage.map(json(morse("5000000", spent: "0", remaining: "5000000", reset: "never"))).windows[0].resetsAt)
        XCTAssertTrue(try MorseUsage.map(json(morse("0", spent: "0", remaining: "0"))).windows.isEmpty, "A $0 limit has no bar")
    }

    func testMorseMissingAmountsNeverBecomeZero() throws {
        for bad in ["{}", #"{"account":{}}"#, #"{"account":{"balance_micros":"5"}}"#, #"{"account":{"balance_micros":1.5}}"#,
                    #"{"account":{"balance_micros":true}}"#, #"{"spend_limit":{}}"#,
                    #"{"spend_limit":{"limit_micros":3000000,"spent_micros":1000000,"reset":"never"}}"#,
                    morse("-1", spent: "0", remaining: "0"), morse("5", spent: "null", remaining: "0")] {
            try assertParseError(bad, MorseUsage.map)
        }
    }

    // MARK: Meshy

    func testMeshyRequestAndRejectedKey() async throws {
        try await checkRequest("https://api.meshy.ai/openapi/v2/balance", ["Authorization": "Bearer synthetic"],
                               body: #"{"balance":1200}"#, windows: 0) { try await MeshyUsage.fetch(key: "synthetic", send: $0) }
    }

    func testMeshyCreditsAreNotMoneyAndNeverInvented() throws {
        let usage = try MeshyUsage.map(json(#"{"balance":1200}"#))
        XCTAssertEqual(usage.sections, [UsageSection("Credits", [UsageRow("Balance", "1,200")])])
        XCTAssertNil(usage.cost)
        for bad in ["{}", "[]", #"{"balance":null}"#, #"{"balance":"1200"}"#, #"{"balance":1.5}"#, #"{"balance":-1}"#,
                    #"{"balance":true}"#, #"{"balance":1e300}"#] {
            try assertParseError(bad, MeshyUsage.map)
        }
    }

    // MARK: Google AI Ultra

    private let now = Fmt.iso("2026-12-26T12:00:00Z")!

    private func hermes(_ windows: String, extra: String = "") -> Data {
        Data(#"{"provider":"google-ai-ultra","source":"google","fetched_at":"2026-12-26T11:59:00Z","windows":[\#(windows)]\#(extra)}"#.utf8)
    }
    private let hermesWindow = #"{"label":"Monthly allowance","used_percent":37.6,"resets_at":"2027-01-10T00:00:00Z"}"#
    private func ompReport(_ amount: String = #"{"used":22.2,"usedFraction":0.222,"unit":"percent"}"#) -> String {
        #"{"provider":"google-ai-ultra","fetchedAt":1798286340000,"limits":[{"id":"monthly","window":{"resetsAt":1799539200000},"amount":\#(amount)}],"metadata":{"email":"user@example.test"}}"#
    }
    private func omp(_ reports: String, extra: String = "") -> Data { Data(#"{"reports":[\#(reports)]\#(extra)}"#.utf8) }

    func testUltraReadsOneMonthlyPoolFromEachCLI() throws {
        let first = try GoogleAIUltraUsage.map(hermes(hermesWindow), from: .hermes, now: now)
        XCTAssertEqual(first.windows.map(\.id), ["monthly"])
        XCTAssertEqual(first.windows[0].usedPercent, 37.6)
        XCTAssertEqual(first.windows[0].resetsAt, Fmt.iso("2027-01-10T00:00:00Z"))
        XCTAssertEqual(first.fetchedAt, Fmt.iso("2026-12-26T11:59:00Z"))
        let second = try GoogleAIUltraUsage.map(omp(ompReport()), from: .omp, now: now)
        XCTAssertEqual(second.windows[0].usedPercent, 22.2)
        XCTAssertEqual(second.windows[0].resetsAt, Fmt.iso("2027-01-10T00:00:00Z"))
        XCTAssertEqual(second.email, "user@example.test")
        let fraction = try GoogleAIUltraUsage.map(omp(ompReport(#"{"usedFraction":0.5,"unit":"percent"}"#)), from: .omp, now: now)
        XCTAssertEqual(fraction.windows[0].usedPercent, 50)
    }

    func testUltraRejectsAmbiguousMissingAndStaleReports() {
        let other = #","accountsWithoutUsage":[{"provider":"google-ai-ultra"}]"#
        let cases: [(GoogleAIUltraUsage.Tool, Data)] = [
            (.hermes, hermes("")), (.hermes, hermes(hermesWindow + "," + hermesWindow)), (.hermes, Data("[]".utf8)), (.hermes, Data()),
            (.hermes, hermes(#"{"label":"Monthly allowance","used_percent":null}"#)),
            (.hermes, hermes(#"{"label":"Monthly allowance","used_percent":101}"#)),
            (.hermes, hermes(#"{"label":"Monthly allowance","used_percent":1,"resets_at":"2026-12-01T00:00:00Z"}"#)),
            (.hermes, hermes(hermesWindow, extra: #","unavailable_reason":"private-marker""#)),
            (.omp, omp(ompReport() + "," + ompReport())), (.omp, omp(ompReport(), extra: other)), (.omp, omp("", extra: other)),
            (.omp, omp(ompReport(#"{"unit":"percent"}"#))), (.omp, omp(ompReport(#"{"used":5,"unit":"requests"}"#))),
            (.omp, Data(#"{"error":"private-marker"}"#.utf8)), (.omp, Data("{}".utf8)),
            (.omp, omp(ompReport().replacingOccurrences(of: "google-ai-ultra", with: "gemini"))),
            (.omp, omp(ompReport().replacingOccurrences(of: "1798286340000", with: "1899000000000"))),
        ]
        for (tool, data) in cases {
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertThrowsError(try GoogleAIUltraUsage.map(data, from: tool, now: now), text) { error in
                XCTAssertNotEqual(error as? ProviderError, GoogleAIUltraUsage.signedOut, text)
                XCTAssertFalse(error.localizedDescription.contains("private-marker"))
            }
        }
        for (tool, data) in [(GoogleAIUltraUsage.Tool.omp, omp("")), (.omp, Data(#"{"error":"Not signed in"}"#.utf8)),
                             (.hermes, Data(#"{"unavailable_reason":"Please log in first"}"#.utf8))] {
            XCTAssertThrowsError(try GoogleAIUltraUsage.map(data, from: tool, now: now)) {
                XCTAssertEqual($0 as? ProviderError, GoogleAIUltraUsage.signedOut)
            }
        }
    }

    /// A temporary home with fake CLIs. AI_MANAGER_ROOT keeps a CLI installed on this Mac out of reach.
    private func ultraHome(hermes: String? = nil, omp: String? = nil) throws -> ProviderPaths {
        let home = testTemporaryDirectory.appending(path: "ultra-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        for (name, body) in [("hermes", hermes), ("omp", omp)] {
            guard let body else { continue }
            try TestCLI.write("#!/bin/sh\necho \"\(name) $*\" >> \"$HOME/calls\"\n\(body)\n", to: home.appending(path: name))
        }
        return ProviderPaths(home: home, env: ["PATH": home.path, "AI_MANAGER_ROOT": home.path, "GEMINI_API_KEY": "synthetic"])
    }
    private var liveHermes: String {
        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        return #"{"provider":"google-ai-ultra","source":"google","fetched_at":"\#(stamp)","unavailable_reason":null,"windows":[{"label":"Monthly allowance","used_percent":37.6,"resets_at":null}]}"#
    }
    private var liveOMP: String {
        #"{"reports":[{"provider":"google-ai-ultra","fetchedAt":\#(Int(Date().timeIntervalSince1970 - 60) * 1000),"limits":[{"id":"monthly","amount":{"used":22.2,"unit":"percent"}}]}]}"#
    }

    func testUltraRunsHermesFirstAndOMPAsFallback() async throws {
        let both = try ultraHome(hermes: "[ -z \"$GEMINI_API_KEY\" ] || exit 9\nopen https://example.test && exit 8\necho '\(liveHermes)'",
                                 omp: "echo '\(liveOMP)'")
        let first = try await GoogleAIUltraUsage.fetch(paths: both)
        XCTAssertEqual(first.windows[0].usedPercent, 37.6)
        XCTAssertEqual(try String(contentsOf: both.home.appending(path: "calls"), encoding: .utf8),
                       "hermes usage --provider google-ai-ultra --json\n")
        let fallback = try ultraHome(hermes: "echo 'Not signed in' >&2; exit 1", omp: "echo '\(liveOMP)'")
        let second = try await GoogleAIUltraUsage.fetch(paths: fallback)
        XCTAssertEqual(second.windows[0].usedPercent, 22.2)
        XCTAssertEqual(try String(contentsOf: fallback.home.appending(path: "calls"), encoding: .utf8),
                       "hermes usage --provider google-ai-ultra --json\nomp usage --provider google-ai-ultra --json --no-extensions\n")
    }

    func testUltraMissingSignedOutFailedAndHungCLIs() async throws {
        func failure(_ paths: ProviderPaths, timeout: TimeInterval = 25) async -> ProviderError? {
            do { _ = try await GoogleAIUltraUsage.fetch(paths: paths, timeout: timeout); return nil } catch { return error as? ProviderError }
        }
        let missing = await failure(try ultraHome())
        XCTAssertEqual(missing, GoogleAIUltraUsage.missing)
        let signedOut = await failure(try ultraHome(hermes: "echo 'Please sign in' >&2; exit 1", omp: #"echo '{"reports":[]}'"#))
        XCTAssertEqual(signedOut, GoogleAIUltraUsage.signedOut)
        let broken = await failure(try ultraHome(hermes: "echo private-marker >&2; exit 1"))
        XCTAssertEqual(broken?.localizedDescription.contains("Hermes could not read"), true)
        XCTAssertEqual(broken?.localizedDescription.contains("private-marker"), false)
        let started = Date()
        let hung = await failure(try ultraHome(hermes: "exec /bin/sleep 30"), timeout: 1)
        XCTAssertNotNil(hung)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    // MARK: Higgsfield

    private let workspace = "0B9F3C52-7A41-4C1E-9D7E-1F2A3B4C5D6E"

    private func login(token: String = "synthetic-token", type: String = "bearer", expires: String = "4000000000") -> String {
        #"{"access_token":"\#(token)","refresh_token":"synthetic-refresh","token_type":"\#(type)","expires_at":\#(expires)}"#
    }
    private func jwt(_ claims: String) -> String {
        "e30." + Data(claims.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + ".s"
    }

    func testHiggsfieldRequestAndRejectedLogin() async throws {
        let session = try HiggsfieldUsage.session(json(login()), workspace: Data("\"\(workspace)\"".utf8))
        try await checkRequest("https://fnf-api-gw.higgsfield.ai/fnf/developer/v2alpha/account/balance",
                               ["Authorization": "Bearer synthetic-token", "hf-workspace-id": workspace.lowercased()],
                               body: #"{"credits":12.5,"subscription_plan_type":"pro"}"#, windows: 0) {
            try await HiggsfieldUsage.fetch(session, send: $0)
        }
    }

    func testHiggsfieldCreditsAreNeverInvented() throws {
        let usage = try HiggsfieldUsage.map(json(#"{"credits":12.5,"subscription_plan_type":"pro","email":"user@example.test"}"#))
        XCTAssertEqual(usage.sections, [UsageSection("Credits", [UsageRow("Balance", "12.5")])])
        XCTAssertEqual(usage.plan, "pro")
        XCTAssertNil(usage.cost)
        for bad in ["{}", #"{"credits":null}"#, #"{"credits":"5"}"#, #"{"credits":-1}"#, #"{"credits":false}"#] {
            try assertParseError(bad, HiggsfieldUsage.map)
        }
    }

    func testHiggsfieldChecksTheSavedLoginBeforeAnyRequest() throws {
        let id = Data("\"\(workspace)\"".utf8)
        for (login, workspace) in [(login(expires: "1"), id), (login(expires: "\"4000000000\""), id), (login(type: "mac"), id),
                                   (login(token: ""), id), (login(token: "a b"), id), ("{}", id), (login(), nil),
                                   (login(), Data("\"not-a-uuid\"".utf8)), (login(), Data("7".utf8))] as [(String, Data?)] {
            XCTAssertThrowsError(try HiggsfieldUsage.session(json(login), workspace: workspace), login) {
                XCTAssertEqual($0 as? ProviderError, .unauthorized(HiggsfieldUsage.signIn))
            }
        }
        // A renewed token keeps the account; another user or workspace is another account.
        func key(_ claims: String, _ workspace: String) throws -> String? {
            HiggsfieldUsage.identity(try json(login(token: jwt(claims))), workspace: Data("\"\(workspace)\"".utf8))?.key
        }
        let first = try key(#"{"sub":"u1","exp":1}"#, workspace)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, try key(#"{"sub":"u1","exp":2}"#, workspace.lowercased()))
        XCTAssertNotEqual(first, try key(#"{"sub":"u2","exp":1}"#, workspace))
        XCTAssertNotEqual(first, try key(#"{"sub":"u1","exp":1}"#, "1B9F3C52-7A41-4C1E-9D7E-1F2A3B4C5D6E"))
    }

    // MARK: The built CLI in a temporary home

    func testCommandLineListsAddsImportsAndReadsUsage() throws {
        let paths = try ultraHome(hermes: "echo '\(liveHermes)'")
        let config = paths.home.appending(path: ".config/higgsfield")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        // Expired on purpose: the import works offline and the usage check stops before the network.
        try Data(login(expires: "1").utf8).write(to: config.appending(path: "credentials.json"))
        let configFile = Data(#"{"workspace_id":"\#(workspace)","theme":"dark"}"#.utf8)
        try configFile.write(to: config.appending(path: "config.json"))
        func cli(_ args: [String], exit: Int32 = 0) throws -> Data {
            let process = Process(), pipe = Pipe()
            process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "ai-manager")
            process.environment = ["AI_MANAGER_ROOT": paths.home.path, "HOME": paths.home.path, "PATH": paths.home.path]
            process.arguments = args
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, exit, args.joined(separator: " "))
            return data
        }
        let list = String(decoding: try cli(["providers", "--json"]), as: UTF8.self)
        for id in ["sakana", "mistral", "capy", "morse", "meshy", "google-ai-ultra", "higgsfield"] {
            XCTAssertTrue(list.contains("\"\(id)\""), id)
        }
        _ = try cli(["add", "google-ai-ultra", "--json"])
        _ = try cli(["import", "higgsfield", "--yes", "--json"])
        let usage = try JSON(data: cli(["usage", "--json"]))
        XCTAssertEqual(usage["accounts"].array.map { $0["provider"].string }, ["google-ai-ultra"])
        XCTAssertEqual(usage["accounts"][0]["windows"][0]["usedPercent"].double, 37.6)
        XCTAssertEqual(usage["errors"].array.map { $0["provider"].string }, ["higgsfield"])
        XCTAssertEqual(usage["errors"][0]["message"].string, HiggsfieldUsage.signIn)
        XCTAssertTrue(String(decoding: try cli(["usage", "google-ai-ultra"]), as: UTF8.self).contains("62% left"))
        let answer = try JSON(data: cli(["guard", "--provider", "google-ai-ultra", "--min-remaining", "10", "--json"]))
        XCTAssertEqual(answer["window"].string, "monthly")
        XCTAssertEqual(try Data(contentsOf: config.appending(path: "config.json")), configFile, "Reading changes nothing")
    }
}
