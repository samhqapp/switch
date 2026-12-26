import Foundation

// Report contracts: CodexBar 063b08a7 and b4223702 (MIT), copyright 2026 Peter Steinberger.
extension ProviderCatalog {
    /// The monthly allowance Google AI Ultra shares with other apps. The signed-in CLI owns the account, so there
    /// is nothing to type or save. It is a separate pool from Gemini CLI and Antigravity.
    static let googleAIUltra = ProviderSpec(
        id: "google-ai-ultra", name: "Google AI Ultra",
        dashboard: "https://aistudio.google.com/docs/google-ai-plan-in-other-apps",
        usage: { _ in try await GoogleAIUltraUsage.fetch(paths: .current) })
}

enum GoogleAIUltraUsage {
    enum Tool: String, CaseIterable {
        case hermes, omp
        var name: String { self == .hermes ? "Hermes" : "OMP" }
        var arguments: [String] {
            ["usage", "--provider", "google-ai-ultra", "--json"] + (self == .omp ? ["--no-extensions"] : [])
        }
    }

    /// Two runs fit in the 60 seconds a usage check gets.
    static let timeout: TimeInterval = 25
    private static let maxOutput = 1_048_576
    // `unavailable`, not `unauthorized`: there is no saved credential whose change would lift a rejected state.
    static let missing = ProviderError.unavailable("Install Hermes Agent or OMP and sign in to Google AI Ultra there.")
    static let signedOut = ProviderError.unavailable("Sign in to Google AI Ultra in Hermes Agent or OMP, then refresh.")

    private static func failed(_ tool: Tool) -> ProviderError {
        .unavailable("\(tool.name) could not read Google AI Ultra usage. Check its sign-in and update it.")
    }
    private static func invalid(_ tool: Tool) -> ProviderError {
        .parse("\(tool.name) returned an unrecognized Google AI Ultra report.")
    }

    /// Hermes first, then OMP when Hermes is missing or fails.
    static func fetch(paths: ProviderPaths, timeout: TimeInterval = timeout) async throws -> ProviderUsage {
        var failures: [ProviderError] = []
        for tool in Tool.allCases {
            guard let executable = ProviderAccountStore.resolveExecutable(tool.rawValue, home: paths.home, environment: paths.env),
                  paths.allowsRead(executable) else { continue }
            do { return try map(await run(tool, executable, paths: paths, timeout: timeout), from: tool) }
            catch let error as ProviderError { failures.append(error) }
        }
        throw failures.first { $0 != signedOut } ?? failures.first ?? missing
    }

    private static func requiresSignIn(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["not logged in", "not signed in", "unauthenticated", "authentication required", "login required",
                "please log in", "please sign in", "no credential is configured"].contains { text.contains($0) }
    }

    /// Exactly one monthly pool of one account, or an error: never a guess about which account owns a number.
    static func map(_ data: Data, from tool: Tool, now: Date = Date()) throws -> ProviderUsage {
        guard let json = try? JSON(data: data), json.raw is [String: Any] else { throw invalid(tool) }
        let reason = json["error"].exists ? json["error"] : json["unavailable_reason"]
        if reason.exists { throw requiresSignIn(reason.string ?? "") ? signedOut : failed(tool) }
        let percent: Double?, fetched: Date?, reset: JSON
        var email: String?
        switch tool {
        case .hermes:
            let monthly = json["windows"].array.filter { $0["label"].string == "Monthly allowance" }
            guard json["provider"].string == "google-ai-ultra", json["source"].string == "google",
                  monthly.count == 1 else { throw invalid(tool) }
            percent = monthly[0]["used_percent"].number
            fetched = json["fetched_at"].date
            reset = monthly[0]["resets_at"]
        case .omp:
            guard json["reports"].raw is [Any] else { throw invalid(tool) }
            let reports = json["reports"].array
            let unread = json["accountsWithoutUsage"].array.contains { $0["provider"].string == "google-ai-ultra" }
            if reports.isEmpty { throw unread ? failed(tool) : signedOut }
            guard reports.count == 1, !unread else {
                throw ProviderError.unavailable("OMP has more than one Google AI Ultra account, so Switch cannot tell which one this usage belongs to.")
            }
            let monthly = reports[0]["limits"].array.filter { $0["id"].string == "monthly" }
            guard reports[0]["provider"].string == "google-ai-ultra", monthly.count == 1,
                  monthly[0].at("amount.unit").string == "percent" else { throw invalid(tool) }
            percent = monthly[0].at("amount.used").number ?? monthly[0].at("amount.usedFraction").number.map { $0 * 100 }
            fetched = reports[0]["fetchedAt"].date
            reset = monthly[0].at("window.resetsAt")
            email = reports[0].at("metadata.email").string
        }
        guard let percent, (0...100).contains(percent), let fetched, fetched <= now,
              !reset.exists || reset.date != nil else { throw invalid(tool) }
        // A reset in the past means the report is from the previous month.
        if let date = reset.date, date <= now { throw failed(tool) }
        return ProviderUsage(
            windows: [UsageWindow(id: "monthly", title: "Monthly allowance", usedPercent: percent, resetsAt: reset.date,
                                  windowMinutes: 43_200)],
            sections: [UsageSection(nil, [UsageRow("Read from", tool.name)])], email: email, fetchedAt: fetched)
    }

