#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_path="${AI_MANAGER_BUILD_PATH:-/private/tmp/ai-manager-build}"
output_path="$build_path/mac-gui-demo-check"

export CLANG_MODULE_CACHE_PATH="$build_path/module-cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$build_path/module-cache/swiftpm"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

source "$repo_root/scripts/mac_gui_model.sh"

swiftc \
  -parse-as-library \
  -D AI_MANAGER_PREVIEW \
  -target "$(uname -m)-apple-macos14.0" \
  "${model_flags[@]}" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/DefaultsChanges.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/BackgroundUsagePreferences.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/ProviderUsageStore.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/ProviderChoices.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/QuotaNotificationLogic.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/BootOnce.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/TokenKind.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/ClaudeActivity.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/MaintenanceStore.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/MaintenanceDemo.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/OverviewDay.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/AccountViewModel.swift" \
  "$repo_root/packages/mac-gui/Sources/AIManagerMacGUI/AccountViewModel+"*.swift \
  "$repo_root/packages/mac-gui/Tests/MockAccountViewModelCheck.swift" \
  -o "$output_path"

"$output_path"
