#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
minimum="$(plutil -extract LSMinimumSystemVersion raw -o - "$repo_root/packaging/macos/Info.plist")"
for binary in "$@"; do
  # The final executable can hide a newer deployment target in a static dependency.
  newest="$(otool -l "$binary" | awk '$1 == "minos" {print $2}' | sort -V | tail -1)"
  if [[ -z "$newest" || "$(printf '%s\n' "$minimum" "$newest" | sort -V | tail -1)" != "$minimum" ]]; then
    printf 'Rebuild %s for macOS %s or earlier (found %s).\n' "$binary" "$minimum" "${newest:-no deployment target}" >&2
    exit 1
  fi
done
