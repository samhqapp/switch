import Foundation
import XCTest
@testable import AIManagerCore

/// Small seeded generator so every property run can be replayed: a failure prints `PROPERTY_SEED=<n>`,
/// and running the test with that variable set repeats exactly that one case.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Runs `body` for `cases` seeds. `tag` goes into every assertion message so a failure names its seed.
func property(_ cases: Int, file: StaticString = #filePath, line: UInt = #line,
              _ body: (_ rng: inout SplitMix64, _ tag: String) throws -> Void) rethrows {
    let seeds: [UInt64]
    if let fixed = ProcessInfo.processInfo.environment["PROPERTY_SEED"].flatMap(UInt64.init) { seeds = [fixed] }
    else {
        var base = SystemRandomNumberGenerator()
        let start = base.next()
        seeds = (0..<UInt64(cases)).map { start &+ $0 }
    }
    for seed in seeds {
        var rng = SplitMix64(seed: seed)
        try body(&rng, "replay: PROPERTY_SEED=\(seed)")
    }
}

func propertyAsync(_ cases: Int, _ body: (_ rng: inout SplitMix64, _ tag: String) async throws -> Void) async rethrows {
    let seeds: [UInt64]
    if let fixed = ProcessInfo.processInfo.environment["PROPERTY_SEED"].flatMap(UInt64.init) { seeds = [fixed] }
    else {
        var base = SystemRandomNumberGenerator()
        let start = base.next()
        seeds = (0..<UInt64(cases)).map { start &+ $0 }
    }
    for seed in seeds {
        var rng = SplitMix64(seed: seed)
        try await body(&rng, "replay: PROPERTY_SEED=\(seed)")
    }
}

