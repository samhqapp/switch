<p align="center">
  <img src="docs/readme/icon-light.png" alt="Switch app icon" width="112" height="112">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/readme/wordmark-dark.png">
    <img src="docs/readme/wordmark-light.png" alt="Switch" height="72">
  </picture>
</p>

<p align="center">
  <b>Coding accounts and usage. Right in your menu bar.</b><br>
  Works with Codex, Claude Code, Droid, Gemini CLI, and more.
</p>

<p align="center">
  <a href="https://github.com/samhqapp/switch/releases/latest"><b>Download for Mac</b></a> &nbsp;·&nbsp;
  <a href="https://switch.samhq.app">Website</a> &nbsp;·&nbsp;
  <a href="#installation">Installation</a> &nbsp;·&nbsp;
  <a href="https://forum.samhq.app/">Forum</a> ·
  <a href="mailto:support@samhq.app">Email support</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/overview-dark.png">
    <img src="docs/screenshots/overview-light.png" alt="Switch overview on Mac" width="880">
  </picture>
</p>

## Why Switch

Switch keeps your work and personal logins for each coding tool in one place, and shows how much usage is left.

- **Quick.** Pick a login in the menu bar. Switch changes it in that tool for you.
- **Careful.** It saves the old login and backs up what it replaces. Settings and local conversations stay.
- **Clear.** See usage, reset times, and token use for each tool.
- **Private.** Hide email addresses or turn on Privacy mode. Switch does not read browser cookie stores.
- **Native.** A small Mac app, plus a terminal app.

There is more: preview Cleanup before it moves anything to the trash, and back up chats and settings.

## Installation

<details open>
<summary><b>Mac</b> (Apple silicon, macOS 14 or later)</summary>

<br>

