#!/usr/bin/env bash

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf '%s\n' 'Switch requires macOS.' >&2
  exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$repo_root/scripts/gate-stamp.sh"
gate_begin native
bash "$repo_root/scripts/gate-stamp.sh" --self-test
bash "$repo_root/scripts/check-source-rules.sh" --self-test
bash "$repo_root/scripts/check-source-rules.sh" "$repo_root"
build_path="${AI_MANAGER_BUILD_PATH:-/private/tmp/ai-manager-build}"

export CLANG_MODULE_CACHE_PATH="$build_path/module-cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$build_path/module-cache/swiftpm"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

swift package --disable-sandbox dump-package >/dev/null
swift test \
  --disable-sandbox \
  --build-path "$build_path"
bash "$repo_root/scripts/check-icon-assets.sh"
bash "$repo_root/scripts/check-mac-gui-demo.sh"
bash "$repo_root/scripts/check-mac-gui-production.sh"
bash "$repo_root/scripts/check-mac-gui-contract.sh"
bash "$repo_root/scripts/check-mac-gui-single-instance.sh"
git -C "$repo_root" diff --check
gate_pass
