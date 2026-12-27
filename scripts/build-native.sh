#!/usr/bin/env bash

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf '%s\n' 'Switch requires macOS.' >&2
  exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_path="${AI_MANAGER_BUILD_PATH:-/private/tmp/ai-manager-build}"
configuration="${AI_MANAGER_CONFIGURATION:-release}"
version="${AI_MANAGER_VERSION:-0.1.0}"
debug_info_format="${AI_MANAGER_DEBUG_INFO_FORMAT:-}"

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'Unsupported version: %s (expected MAJOR.MINOR.PATCH)\n' "$version" >&2
  exit 2
fi

if [[ -n "$debug_info_format" ]]; then
  case "$debug_info_format" in
    dwarf|codeview|none) ;;
    *)
      printf 'Unsupported debug information format: %s (expected dwarf, codeview, or none)\n' "$debug_info_format" >&2
      exit 2
      ;;
  esac
fi

bash "$repo_root/scripts/check-mac-gui-permissions.sh" --self-test
bash "$repo_root/scripts/check-mac-gui-permissions.sh"

export CLANG_MODULE_CACHE_PATH="$build_path/module-cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$build_path/module-cache/swiftpm"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

case "$configuration" in
  debug|release) ;;
  *)
    printf 'Unsupported Swift build configuration: %s\n' "$configuration" >&2
    exit 2
    ;;
esac

swift_build() {
  if [[ -n "$debug_info_format" ]]; then
    swift build \
      --disable-sandbox \
      --build-path "$build_path" \
      --configuration "$configuration" \
      -debug-info-format "$debug_info_format" \
      "$@"
  else
    swift build \
      --disable-sandbox \
      --build-path "$build_path" \
      --configuration "$configuration" \
      "$@"
  fi
}

swift_build --product AIManager
swift_build --product ai-manager

bin_path="$(swift_build --show-bin-path)"