    /// Only what the CLI needs to find its own login and the network; no provider keys from the environment.
    private static let passedEnvironment: Set<String> = [
        "USER", "LANG", "LC_ALL", "TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
        "HERMES_HOME", "PI_CODING_AGENT_DIR", "PI_CONFIG_DIR", "OMP_PROFILE", "PI_PROFILE",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "all_proxy", "no_proxy",
    ]

    /// Output goes to files, so a child that keeps a pipe open cannot hang the check. What the CLI printed is
    /// never part of an error message.
    private static func run(_ tool: Tool, _ executable: URL, paths: ProviderPaths, timeout: TimeInterval) async throws -> Data {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: "switch-ultra-\(UUID().uuidString)", directoryHint: .isDirectory)
        let browser = directory.appending(path: "open")
        let outURL = directory.appending(path: "out"), errorURL = directory.appending(path: "err")
        defer { try? files.removeItem(at: directory) }
        let privateFile: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        // A signed-out CLI finds this `open` first and cannot start a browser sign-in.
        guard (try? files.createDirectory(at: directory, withIntermediateDirectories: false,
                                          attributes: [.posixPermissions: 0o700])) != nil,
              files.createFile(atPath: browser.path, contents: Data("#!/bin/sh\nexit 1\n".utf8),
                               attributes: [.posixPermissions: 0o700]),
              files.createFile(atPath: outURL.path, contents: nil, attributes: privateFile),
              files.createFile(atPath: errorURL.path, contents: nil, attributes: privateFile),
              let out = try? FileHandle(forWritingTo: outURL),
              let errors = try? FileHandle(forWritingTo: errorURL) else { throw failed(tool) }
        defer {
            try? out.close()
            try? errors.close()
        }
        var environment = paths.env.filter { passedEnvironment.contains($0.key) }
        environment["HOME"] = paths.home.path
        environment["BROWSER"] = browser.path
        // An app started from Finder has a short PATH, and both CLIs start through `#!/usr/bin/env`.
        environment["PATH"] = ([directory.path, executable.deletingLastPathComponent().path,
                                paths.home.appending(path: ".bun/bin").path, paths.home.appending(path: ".local/bin").path,
                                "/opt/homebrew/bin", "/usr/local/bin"]
            + [paths.value("PATH"), "/usr/bin:/bin:/usr/sbin:/sbin"].compactMap { $0 }).joined(separator: ":")
        let process = Process()
        process.executableURL = executable
        process.arguments = tool.arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = errors
        var watchdog: Task<Void, Error>?
        // The termination handler, set before run(), fires even when the child exits at once.
        let launched = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            process.terminationHandler = { _ in done.resume(returning: true) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume(returning: false)
                return
            }
            watchdog = Task.detached {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                process.terminate()
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        watchdog?.cancel()
        func read(_ url: URL) -> Data {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: maxOutput + 1)) ?? Data()
        }
        guard launched, process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw requiresSignIn(String(decoding: read(errorURL), as: UTF8.self)) ? signedOut : failed(tool)
        }
        let output = read(outURL)
        guard output.count <= maxOutput else { throw invalid(tool) }
        return output
    }
}
