import Foundation

extension ProviderCatalog {
    /// `agy` keeps this file only when SSH_TTY is set, which selects its file token store.
    private static let antigravityToken = LiveFile(".gemini/antigravity-cli/antigravity-oauth-token")

    /// Limits come only from the official `agy -p "/usage"` command (Antigravity terms allow no internal APIs).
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
    static let arguments = ["-p", "/usage", "--output-format", "json"]
    static let timeout: TimeInterval = 30

    /// What one `agy` run said, and the account it ran as (from the log that run wrote).
    struct Answer: Sendable {
        var output: Data
        var email: String?
    }

    /// One `agy` run answers every Antigravity account in a refresh: the CLI only knows its signed-in account.
    private actor SharedRun {
        static let shared = SharedRun()
        private var last: (at: Date, result: Result<Answer, Error>)?
        private var running: Task<Answer, Error>?

        func answer(_ run: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
            if let last, Date().timeIntervalSince(last.at) < 60 { return try last.result.get() }
            if let running { return try await running.value }
            let task = Task { try await run() }
            running = task
            let result = await task.result
            running = nil
            last = (Date(), result)
            return try result.get()
        }
    }

    /// Live limits for the account `accountEmail`, only when `agy` is signed in to it right now.
    static func read(accountEmail: String?, paths: ProviderPaths = .current) async throws -> ProviderUsage {
        let answer = try await SharedRun.shared.answer { try await run(paths: paths) }
        guard let email = accountEmail?.lowercased(), answer.email == email else {
            throw ProviderError.unavailable(AntigravityLimits.notSignedIn)
        }
        return try map(cli: JSON(data: answer.output), email: accountEmail)
    }

    static func run(paths: ProviderPaths) async throws -> Answer {
        guard let agy = ProviderAccountStore.resolveExecutable("agy", home: paths.home, environment: paths.env) else {
            throw ProviderError.unavailable(AntigravityLimits.notInstalled)
        }
        let started = Date()
        let output = try await capture(agy, arguments, timeout: timeout)
        let logs = paths.home.appending(path: ".gemini/antigravity-cli/log", directoryHint: .isDirectory)
        return Answer(output: output, email: signedInEmail(logs: logs, since: started))
    }

