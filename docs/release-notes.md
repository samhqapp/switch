Switch is a native macOS app for keeping multiple AI coding-tool accounts ready
and switching the account used by new sessions.

Switch 3.16.0 brings your usage history and upcoming resets together on Home.

- Pick a date range on Home and search a day's activity by account, model, or project.
  The reset timeline stays in place as you move through it.
- Open an account to compare its recent limits across reset periods. Each provider's
  menu bar icon shows when its usage is refreshing. You can pause checks for one account.
- Review disk space by tool in Utilities and choose files to move to Trash.
  Switch keeps the usage it has already recorded when you remove a conversation.
- In Settings, open Data folders to save daily token totals and estimated costs by
  tool and model to iCloud Drive. This is off by default. Chats and logins stay local.
- Run `switch stats --json --indexed --period all` to read saved usage without a scan.
  Use `--live` instead of `--indexed` to update the records first.

Switch 3.15.2 opens the Accounts page faster.

- The first switch to the Accounts page takes about 102 ms, down from 138 ms (median of
  10 runs). The slowest run dropped from 204 ms to 126 ms.

Switch 3.15.1 makes Use reach your terminals and keeps Switch light when it sits idle.

- Use on a Claude account now switches plain `claude` in zsh, bash, and fish, including
  terminals that are already open. They follow on their next command. Chats and project
  history stay shared across accounts.
- Settings > Accounts > "Use the selected Claude account in terminals" turns this off, and Use then
  leaves your shell alone.
- Claude started from Switch always uses the selected account's sign-in.
- Idle memory stays around 68 MB, down from 250-300 MB. Usage history loads in a
  short-lived helper that quits after each refresh.

Switch 3.15 quiets limit reminders, removes every saved copy of a deleted sign-in, and
fixes two sign-in problems.

- Right-click a popover row that shows the unused-limit reminder and pick "Never remind
  for ..." to mute that one limit group. Bars and usage stay.
- Settings > Notifications > Unused limit reminder folds the limit groups under one row
  per service, with an "N of M on" count. Turn a switch back on to undo a mute.
- Settings now sits last in the sidebar and in the View menu (Cmd-3 Utilities, Cmd-4
  Settings).
- Deleting an account removes every saved copy of its sign-in, including backups and Droid
  logins. Usage stats and history stay.
- Deleting a Codex account no longer fails with a "symbolic-link cycle" error.
- Sign-in no longer gets stuck when AGENTS.md is a link to a shared file. A failed
  sign-in rolls back at once, and Cancel always closes the sheet.
- Quit closes any open sheet first, from the app menu, the menu bar, and the Dock.

Switch 3.14 cleans every tool at once, lets you remove any account, and shows numbers
the way you pick.

- Cleanup has an All tools choice: one scan of every tool on one page. Each row names
  its tool, and trash and restore still work per tool.
- You can remove any account, even the only saved account of a tool. Its usage stats
  stay after you remove the account, a chat, or a whole tool folder.
- Removed Copilot and OpenCode chats keep their tokens in your history.
- Settings > Number format: US English (1.2M, 3.4B) by default, or System to follow
  your Mac's region. Prices always show in US dollars.
- The command line tool now installs as `@samhq/switch`. The old `@smdl/switch` package
  is retired.
- Table rows in a scrolling list stay clear of the scroll bar.
- The menu bar item no longer shows a usage tooltip when you hover it.

Switch 3.13 tidies the Accounts page, reads Antigravity limits the supported way, and
stays light on very large OpenCode and log files.

- Accounts shows Usage, Activity, and Files as tabs under the selected account, and
  remembers the last tab you picked.
- A long accounts list takes at most half the page and scrolls inside its card.
- Antigravity limits now come only from the `agy` command line tool. If agy is missing
  or signed in to another account, the account says "Can't read limits" and tells you
  what to do.
- A signed-out agy no longer opens a browser from a background refresh.
- OpenCode token history reads only new messages: a usage pass takes 6-28 ms, down from
  about 870 ms.
