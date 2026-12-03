# Gate stamps: a gate that passed on a clean tree writes a stamp; with GATE_USE_STAMPS=1 the same gate on the
# same commit, clean tree, and same script skips. Source it, call `gate_begin <name>` at the top and
# `gate_pass` at the end. Self-test: bash scripts/gate-stamp.sh --self-test
gate_stamp_dir="${GATE_STAMP_DIR:-$(cd "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --path-format=absolute --git-common-dir)/.." && pwd)/tmp/gate-stamps}"
gate_name=''
gate_key=''

gate_current_key() { # $1 = gate script path; prints nothing for a dirty tree
  local root
  root="$(git -C "$(dirname "$1")" rev-parse --show-toplevel)" || return 0
  [[ -z "$(git -C "$root" status --porcelain --untracked-files=all)" ]] || return 0
  printf '%s %s\n' "$(git -C "$root" rev-parse HEAD)" "$(shasum -a 256 "$1" | cut -d ' ' -f 1)"
}

gate_begin() { # $1 = gate name; exits 0 when the stamp matches and GATE_USE_STAMPS=1
  local stamp
  gate_name="$1"
  gate_script="$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)/$(basename "${BASH_SOURCE[1]}")"
  gate_key="$(gate_current_key "$gate_script")"
  [[ -n "$gate_key" && "${GATE_USE_STAMPS:-0}" == 1 && -f "$gate_stamp_dir/$gate_name" ]] || return 0
  read -r stamp < "$gate_stamp_dir/$gate_name" || return 0
  if [[ "${stamp% *}" == "$gate_key" ]]; then
    printf 'gate %s: passed on %s at %s, skipped\n' "$gate_name" "${gate_key:0:12}" "${stamp##* }"
    exit 0
  fi
}

gate_pass() { # writes the stamp only when the tree is still clean on the same commit
  [[ -n "$gate_key" && "$(gate_current_key "$gate_script")" == "$gate_key" ]] || return 0
  mkdir -p "$gate_stamp_dir"
  printf '%s %s\n' "$gate_key" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$gate_stamp_dir/$gate_name"
}

if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == --self-test ]]; then
  set -euo pipefail
  dir="$(mktemp -d)"
  trap 'rm -rf "$dir"' EXIT
  git -C "$dir" init -q repo
  git -C "$dir/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
  printf 'source %q\ngate_begin demo\necho RAN\ngate_pass\n' "${BASH_SOURCE[0]}" > "$dir/repo/gate.sh"
  git -C "$dir/repo" add gate.sh
  git -C "$dir/repo" -c user.name=t -c user.email=t@t commit -q -m two
  run() { GATE_STAMP_DIR="$dir/stamps" GATE_USE_STAMPS=1 bash "$dir/repo/gate.sh"; }
  [[ "$(run)" == RAN ]] || { echo 'FAIL: first run did not run' >&2; exit 1; }
  [[ "$(run)" == 'gate demo: passed on '*', skipped' ]] || { echo 'FAIL: stamp hit did not skip' >&2; exit 1; }
  git -C "$dir/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m three
  [[ "$(run)" == RAN ]] || { echo 'FAIL: changed commit used an old stamp' >&2; exit 1; }
  touch "$dir/repo/dirty"
  [[ "$(run)" == RAN && "$(run)" == RAN ]] || { echo 'FAIL: dirty tree used or wrote a stamp' >&2; exit 1; }
  echo 'gate-stamp self-test passed'
fi