    /// The email in the newest `agy` process log started at or after `since`: the run that just answered.
    static func signedInEmail(logs: URL, since: Date) -> String? {
        let keys: Set<URLResourceKey> = [.creationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: Array(keys))) ?? []
        let fresh = files.compactMap { file -> (URL, Date)? in
            guard file.pathExtension == "log",
                  let created = (try? file.resourceValues(forKeys: keys))?.creationDate,
                  created >= since.addingTimeInterval(-1) else { return nil }
            return (file, created)
        }
        for (file, created) in fresh.sorted(by: { $0.1 > $1.1 }) {
            guard let data = try? Data(contentsOf: file) else { continue }
            if let log = AntigravityTokenIngest.processLog(String(decoding: data, as: UTF8.self), created: created) {
                return log.email
            }
        }
        return nil
    }

    /// agy's stderr so far; `append` is true once, when the sign-in prompt first shows up.
    private final class StderrWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        private var found = false
        var signedOut: Bool { lock.withLock { found } }

        func append(_ data: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !found, !data.isEmpty else { return false }
            text += String(decoding: data, as: UTF8.self)
            found = text.contains("Authentication required")
            return found
        }
    }

    /// Runs off the main thread; stdout goes to a temp file so a child that keeps the pipe open cannot hang us.
    static func capture(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async throws -> Data {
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
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = executable.deletingLastPathComponent().path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        let errors = Pipe(), stderr = StderrWatch()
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
            if stderr.append(handle.availableData) { stop() }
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
        if stderr.signedOut { throw ProviderError.unavailable(AntigravityLimits.signedOut) }
        guard launched, process.terminationReason == .exit, process.terminationStatus == 0,
              let data = try? Data(contentsOf: outURL) else {
            throw ProviderError.unavailable("agy could not read Antigravity limits.")
        }
        return data
    }

    /// Pure mapper for `agy -p "/usage" --output-format json`: `command.data.groups[].buckets[]`.
    static func map(cli: JSON, email: String?) throws -> ProviderUsage {
        guard cli["status"].string == "SUCCESS" else {
            throw ProviderError.unavailable("agy could not read Antigravity limits.")
        }
        let data = cli.at("command.data")
        guard data["groups"].exists else { throw ProviderError.parse("agy returned no Antigravity limits.") }
        return ProviderUsage(windows: windows(data["groups"].array), email: email)
    }

    private static let knownBuckets: [(bucket: String, id: String, title: String, minutes: Int)] = [
        ("gemini-5h", "session", "Gemini 5-hour", 300), ("gemini-weekly", "weekly", "Gemini weekly", 10080),
        ("3p-5h", "claude-session", "Claude 5-hour", 300), ("3p-weekly", "claude-weekly", "Claude weekly", 10080),
    ]
    private static let argonGroup = "Gemini 4 Argon"

    private static func isArgonGroup(_ group: JSON) -> Bool { group["name"].string == argonGroup }

    private static func used(_ fraction: Double) -> Double { (1 - min(max(fraction, 0), 1)) * 100 }

    /// An unused bucket reports 1970-01-01: it has no reset date, never a past one.
    private static func reset(_ bucket: JSON) -> Date? {
        bucket["reset_time"].date.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }

    private static func windows(_ all: [JSON]) -> [UsageWindow] {
        var found: [String: JSON] = [:]
        // The Argon group is read below; its bucket must never take a shared pool's id.
        for bucket in all.filter({ !isArgonGroup($0) }).flatMap({ $0["buckets"].array }) {
            // Exact ids only: a new bucket must never join a pool by its display name.
            guard let id = bucket["id"].string, found[id] == nil, bucket["remaining_fraction"].double != nil
            else { continue }
            found[id] = bucket
        }
        var windows = knownBuckets.compactMap { entry -> UsageWindow? in
            guard let bucket = found[entry.bucket], let left = bucket["remaining_fraction"].double else { return nil }
            return pool(id: entry.id, title: entry.title, used: used(left), reset: reset(bucket), minutes: entry.minutes)
        }
        if let argon = argonWindow(all) { windows.insert(argon, at: windows.firstIndex { $0.id.hasPrefix("claude") } ?? windows.endIndex) }
        return windows
    }

    /// The separate Gemini 4 Argon weekly quota: one unambiguous, enabled weekly bucket with its own id.
    private static func argonWindow(_ groups: [JSON]) -> UsageWindow? {
        let weekly = groups.filter(isArgonGroup).flatMap { $0["buckets"].array }.filter { $0["window"].string == "weekly" }
        guard weekly.count == 1, let bucket = weekly.first,
              let id = bucket["id"].string, !id.isEmpty,
              !knownBuckets.contains(where: { $0.bucket == id }),
              // A malformed flag cannot establish access.
              !(bucket["disabled"].exists && bucket["disabled"].bool == nil), bucket["disabled"].bool != true,
              let left = bucket["remaining_fraction"].double else { return nil }
        return pool(id: "argon-weekly", title: "Gemini 4 Argon weekly", used: used(left),
                    reset: reset(bucket), minutes: 10080)
    }

    /// A 5-hour pool with no usage has not started its window yet; the reset then only restates the window.
    private static func pool(id: String, title: String, used: Double, reset: Date?, minutes: Int) -> UsageWindow {
        UsageWindow(id: id, title: title, usedPercent: used, resetsAt: reset, windowMinutes: minutes,
                    detail: minutes == 300 && used == 0 ? "Not started" : nil)
    }

    static func identity(_ file: JSON?) -> CredentialIdentity? {
        guard let claims = file.flatMap({ Fmt.jwtClaims($0["id_token"].string ?? "") }) else { return nil }
        let email = claims["email"].string
        guard let key = claims["sub"].string ?? email?.lowercased() else { return nil }
        return CredentialIdentity(key: key, email: email)
    }
}
