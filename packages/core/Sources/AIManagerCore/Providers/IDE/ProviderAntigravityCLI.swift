import Foundation

extension ProviderCatalog {
    /// `agy` keeps this file only when SSH_TTY is set, which selects its file token store.
    private static let antigravityToken = LiveFile(".gemini/antigravity-cli/antigravity-oauth-token")

    /// Limits come only from the official agy CLI.
    static let antigravityCLI = ProviderSpec(
        id: "antigravity-cli", name: "Antigravity CLI", style: .files,
        files: [antigravityToken], login: ["agy"], loginEnv: ["SSH_TTY": "1"],
        dashboard: "https://antigravity.google",
        identify: { credential in AntigravityCLIUsage.identity(credential.json(antigravityToken.id)) },
        fetch: { credential in
            let email = AntigravityCLIUsage.identity(credential.json(antigravityToken.id))?.email
            return FetchResult(try await AntigravityCLIUsage.read(accountEmail: email))
        })
}

/// Why Switch shows no live Antigravity limits. The UI shows `short` with the reason as a tooltip.
public enum AntigravityLimits {
    public static let short = "Can't read limits"
    public static let notSignedIn =
        "Antigravity only shows limits for the account signed in to agy. Sign in to it in agy to see them."
    public static let notInstalled = "Install agy to see Antigravity limits."
    public static let signedOut = "Sign in to agy to see Antigravity limits."

    /// The tooltip for a usage error that only means "can't read limits", else nil.
    public static func help(for error: String?) -> String? { [notSignedIn, notInstalled, signedOut].first { $0 == error } }
}

enum AntigravityCLIUsage {
    static let arguments = ["usage", "--json"]
    private enum CommandError: Error { case unsupportedUsage }
    static let timeout: TimeInterval = 30

    /// What one `agy` run said, and the account it ran as (from the log that run wrote).
    struct Answer: Sendable {
        var output: Data
        var email: String?
    }

    /// One `agy` run answers every Antigravity account in a refresh: the CLI only knows its signed-in account.
    private actor SharedRun {
        static let shared = SharedRun()
        private var last: (home: URL, at: Date, result: Result<Answer, Error>)?
        private var running: [URL: Task<Answer, Error>] = [:]

        func answer(home: URL, _ run: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
            if let last, last.home == home, Date().timeIntervalSince(last.at) < 60 { return try last.result.get() }
            if let task = running[home] { return try await task.value }
            let task = Task { try await run() }
            running[home] = task
            let result = await task.result
            running[home] = nil
            last = (home, Date(), result)
            return try result.get()
        }
    }

    /// Live limits for the account `accountEmail`, only when `agy` is signed in to it right now.
    static func read(accountEmail: String?, paths: ProviderPaths = .current) async throws -> ProviderUsage {
        let answer = try await SharedRun.shared.answer(home: paths.home) { try await run(paths: paths) }
        guard let email = accountEmail?.lowercased(), answer.email == email else {
            throw ProviderError.unavailable(AntigravityLimits.notSignedIn)
        }
        return try map(cli: JSON(data: answer.output), email: accountEmail)
    }

