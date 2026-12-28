#!/usr/bin/env bash
set -euo pipefail

binary="$1"
AI_MANAGER_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/switch-logs.XXXXXX")"
export AI_MANAGER_ROOT
trap 'rm -rf "$AI_MANAGER_ROOT"' EXIT
log="$AI_MANAGER_ROOT/application-support/logs/events.jsonl"
[[ "$("$binary" logs --path)" == "$log" ]]
[[ "$("$binary" logs)" == "No events yet: $log" ]]
mkdir -p "$(dirname "$log")"
seq 60 >"$log"
[[ "$("$binary" logs)" == "$(tail -50 "$log")" ]]
[[ "$("$binary" logs 2)" == $'59\n60' ]]
[[ "$("$binary" logs 61)" == "$(cat "$log")" ]]
[[ "$("$binary" logs 2 --path)" == "$log" ]]
[[ "$("$binary" logs --path 2)" == "$log" ]]

reject_logs() {
  if "$binary" logs "$@" >"$AI_MANAGER_ROOT/out" 2>"$AI_MANAGER_ROOT/err" ||
    [[ -s "$AI_MANAGER_ROOT/out" || "$(cat "$AI_MANAGER_ROOT/err")" != 'Error: Usage: ai-manager logs [lines] [--path]' ]]; then
    printf 'Expected a usage error and empty stdout for logs %s\n' "$*" >&2
    exit 1
  fi
}
for value in -1 0 bogus 1.5 999999999999999999999 --bogus -x -- ''; do
  reject_logs "$value"
  reject_logs --path "$value"
  reject_logs "$value" --path
done
reject_logs 2 5
reject_logs 2 --path 5
reject_logs --path --path
reject_logs 2 --bogus
reject_logs -- 2
reject_logs --mode bogus
reject_logs --path --mode bogus
reject_logs --mode full
reject_logs --keep-saved --use-login
reject_logs 2 --use-login --use-login --path
reject_logs --path --keep-saved --keep-saved
reject_logs --json
reject_logs --yes
printf '%s\n' 'CLI logs checks passed.'
