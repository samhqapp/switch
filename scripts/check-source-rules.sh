#!/usr/bin/env bash
# Source rules that used to live as prose in the specs. Each rule says what to do instead.
# Usage: check-source-rules.sh [repo-root] | --self-test
set -euo pipefail

# rule <name> <pattern> <fix> [allowed file suffix...]: fail when <pattern> appears in a Swift source
# file under packages/*/Sources whose path does not end with an allowed suffix.
rule() {
  local name=$1 pattern=$2 fix=$3; shift 3
  local hits file allowed ok bad=0
  hits=$(grep -rElI --include='*.swift' -e "$pattern" "$root"/packages/*/Sources 2>/dev/null || true)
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
  rule no-liquid-glass 'glassEffect' \
    'Switch uses the Sequoia look with no Liquid Glass. Use the shared card and material styles.' || failed=1
  rule no-cookie-or-js-scraping 'QuickJS|HTTPCookieStorage' \
    'Providers never read browser cookies or run page scripts. Use the tool login file or an API key.' || failed=1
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
  mkdir -p "$src/Providers"
  printf 'let session = URLSession.shared\n' >"$src/Providers/ProviderKit.swift"
  printf 'import Foundation\n' >"$src/Clean.swift"
  check "$tmp" 2>/dev/null || { echo 'self-test: a clean tree failed' >&2; exit 1; }
  printf '#if canImport(Glibc) || os(Linux)\nlet x = 1\n#endif\n' >"$src/Port.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: #if os(Linux) passed' >&2; exit 1; fi
  rm "$src/Port.swift"
  printf 'let s = URLSession.shared\n' >"$src/Other.swift"
  if check "$tmp" 2>/dev/null; then echo 'self-test: URLSession outside the allowlist passed' >&2; exit 1; fi
  rm "$src/Other.swift"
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
