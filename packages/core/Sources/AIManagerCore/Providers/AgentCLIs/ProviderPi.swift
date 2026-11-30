import Foundation

extension ProviderCatalog {
    /// Local read-only history: Pi has no account or quota, only session logs.
    static let agentPi = ProviderSpec(
        id: "pi", name: "Pi",
        usage: { _ in
            let paths = ProviderPaths.current
            return try PiUsage.scan(now: Date(), directories: PiUsage.sessionDirectories(home: paths.home).filter(paths.allowsRead))
        })
}

enum PiUsage {
    struct Entry: Equatable {
        var id: String?
        var date: Date
        var model: String?
        var counts = TokenUsageCounts()
        var total: Double { Double(counts.displayedTotal) }
        var recordedCost: Double?
        var cost: Double { recordedCost ?? 0 }
        /// The session header id (else the log name) and the project folder name (else the Pi folder slug).
        var session: String?
        var project: String?
    }

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()

    struct Parser: Codable {
        private static let marker = Data(#""usage""#.utf8)
        private static let header = Data(#""session""#.utf8)
        private var headerSeen = false
        private var session: String?
        private var project: String?

        init(file: URL?) {
            let folder = file?.deletingLastPathComponent().lastPathComponent ?? ""
            session = file?.deletingPathExtension().lastPathComponent
            project = folder.count > 4 && folder.hasPrefix("--") && folder.hasSuffix("--")
                ? String(folder.dropFirst(2).dropLast(2)) : nil
        }

        mutating func entry(in line: Data) -> Entry? {
            guard line.range(of: Self.marker) != nil || line.range(of: Self.header) != nil else { return nil }
            let object = JSON(try? JSONSerialization.jsonObject(with: line))
            if object["type"].string == "session" {
                // The first header owns the session; a copied session keeps its own new header.
                if !headerSeen {
                    headerSeen = true
                    session = object["id"].string ?? session
                    if let cwd = object["cwd"].string, !cwd.isEmpty {
                        let name = URL(fileURLWithPath: cwd).lastPathComponent
                        project = name.isEmpty ? cwd : name
                    }
                }
                return nil
            }
            let message = object["message"]
            guard object["type"].string == "message", message["role"].string == "assistant",
                  message["usage"].raw is [String: Any],
                  let stamp = object["timestamp"].string, let date = fractional.date(from: stamp) ?? plain.date(from: stamp)
            else { return nil }
            let usage = message["usage"]
            var entry = Entry(id: object["id"].string, date: date, model: message["model"].string ?? object["model"].string,
                              session: session, project: project)
            let input = usage["input"].tokenCount, output = usage["output"].tokenCount
            let read = usage["cacheRead"].tokenCount, write = usage["cacheWrite"].tokenCount
            entry.counts = .init(input: input, output: output, cacheRead: read, cacheWrite: write,
                                 total: usage["totalTokens"].tokenCount ?? ProviderTokenDays.sum(input, output, read, write))
            entry.recordedCost = usage.at("cost.total").double.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            return entry
        }
    }

    /// Assistant lines of one session log, including a complete final line from a standalone export.
    static func entries(in data: Data, file: URL? = nil) -> [Entry] {
        var parser = Parser(file: file)
        return data.split(separator: UInt8(ascii: "\n")).compactMap { parser.entry(in: $0) }
    }

    /// Today and the last 30 days, in the local time zone. Tokens and Pi's own recorded cost only.
    static func map(_ entries: [Entry], now: Date, calendar: Calendar = .current) -> ProviderUsage {
        var seen = Set<String>()
        let unique = entries.filter { $0.id.map { seen.insert($0).inserted } ?? true }
        let today = calendar.startOfDay(for: now)
        let month = now.addingTimeInterval(-30 * 86400)
        func section(_ title: String, _ items: [Entry]) -> UsageSection {
            let sum = { (value: KeyPath<TokenUsageCounts, Int64?>) in items.reduce(0.0) { $0 + Double($1.counts[keyPath: value] ?? 0) } }
            var rows = [UsageRow("Messages", Fmt.number(Double(items.count))),
                        UsageRow("Tokens", Fmt.number(items.reduce(0) { $0 + $1.total })),
                        UsageRow("Input", Fmt.number(sum(\.input))),
                        UsageRow("Output", Fmt.number(sum(\.output))),
                        UsageRow("Cache", Fmt.number(sum(\.cacheRead) + sum(\.cacheWrite)))]
            let cost = items.reduce(0) { $0 + $1.cost }
            if cost > 0 { rows.append(UsageRow("Recorded cost", Fmt.money(cost))) }
            // Per-model split, heaviest first. Only the model Pi recorded on the message is used.
            let byModel = Dictionary(grouping: items.filter { $0.model != nil }, by: { $0.model! })
                .sorted { $0.value.reduce(0) { $0 + $1.total } > $1.value.reduce(0) { $0 + $1.total } }
            for (model, group) in byModel.prefix(5) {
                let spent = group.reduce(0) { $0 + $1.cost }
                rows.append(UsageRow("Model \(model)", "\(Fmt.number(Double(group.reduce(0) { $0 + $1.total }))) tokens · "
                    + "\(group.count) \(group.count == 1 ? "message" : "messages")" + (spent > 0 ? " · \(Fmt.money(spent))" : "")))
            }
            return UsageSection(title, rows)
        }
        let recent = unique.filter { $0.date >= month && $0.date <= now }
        var days = ProviderTokenDays()
        let first = ProviderTokenDays.utcDay.format(month), last = ProviderTokenDays.utcDay.format(now)
        for entry in recent {
            let day = ProviderTokenDays.utcDay.format(entry.date)
            days.add(day, model: entry.model, project: entry.project, counts: entry.counts,
                     partial: day == first || day == last)
        }
        // Every project is listed, so the project rows add up to the 30-day total. Messages repeated by a
        // copied session were dropped above, so each one counts in one session only.
        func rows(_ groups: [String: [Entry]], by order: ([Entry], [Entry]) -> Bool, limit: Int) -> [UsageRow] {
            groups.sorted { order($0.value, $1.value) }.prefix(limit).map { name, items in
                let cost = items.reduce(0) { $0 + $1.cost }
                return UsageRow(name, (cost > 0 ? "\(Fmt.money(cost)) · " : "")
                    + "\(Fmt.number(Double(items.reduce(0) { $0 + $1.total }))) tokens")
            }
        }
        let spend = { (items: [Entry]) in (items.reduce(0) { $0 + $1.cost }, items.reduce(0) { $0 + $1.total }) }
        let projects = rows(Dictionary(grouping: recent) { $0.project ?? "Unknown project" },
                            by: { spend($0) > spend($1) }, limit: .max)
        let sessions = rows(Dictionary(grouping: recent) { "\($0.project ?? "Unknown project") · \(($0.session ?? "unknown").prefix(8))" },
                            by: { ($0.map(\.date).max() ?? .distantPast) > ($1.map(\.date).max() ?? .distantPast) }, limit: 10)
        return ProviderUsage(sections: [section("Today", unique.filter { $0.date >= today && $0.date <= now }),
                                        section("Last 30 days", recent),
                                        UsageSection("Projects, last 30 days", projects),
                                        UsageSection("Recent sessions", sessions)], tokenRows: days.rows, sharedTokenRows: true)
    }

    static func sessionsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let paths = ProviderPaths(home: home, env: environment)
        if let sessions = paths.override("PI_CODING_AGENT_SESSION_DIR") { return sessions }
        if let agent = paths.override("PI_CODING_AGENT_DIR") { return agent.appending(path: "sessions") }
        return home.appending(path: ".pi/agent/sessions")
    }

