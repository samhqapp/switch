#!/usr/bin/env bash
# Source rules that used to live as prose in the specs. Each rule says what to do instead.
# Usage: check-source-rules.sh [repo-root] | --self-test
set -euo pipefail

# rule [-i] <name> <pattern> <fix> [allowed file suffix...]: fail when <pattern> appears in a Swift source
# file under packages/*/Sources whose path does not end with an allowed suffix.
rule() {
  local grep_flags=-rElI
  if [[ $1 == -i ]]; then grep_flags+=i; shift; fi
  local name=$1 pattern=$2 fix=$3; shift 3
  local hits file allowed ok bad=0
  hits=$(grep "$grep_flags" --include='*.swift' -e "$pattern" "$root"/packages/*/Sources 2>/dev/null || true)
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    ok=0
    for allowed in "$@"; do [[ "$file" == *"$allowed" ]] && ok=1; done
    if (( ! ok )); then
      printf 'source rule "%s": %s\n  -> %s\n' "$name" "${file#"$root"/}" "$fix" >&2
      bad=1
    fi
  done <<<"$hits"
  return $bad
}

check() {
  root=$1
  local failed=0
  rule mac-only '#(if|elseif).*os\((Linux|Windows)\)' \
    'Switch is Mac only. Delete the branch; Git history keeps the old port.' || failed=1
  rule network-allowlist 'URLSession' \
    'Only provider and pricing reads go online. Route the call through ProviderKit, or add the file here with a reason.' \
    Providers/ProviderKit.swift CodexAPIPricing.swift || failed=1
  rule keychain-droid-only 'SecItem' \
    'Only the Droid login reader may read the Keychain. Read credentials from the tool files instead.' \
    DroidLoginReader.swift || failed=1
  rule keychain-read-only 'SecItem(Add|Update|Delete)' \
    'Leave Keychain items to the provider. Keep the Droid key in memory and use private files for saved logins.' || failed=1
  local create_table='CREATE[[:blank:]]+(TEMP(ORARY)?[[:blank:]]+)?TABLE[[:blank:]]+(IF[[:blank:]]+NOT[[:blank:]]+EXISTS[[:blank:]]+)?'
  local auth_table='[]["`]?([[:alnum:]]+_)*((auth(entication)?|credentials?|passwords?|secrets?|api_keys?|access_tokens?|refresh_tokens?)(_[[:alnum:]_]+)?|tokens?)'
  rule -i no-auth-tables "$create_table$auth_table"'($|[]["`([:blank:]])' \
    'Store authentication in private credential files. Use SQLite for non-authentication data such as token counts.' || failed=1
  rule no-liquid-glass 'glassEffect' \
    'Switch uses the Sequoia look with no Liquid Glass. Use the shared card and material styles.' || failed=1
  rule no-cookie-or-js-scraping 'QuickJS|HTTPCookieStorage' \
    'Providers never read browser cookies or run page scripts. Use the tool login file or an API key.' || failed=1
  rule -i cookie-header-cursor-only '"Cookie"[[:blank:]]*:|forHTTPHeaderField:[[:blank:]]*"Cookie"' \
    'Use the tool login file or an API key. Only the Cursor adapter may build a Cookie header from the native login.' \
    Providers/IDE/ProviderCursor.swift || failed=1
  rule privacy-raw-account-text '(^|[^[:alnum:]_])Text[[:blank:]]*\([[:blank:]]*(verbatim:[[:blank:]]*)?([[:alnum:]_]+\??\.)+(email|emailAddress|identity\??\.(label|name))([^[:alnum:]_]|$)' \
    'Format account names and emails with PrivacyText.label before displaying them in Text.' || failed=1
  rule clipboard-allowlist 'NSPasteboard' \
    'Copy only from the two user copy actions, so Preview mode never touches the real clipboard.' \
    MenuBarPopover.swift AccountViewModel+AccountActions.swift || failed=1
  # A direct call only: menus keep the native #selector(NSApplication.terminate(_:)) with target AppQuit.shared
  # (the GUI contract checks that target).
  rule quit-closes-sheets 'NSApp(lication\.shared)?\.terminate\(' \
    'An open sheet blocks a plain terminate, so Quit does nothing. Call AppQuit.shared.terminate(_:) instead.' \
    AppQuit.swift || failed=1
  return $failed
}

if [[ "${1:-}" == --self-test ]]; then
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  src=$tmp/packages/core/Sources/Core
  mkdir -p "$src/Providers/IDE"
  printf 'let session = URLSession.shared\n' >"$src/Providers/ProviderKit.swift"
  printf 'import Foundation\n' >"$src/Clean.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: a clean tree failed' >&2; exit 1; }
  printf '#if canImport(Glibc) || os(Linux)\nlet x = 1\n#endif\n' >"$src/Port.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: #if os(Linux) passed' >&2; exit 1; fi
  rm "$src/Port.swift"
  printf 'let s = URLSession.shared\n' >"$src/Other.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: URLSession outside the allowlist passed' >&2; exit 1; fi
  rm "$src/Other.swift"
  printf 'SecItemCopyMatching(query, &result)\n' >"$src/DroidLoginReader.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: Droid Keychain read failed' >&2; exit 1; }
  printf 'SecItemUpdate(query, attributes)\n' >"$src/DroidLoginReader.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: Droid Keychain write passed' >&2; exit 1; fi
  printf 'SecItemCopyMatching(query, &result)\n' >"$src/DroidLoginReader.swift"
  printf 'let sql = "CREATE TABLE IF NOT EXISTS token_usage(input INTEGER)"\n' >"$src/Schema.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: numeric token table failed' >&2; exit 1; }
  printf 'let sql = "create table if not exists [Account_Credentials](value TEXT)"\n' >"$src/Schema.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: credential table passed' >&2; exit 1; fi
  printf 'let sql = "CREATE TABLE IF NOT EXISTS token_usage(input INTEGER)"\n' >"$src/Schema.swift"
  printf 'let headers = ["Cookie": session.cookie]\n' >"$src/Providers/IDE/ProviderCursor.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: Cursor session header failed' >&2; exit 1; }
  printf 'let headers = ["Cookie": session.cookie]\n' >"$src/Clean.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: Cookie header outside Cursor passed' >&2; exit 1; fi
  printf 'Text(PrivacyText.label(account.identity, settings))\n' >"$src/Clean.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: privacy-formatted account name failed' >&2; exit 1; }
  printf 'Text(account.identity.label ?? "Account")\n' >"$src/Clean.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: raw account label passed' >&2; exit 1; fi
  printf 'import Foundation\n' >"$src/Clean.swift"
  printf 'NSApp.terminate(nil)\n' >"$src/AppQuit.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: terminate inside AppQuit failed' >&2; exit 1; }
  printf 'let q = #selector(NSApplication.terminate(_:))\n' >"$src/Menu.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: the native terminate selector failed' >&2; exit 1; }
  printf 'NSApplication.shared.terminate(nil)\n' >"$src/Menu.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: terminate outside AppQuit passed' >&2; exit 1; fi
  echo 'source rules self-test passed'
  exit 0
fi

check "${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
