# Security policy

Switch provides a native Mac account-manager GUI and shared core and
terminal tools for macOS. It does not provide a proxy, provider
router, hosted service, or OAuth implementation.

## Report a vulnerability

Do not open a public issue for a vulnerability. Do not include credentials,
tokens, transcripts, private settings, or unredacted logs in a report. Use
GitHub private vulnerability reporting and include the affected commit,
operating system and architecture, reproduction steps, and security effect.

For other defects, post on the [forum](https://forum.samhq.app/) or email
[support@samhq.app](mailto:support@samhq.app). Use synthetic homes and redact
account identities, tokens, auth files, transcripts, and private paths.

## Security boundaries

- Credentials stay in Codex-compatible private files.
- App metadata contains no raw credential bytes.
- The app reads one login Keychain item: the Droid (Factory CLI) file key. A Keychain prompt can show only after your click.
  No other code touches the Keychain; `scripts/check-source-rules.sh` enforces this.
- Discovery does not make network calls or execute imported hooks.
- Imported commands and plugins are preserved only as data.
- User-selected paths are inspected with bounded file operations.
- Staging, backups, and account homes use private permissions.
- Source data remains unchanged after a successful import.
- Failed mutations retain a usable prior state and a recovery record.

The app does not request Full Disk Access, Accessibility, Automation, or
network access merely to inspect a selected Codex home.
