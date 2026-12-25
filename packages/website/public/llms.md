# Switch

Native Swift and SwiftUI macOS menu bar app and terminal CLI for viewing AI coding tool usage limits and reset times, and switching between work and personal logins locally on your Mac.

- Price: Free and open source (MIT License)
- Platform: macOS 14 Sonoma or later (Apple silicon)
- Publisher: samhq (Suraj Mandal)
- Website: https://switch.samhq.app/
- Source code: https://github.com/samhqapp/switch

## Install on macOS

- Homebrew cask: `brew install --cask samhqapp/tap/switch`
- Direct DMG download: https://github.com/samhqapp/switch/releases/download/v3.15.2/Switch-v3.15.2-mac-arm64.dmg
- Direct ZIP download: https://github.com/samhqapp/switch/releases/download/v3.15.2/Switch-v3.15.2-mac-arm64.zip
- Terminal installer (app + CLI): `curl -fsSL https://raw.githubusercontent.com/samhqapp/switch/master/install.sh | sh`
- Terminal CLI via npm: `npx --yes @samhq/switch` or `npm install --global @samhq/switch@latest`

Install each coding tool separately before adding its login to Switch.

## Supported coding tools and providers (78 total)

### Account switching and live usage

- **Claude Code**: Separate account profiles with shared local conversations and settings; shows 5-hour session, weekly, and per-model usage windows with reset countdowns; supports launches through Switch and optional terminal integration for plain `claude` commands.
- **Codex CLI**: Replaces `~/.codex/auth.json` after backing up the outgoing login; shows session and weekly quota windows with reset times; reopen active sessions to use the new login.
- **Droid (Factory)**: Replaces auth files and updates eligible local conversations so session IDs and message bodies remain intact; shows usage windows and reset times.
- **Grok Build**: Replaces `~/.grok/auth.json`, which the CLI reloads before its next API call; shows usage windows and local spend.
- **Gemini CLI**: Replaces `~/.gemini/oauth_creds.json` and `~/.gemini/google_accounts.json`; shows per-model quota windows and reset times.
- **Cursor**: Switches Cursor editor auth entries (separate from Cursor CLI; quit Cursor before switching); shows plan usage and spend.
- **GitHub Copilot**: Switches `~/.config/github-copilot/apps.json`; shows monthly quota windows.
- **Kimi Code**: Switches `~/.kimi-code/credentials/kimi-code.json`; shows rate and quota windows.
- **Kiro**: Switches Kiro token and profile state; shows monthly, bonus, and overage credits.
- **Additional file-backed tools**: Vertex AI, Antigravity CLI, Codebuff, Kilo, OpenCode Go, Devin, Ollama, and Muse Code.

### Usage checks (API-key and session providers)

Supports live usage and spend checks across 78 total tools and providers, including OpenRouter, DeepSeek, AWS Bedrock, Azure OpenAI, xAI, Windsurf, Amp, JetBrains AI, Warp, Vercel AI Gateway, Groq, Hugging Face, MiniMax, z.ai / GLM, Fireworks, DeepInfra, Poe, LiteLLM, ElevenLabs, Tavily, Exa, Deepgram, and more.

## Local-first privacy and security

- **Local storage only**: Saved logins live in private user-only folders on your Mac (`0700`/`0600`). There is no Switch account, no cloud sync, and no proxy or router between your Mac and your AI providers.
- **Backup before every switch**: Switch saves the outgoing login and backs up replaced files before writing the next login, with recovery records if a switch is interrupted.
- **No browser cookie scraping**: Switch never reads browser cookie stores. Providers that need a browser session accept a value you paste.
- **Minimal macOS permissions**: Switch does not request Full Disk Access, Accessibility, or Automation permissions. Only Droid (Factory CLI) reads its single file-encryption key from the login Keychain, and only after you click.
- **Privacy mode**: Replace real email addresses with stable aliases when sharing your screen.
- **Apple signed and notarized**: Every release is signed, notarized by Apple, and published with SHA-256 checksums.

## Native macOS footprint

- Native Swift and SwiftUI app with no Electron or web views.
- Measured on Apple silicon: ~0.1% CPU between checks, under 1 second per refresh, 0.6% CPU averaged over a day (Switch 3.8.2), and ~68 MB memory when idle (Switch 3.15.1).

## Pages and links

- [Home](https://switch.samhq.app/)
- [Supported tools and providers](https://switch.samhq.app/tools/)
- [Install and troubleshooting guide](https://switch.samhq.app/guide/)
- [About Switch](https://switch.samhq.app/about/)
- [Patch notes](https://switch.samhq.app/patchnotes)
- [Privacy policy](https://switch.samhq.app/privacy/)
- [Security](https://switch.samhq.app/security/)
- [Terms of use](https://switch.samhq.app/terms/)
- [GitHub repository](https://github.com/samhqapp/switch)
- [Forum](https://forum.samhq.app/)
