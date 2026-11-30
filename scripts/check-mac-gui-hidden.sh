#!/usr/bin/env bash
# Checks never show a window, a sheet, or the app on the owner's screen. Check code orders windows in and
# activates the app only through packages/mac-gui/Tests/HiddenHarness.swift, and every check entry point
# (an @main that uses AppKit or SwiftUI) calls HiddenHarness.install() before it opens anything.
# Usage: check-mac-gui-hidden.sh [folder ...]   (default: packages/mac-gui/Tests packages/mac-gui/UnitTests)
#        check-mac-gui-hidden.sh --self-test

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pattern='\b(orderFront|orderBack|orderFrontRegardless|makeKeyAndOrderFront|orderWindow|beginSheet|beginCriticalSheet|makeKey)\(|\bNSApp(lication\.shared)?\.activate\(|\.activate\((ignoringOtherApps|options):|\brunModal\((for:|\))'

if [[ "${1:-}" == "--self-test" ]]; then
  dir="$(mktemp -d)"
  trap 'rm -rf "$dir"' EXIT
  mkdir -p "$dir/order" "$dir/entry" "$dir/good"
  printf '%s\n' 'func show(_ w: NSWindow) { w.alphaValue = 0; w.orderFrontRegardless() }' > "$dir/order/Check.swift"
  printf '%s\n' 'import AppKit' '@main enum Check { static func main() { _ = NSWindow() } }' > "$dir/entry/Check.swift"
  printf '%s\n' 'import AppKit' '@main enum Check { static func main() { HiddenHarness.install(); HiddenHarness.orderIn(NSWindow()) } }' \
    > "$dir/good/Check.swift"
  printf '%s\n' 'func hook(_ w: NSWindow) { w.orderFrontRegardless() }' > "$dir/good/HiddenHarness.swift"
  if bash "$0" "$dir/order" 2>/dev/null; then echo 'FAIL: orderFrontRegardless outside HiddenHarness passed' >&2; exit 1; fi
  if bash "$0" "$dir/entry" 2>/dev/null; then echo 'FAIL: an AppKit @main without HiddenHarness.install() passed' >&2; exit 1; fi
  bash "$0" "$dir/good" || { echo 'FAIL: a check that uses HiddenHarness failed' >&2; exit 1; }
  echo 'check-mac-gui-hidden self-test passed'
  exit 0
fi

folders=("$@")
if (( ${#folders[@]} == 0 )); then
  source "$repo_root/scripts/gate-stamp.sh"
  gate_begin hidden
  folders=("$repo_root/packages/mac-gui/Tests" "$repo_root/packages/mac-gui/UnitTests")
fi
status=0
if rg -n "$pattern" "${folders[@]}" --glob '*.swift' --glob '!HiddenHarness.swift'; then
  printf '%s\n' 'MAC_GUI_HIDDEN_FAIL check code orders a window in or activates the app: use HiddenHarness.orderIn(_:) or HiddenHarness.activate(), so nothing shows on the screen' >&2
  status=1
fi
while IFS= read -r file; do
  if rg -q '^import (AppKit|SwiftUI)' "$file" && ! rg -q 'HiddenHarness\.install\(\)' "$file"; then
    printf '%s\n' "$file" >&2
    printf '%s\n' 'MAC_GUI_HIDDEN_FAIL a check entry point uses AppKit without HiddenHarness.install(): call it first in main, so no window it opens can show' >&2
    status=1
  fi
done < <(rg -l '^\s*@main\b' "${folders[@]}" --glob '*.swift' || true)
if (( status == 0 )) && declare -F gate_pass >/dev/null; then gate_pass; fi
exit "$status"