- A very long error line no longer freezes the event log for seconds.
- A bad usage figure no longer affects which account is the default.
- Very large Codex token totals no longer show a negative output share.

Switch 3.12 shows more token history, finds your signed-in tools by itself, and works
quietly in the background.

- Signed-in tools show up by themselves. No import step.
- Activity cards show a token split bar, stacked daily bars, and a Yearly view you pick
  in the card title.
- More token history: Copilot CLI, Antigravity per account, OpenCode, Droid per account,
  and older Codex history.
- Background work shows only a small spinner in the menu bar. No more pop-ups.
- Switch no longer starts Droid while you are signed out of it.
- Notices are plain and show once per restart.
- The Active accounts count is right again.
- The menu bar tooltip no longer gets stuck on screen.
- The first history scan is lighter on your Mac.

Switch 3.11 updates itself, uses much less memory, and shows token history for every
provider.

- Automatic updates. Pick Check for Updates… in the app menu, or turn on automatic
  install in Settings. If you have 3.10.0, install 3.11.0 by hand once; after that,
  updates come inside the app.
- Much lower memory: about 47 MB, down from 365 MB or more. No more CPU spikes in the
  background.
- Token history shows input, output, and cache tokens per day for every provider that
  reports them, not only Claude Code and Droid.
- All accounts refresh their usage again, including accounts hidden from the menu bar.
- Droid shows Sign in again when its login has ended.
- The Conversations page is removed.
- Rename any account, Settings now uses tabs, and Overview has an At a glance card with
  usage groups you can reorder with a drag.
- An optional reminder tells you when a weekly or monthly limit resets soon with usage
  left (Settings > Notifications).

Switch 3.10 adds a Today view, a cleaner Utilities page, safer account switches, and a
check for new versions.

- Overview has a Today range beside Week and Month, with tokens per hour and the busiest
  hour of the day.
- Maintenance is now Utilities, below History. Cleanup shows first how much space is safe
  to free, with one Clear button.
- History shows Claude Code chats beside Codex chats, filters by app, and has right-click
  Copy actions.
- Right-click a service in the menu bar popover and pick Choose Bars to set which bars it
  shows.
- Settings shows the version and says when a newer Switch is out. Switch asks its
  update server once a day; the privacy page lists what that request sends.
- Deleting an account keeps its usage history in Overview.
- Account switches are crash-safe: an interrupted switch rolls back on the next start, and
  a sign-in made after the crash is kept.
- Sign-in is now only the tool's own browser or device sign-in, or the provider's API key.
  25 providers that worked only with a pasted cookie or web session are removed; their
  saved accounts stay on disk, hidden. TrustedRouter is new.
- Fixes and price updates from CodexBar and OpenUsage for Claude, Codex, Cursor, Grok,
  OpenCode Go, and more. A rejected key now says Sign in again instead of retrying.
- After a crash, the next start shows the report with a Send button. Nothing is sent
  unless you press Send.
- "Open System Settings" and "Open Login Items" now show a small guide beside System
  Settings that says which switch to turn on, and closes once access is on.
- The only account of an add-on provider such as Gemini CLI can now be deleted.
- A background launch shows no window, so Switch never jumps to the front at login.
- Switch writes a small event log (1 MB per file, 3 files, 14 days) that `switch logs`
  shows; it holds no keys or tokens.

Switch 3.8 adds Droid (Factory) accounts and makes every page faster and calmer.

Switch 3.8.2 is signed with Developer ID and notarized by Apple, so macOS opens it
without a security warning.

- A new Dock icon at the full macOS Dock size: a red emergency-stop button on a cream
  tile, warm stone in the Dark icon style.
- Order and hide services in the menu bar with a drag, and hide single accounts with the
  eye on each account row. "One account per service" keeps the menu bar short.
- Rename Droid accounts after they are added, and tell Droid accounts with the same
  masked email apart. Switching Droid accounts brings recent chats along.