    static func run(paths: ProviderPaths) async throws -> Answer {
        guard let agy = ProviderAccountStore.resolveExecutable("agy", home: paths.home, environment: paths.env) else {
            throw ProviderError.unavailable(AntigravityLimits.notInstalled)
        }
        let logs = paths.home.appending(path: ".gemini/antigravity-cli/log", directoryHint: .isDirectory)
        func attempt(_ args: [String]) async throws -> Answer {
            let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? [])
            let started = Date()
            var environment = paths.env
            environment["HOME"] = paths.home.path
            let output = try await capture(agy, args, timeout: timeout, environment: environment)
            return Answer(output: output, email: signedInEmail(logs: logs, since: started, excluding: existing))
        }
        do { return try await attempt(arguments) }
        catch CommandError.unsupportedUsage { return try await attempt(["-p", "/usage", "--output-format", "json"]) }
    }

    /// Reject ambiguous concurrent logins and logs from a previous attempt in the same second.
    static func signedInEmail(logs: URL, since: Date, excluding: Set<String> = []) -> String? {
        let keys: Set<URLResourceKey> = [.creationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: Array(keys))) ?? []
        let fresh = files.compactMap { file -> (URL, Date)? in
            guard file.pathExtension == "log", !excluding.contains(file.lastPathComponent),
                  let created = (try? file.resourceValues(forKeys: keys))?.creationDate,
                  created >= since.addingTimeInterval(-1) else { return nil }
            return (file, created)
        }
        // Concurrent CLI invocations can each create a log during this read.
        // Use the quota only if every new log independently identifies the same login.
        var owner: String?
        for (file, created) in fresh {
            guard let data = try? Data(contentsOf: file),
                  let email = AntigravityTokenIngest.processLog(String(decoding: data, as: UTF8.self), created: created)?.email,
                  owner == nil || owner == email else { return nil }
            owner = email
        }
        return owner
    }

    /// Drain once more after exit. A fast CLI can exit before the first readability callback.
    private final class StderrWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self).lowercased() } }
        var signedOut: Bool {
            text.contains("authentication required") || text.contains("please sign in to view account usage")
        }

        func drain(_ handle: FileHandle) {
            lock.withLock {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                    guard count > 0 else { return }
                    bytes.append(contentsOf: buffer.prefix(count))
                    if bytes.count > 65536 { bytes.removeFirst(bytes.count - 65536) }
                }
            }
        }
    }

    /// Runs off the main thread; stdout goes to a temp file so a child that keeps the pipe open cannot hang us.
    static func capture(_ executable: URL, _ arguments: [String], timeout: TimeInterval,
                        environment: [String: String] = ProcessInfo.processInfo.environment) async throws -> Data {
        let outURL = FileManager.default.temporaryDirectory.appending(path: "switch-agy-\(UUID().uuidString).json")
        guard FileManager.default.createFile(atPath: outURL.path, contents: nil),
              let out = try? FileHandle(forWritingTo: outURL) else {
            throw ProviderError.unavailable("agy could not read Antigravity limits.")
        }
        defer {
            try? out.close()
            try? FileManager.default.removeItem(at: outURL)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // PATH holds only agy's own folder, so a signed-out agy cannot reach `open` and pop a browser.
        var environment = environment
        environment["PATH"] = executable.deletingLastPathComponent().path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        let errors = Pipe(), stderr = StderrWatch()
        guard fcntl(errors.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK) != -1 else {
            throw ProviderError.unavailable("agy could not read Antigravity limits.")
        }
        process.standardError = errors
        let stop: @Sendable () -> Void = {
            process.terminate()
            Task.detached {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        // Signed out, agy waits for a browser sign-in until its own timeout; stop it at the first sign of that.
        errors.fileHandleForReading.readabilityHandler = { handle in
            stderr.drain(handle)
            if stderr.signedOut && process.isRunning { stop() }
        }
        defer { errors.fileHandleForReading.readabilityHandler = nil }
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
                stop()
            }
        }
        watchdog?.cancel()
        stderr.drain(errors.fileHandleForReading)
        if stderr.signedOut { throw ProviderError.unavailable(AntigravityLimits.signedOut) }
        if launched, process.terminationReason == .exit, process.terminationStatus != 0,
           arguments == Self.arguments,
           stderr.text.range(of: #"(?m)^(?:error:\s*)?(?:unknown|unsupported|unrecognized|invalid) (?:sub)?command:?\s+['" ]*usage\b"#,
                             options: .regularExpression) != nil {
            throw CommandError.unsupportedUsage
        }
        guard launched, process.terminationReason == .exit, process.terminationStatus == 0,
              let data = try? Data(contentsOf: outURL) else {
            throw ProviderError.unavailable("agy could not read Antigravity limits.")
        }
        return data
    }

    /// The usage subcommand returns groups directly. Older versions wrap them in a command result.
    static func map(cli: JSON, email: String?) throws -> ProviderUsage {
        let wrapped = cli["command"].exists
        guard (!wrapped && !cli["status"].exists) || cli["status"].string == "SUCCESS" else {
            throw ProviderError.unavailable("agy could not read Antigravity limits.")
        }
        let data = wrapped ? cli.at("command.data") : cli
        let limits = windows(data["groups"].array)
        guard !limits.isEmpty else { throw ProviderError.parse("agy returned no Antigravity limits.") }
        return ProviderUsage(windows: limits, email: email)
    }

    private static let knownBuckets: [(bucket: String, id: String, title: String, minutes: Int)] = [
        ("gemini-5h", "session", "Gemini 5-hour", 300), ("gemini-weekly", "weekly", "Gemini weekly", 10080),
        ("3p-5h", "claude-session", "Claude & GPT 5-hour", 300), ("3p-weekly", "claude-weekly", "Claude & GPT weekly", 10080),
    ]
    private static let argonGroup = "Gemini 4 Argon"

    private static func isArgonGroup(_ group: JSON) -> Bool { group["name"].string == argonGroup }

    private static func used(_ bucket: JSON, window: String) -> Double? {
        let disabled = bucket["disabled"]
        guard !disabled.exists || (JSON.isBoolean(disabled.raw) && disabled.bool == false),
              bucket["window"].string == window, let left = bucket["remaining_fraction"].double,
              left.isFinite, (0...1).contains(left) else { return nil }
        return (1 - left) * 100
    }

    /// An unused bucket reports 1970-01-01: it has no reset date, never a past one.
    private static func reset(_ bucket: JSON) -> Date? {
        bucket["reset_time"].date.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }

    private static func windows(_ all: [JSON]) -> [UsageWindow] {
        // The Argon group is read below; its bucket must never take a shared pool's id.
        let buckets = all.filter { !isArgonGroup($0) }.flatMap { $0["buckets"].array }
        var windows = knownBuckets.compactMap { entry -> UsageWindow? in
            for bucket in buckets where bucket["id"].string == entry.bucket {
                guard let percent = used(bucket, window: entry.minutes == 300 ? "5h" : "weekly") else { continue }
                return pool(id: entry.id, title: entry.title, used: percent, reset: reset(bucket), minutes: entry.minutes)
            }
            return nil
        }
        if let argon = argonWindow(all) { windows.insert(argon, at: windows.firstIndex { $0.id.hasPrefix("claude") } ?? windows.endIndex) }
        return windows
    }

    /// The separate Gemini 4 Argon weekly quota: one unambiguous, enabled weekly bucket with its own id.
    private static func argonWindow(_ groups: [JSON]) -> UsageWindow? {
        var found: [String: UsageWindow] = [:]
        for bucket in groups.filter(isArgonGroup).flatMap({ $0["buckets"].array }) {
            guard let id = bucket["id"].string, !knownBuckets.contains(where: { $0.bucket == id }),
                  let percent = used(bucket, window: "weekly"), found[id] == nil else { continue }
            found[id] = pool(id: "argon-weekly", title: "Gemini 4 Argon weekly", used: percent,
                             reset: reset(bucket), minutes: 10080)
        }
        return found.count == 1 ? found.values.first : nil
    }

    /// A 5-hour pool with no usage has not started its window yet; the reset then only restates the window.
    private static func pool(id: String, title: String, used: Double, reset: Date?, minutes: Int) -> UsageWindow {
        UsageWindow(id: id, title: title, usedPercent: used, resetsAt: reset, windowMinutes: minutes,
                    detail: minutes == 300 && used == 0 ? "Not started" : nil)
    }

    static func identity(_ file: JSON?) -> CredentialIdentity? {
        guard let claims = file.flatMap({ Fmt.jwtClaims($0["id_token"].string ?? "") }) else { return nil }
        func nonempty(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        let email = nonempty(claims["email"].string)
        guard let key = nonempty(claims["sub"].string) ?? email?.lowercased() else { return nil }
        return CredentialIdentity(key: key, email: email)
    }
}