Run this in Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/samhqapp/switch/master/install.sh | sh
```

It installs the Mac app and the Switch CLI. Run it again to update.

Or [download the `.dmg`](https://github.com/samhqapp/switch/releases/latest), open it, and drag **Switch** to **Applications**.

Then:

1. Open Switch, or run `~/.local/bin/switch` in a terminal.
2. Choose **Add Account** and follow the sign-in steps for your tool.
3. Check usage and choose the account you want to use.

</details>

<details>
<summary>Requirements and install locations</summary>

<br>

Install each coding tool separately. The Mac app goes in `~/Applications`, and terminal commands go in `~/.local/bin`. The installer needs no administrator access and keeps your account data in place.

</details>

## Screenshots

Overview, Accounts, Settings, History, Utilities, and the menu bar. Click one to see it full size.

**Mac**

<p>
<a href="docs/readme/shots/mac/overview-light.webp"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/readme/shots/mac/overview-dark.webp"><img src="docs/readme/shots/mac/overview-light.webp" alt="Overview on Mac" width="120"></picture></a>
<a href="docs/readme/shots/mac/accounts-light.webp"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/readme/shots/mac/accounts-dark.webp"><img src="docs/readme/shots/mac/accounts-light.webp" alt="Accounts on Mac" width="120"></picture></a>
<a href="docs/readme/shots/mac/settings-light.webp"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/readme/shots/mac/settings-dark.webp"><img src="docs/readme/shots/mac/settings-light.webp" alt="Settings on Mac" width="120"></picture></a>
<a href="docs/readme/shots/mac/utilities-light.webp"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/readme/shots/mac/utilities-dark.webp"><img src="docs/readme/shots/mac/utilities-light.webp" alt="Utilities on Mac" width="120"></picture></a>
<a href="docs/readme/shots/mac/menubar-light.webp"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/readme/shots/mac/menubar-dark.webp"><img src="docs/readme/shots/mac/menubar-light.webp" alt="Menu bar on Mac" width="120"></picture></a>
</p>

## Learn more

<details>
<summary><b>Accounts and access</b></summary>

<br>

Switch changes the selected tool's login while preserving its local settings and workspace data. It saves the outgoing login and backs up replaced data. Each tool has its own default account.

| Tool or provider | What selecting an account does |
| --- | --- |
| Codex CLI | Replaces its auth file. Running sessions may need to reopen to use the new account. |
| Grok Build | Replaces its auth file, which the CLI reloads before its next API call. |
| Claude Code | Uses a separate account profile with shared local conversations and settings. The default applies to launches through Switch; optional terminal integration also covers plain `claude` commands. |
| Droid / Factory | Replaces auth files and queues eligible local conversation updates when the login changes. Original session IDs and message bodies remain intact. If Droid is busy or an update fails, Switch waits at least 5 minutes before retrying. The delay doubles after each failure, up to 6 hours. |
| File-backed integrations, including Gemini CLI, Cursor, Kimi Code, and Kiro | Change only the selected tool's supported auth files or entries. Support differs by client; Cursor editor switching does not switch Cursor CLI. Quit the affected app before switching. |
| API-key and session providers | Save credentials and check usage. Selecting a default does not generally change a coding tool's login. |

Local history and cloud access are separate. Droid cloud missions stay with their owner. Codex account rules can restrict which conversations a different account can resume. Other tools can also require the original account for cloud history or attachments.

With exactly two saved Claude Code accounts, `switch claude-shell approve-pair` allows either login to resume the other's local sessions. Earlier messages and files can reach the other organization. Run `switch claude-shell revoke-pair` to withdraw approval. With terminal integration enabled and the Switch CLI installed in `~/.local/bin`, a new zsh shell checks the owner for `claude --resume <UUID>` or `claude -r <UUID>` in the original project directory. Switch keeps Claude's prompt for unknown owners and ambiguous commands. Running processes keep their original login until restarted.

</details>

<details>
<summary><b>Use Switch in the terminal</b></summary>

<br>

Run without a global install:

```bash
npx --yes @samhq/switch
```

Or install and update globally:

```bash
npm install --global @samhq/switch@latest
switch
```

The terminal uses the same account store and switching engine as the Mac app. Use arrow keys to move, Enter to select, and Escape to go back. `ai-manager` is also available as an alias.

```bash
switch --version
switch providers
switch usage --json
switch guard --provider codex --min-remaining 10
switch limits
switch stats --json --indexed
switch stats --json --indexed --period all
switch stats --json --max-age 300 --period month
switch stats --json --live --provider droid --period year
switch help
```

`switch limits` prints JSON for coding agents: how much of each limit is left, how fast it is being used, when it resets, and how old the number is. `switch limits --watch` prints one line when a limit runs low, is used up, or resets. The Mac app also adds a `switch_limits` skill to `~/.agents/skills` so agents know how to use it.

`switch stats --json` returns local usage records for the last week by default. Use
`--indexed` to skip scanning, even when stale. The default waits for a local scan if the
last successful stats scan is at least five minutes old. Set that age in seconds with
`--max-age`, or force a scan with `--live`. These scans read available local history.
Missing tools can still have saved records. A successful scan does not prove that every
tool reported usage. Check `scanCompletedAt`, `stale` and `missing` before using cached data.

Use `switch stats import /path/to/usage_analysis.sqlite --json` with a trusted Switch analysis
snapshot. It matches project paths to existing sessions and adds new Z Code and Continue
events. Running it twice skips events already counted. Use `--period all` to include earlier years.

In Settings, turn on iCloud Drive to save a summary to the Switch folder in iCloud Drive.
Switch updates one JSON file per Mac every 15 minutes while running. The file contains daily
token totals and available cost estimates by tool and model. Local accounts, projects, backups,
and conversations stay on the Mac. Turning sync off leaves existing files in place.

For totals, add `tokensForTotal` and known `costForTotalUSD` values. Raw session detail may
overlap provider reports. Records include the UTC day, provider, account, model, project,
session and token splits where available. Shared records have no confirmed account.
Droid reports whole sessions on the last active day. Treat absent counts as unknown.
The output can contain local project paths and session identifiers. Keep it private.

The npm package supports Apple Silicon Macs only.

</details>

<details>
<summary><b>History, backups, and privacy</b></summary>

<br>

Review token use by account, model, or project. Preview Cleanup changes before moving conversations and caches to recoverable trash. Back up chats and settings to a folder or drive, or export your prompts as Markdown.

Cleanup compresses individual transcript files in private SQLite archives when they take less space that way. Switch checks the bytes before removing the plain copy. Restore brings the original content and companion files back, even if an organization has no saved login. Remove for good deletes the archive. Deleting files outside Switch skips this protection.

Hide email addresses or use Privacy mode for stable account aliases. Switch does not read the macOS Keychain or browser cookie stores. Providers that need a browser session accept a pasted session instead.

</details>

<details>
<summary><b>Build it yourself</b></summary>

<br>

Swift Package Manager builds Zstandard from source. The packaged app and CLI include the decoder.

From the repository root, run `make tui` to open the terminal interface, `scripts/check-native.sh` to run native checks, or `scripts/build-native.sh` to package the Mac app and CLI.

[Security policy](SECURITY.md) · [Release notes](docs/release-notes.md)

Usage integrations include work adapted from [OpenUsage](https://github.com/robinebers/openusage) and [CodexBar](https://github.com/steipete/CodexBar).

</details>

<br>

<p align="center">
  Open source apps can look this good. If you agree, a star on GitHub helps more people find Switch.<br>
  <a href="https://github.com/samhqapp/switch"><b>⭐ Star Switch on GitHub</b></a>
</p>

## License

Switch is released under the [MIT license](LICENSE).