- Idle memory is much lower: the main window is freed when it closes, and page switches
  stay fast.
- Cleanup filters conversations, cleans OpenCode chats, and backs up Copilot prompts.
- Fixes a crash on account hover and a crash in backups after an account change.

- Droid accounts switch by swapping their login file. Accounts lists Droid missions with
  progress and the account that started each one. Resume switches to that account first,
  because only it can continue the mission. Start here begins a new mission on the current
  account from a plan of what is left.
- Overview is now a usage dashboard with daily history by account, model, and project,
  including Claude Code and Droid.
- Set the order in which Switch uses your accounts, and get action results as macOS
  notifications.
- Privacy mode shows each account as a made-up name for screenshots and screen sharing.
  Usage can show Left or Used, and every
  bar uses its provider's brand color and official icon.
- Backups use an incremental snapshot engine and can save several tools into one shared
  folder. Cleanup scans each tool by category and clears old app versions and pasted
  images.
- Conversations are grouped by day, keep the model that wrote each message, and remember
  the reading place.
- OpenCode 2 logins, z.ai keys from the Z Code app, and other signed-in tools import
  automatically.
- Pages stay loaded, so page switches are instant. The wheel scrolls a page from any
  point, and pages stay still while scrolling. The window is 1200 pt wide, disabled
  buttons are dimmed, and light mode uses one solid page color.
- A restarted CLI keeps its options.

Switch 3.4 adds every usage provider from OpenUsage and CodexBar that works without
the macOS Keychain or browser cookie stores, about 95 in total, and gives each one the
quick account switch.

- Command-line tools such as Gemini CLI, Antigravity CLI, Cursor, GitHub Copilot, Kiro,
  Kimi Code, Kilo, Codebuff, Devin, OpenCode Go, Ollama, and Vertex AI switch by
  swapping only their login file, JSON entry, or database rows. Conversations and
  settings stay. The previous login is saved first and the replaced bytes are backed up.
- API and plan providers such as OpenRouter, z.ai, DeepSeek, MiniMax, Mistral, Groq,
  OpenAI, AWS Bedrock, Warp, and Factory save a key or pasted session per account.
- Grok Build and Claude Code now show usage. Claude Code profiles share one history in
  `~/.claude`, and an optional setting makes a plain `claude` command use the selected
  account.
- Usage pages and menu cards show reset countdowns and a pace color that warns before a
  window runs out. Optional notifications, provider incident dots, and a setting to hide
  email addresses are new.
- The terminal adds `switch usage --json`, `switch guard`, `switch add`, and
  `switch import`.

Hooks, the plugin engine, browser cookie import, widgets, sync, and telemetry from those
apps are left out on purpose.

Switch 3.7 redraws the window in a macOS Sequoia style. The Overview shows the focused
account, an accounts table, current limits, recent activity with an estimated cost, and
backup status. Every page uses the same aligned cards and tables. The search field is in
the top bar on Command-K, and clicking an account in the menu bar popover switches to it.

Switch 3.5 closes the gaps a field-by-field comparison with OpenUsage and CodexBar found:

- Claude Code shows the 5-hour session, weekly, and per-model weekly limits, the plan,
  and the usage credits state. The usage panel is now read from a replayed terminal
  screen, so no row is lost.
- Codex shows plan names such as Pro 200, rate-limit reset credits, credits in dollars,
  Spark and other model windows, team credit pools, and pace. An expired Codex sign-in
  now says Sign in again.
- Every provider shows the extra windows, money, plan, and detail rows the reference
  apps show, and 13 providers draw 30-day charts.
- Reset times can show a countdown or the exact time, a global shortcut opens the menu,
  Add Account marks tools already signed in on this Mac, and usage rows can be hidden.

Download the Mac ZIP, unzip it, and move `Switch.app` to Applications. Switch
requires macOS 14 or later on Apple Silicon.

The terminal interface remains available through the `@smdl/switch` npm package.