# Swift Build combines the C objects. Older SwiftPM keeps one per source file.
zstd_objects=("$bin_path/libzstd.o")
if [[ -d "$bin_path/libzstd.build" ]]; then
  zstd_objects=("$bin_path"/libzstd.build/*/*.o)
fi
bash "$repo_root/scripts/check_macos_target.sh" "$bin_path/AIManager" "$bin_path/ai-manager" "${zstd_objects[@]}"

artifact_path="$build_path/artifacts"
package_path="$build_path/package"
app_path="$package_path/Switch.app"

mkdir -p "$artifact_path" "$package_path"
rm -rf "$app_path"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Helpers" "$app_path/Contents/Resources"
chmod 0755 "$artifact_path" "$package_path" "$app_path" "$app_path/Contents" "$app_path/Contents/MacOS" "$app_path/Contents/Helpers" "$app_path/Contents/Resources"

install -m 0755 "$bin_path/ai-manager" "$artifact_path/ai-manager"
install -m 0755 "$bin_path/AIManager" "$app_path/Contents/MacOS/AIManager"
install -m 0644 \
  "$repo_root/packaging/macos/Info.plist" \
  "$app_path/Contents/Info.plist"
ditto "$repo_root/packages/mac-gui/Resources/Icons" "$app_path/Contents/Resources/Icons"
install -m 0644 "$repo_root/LICENSE" "$app_path/Contents/Resources/LICENSE"
# SamPermissions' panel text; Bundle.module looks in Contents/Resources.
ditto "$bin_path/PermissionFlow_PermissionFlow.bundle" \
  "$app_path/Contents/Resources/PermissionFlow_PermissionFlow.bundle"
# Sparkle 2. The app is not sandboxed, so Sparkle's XPC services never ship (CVE-2025-10015 and -10016).
sparkle="$app_path/Contents/Frameworks/Sparkle.framework"
mkdir -p "$app_path/Contents/Frameworks"
ditto "$bin_path/Sparkle.framework" "$sparkle"
rm -rf "$sparkle/XPCServices" "$sparkle/Versions/B/XPCServices"
/usr/bin/install_name_tool -add_rpath @executable_path/../Frameworks "$app_path/Contents/MacOS/AIManager"
install -m 0644 "$repo_root/packages/mac-gui/Resources/Icons/AppIcon.icns" \
  "$app_path/Contents/Resources/AppIcon.icns"
install -m 0644 "$repo_root/packages/mac-gui/Resources/Icons/AppIcon.car" \
  "$app_path/Contents/Resources/Assets.car"

source_revision="unknown"
if source_revision="$(git -C "$repo_root" rev-parse --short=12 HEAD 2>/dev/null)"; then
  :
fi
source_dirty="false"
if [[ -n "$(git -C "$repo_root" status --porcelain --untracked-files=all)" ]]; then
  source_dirty="true"
fi

/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" \
  "$app_path/Contents/Info.plist"
# Sparkle compares this number: major*1000000 + minor*1000 + patch, the build in samhq_backend releases.json.
IFS=. read -r major minor patch <<< "$version"
/usr/bin/plutil -replace CFBundleVersion -string "$((10#$major * 1000000 + 10#$minor * 1000 + 10#$patch))" \
  "$app_path/Contents/Info.plist"
/usr/bin/plutil -replace AIManagerBuildConfiguration -string "$configuration" \
  "$app_path/Contents/Info.plist"
/usr/bin/plutil -replace AIManagerSourceRevision -string "$source_revision" \
  "$app_path/Contents/Info.plist"
/usr/bin/plutil -replace AIManagerSourceDirty -bool "$source_dirty" \
  "$app_path/Contents/Info.plist"
# Public IndieCrumb ingest key for the crash prompt; without it the app shows no prompt.
if [[ -n "${INDIECRUMB_KEY:-}" ]]; then
  /usr/bin/plutil -replace IndieCrumbKey -string "$INDIECRUMB_KEY" \
    "$app_path/Contents/Info.plist"
fi

test_root="${AI_MANAGER_TEST_ROOT:-}"
test_executable="${AI_MANAGER_TEST_CODEX_EXECUTABLE:-}"
if [[ -n "$test_root" || -n "$test_executable" ]]; then
  if [[ "$configuration" != "debug" ]]; then
    printf '%s\n' 'AI_MANAGER_TEST_ROOT and AI_MANAGER_TEST_CODEX_EXECUTABLE require a debug build.' >&2
    exit 2
  fi
  if [[ -z "$test_root" || "$test_root" != /* ]]; then
    printf '%s\n' 'AI_MANAGER_TEST_ROOT must be an absolute path for a debug test bundle.' >&2
    exit 2
  fi
  if [[ -n "$test_executable" && "$test_executable" != /* ]]; then
    printf '%s\n' 'AI_MANAGER_TEST_CODEX_EXECUTABLE must be an absolute path for a debug test bundle.' >&2
    exit 2
  fi
  if ! /usr/bin/plutil -extract LSEnvironment xml1 -o - "$app_path/Contents/Info.plist" >/dev/null 2>&1; then
    /usr/bin/plutil -insert LSEnvironment -xml '<dict/>' "$app_path/Contents/Info.plist"
  fi
  /usr/bin/plutil -replace LSEnvironment.AI_MANAGER_ROOT -string "$test_root" \
    "$app_path/Contents/Info.plist"
  if [[ -n "$test_executable" ]]; then
    /usr/bin/plutil -replace LSEnvironment.AI_MANAGER_CODEX_EXECUTABLE -string "$test_executable" \
      "$app_path/Contents/Info.plist"
  fi
fi

signing_identity="${AI_MANAGER_SIGNING_IDENTITY:-}"
if [[ -n "$signing_identity" ]]; then
  /usr/bin/codesign \
    --force \
    --options runtime \
    --timestamp \
    --sign "$signing_identity" \
    "$artifact_path/ai-manager"
  install -m 0755 "$artifact_path/ai-manager" "$app_path/Contents/Helpers/ai-manager"
  # Inside out: Sparkle's helpers, then the framework, then the app.
  for part in "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"; do
    /usr/bin/codesign --force --options runtime --timestamp --sign "$signing_identity" "$part"
  done
  /usr/bin/codesign \
    --force \
    --options runtime \
    --timestamp \
    --entitlements "$repo_root/packaging/macos/AIManager.entitlements" \
    --sign "$signing_identity" \
    "$app_path"
else
  /usr/bin/codesign --force --sign - "$artifact_path/ai-manager"
  install -m 0755 "$artifact_path/ai-manager" "$app_path/Contents/Helpers/ai-manager"
  for part in "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"; do
    /usr/bin/codesign --force --sign - "$part"
  done
  /usr/bin/codesign \
    --force \
    --entitlements "$repo_root/packaging/macos/AIManager.entitlements" \
    --sign - \
    "$app_path"
fi

/usr/bin/plutil -lint "$app_path/Contents/Info.plist"
/usr/bin/codesign --verify --deep --strict "$app_path"
/usr/bin/codesign --verify --strict "$artifact_path/ai-manager"

printf 'Built %s\n' "$app_path"
printf 'Built %s\n' "$artifact_path/ai-manager"