    /// Session roots of Pi and its OMP fork: the Pi root, then the OMP default or named-profile roots.
    /// A relative PI_CONFIG_DIR is read from the home folder, as OMP does.
    static func sessionDirectories(environment: [String: String] = ProcessInfo.processInfo.environment,
                                   home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        func path(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
        let config = home.appending(path: path("PI_CONFIG_DIR").flatMap { isAbsolutePath($0) ? nil : $0 } ?? ".omp")
        let paths = ProviderPaths(home: home, env: environment)
        let share = paths.xdg("XDG_DATA_HOME", fallback: ".local/share")
        let profile = (path("OMP_PROFILE") ?? path("PI_PROFILE")).flatMap {
            $0 != "default" && $0.range(of: #"^[a-z0-9][a-z0-9._-]{0,63}$"#, options: .regularExpression) != nil ? $0 : nil
        }
        var roots = [sessionsDirectory(environment: environment, home: home)]
        if let profile {
            for base in [config, share.appending(path: "omp")] {
                let named = base.appending(path: "profiles/\(profile)")
                roots += [named.appending(path: "sessions"), named.appending(path: "agent/sessions")]
            }
        } else {
            roots += [config.appending(path: "agent/sessions"), share.appending(path: "omp/sessions")]
        }
        var seen = Set<String>()
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Reads only logs changed in the last 31 days.
    static func scan(now: Date, directory: URL) throws -> ProviderUsage {
        try scan(now: now, directories: [directory])
    }

    static func scan(now: Date, directories: [URL] = sessionDirectories()) throws -> ProviderUsage {
        let existing = directories.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { throw ProviderError.unavailable("Pi has no session history on \(PlatformText.thisComputer).") }
        let cutoff = now.addingTimeInterval(-31 * 86400)
        var entries: [Entry] = []
        for directory in existing {
            guard let walker = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker where url.pathExtension == "jsonl" {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true, (values?.contentModificationDate ?? .distantPast) >= cutoff,
                      let reader = try? JSONLReader(url: url) else { continue }
                var parser = Parser(file: url)
                while let line = try? reader.next() {
                    if let entry = autoreleasepool(invoking: { parser.entry(in: line) }), entry.date >= cutoff {
                        entries.append(entry)
                    }
                }
            }
        }
        return map(entries, now: now)
    }
}