private func randomString(_ alphabet: [String], _ length: ClosedRange<Int>, _ rng: inout SplitMix64) -> String {
    (0..<Int.random(in: length, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }.joined()
}

/// One property per bug fixed on master. Each test names the fix commit it guards.
final class BugPropertyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appending(path: "property-\(UUID())").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    /// b8e7c3dd: a thread total split by model ratio keeps the exact total, and no part goes negative,
    /// for any Int64 total a Codex state database can hold.
    func testThreadSplitKeepsTheExactTotal() {
        property(500) { rng, tag in
            let tokens = Bool.random(using: &rng) ? Int64.random(in: 1...10_000_000, using: &rng)
                : Int64.random(in: 1...Int64.max, using: &rng)
            // A model that used only one token type is common (output only, input only), so zeros are frequent.
            let parts = (0..<4).map { _ in Int.random(in: 0..<3, using: &rng) == 0 ? 0 : Int64.random(in: 0...1_000_000_000, using: &rng) }
            let ratio = TokenUsageCounts(input: parts[0], output: parts[1], cacheRead: parts[2], cacheWrite: parts[3],
                                         total: parts.reduce(0, +))
            let split = CodexThreadBackfill.split(tokens, by: ratio)
            XCTAssertEqual(split.total, tokens, tag)
            guard let i = split.input, let o = split.output, let r = split.cacheRead, let w = split.cacheWrite else {
                XCTAssertEqual(ratio.total, 0, "only an empty ratio stays total only; \(tag)")
                return
            }
            XCTAssertTrue([i, o, r, w].allSatisfy { $0 >= 0 }, "\([i, o, r, w]) \(tag)")
            XCTAssertEqual(i.addingReportingOverflow(o).partialValue &+ r &+ w, tokens, tag)
        }
    }

    /// b8e7c3dd: moving shared Codex sources to their creator account never adds or loses tokens, and
    /// replacing a source never counts its old rows again.
    func testLedgerMovesAndReplacesWithoutDoubleCounting() async throws {
        let days = (1...9).map { "2026-03-0\($0)" }
        try await propertyAsync(25) { rng, tag in
            let folder = root.appending(path: UUID().uuidString)
            let store = try CodexUsageStatisticsCache(databaseURL: folder.appending(path: "cache.sqlite"),
                                                      activityDatabaseURL: folder.appending(path: "daily.sqlite"))
            let now = Date(timeIntervalSince1970: 1_773_144_000)
            let accounts = (0..<3).map { _ in UUID().uuidString.lowercased() }
            var latest: [String: Int64] = [:]
            var cursors: [String: TokenUsageCursor] = [:]
            for round in 0..<2 {
                var updates: [TokenUsageSourceUpdate] = []
                for index in 0..<Int.random(in: 1...8, using: &rng) {
                    let source = "codex:thread-\(index)"
                    let rows = (0..<Int.random(in: 1...3, using: &rng)).map { _ in
                        TokenUsageRow(day: days.randomElement(using: &rng)!,
                                      counts: .init(total: Int64.random(in: 1...1_000_000, using: &rng)))
                    }
                    // Two rows on one day merge in the ledger; keep the property on whole sources.
                    let unique = Dictionary(grouping: rows, by: \.day).compactMap(\.value.first)
                    let cursor = TokenUsageCursor(size: Int64(round + 1), modified: now, offset: 0)
                    updates.append(.init(accountID: nil, source: source, rows: unique, cursor: cursor,
                                         previous: cursors[source]))
                    latest[source] = unique.compactMap(\.counts.total).reduce(0, +)
                    cursors[source] = cursor
                }
                let saved = try await store.replaceTokenUsage(provider: "codex", updates: updates, observedAt: now)
                XCTAssertTrue(saved, tag)
            }
            var owners: [String: String] = [:]
            for source in latest.keys where Bool.random(using: &rng) { owners[source] = accounts.randomElement(using: &rng)! }
            try await store.assignTokenSources(provider: "codex", owners)
            let rows = try await store.historyRows(from: "2026-03-01", through: "2026-03-09")
                .filter { $0.point.service == "codex" && $0.quarter == nil }
            XCTAssertEqual(rows.reduce(0) { $0 + $1.point.tokens }, latest.values.reduce(0, +), "grand total; \(tag)")
            for account in accounts {
                let expected = owners.filter { $0.value == account }.keys.reduce(Int64(0)) { $0 + latest[$1]! }
                let actual = rows.filter { $0.point.accountID?.lowercased() == account }.reduce(0) { $0 + $1.point.tokens }
                XCTAssertEqual(actual, expected, "account \(account); \(tag)")
            }
        }
    }

    /// 63f1ba2e: a saved account name is trimmed, 1 to 100 characters, at most 400 UTF-8 bytes, free of line
    /// breaks and control characters except emoji joiners, and saving it again changes nothing.
    func testAccountNamesStayWithinTheirLimits() {
        let alphabet = ["a", "Z", "7", " ", "@", "é", "日", "👩", "\u{200D}", "💻", "\u{200C}", "\n", "\t", "\u{2028}",
                        "\u{2029}", "\u{0007}", "\u{1F}", "👨‍👩‍👧‍👦", "🏳️‍🌈", "\r\n"]
        let refused = CharacterSet.controlCharacters.union(.newlines)
        property(600) { rng, tag in
            let raw = randomString(alphabet, 0...130, &rng)
            guard let name = try? AccountManager.accountName(raw) else {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let clean = !trimmed.unicodeScalars.contains { $0 != "\u{200D}" && $0 != "\u{200C}" && refused.contains($0) }
                XCTAssertFalse(!trimmed.isEmpty && trimmed.count <= 100 && trimmed.utf8.count <= 400 && clean,
                               "refused a valid name \(raw.debugDescription); \(tag)")
                return
            }
            XCTAssertEqual(name, name.trimmingCharacters(in: .whitespacesAndNewlines), tag)
            XCTAssertTrue((1...100).contains(name.count) && name.utf8.count <= 400, tag)
            XCTAssertFalse(name.unicodeScalars.contains { $0 != "\u{200D}" && $0 != "\u{200C}" && refused.contains($0) }, tag)
            XCTAssertEqual(try? AccountManager.accountName(name), name, tag)
        }
    }

    /// 76c6f2ab: only a refused refresh token (`invalid_grant` on 400/401/403, or `shouldLogout`) signs a Cursor
    /// account out; every other reply is a retry.
    func testCursorRenewalSignsOutOnlyOnARefusedToken() {
        property(400) { rng, tag in
            let status = [200, 400, 401, 403, 404, 429, 500].randomElement(using: &rng)!
            let error = [nil, "invalid_grant", "invalid_request", "invalid_client", "Invalid_Grant"].randomElement(using: &rng)!
            let logout = [nil, true, false].randomElement(using: &rng)!
            var body: [String: Any] = ["access_token": "a", "refresh_token": "r"]
            if let error { body["error"] = error }
            if let logout { body["shouldLogout"] = logout }
            let data = try! JSONSerialization.data(withJSONObject: body)
            let signOut = ([400, 401, 403].contains(status) && error == "invalid_grant") || logout == true
            do {
                _ = try CursorUsage.renewal(HTTPResponse(status: status, data: data, headers: [:]))
                XCTAssertFalse(signOut, "status \(status) error \(error ?? "-") logout \(String(describing: logout)); \(tag)")
            } catch {
                XCTAssertEqual(error as? ProviderError == .unauthorized("Sign in to Cursor again."), signOut,
                               "status \(status) \(error); \(tag)")
            }
        }
    }

    /// 76c6f2ab: a Copilot token only ever goes to `api.` of its own accepted host, and an accepted host is
    /// github.com or exactly one lowercase `<name>.ghe.com` label.
    func testCopilotTokensOnlyGoToTheirOwnHost() {
        let alphabet = ["a", "z", "0", "9", "-", ".", "A", "@", "/", ":", "ghe", "github", "com", "x"]
        property(800) { rng, tag in
            var host = randomString(alphabet, 0...12, &rng)
            if Bool.random(using: &rng) { host += [".ghe.com", ".github.com", "ghe.com", ".ghe.com.evil"].randomElement(using: &rng)! }
            guard CopilotUsage.isKnownHost(host) else { return }
            XCTAssertNotNil(host.range(of: #"^(github\.com|[a-z0-9]([a-z0-9-]*[a-z0-9])?\.ghe\.com)$"#, options: .regularExpression),
                            "\(host) \(tag)")
            XCTAssertEqual(URL(string: CopilotUsage.apiURL(host, "/user"))?.host, "api." + host, tag)
        }
    }

    /// d96399c6: the Bedrock cost cache only answers with what was stored under that exact credential hash,
    /// within 6 hours, never from the future.
    func testBedrockCacheAnswersOnlyFreshPagesOfTheSameKey() {
        property(200) { rng, tag in
            let cache = BedrockCostCache()
            let keys = (0..<6).map { BedrockCostCache.fingerprint(["key\($0)", "secret", "2026-12-01", "2026-12-04"]) }
            XCTAssertEqual(Set(keys).count, keys.count, tag)
            var stored: [String: (value: Int, at: Date)] = [:]
            var clock = Date(timeIntervalSince1970: 1_800_000_000)
            for step in 0..<40 {
                clock.addTimeInterval(Double.random(in: 1...7_200, using: &rng))
                let key = keys.randomElement(using: &rng)!
                if Bool.random(using: &rng) {
                    cache.store([JSON(step)], key: key, now: clock)
                    stored[key] = (step, clock)
                } else {
                    let asked = clock.addingTimeInterval(Double.random(in: -3_600...0, using: &rng))
                    guard let pages = cache.pages(key, now: asked) else { continue }
                    let entry = try! XCTUnwrap(stored[key], "hit on a key never stored; \(tag)")
                    XCTAssertEqual(pages.first?.int, entry.value, tag)
                    XCTAssertTrue(entry.at <= asked && asked.timeIntervalSince(entry.at) < BedrockCostCache.ttl, tag)
                }
            }
        }
    }

    /// cfa498a9: a settings link written through a symlinked alias of the shared root counts as the same place
    /// as the real path, for any mix of `.` and `..` steps that stays inside the root.
    func testAliasedPathsResolveToTheSamePlace() throws {
        let real = root.appending(path: "real"), alias = root.appending(path: "alias")
        try fm.createDirectory(at: real.appending(path: "a/b"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: real)
        property(300) { rng, tag in
            var depth = 0
            var parts: [String] = []
            for _ in 0..<Int.random(in: 0...6, using: &rng) {
                let part = ["a", "b", "c", ".", ".."].randomElement(using: &rng)!
                if part == ".." { guard depth > 0 else { continue }; depth -= 1 } else if part != "." { depth += 1 }
                parts.append(part)
            }
            let tail = parts.joined(separator: "/")
            let viaReal = tail.isEmpty ? real : real.appending(path: tail)
            let viaAlias = tail.isEmpty ? alias : alias.appending(path: tail)
            XCTAssertTrue(CoreSupport.sameLocation(viaReal, viaAlias), "\(tail) \(tag)")
        }
    }

    /// e11db706: a restore into any new folder, at any depth, on an existing drive restores instead of waiting.
    func testRestoreIntoNewFoldersNeverWaits() async throws {
        let home = root.appending(path: "home")
        try fm.createDirectory(at: home.appending(path: "sessions"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: home.appending(path: "sessions/a.jsonl"))
        let engine = BackupEngine(applicationSupport: root.appending(path: "support"))
        let set = BackupSet(name: "Codex", source: BackupSource(id: "codex", service: .codex, home: home),
                            items: [BackupItem("sessions")], destination: root.appending(path: "dest"),
                            includeLogins: false, keep: 10)
        try fm.createDirectory(at: set.destination, withIntermediateDirectories: true)
        let snapshot = try await engine.snapshot(set)
        try await propertyAsync(8) { rng, tag in
            let names = (0..<Int.random(in: 1...4, using: &rng)).map { _ in randomString(["n", "e", "w", " ", "1", "é"], 1...8, &rng) }
            let target = names.reduce(root.appending(path: "restore-\(UUID().uuidString)")) { $0.appending(path: $1) }
            let result = try await engine.restore(snapshot, set: set, to: target)
            XCTAssertEqual(result.restored, 1, tag)
            XCTAssertEqual(try String(contentsOf: target.appending(path: "sessions/a.jsonl"), encoding: .utf8), "alpha", tag)
        }
    }

    /// 890611c4: the probe answers the folder-trust prompt only by the option the latest `❯` marker points at.
    func testTrustPromptReadsTheLatestSelection() {
        let options = ["No, exit", "Yes, I trust this folder", "No", "Yes, proceed"]
        property(120) { rng, tag in
            var text = "Quick safety check: Is this a project you created or one you trust?\n"
            var chosen = ""
            for _ in 0..<Int.random(in: 1...3, using: &rng) {
                let shown = options.shuffled(using: &rng)
                let pick = Int.random(in: 0..<shown.count, using: &rng)
                for (index, option) in shown.enumerated() {
                    let bold = Bool.random(using: &rng)
                    text += index == pick ? (bold ? "\u{1B}[1m❯ \(option)\u{1B}[0m\n" : "❯ \(option)\n") : "  \(option)\n"
                }
                chosen = shown[pick]
            }
            text += "Enter to confirm · Esc to cancel\n"
            XCTAssertEqual(ClaudeUsage.trustSelectionIsNo(text), chosen.hasPrefix("No"), "\(chosen) \(tag)")
        }
    }
}

/// Implicit invariants of the core data paths, each proved over many seeded inputs (or exhaustively).
final class InvariantPropertyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appending(path: "invariant-\(UUID())").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    /// Every kind of secret the event log redacts stays redacted inside random text, and a long run of word
    /// letters (an error line with no spaces) sanitizes fast. The regexes used to go quadratic on such runs.
    func testEventLogRedactsEverySecretKindAndStaysFast() {
        func run(_ chars: String, _ n: Int, _ rng: inout SplitMix64) -> String {
            String((0..<n).map { _ in chars.randomElement(using: &rng)! })
        }
        let alnum = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        property(200) { rng, tag in
            let secrets: [(text: String, secret: String)] = {
                let s = [
                    ["sk-", "pk_", "rk-"].randomElement(using: &rng)! + run(alnum, 24, &rng),
                    "ghp_" + run(alnum, 36, &rng), "AKIA" + run("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567", 16, &rng),
                    (0..<3).map { _ in run(alnum + "_-", 16, &rng) }.joined(separator: "."),
                    "9" + run("0123456789abcdef", 40, &rng),
                    run(alnum, 8, &rng) + "." + run(alnum, 5, &rng) + "@" + run(alnum, 6, &rng) + ".example.com",
                ]
                let bearer = run(alnum, 14, &rng), value = run(alnum, 10, &rng)
                return s.map { ($0, $0) } + [
                    ("Bearer " + bearer, bearer),
                    (["api_key=", "refresh_token: ", "password=", "{\"sessionCookie\":\""].randomElement(using: &rng)! + value, value),
                ]
            }()
            var parts = secrets.map(\.text)
            for _ in 0..<Int.random(in: 0...12, using: &rng) { parts.append(run(alnum, Int.random(in: 1...20, using: &rng), &rng)) }
            parts.shuffle(using: &rng)
            let line = parts.joined(separator: [" ", ", ", "; ", " | ", " (", ") "].randomElement(using: &rng)!)
            let clean = EventLog.sanitize(line, limit: 4_000)
            for (_, secret) in secrets { XCTAssertFalse(clean.contains(secret), "\(secret) in \(clean) \(tag)") }
        }
        for unit in ["abcXYZ", "a1b2_c3-"] {
            let start = Date()
            _ = EventLog.sanitize(String(repeating: unit, count: 10_000 / unit.count + 1))
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.05, unit)
        }
    }

    /// Auto switch, checked over every state of a 3-account provider: it never picks the default, never picks an
    /// account at or below the threshold, says `noneLeft` only when nobody is above it, and never switches back.
    func testAutoSwitchExhaustively() {
        let levels: [Double?] = [nil, 0, 1, 2, 5, 10, 20, 50, 100]
        let ids = (0..<3).map { _ in UUID() }
        var checked = 0
        for a in levels { for b in levels { for c in levels {
            let order = zip(ids, [a, b, c]).map { AutoSwitch.Candidate(id: $0, leftPercent: $1) }
            for threshold in AutoSwitch.thresholds.map(Double.init) { for current in ids {
                checked += 1
                let left = order.first { $0.id == current }!.leftPercent
                let others = order.filter { $0.id != current }
                switch AutoSwitch.decide(order: order, defaultID: current, threshold: threshold) {
                case .stay:
                    XCTAssertTrue(left == nil || left! > threshold)
                case .noneLeft:
                    XCTAssertTrue(left! <= threshold && others.allSatisfy { ($0.leftPercent ?? -1) <= threshold })
                case .switchTo(let next):
                    let target = order.first { $0.id == next }!
                    XCTAssertNotEqual(next, current)
                    XCTAssertGreaterThan(target.leftPercent!, threshold)
                    XCTAssertEqual(next, others.first { ($0.leftPercent ?? -1) > threshold }!.id, "first in order")
                    XCTAssertEqual(AutoSwitch.decide(order: order, defaultID: next, threshold: threshold), .stay, "no flip-flop")
                }
            } }
        } } }
        XCTAssertEqual(checked, 9 * 9 * 9 * 5 * 3)
    }

    /// Percent left is never NaN and never below zero, and a window with no real figure (missing or NaN) never
    /// counts as empty, so it can never trigger an auto switch.
    func testPercentLeftIsARealNumberFromRealFigures() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        property(500) { rng, tag in
            let windows = (0..<Int.random(in: 0...4, using: &rng)).map { index in
                UsageWindow(id: ["session", "weekly", "monthly", "x"][index],
                            title: "w",
                            usedPercent: [nil, .nan, .infinity, -5, 0, 37.5, 99, 100, 140].randomElement(using: &rng)!,
                            resetsAt: [nil, now.addingTimeInterval(-60), now.addingTimeInterval(3_600)].randomElement(using: &rng)!)
            }
            guard let left = AutoSwitch.leftPercent(of: windows, now: now) else { return }
            XCTAssertFalse(left.isNaN, tag)
            XCTAssertGreaterThanOrEqual(left, 0, tag)
            let main = windows.filter { $0.id == "session" || $0.id == "weekly" }
            let pool = main.isEmpty ? windows : main
            XCTAssertTrue(pool.contains { $0.usedPercent.map { !$0.isNaN } == true }, "a figure came from nothing; \(tag)")
        }
    }

    /// Summing token counts is order free (commutative and associative), keeps a missing class missing, and turns
    /// overflow into "unknown" instead of wrapping to a negative number.
    func testTokenCountsCombineLikeNumbers() {
        func counts(_ rng: inout SplitMix64) -> TokenUsageCounts {
            func part(_ rng: inout SplitMix64) -> Int64? {
                switch Int.random(in: 0..<10, using: &rng) {
                case 0: nil
                case 1: Int64.max - Int64.random(in: 0...10, using: &rng)
                default: Int64.random(in: 0...1_000_000_000, using: &rng)
                }
            }
            return .init(input: part(&rng), output: part(&rng), cacheRead: part(&rng), cacheWrite: part(&rng),
                         total: part(&rng), reportedInput: part(&rng))
        }
        property(500) { rng, tag in
            let (a, b, c) = (counts(&rng), counts(&rng), counts(&rng))
            XCTAssertEqual(a.combined(with: b), b.combined(with: a), tag)
            XCTAssertEqual(a.combined(with: b).combined(with: c), a.combined(with: b.combined(with: c)), tag)
            let sum = a.combined(with: b)
            for (l, r, s) in [(a.input, b.input, sum.input), (a.total, b.total, sum.total), (a.cacheRead, b.cacheRead, sum.cacheRead)] {
                if l == nil || r == nil { XCTAssertNil(s, tag) }
                if let s { XCTAssertGreaterThanOrEqual(s, 0, tag); XCTAssertEqual(s, l! + r!, tag) }
            }
            XCTAssertGreaterThanOrEqual(sum.displayedTotal, 0, tag)
        }
    }

    /// The JSONL reader returns every non-empty line exactly once, byte for byte, even when lines cross its
    /// 1 MiB read chunks; each record's offset points at its first byte, and resuming there replays the rest.
    func testJSONLReaderNeverDropsOrSplitsALine() throws {
        try property(10) { rng, tag in
            var lines: [Data] = []
            var file = Data()
            var starts: [Int] = []
            while file.count < 2_600_000 {
                let length = Int.random(in: 0..<10, using: &rng) == 0 ? Int.random(in: 100_000...700_000, using: &rng)
                    : Int.random(in: 0...300, using: &rng)
                let byte = UInt8.random(in: 0x20...0x7E, using: &rng)
                let line = Data(repeating: byte, count: length)
                if !line.isEmpty { lines.append(line); starts.append(file.count) }
                file.append(line)
                file.append(0x0A)
            }
            if Bool.random(using: &rng) { let tail = Data("{\"tail\":1}".utf8); starts.append(file.count); lines.append(tail); file.append(tail) }
            let url = root.appending(path: "\(UUID()).jsonl")
            try file.write(to: url)
            let reader = try JSONLReader(url: url)
            var read: [Data] = []
            var offsets: [Int] = []
            while let record = try reader.next() { read.append(record); offsets.append(Int(reader.lastRecordOffset)) }
            XCTAssertEqual(read.count, lines.count, tag)
            XCTAssertTrue(read == lines, "a line changed; \(tag)")
            XCTAssertEqual(offsets, starts, tag)
            let resume = Int.random(in: 0..<lines.count, using: &rng)
            let again = try JSONLReader(url: url, startingAt: UInt64(starts[resume]))
            var rest: [Data] = []
            while let record = try again.next() { rest.append(record) }
            XCTAssertTrue(rest == Array(lines[resume...]), "resume at \(resume); \(tag)")
        }
    }

    /// An atomic write either fully replaces the file or leaves the old bytes, and never leaves a temp file.
    func testAtomicWriteIsAllOrNothing() throws {
        struct Stop: Error {}
        let file = root.appending(path: "state/accounts.json")
        try property(200) { rng, tag in
            let before = try? Data(contentsOf: file)
            let data = Data((0..<Int.random(in: 0...4_096, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
            let fail = Bool.random(using: &rng)
            do {
                try CoreSupport.atomicWrite(data, to: file, fileManager: fm) { if fail { throw Stop() } }
                XCTAssertFalse(fail, tag)
                XCTAssertEqual(try Data(contentsOf: file), data, tag)
            } catch is Stop {
                XCTAssertEqual(try? Data(contentsOf: file), before, tag)
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).filter { $0 != "accounts.json" }, [], tag)
        }
    }

    /// A yearless Claude reset time ("Resets 5am", "Resets Dec 2 at 12am") resolves to the next match: never more
    /// than 12 hours in the past (a reset that just passed) and never more than a year ahead.
    func testClaudeResetDatesAreTheNextMatch() {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        property(400) { rng, tag in
            let now = Date(timeIntervalSince1970: Double.random(in: 1_700_000_000...1_900_000_000, using: &rng))
            let hour = Int.random(in: 1...12, using: &rng), minute = Int.random(in: 0...59, using: &rng)
            let clock = "\(hour)" + (Bool.random(using: &rng) ? ":" + String(format: "%02d", minute) : "")
                + (Bool.random(using: &rng) ? "am" : "pm")
            let zone = ["", " (UTC)", " (Europe/Vienna)", " (Asia/Kolkata)"].randomElement(using: &rng)!
            let text = Bool.random(using: &rng) ? "Resets \(clock)\(zone)"
                : "Resets \(months.randomElement(using: &rng)!) \(Int.random(in: 1...28, using: &rng)) at \(clock)\(zone)"
            guard let date = ClaudeUsage.resetDate(text, now: now) else { return XCTFail("\(text) did not parse; \(tag)") }
            XCTAssertGreaterThan(date.timeIntervalSince(now), -12 * 3_600, "\(text) \(tag)")
            XCTAssertLessThanOrEqual(date.timeIntervalSince(now), 366 * 86_400, "\(text) \(tag)")
        }
    }
}
