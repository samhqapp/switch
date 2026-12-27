import CSQLite
import Foundation

extension ProviderCatalog {
    private static let openCodeAuth = LiveFile(".local/share/opencode/auth.json", key: "opencode-go",
                                               databaseRow: "opencode-go", root: .openCode)

    // OpenCode Zen (id "opencode") is not ported: its balance needs a browser cookie, and no key endpoint exists.
    static let agentOpenCodeGo = ProviderSpec(
        id: "opencodego", name: "OpenCode Go", style: .files,
        files: [openCodeAuth],
        dashboard: "https://opencode.ai/auth",
        identify: { credential in
            let login = credential.json(openCodeAuth.id)
            if let key = OpenCodeGoUsage.apiKey(login) { return CredentialIdentity(key: AgentCLIsKit.fingerprint(key)) }
            return OpenCodeGoUsage.workspace(login).map { CredentialIdentity(key: $0.key, email: $0.email) }
        },
        usage: { credential in
            let login = credential.json(openCodeAuth.id)
            let response = try await HTTP.send("https://opencode.ai/zen/go/v1/usage", headers: OpenCodeGoUsage.headers(login))
            var usage = try OpenCodeGoUsage.map(response)
            usage.organization = OpenCodeGoUsage.workspace(login)?.name
            guard usage.availability != .noPlan else { return usage }
            // The local logs belong to the signed-in OpenCode, so only a live credential may read them.
            // They name no workspace, so a workspace sign-in shows no spend instead of another workspace's.
            if credential.isLive, let key = OpenCodeGoUsage.apiKey(login),
               let spend = await OpenCodeGoUsage.SpendScans.shared.spend(account: AgentCLIsKit.fingerprint(key), scan: {
                OpenCodeGoUsage.localSpend(directory: OpenCodeGoUsage.dataDirectory())
            }) {
                usage.sections += [spend.section].compactMap { $0 }
                usage.charts += [spend.chart].compactMap { $0 }
            }
            return usage
        })
}

enum OpenCodeGoUsage {
    /// A large history can take minutes to scan, so the quota never waits more than `budget` for it.
    /// A scan past the budget keeps running; until it ends, the account's previous spend is shown.
    actor SpendScans {
        static let shared = SpendScans()
        private var last: [String: MajorsSpend.Report] = [:]
        private var running: Set<String> = []
        private struct Waiter {
            let result: CheckedContinuation<MajorsSpend.Report?, Never>
            let timeout: Task<Void, Never>
        }
        private var waiters: [String: [UUID: Waiter]] = [:]

        func spend(account: String, budget: Duration = .seconds(5),
                   scan: @escaping @Sendable () -> MajorsSpend.Report?) async -> MajorsSpend.Report? {
            if running.insert(account).inserted {
                let paths = ProviderPaths.managerPaths
                Task.detached {
                    let report = ProviderPaths.$managerPaths.withValue(paths) { scan() }
                    await self.finish(account, report)
                }
            }
            let deadline = ContinuousClock.now + budget
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { result in
                    guard !Task.isCancelled, ContinuousClock.now < deadline, running.contains(account) else {
                        return result.resume(returning: last[account])
                    }
                    let timeout = Task {
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        self.resume(account, id)
                    }
                    waiters[account, default: [:]][id] = Waiter(result: result, timeout: timeout)
                }
            } onCancel: {
                Task { await self.resume(account, id) }
            }
        }

        private func resume(_ account: String, _ id: UUID) {
            guard let waiter = waiters[account]?.removeValue(forKey: id) else { return }
            waiter.timeout.cancel()
            waiter.result.resume(returning: last[account])
            if waiters[account]?.isEmpty == true { waiters[account] = nil }
        }

