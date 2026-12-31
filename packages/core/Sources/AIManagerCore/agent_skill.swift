import Foundation

/// The skill file that tells coding agents how to read their limits. The app writes it at launch.
public enum AgentSkill {
    public static let name = "switch_limits"
    static let marker = "<!-- Switch keeps this file up to date. Delete this line to keep your own changes. -->"

    static func text(cli: URL) -> String {
        let command = "'" + cli.path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        return """
        ---
        name: \(name)
        description: Check how much of each AI coding limit is left, how fast it is used, and when it resets. Use before large or parallel work, during long runs, and when a provider refuses a request for being over its limit.
        ---
        \(marker)

        # Check your limits

        Run this. It prints JSON.

        ```sh
        \(command) limits
        ```

        Add a provider ID (such as `claude-code` or `codex`) or an account ID to see only that one.

        ## Read the answer

        Each account has `windows`, one for each limit, such as a short session limit and a weekly one.
        A field with no value is left out.

        - `remainingPercent`: how much is left.
        - `percentPerHour`: average rate since the window started.
        - `recentPercentPerHour`: rate over the last hour. It appears after two checks at least five minutes apart.
        - `runsOutInSeconds`: present only when the limit will be reached before it resets.
        - `resetsInSeconds`, `resetsAt`: when the limit comes back.
        - `state`: `ok`, `low`, `running_out`, `spent`, or `unknown`.
        - `ageSeconds`, `stale`: how old the number is. Numbers are read again after one minute.
        - `problem`: why a newer number could not be read. `paused` means the person turned checks off.

        ## Decide how to work

        - `ok`: work as usual.
        - `low` or `running_out`: do the most important part first, run fewer workers at once,
          use a smaller model for simple steps, and save your progress often.
        - `spent`: do not start new work on this account. Wait for the reset, or tell the person.
        - `unknown` or `stale`: do not assume there is room. Say that the number is old.

        The most limited window decides. An account is only as free as its tightest one.
        Do not switch accounts unless the person asks.

        ## Get told when something changes

        This keeps running and prints one line of JSON for each event: `low`, `running_out`, `spent`, or `reset`.

        ```sh
        \(command) limits --watch
        ```

        Add `--exec <program>` to run your own program for each event. The event is in `SWITCH_EVENT`.
        Add `--low <percent>` to change when `low` starts. The normal value is 20.

        For a yes or no answer in a script or a hook, check one provider once. Exit code 0 means go on,
        1 means stop, and 69 means the limit could not be read. Do not call it in a fast loop.

        ```sh
        \(command) guard --provider codex --min-remaining 10
        ```

        """
    }

    /// Writes the shared skill and links it where Claude Code looks. A file the person changed stays.
    public static func install(cli: URL, home: URL, fileManager: FileManager = .default) throws {
        let folder = home.appending(path: ".agents/skills/\(name)", directoryHint: .isDirectory)
        let file = folder.appending(path: "SKILL.md")
        let next = text(cli: cli)
        if fileManager.fileExists(atPath: file.path) {
            let current = try String(contentsOf: file, encoding: .utf8)
            guard current.contains(marker) else { return }
            if current != next { try Data(next.utf8).write(to: file, options: .atomic) }
        } else {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(next.utf8).write(to: file, options: .atomic)
        }
        let claude = home.appending(path: ".claude", directoryHint: .isDirectory)
        guard fileManager.fileExists(atPath: claude.path) else { return }
        let link = claude.appending(path: "skills/\(name)")
        guard !CoreSupport.entryExists(link) else { return }
        try fileManager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: folder.path)
    }
}
