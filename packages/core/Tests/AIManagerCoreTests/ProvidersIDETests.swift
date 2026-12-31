import XCTest
@testable import AIManagerCore

final class ProvidersIDETests: XCTestCase {
    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }

    /// Unsigned JWT with the given claims.
    private func jwt(_ claims: String) -> String {
        let part = Data(claims.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(part).sig"
    }

    private func credential(_ id: String, _ text: String) -> ProviderCredential {
        ProviderCredential(files: [id: Data(text.utf8)])
    }

    func testCatalogListsGroup() {
        XCTAssertEqual(ProviderCatalog.ide.map(\.id.rawValue),
                       ["gemini-cli", "antigravity-cli", "vertexai", "copilot", "cursor", "windsurf", "jetbrains"])
        let agy = ProviderCatalog.ide[1]
        XCTAssertEqual(agy.login, ["agy"])
        XCTAssertEqual(agy.loginEnv, ["SSH_TTY": "1"])
        XCTAssertEqual(ProviderCatalog.ide[2].files.first?.homeEnv, "CLOUDSDK_CONFIG")
    }

    // MARK: Gemini CLI

    func testGeminiMapsFamiliesWithLowestFraction() throws {
        let quota = try json("""
        {"buckets":[
          {"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"2026-01-01T00:00:00Z"},
          {"modelId":"gemini-3-pro-preview","remainingFraction":0.25,"resetTime":"2026-01-02T00:00:00Z"},
          {"modelId":"gemini-2.5-flash","remainingFraction":0.9,"resetTime":"2026-01-01T00:00:00Z"},
          {"modelId":"gemini-2.5-flash-lite","remainingFraction":1}]}
        """)
        let assist = try json(#"{"currentTier":{"id":"free-tier"},"cloudaicompanionProject":{"id":"p1"}}"#)
        let claims = Fmt.jwtClaims(jwt(#"{"email":"a@corp.com","hd":"corp.com","sub":"42"}"#))
        let usage = try GeminiCLIUsage.map(quota: quota, assist: assist, claims: claims)
        XCTAssertEqual(usage.windows.map(\.id), ["pro", "flash", "flash-lite"])
        XCTAssertEqual(usage.windows[0].usedPercent ?? -1, 75, accuracy: 0.001)
        XCTAssertEqual(usage.windows[1].usedPercent ?? -1, 10, accuracy: 0.001)
        XCTAssertEqual(usage.windows[2].usedPercent ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(usage.windows[0].windowMinutes, 1440)
        XCTAssertEqual(usage.plan, "Workspace")
        XCTAssertEqual(usage.email, "a@corp.com")
        XCTAssertEqual(IDEAuth.project(assist), "p1")
    }

    func testGeminiIdentityFromIdTokenAndAccountsFile() {
        let spec = ProviderCatalog.ide[0]
        let creds = spec.files[0].id, accounts = spec.files[1].id
        var credential = credential(creds, #"{"id_token":"\#(jwt(#"{"email":"me@x.com","sub":"7"}"#))"}"#)
        XCTAssertEqual(spec.identify?(credential), CredentialIdentity(key: "7", email: "me@x.com"))
        credential = self.credential(creds, #"{"access_token":"a"}"#)
        credential.files[accounts] = Data(#"{"active":"Pat@X.com","old":[]}"#.utf8)
        XCTAssertEqual(spec.identify?(credential), CredentialIdentity(key: "pat@x.com", email: "Pat@X.com"))
        XCTAssertNil(spec.identify?(self.credential(creds, "{}")))
    }

    func testGeminiParsesClientFromInstalledJavaScript() {
        let js = """
        const OAUTH_CLIENT_ID = '123-abc.apps.googleusercontent.com';
        const OAUTH_CLIENT_SECRET = 'TEST-secret_value';
        """
        let client = GeminiCLIUsage.parseClient(js: js)
        XCTAssertEqual(client?.id, "123-abc.apps.googleusercontent.com")
        XCTAssertEqual(client?.secret, "TEST-secret_value")
        XCTAssertNil(GeminiCLIUsage.parseClient(js: "const x = 1;"))
        let env = ["GEMINI_OAUTH_CLIENT_ID": "i", "GEMINI_OAUTH_CLIENT_SECRET": "s"]
        XCTAssertEqual(GeminiCLIUsage.oauthClient(env: env)?.secret, "s")
    }

    // MARK: Antigravity CLI

    /// The shape `agy -p "/usage" --output-format json` printed on agy 1.5.21.
    private let agyUsage = """
    {"status":"SUCCESS","response":"tab text","usage":{"total_tokens":0},"command":{"name":"usage","data":{
      "description":"Usage limits","groups":[
      {"name":"Gemini Models","description":"Models within this group: ...","buckets":[
        {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.43,"reset_time":"2026-12-08T12:44:54Z"},
        {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-12-04T01:17:11Z"}]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-12-08T19:26:36Z"},
        {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """

    func testAntigravityMapsAgyUsageCommand() throws {
        let usage = try AntigravityCLIUsage.map(cli: json(agyUsage), email: "u@gmail.com")
        XCTAssertEqual(usage.windows.map(\.id), ["session", "weekly", "claude-session", "claude-weekly"])
        for (window, expected) in zip(usage.windows, [0.0, 57, 0, 50]) {
            XCTAssertEqual(window.usedPercent ?? -1, expected, accuracy: 1e-9)
        }
        XCTAssertEqual(usage.windows.map(\.windowMinutes), [300, 10_080, 300, 10_080])
        XCTAssertEqual(usage.windows[0].resetsAt, Fmt.iso("2026-12-04T01:17:11Z"))
        XCTAssertEqual(usage.windows[0].detail, "Not started")
        // An unused bucket's 1970 reset means no reset date, never a past one.
        XCTAssertNil(usage.windows[2].resetsAt)
        XCTAssertEqual(usage.email, "u@gmail.com")

        let failed = agyUsage.replacingOccurrences(of: #""status":"SUCCESS""#, with: #""status":"ERROR""#)
        XCTAssertThrowsError(try AntigravityCLIUsage.map(cli: json(failed), email: nil))
        XCTAssertThrowsError(try AntigravityCLIUsage.map(cli: json(#"{"status":"SUCCESS","command":{"data":{}}}"#), email: nil))
    }

    func testAntigravityMapsBucketsByExactIdFirstWins() throws {
        let usage = try AntigravityCLIUsage.map(cli: json("""
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.75},{"id":"gemini-image-5h","window":"5h","remaining_fraction":0.1},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.0},{"id":"3p-weekly"}]}]}}}
        """), email: nil)
        XCTAssertEqual(usage.windows.map(\.id), ["session"])
        XCTAssertEqual(usage.windows[0].usedPercent ?? -1, 25, accuracy: 1e-9)
    }

    private let directUsage = """
    {"groups":[{"name":"Gemini Models","buckets":[
      {"id":"gemini-5h","window":"5h","disabled":true,"remaining_fraction":0},
      {"id":"gemini-5h","window":"weekly","remaining_fraction":0},
      {"id":"gemini-5h","window":"5h","remaining_fraction":0.75,"reset_time":0},
      {"id":"gemini-weekly","window":"weekly","remaining_fraction":0}]},
      {"name":"Claude and GPT models","buckets":[
      {"id":"3p-weekly","window":"weekly","remaining_fraction":1.1},
      {"id":"3p-weekly","window":"weekly","remaining_fraction":"NaN"},
      {"id":"3p-weekly","window":"weekly","remaining_fraction":-1},
      {"id":"3p-weekly","remaining_fraction":0.8},
      {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}
    """

    func testAntigravityValidatesBucketsBeforeDeduplication() throws {
        let windows = try AntigravityCLIUsage.map(cli: json(directUsage), email: nil).windows
        XCTAssertEqual(windows.map(\.id), ["session", "weekly", "claude-session"])
        XCTAssertEqual(windows.map(\.usedPercent), [25, 100, 0])
        XCTAssertEqual(windows.last?.title, "Claude & GPT 5-hour")
        XCTAssertTrue(windows.allSatisfy { $0.resetsAt == nil })
        for bad in [#"{"groups":{}}"#, #"{"groups":[]}"#, #"{"status":"ERROR","groups":[]}"#] {
            XCTAssertThrowsError(try AntigravityCLIUsage.map(cli: json(bad), email: nil))
        }
    }

    private func fakeAgy(_ body: String) throws -> ProviderPaths {
        let home = FileManager.default.temporaryDirectory.appending(path: "agy-\(UUID())")
        let logs = home.appending(path: ".gemini/antigravity-cli/log")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        echo "$*" >> "$HOME/calls"
        echo "auth email=User@example.test" > "$HOME/.gemini/antigravity-cli/log/cli-$$.log"
        \(body)
        """
        _ = try TestCLI.write(script, to: home.appending(path: "agy"))
        return ProviderPaths(home: home, env: ["PATH": home.path])
    }

    func testAntigravitySharesOnlyMatchingUsageAndRetriesOnlyUnsupportedCommand() async throws {
        for legacy in [false, true] {
            let paths = try fakeAgy("""
            if [ "$1" = usage ]; then
              \(legacy ? "echo 'Error: unknown command \"usage\" for \"agy\"' >&2; exit 1" : "echo '\(directUsage)'; exit 0")
            fi
            echo '\(agyUsage)'
            """)
            defer { try? FileManager.default.removeItem(at: paths.home) }
            async let first = AntigravityCLIUsage.read(accountEmail: "user@example.test", paths: paths)
            async let other = AntigravityCLIUsage.read(accountEmail: "other@example.test", paths: paths)
            let result = try await first
            XCTAssertEqual(result.windows.first?.usedPercent, legacy ? 0 : 25)
            do {
                _ = try await other
                XCTFail("Mismatched account received limits")
            } catch ProviderError.unavailable(let message) { XCTAssertEqual(message, AntigravityLimits.notSignedIn) }
            let calls = try String(contentsOf: paths.home.appending(path: "calls"), encoding: .utf8)
            XCTAssertEqual(calls, "usage --json\n" + (legacy ? "-p /usage --output-format json\n" : ""))
        }
        for error in ["Please sign in to view account usage.", "network error"] {
            let paths = try fakeAgy("echo '\(error)' >&2; exit 1")
            defer { try? FileManager.default.removeItem(at: paths.home) }
            do {
                _ = try await AntigravityCLIUsage.run(paths: paths)
                XCTFail("Expected a failed command")
            } catch ProviderError.unavailable(let message) {
                XCTAssertEqual(message == AntigravityLimits.signedOut, error.hasPrefix("Please"))
            }
            XCTAssertEqual(try String(contentsOf: paths.home.appending(path: "calls"), encoding: .utf8), "usage --json\n")
        }
    }

    func testAntigravityCLIUsageJSONAndGuard() throws {
        let paths = try fakeAgy("/bin/cat \"$HOME/response\"")
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let file = paths.home.appending(path: ".gemini/antigravity-cli/antigravity-oauth-token")
        let token = jwt(#"{"email":"user@example.test","sub":"99"}"#)
        try Data(#"{"id_token":"\#(token)"}"#.utf8).write(to: file)
        let response = paths.home.appending(path: "response")
        try Data(directUsage.utf8).write(to: response)
        func cli(_ args: [String], exit: Int32 = 0) throws -> JSON {
            let process = Process(), pipe = Pipe()
            process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "ai-manager")
            process.environment = ["AI_MANAGER_ROOT": paths.home.path, "HOME": paths.home.path, "PATH": paths.home.path]
            process.arguments = args + ["--json"]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, exit)
            return try JSON(data: data)
        }
        _ = try cli(["import", "antigravity-cli", "--yes"])
        let usage = try cli(["usage"])
        let windows = usage["accounts"][0]["windows"].array
        XCTAssertEqual(windows.map { $0["remainingPercent"].int }, [75, 0, 100])
        XCTAssertFalse(windows.contains { $0["resetsAt"].exists })
        let args = ["guard", "--provider", "antigravity-cli", "--min-remaining", "10"]
        XCTAssertEqual(try cli(args, exit: 1)["window"].string, "weekly")
        let disabled = directUsage.replacingOccurrences(of: #""id":"gemini-weekly""#, with: #""id":"gemini-weekly","disabled":true"#)
        try Data(disabled.utf8).write(to: response)
        XCTAssertEqual(try cli(args, exit: 69)["decision"].string, "unknown")
        XCTAssertEqual(try cli(args + ["--window", "weekly"], exit: 69)["decision"].string, "unknown")
        XCTAssertEqual(try cli(args + ["--window", "claude-session"])["decision"].string, "allow")
    }

    func testAntigravitySignedInEmailComesFromTheNewestLogOfThisRun() throws {
        let logs = FileManager.default.temporaryDirectory.appending(path: "agy-logs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logs) }
        let old = logs.appending(path: "cli-old.log"), new = logs.appending(path: "cli-new.log")
        try Data("I1204 auth email=old@gmail.com".utf8).write(to: old)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-3_600)], ofItemAtPath: old.path)
        let started = Date()
        XCTAssertNil(AntigravityCLIUsage.signedInEmail(logs: logs, since: started))
        try Data("I1204 auth email=New@Gmail.com".utf8).write(to: new)
        XCTAssertEqual(AntigravityCLIUsage.signedInEmail(logs: logs, since: started), "new@gmail.com")
        let concurrent = logs.appending(path: "cli-concurrent.log")
        try Data("auth email=new@gmail.com".utf8).write(to: concurrent)
        XCTAssertEqual(AntigravityCLIUsage.signedInEmail(logs: logs, since: started), "new@gmail.com")
        try Data("auth email=other@example.test".utf8).write(to: concurrent)
        XCTAssertNil(AntigravityCLIUsage.signedInEmail(logs: logs, since: started))
        try Data("starting".utf8).write(to: concurrent)
        XCTAssertNil(AntigravityCLIUsage.signedInEmail(logs: logs, since: started))
        XCTAssertEqual(AntigravityCLIUsage.signedInEmail(logs: logs, since: started,
            excluding: [concurrent.lastPathComponent]), "new@gmail.com")

        XCTAssertEqual(AntigravityLimits.help(for: AntigravityLimits.notSignedIn), AntigravityLimits.notSignedIn)
        XCTAssertNil(AntigravityLimits.help(for: "agy could not read Antigravity limits."))
    }

    func testAntigravitySignedOutAgyStopsAtOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agy-fake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let agy = dir.appending(path: "agy")
        // A signed-out agy prints the sign-in prompt, then waits; PATH must not reach `open`.
        try Data("""
        #!/bin/sh
        echo "PATH=$PATH" > "\(dir.path)/path.txt"
        printf 'Authentication required. Please visit the URL to log in:\\n  https://accounts.google.com/o/oauth2/auth\\n' >&2
        exec /bin/sleep 60
        """.utf8).write(to: agy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)

        let started = Date()
        do {
            _ = try await AntigravityCLIUsage.capture(agy, AntigravityCLIUsage.arguments, timeout: 30)
            XCTFail("a signed-out agy must not return limits")
        } catch ProviderError.unavailable(let message) {
            XCTAssertEqual(message, AntigravityLimits.signedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(try String(contentsOf: dir.appending(path: "path.txt"), encoding: .utf8), "PATH=\(dir.path)\n")
        XCTAssertEqual(AntigravityLimits.help(for: AntigravityLimits.signedOut), AntigravityLimits.signedOut)
    }

    func testAntigravityIdentity() throws {
        let spec = ProviderCatalog.ide[1]
        let token = #"{"token":{"access_token":"a"},"auth_method":"consumer","id_token":"\#(jwt(#"{"email":"u@gmail.com","sub":"99"}"#))"}"#
        XCTAssertEqual(spec.identify?(credential(spec.files[0].id, token)), CredentialIdentity(key: "99", email: "u@gmail.com"))
    }

    func testLiveCredentialNeverRefreshes() async throws {
        do {
            _ = try await IDEAuth.authorized(access: "old", expiry: Date().addingTimeInterval(-10), live: true,
                                             hint: "Open it.", refresh: { XCTFail("must not refresh"); return "" },
                                             call: { $0 })
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(error as? ProviderError, .unauthorized("Open it."))
        }
        let vault = try await IDEAuth.authorized(access: "old", expiry: Date().addingTimeInterval(-10), live: false,
                                                 hint: "x", refresh: { "new" }, call: { $0 })
        XCTAssertEqual(vault, "new")
    }

    // MARK: Vertex AI

    func testVertexMapsPeakQuotaAcrossSeries() throws {
        let usage = [try json("""
        {"metric":{"labels":{"quota_metric":"aiplatform.googleapis.com/online_prediction_requests","limit_name":"L1"}},
         "resource":{"labels":{"location":"us-central1"}},
         "points":[{"value":{"int64Value":"30"}},{"value":{"int64Value":"60"}}]}
        """), try json("""
        {"metric":{"labels":{"quota_metric":"aiplatform.googleapis.com/tokens"}},
         "resource":{"labels":{"location":"global"}},"points":[{"value":{"doubleValue":10}}]}
        """)]
        let limit = [try json("""
        {"metric":{"labels":{"quota_metric":"aiplatform.googleapis.com/online_prediction_requests","limit_name":"L1"}},
         "resource":{"labels":{"location":"us-central1"}},"points":[{"value":{"int64Value":"100"}}]}
        """), try json("""
        {"metric":{"labels":{"quota_metric":"aiplatform.googleapis.com/tokens","limit_name":"T"}},
         "resource":{"labels":{"location":"global"}},"points":[{"value":{"doubleValue":1000}}]}
        """)]
        let mapped = VertexAIUsage.map(usage: usage, limit: limit, project: "proj", email: "me@x.com")
        XCTAssertEqual(mapped.windows.first?.usedPercent ?? -1, 60, accuracy: 0.001)
        XCTAssertEqual(mapped.windows.first?.windowMinutes, 1440)
        XCTAssertEqual(mapped.organization, "proj")
        XCTAssertEqual(mapped.email, "me@x.com")
        XCTAssertTrue(VertexAIUsage.map(usage: nil, limit: nil, project: nil, email: nil).windows.isEmpty)
    }

    func testVertexIdentityAndProject() throws {
        let spec = ProviderCatalog.ide[2]
        let id = spec.files[0].id
        let withEmail = credential(id, #"{"type":"authorized_user","account":"Dev@X.com","refresh_token":"r"}"#)
        XCTAssertEqual(spec.identify?(withEmail), CredentialIdentity(key: "dev@x.com", email: "Dev@X.com"))
        let anonymous = credential(id, #"{"type":"authorized_user","refresh_token":"r1"}"#)
        XCTAssertEqual(spec.identify?(anonymous), spec.identify?(anonymous))
        XCTAssertNotEqual(spec.identify?(anonymous)?.key, spec.identify?(credential(id, #"{"refresh_token":"r2"}"#))?.key)
        XCTAssertEqual(VertexAIUsage.project(try json(#"{"quota_project_id":"qp"}"#), env: [:]), "qp")
        XCTAssertEqual(VertexAIUsage.project(try json("{}"), env: ["GOOGLE_CLOUD_PROJECT": "envp"]), "envp")
    }

    // MARK: Copilot

    func testCopilotMapsPremiumAndChatSnapshots() throws {
        let body = try json("""
        {"copilot_plan":"individual_pro","quota_reset_date":"2026-02-01T00:00:00Z","quota_snapshots":{
         "premium_interactions":{"entitlement":500,"remaining":450,"percent_remaining":90,"overage_permitted":true,"overage_count":3},
         "chat":{"entitlement":-1,"remaining":-1,"unlimited":true},
         "completions":{"entitlement":2000,"remaining":1500}}}
        """)
        let usage = try CopilotUsage.map(body)
        XCTAssertEqual(usage.windows.map(\.id), ["credits", "completions"])
        XCTAssertEqual(usage.windows[0].usedPercent ?? -1, 10, accuracy: 0.001)
        XCTAssertEqual(usage.windows[1].usedPercent ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(usage.windows[0].resetsAt, Fmt.iso("2026-02-01T00:00:00Z"))
        XCTAssertEqual(usage.plan, "Individual Pro")
        XCTAssertEqual(usage.sections.first?.rows.first?.label, "Extra usage")
    }

    func testCopilotContradictorySeatLosesOnlyThePremiumPercent() throws {
        let usage = try CopilotUsage.map(json("""
        {"token_based_billing":true,"quota_reset_date":"soon","limited_user_reset_date":"2026-03-01","quota_snapshots":{
         "premium_interactions":{"entitlement":1500,"remaining":1500,"percent_remaining":100,"credits_used":0,"overage_count":42.5,"overage_permitted":true},
         "chat":{"entitlement":200,"remaining":150}}}
        """))
        XCTAssertEqual(usage.windows.map(\.id), ["credits", "chat"])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [nil, 25])
        XCTAssertEqual(usage.windows[0].detail, "Unavailable")
        // An unreadable primary date falls back to the second one.
        XCTAssertEqual(usage.windows[0].resetsAt, Fmt.iso("2026-03-01"))
        XCTAssertNotNil(usage.windows[0].resetsAt)
    }

    func testCopilotIdleSeatKeepsItsFullPremiumQuota() throws {
        for (billing, overage, credits) in [(true, 0, 0), (false, 42, 0), (true, 42, 7)] {
            let usage = try CopilotUsage.map(json("""
            {"token_based_billing":\(billing),"quota_snapshots":{"premium_interactions":
             {"entitlement":1500,"remaining":1500,"percent_remaining":100,"credits_used":\(credits),"overage_count":\(overage)}}}
            """))
            XCTAssertEqual(usage.windows.first?.usedPercent, 0)
            XCTAssertNil(usage.windows.first?.detail)
        }
    }

    func testCopilotLegacyFreeAndOrgSeat() throws {
        let free = try CopilotUsage.map(json(#"{"copilot_plan":"free","limited_user_reset_date":"2026-03-01","limited_user_quotas":{"chat":182},"monthly_quotas":{"chat":200}}"#))
        XCTAssertEqual(free.windows.first?.usedPercent ?? -1, 9, accuracy: 0.001)
        let org = try CopilotUsage.map(json(#"{"copilot_plan":"business","token_based_billing":true,"quota_snapshots":{"premium_interactions":{"entitlement":0,"credits_used":12}}}"#))
        XCTAssertTrue(org.windows.isEmpty)
        XCTAssertEqual(org.sections.first?.rows.first?.value, "12")
        XCTAssertThrowsError(try CopilotUsage.map(json(#"{"copilot_plan":"free"}"#)))
    }

    func testCopilotIdentityFromAppsFile() {
        let spec = ProviderCatalog.ide[3]
        let id = spec.files[0].id
        let apps = #"{"github.example.com:Iv1.x":{"user":"corp","oauth_token":"gho_c"},"github.com:Iv1.b507a08c87ecfe98":{"user":"Octo","oauth_token":"gho_a","githubAppId":"Iv1.b507a08c87ecfe98"}}"#
        XCTAssertEqual(spec.identify?(credential(id, apps)), CredentialIdentity(key: "github:octo"))
        XCTAssertNil(spec.identify?(credential(id, #"{"github.example.com":{"oauth_token":"x"}}"#)))
    }

    func testCopilotEndedSubscriptionHasItsOwnDiagnostic() throws {
        XCTAssertThrowsError(try CopilotUsage.map(json(#"{"access_type_sku":"subscription_ended"}"#))) { error in
            guard case ProviderError.unavailable(let detail) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(detail.contains("subscription has ended"))
        }
        XCTAssertThrowsError(try CopilotUsage.map(json("{}"))) { error in
            guard case ProviderError.parse = error else { return XCTFail("Unknown data must not imply an ended subscription.") }
        }
    }

    // MARK: Cursor

    func testCursorMapsPoolsOnDemandAndCredits() throws {
        let usage = try json("""
        {"billingCycleStart":"1770000000000","billingCycleEnd":"1772592000000","enabled":true,
         "planUsage":{"limit":2000,"remaining":1500,"totalSpend":500,"totalPercentUsed":25,"autoPercentUsed":10,"apiPercentUsed":40},
         "spendLimitUsage":{"limitType":"individual","individualLimit":5000,"individualRemaining":4000,"individualUsed":1000}}
        """)
        let plan = try json(#"{"planInfo":{"planName":"Pro"}}"#)
        let credits = try json(#"{"hasCreditGrants":true,"totalCents":"1000","usedCents":"250"}"#)
        let mapped = try CursorUsage.map(usage: usage, plan: plan, credits: credits, membership: "pro", email: "c@x.com")
        XCTAssertEqual(mapped.windows.map(\.id), ["total", "auto", "api"])
        XCTAssertEqual(mapped.windows.map(\.usedPercent), [25, 10, 40])
        XCTAssertEqual(mapped.windows[0].windowMinutes, 43_200)
        XCTAssertEqual(mapped.windows[0].resetsAt, Date(timeIntervalSince1970: 1_772_592_000))
        XCTAssertEqual(mapped.cost?.used, 10)
        XCTAssertEqual(mapped.cost?.limit, 50)
        XCTAssertEqual(mapped.cost?.balance, 7.5)
        XCTAssertEqual(mapped.plan, "Pro")
        XCTAssertEqual(mapped.email, "c@x.com")
    }

    func testCursorTeamDollarsAndDisabled() throws {
        let team = try json(#"{"enabled":true,"planUsage":{"limit":2000,"totalSpend":500},"spendLimitUsage":{"limitType":"team","pooledLimit":10000}}"#)
        let mapped = try CursorUsage.map(usage: team, plan: nil, credits: nil, membership: "team", email: nil)
        XCTAssertEqual(mapped.windows.first?.usedPercent ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(mapped.windows.first?.detail, "$5.00 / $20.00")
        XCTAssertThrowsError(try CursorUsage.map(usage: json(#"{"enabled":false}"#), plan: nil, credits: nil, membership: nil, email: nil))
    }

    func testCursorIdentityFromRows() {
        let spec = ProviderCatalog.ide[4]
        let rows = #"{"cursorAuth/accessToken":"\#(jwt(#"{"sub":"auth0|user_01ABC","exp":4102444800}"#))","cursorAuth/cachedEmail":"c@x.com","cursorAuth/stripeMembershipType":"pro_plus"}"#
        XCTAssertEqual(spec.identify?(credential(spec.files[0].id, rows)),
                       CredentialIdentity(key: "user_01ABC", email: "c@x.com", plan: "Pro Plus"))
        XCTAssertEqual(spec.files[0].sqliteTable, "ItemTable")
        XCTAssertTrue(spec.files[0].sqliteKeys.contains("cursorAuth/refreshToken"))
    }

    // MARK: JetBrains AI

    private let jetBrainsXML = """
    <application><component name="AIAssistantQuotaManager2">
    <option name="quotaInfo" value="{&quot;type&quot;:&quot;Available&quot;,&quot;current&quot;:&quot;9000000&quot;,&quot;maximum&quot;:&quot;9000000&quot;,&quot;tariffQuota&quot;:{&quot;current&quot;:&quot;250000&quot;,&quot;maximum&quot;:&quot;1000000&quot;,&quot;available&quot;:&quot;750000&quot;},&quot;topUpQuota&quot;:{&quot;current&quot;:&quot;0&quot;,&quot;maximum&quot;:&quot;500000&quot;,&quot;available&quot;:&quot;500000&quot;}}" />
    <option name="nextRefill" value="{&quot;type&quot;:&quot;Known&quot;,&quot;next&quot;:&quot;2026-11-09T21:00:00Z&quot;,&quot;tariff&quot;:{&quot;amount&quot;:&quot;1000000&quot;,&quot;duration&quot;:&quot;PT720H&quot;}}" />
    </component></application>
    """

    func testJetBrainsMapsTariffQuotaOnly() throws {
        let usage = try JetBrainsUsage.map(xml: jetBrainsXML, ide: "IntelliJIdea2026.1")
        XCTAssertEqual(usage.windows.first?.usedPercent ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(usage.windows.first?.windowMinutes, 43_200)
        XCTAssertEqual(usage.windows.first?.resetsAt, Fmt.iso("2026-11-09T21:00:00Z"))
        XCTAssertEqual(usage.plan, "Available")
        XCTAssertEqual(usage.organization, "IntelliJIdea2026.1")
        XCTAssertEqual(usage.sections.first?.rows.first?.value, "5")
        XCTAssertThrowsError(try JetBrainsUsage.map(xml: "<application/>", ide: nil))
    }

    func testJetBrainsPicksNewestQuotaFile() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ide-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = ProviderPaths(home: home, env: [:])
        for (name, age) in [("PyCharm2025.3", -3600.0), ("WebStorm2026.1", 0)] {
            let options = paths.appConfig("JetBrains").appending(path: "\(name)/options")
            try FileManager.default.createDirectory(at: options, withIntermediateDirectories: true)
            let file = options.appendingPathComponent("AIAssistantQuotaManager2.xml")
            try jetBrainsXML.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(age)], ofItemAtPath: file.path)
        }
        XCTAssertEqual(try JetBrainsUsage.newestQuotaFile(home: home, env: [:]).1, "WebStorm2026.1")
        XCTAssertThrowsError(try JetBrainsUsage.newestQuotaFile(home: home.appendingPathComponent("none"), env: [:]))
    }
}