        private func finish(_ account: String, _ report: MajorsSpend.Report?) {
            last[account] = report
            running.remove(account)
            if let pending = waiters[account]?.keys {
                for id in pending { resume(account, id) }
            }
        }
    }

    static func apiKey(_ login: JSON?) -> String? {
        guard let login, !["oauth", "external"].contains(login["type"].string) else { return nil }
        // A key for a custom Console server never goes to the public host.
        let server = login.at("metadata.server")
        guard !server.exists || isProduction(server) else { return nil }
        return login["key"].string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyText
    }

    /// The production Console. console.opencode.ai is its retired name, which older sign-ins still store.
    private static func isProduction(_ server: JSON) -> Bool {
        guard let text = server.raw as? String, let url = URLComponents(string: text) else { return false }
        return url.scheme == "https" && ["opencode.ai", "console.opencode.ai"].contains(url.host)
            && (url.port ?? 443) == 443 && url.user == nil && url.password == nil
    }

    /// The Console workspace an OAuth sign-in belongs to. `key` stays the same when the tokens rotate.
    struct Workspace {
        let key: String
        let orgID: String
        let email: String?
        let name: String?
    }

    /// Reads the token-free value that `login` makes. Nil unless it names a production server, an account and
    /// a workspace. A value that still holds tokens has no identity here, so it is never saved.
    static func workspace(_ login: JSON?) -> Workspace? {
        guard let login, login["type"].string == "oauth", !login["access"].exists, !login["refresh"].exists else { return nil }
        let metadata = login["metadata"]
        guard isProduction(metadata["server"]),
              let accountID = metadata["accountID"].raw as? String, !accountID.isEmpty,
              let orgID = metadata["orgID"].raw as? String, !orgID.isEmpty,
              // The ID becomes a header value.
              orgID.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return Workspace(key: AgentCLIsKit.fingerprint("oauth\n\(accountID)\n\(orgID)"), orgID: orgID,
                         email: metadata["email"].string, name: metadata["orgName"].string)
    }

    /// Request headers for one login. OAuth tokens are never saved, so each call reads them again from the
    /// active database row, and only while that row still belongs to the same account and workspace.
    static func headers(_ login: JSON?, now: Date = Date()) throws -> [String: String] {
        if let key = apiKey(login) { return HTTP.bearer(key) }
        guard let expected = workspace(login) else {
            throw ProviderError.missingCredential("Sign in with opencode auth login, then import the sign-in.")
        }
        guard let active = databaseLogin("opencode-go", directory: dataDirectory()),
              let row = try? JSON(data: active.value), workspace(row)?.key == expected.key else {
            throw ProviderError.unavailable("OpenCode is using another sign-in. Select this workspace in OpenCode to check its usage.")
        }
        guard let expires = row["expires"].date, expires > now else {
            throw ProviderError.unavailable("The OpenCode sign-in has expired. Open OpenCode to renew it.")
        }
        return HTTP.bearer(active.key).merging(["x-opencode-org-id": expected.orgID]) { $1 }
    }

    /// The value Switch may save and the secret to send. An OAuth value is saved without its tokens; the
    /// expiry stays, so a renewed sign-in reads as a changed credential.
    private static func login(_ object: [String: Any], _ value: Data) -> (value: Data, key: String)? {
        let login = JSON(object)
        if let key = apiKey(login) { return (value, key) }
        guard login["type"].string == "oauth", login["expires"].date != nil, let expires = object["expires"],
              let access = login["access"].string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyText,
              let metadata = (object["metadata"] as? [String: Any])?
                  .filter({ ["server", "accountID", "orgID", "email", "orgName"].contains($0.key) }) else { return nil }
        let saved: [String: Any] = ["type": "oauth", "expires": expires, "metadata": metadata]
        guard workspace(JSON(saved)) != nil,
              let data = try? JSONSerialization.data(withJSONObject: saved, options: .sortedKeys) else { return nil }
        return (data, access)
    }

    static func map(_ response: HTTPResponse) throws -> ProviderUsage {
        if response.status == 403, response.text.contains("EntitlementError") {
            return ProviderUsage(plan: "No Go plan", availability: .noPlan)
        }
        try HTTP.check(response)
        return try map(response.json(), serverDate: httpDate(response.headers["date"]))
    }

    /// Mirrors OpenCode: OPENCODE_DATA_DIR, then $XDG_DATA_HOME/opencode, then ~/.local/share/opencode.
    static func dataDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        ProviderPaths(home: ProviderPaths.current.home, env: env).root(.openCode)
    }

    private static func database(in directory: URL, paths: ProviderPaths) -> URL? {
        if directory.standardizedFileURL.path == paths.root(.openCode).standardizedFileURL.path {
            return paths.openCodeDatabase(in: directory)
        }
        return directory.appending(path: "opencode.db")
    }

    /// The active `credential` row of one integration in `opencode.db` (OpenCode 2 keeps logins there,
    /// not in auth.json). Read only; nil when the database, the table or the row is missing, or the
    /// value is not JSON with a non-empty `key`. OpenCode Go also takes a complete OAuth sign-in: its
    /// `key` is the access token, and its `value` holds no tokens.
    static func databaseLogin(_ integration: String, directory: URL) -> (value: Data, key: String)? {
        let paths = ProviderPaths.current
        guard let database = database(in: directory, paths: paths), paths.allowsRead(database) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1_500)
        var statement: OpaquePointer?
        let sql = "SELECT value FROM credential WHERE integration_id = ?1 AND active = 1 ORDER BY time_updated DESC LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { sqlite3_finalize(statement); return nil }
        defer { sqlite3_finalize(statement) }
        let integrations = integration == "opencode-go" ? [integration, "opencode"] : [integration]
        for candidate in integrations {
            sqlite3_bind_text(statement, 1, candidate, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { sqlite3_reset(statement); continue }
            guard code == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            let value = Data(bytes: text, count: Int(sqlite3_column_bytes(statement, 0)))
            guard let object = (try? JSONSerialization.jsonObject(with: value)) as? [String: Any] else { return nil }
            if integration == "opencode-go" || integration == "opencode" { return login(object, value) }
            guard let key = (object["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyText else { return nil }
            return (value, key)
        }
        return nil
    }

    /// True when `opencode.db` is an OpenCode 2 database, which holds the logins.
    static func hasCredentialTable(directory: URL) throws -> Bool {
        let paths = ProviderPaths.current
        // Treat an in-memory database as CLI-owned so switching cannot write a stale auth.json.
        guard let database = database(in: directory, paths: paths) else { return true }
        guard paths.allowsRead(database) else { throw AIManagerError.unsafePath(database.path) }
        guard CoreSupport.entryExists(database) else { return false }
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw ProviderError.unavailable("OpenCode's login database could not be read. Close OpenCode and try again.")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1_500)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'credential'", -1, &statement, nil) == SQLITE_OK else {
            throw ProviderError.unavailable("OpenCode's login database could not be read. Close OpenCode and try again.")
        }
        let code = sqlite3_step(statement)
        guard code == SQLITE_ROW || code == SQLITE_DONE else {
            throw ProviderError.unavailable("OpenCode's login database could not be read. Close OpenCode and try again.")
        }
        return code == SQLITE_ROW
    }

    private static let history = OpenCodeSpendHistory()

    /// Today, Yesterday and Last 30 days from the cost OpenCode records on each hosted (Go and Zen)
    /// assistant message in `opencode*.db`. OpenCode 1 writes `message`, OpenCode 2 `session_message`
    /// and copies old rows under the same id, so ids are counted once. Read only.
    static func localSpend(directory: URL, now: Date = Date(), calendar: Calendar = .current) -> MajorsSpend.Report? {
        let paths = ProviderPaths.current
        guard paths.allowsRead(directory) else { return nil }
        let since = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? now
        let files: [URL]
        if paths.value("OPENCODE_DB") != nil, directory.standardizedFileURL.path == paths.root(.openCode).standardizedFileURL.path {
            files = database(in: directory, paths: paths).map { [$0] } ?? []
        } else {
            files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
                .filter { $0.hasPrefix("opencode") && $0.hasSuffix(".db") }.sorted()
                .map { directory.appending(path: $0) }
        }
        let entries = history.dailyTotals(files: files.filter(paths.allowsRead), since: since, calendar: calendar)
        return MajorsSpend.report(entries, now: now, calendar: calendar, title: "Spend (\(PlatformText.thisComputer))")
    }

    static func httpDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    static func map(_ json: JSON, serverDate: Date? = nil) throws -> ProviderUsage {
        let usage = json["usage"]
        var windows: [UsageWindow] = []
        for (id, source, title, minutes) in [("session", "rolling", "5 hours", 300), ("weekly", "weekly", "Weekly", 10080),
                                              ("monthly", "monthly", "Monthly", 43200)] {
            let entry = usage[source]
            // A used-up limit says so in `status`; the rounded percent can still read lower.
            let limited = entry["status"].string == "rate-limited"
            let reset = entry["resetsAt"].date
            let reported = entry["percent"].double.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            guard let percent = limited ? max(100, reported ?? 100) : reported else {
                // Keep the unreadable meter in place, so no reader takes the next one for it.
                windows.append(UsageWindow(id: id, title: title, usedPercent: nil, resetsAt: reset, windowMinutes: minutes,
                                           detail: "Unavailable"))
                continue
            }
            // A 5-hour window that has not started yet reports a reset exactly 5 hours after the server time.
            if id == "session", percent == 0, let reset, let serverDate,
               abs(reset.timeIntervalSince(serverDate.addingTimeInterval(5 * 3600))) <= 2 {
                windows.append(UsageWindow(id: id, title: title, usedPercent: 0, windowMinutes: minutes, detail: "Not started"))
                continue
            }
            windows.append(UsageWindow(id: id, title: title, usedPercent: percent, resetsAt: reset, windowMinutes: minutes))
        }
        guard windows.contains(where: { $0.usedPercent != nil }) else { throw ProviderError.parse("OpenCode Go returned no usage windows.") }
        return ProviderUsage(windows: windows, plan: "Go")
    }
}

private extension String {
    var nonEmptyText: String? { isEmpty ? nil : self }
}
