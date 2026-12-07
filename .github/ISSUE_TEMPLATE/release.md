---
name: Release
about: Checklist for one Switch feature or patch release
title: Release X.Y.Z
labels: release
---

Version: X.Y.Z  ·  Milestone: X.Y.Z

## Before the tag

- [ ] Every PR for this release is merged and the milestone is closed
- [ ] Version-bump PR merged. The source version lives in `package.json` and
      `packages/core/Sources/AIManagerCore/BuildInfo.swift` (check with
      `git grep -n '<old version>'`; the app's `Info.plist` version comes from the release script)
- [ ] Notes added to `docs/release-notes.md`
- [ ] Mac gates pass: `scripts/check-native.sh`, `scripts/check-mac-gui-contract.sh`,
      `scripts/check-mac-gui-production.sh`, `scripts/check-mac-gui-lint.sh`
- [ ] CLI checks pass: `scripts/check-npm-tui.sh`, `scripts/check-installer.sh`
- [ ] `scripts/check-release-readiness.sh` passes

## Ship

- [ ] `scripts/release-macos.sh --notarized vX.Y.Z` (or `--xcode`): signed, notarized,
      tag, and GitHub Release with ZIP, DMG, and checksums
- [ ] npm, minor releases (X.Y.0) only, skip for patches: `scripts/prepare-npm-tui.sh`, the owner runs
      `npm publish --access public` (browser 2FA), then `npm view @samhq/switch version`
- [ ] GitHub Release notes copied from `docs/release-notes.md`

## After the tag

- [ ] Pinned public versions updated in a PR: `install.sh`, installer fixtures in
      `scripts/check-installer.sh`, and `packages/website/public/` (`site.js`, `index.html`, download toasts,
      security page). Run `bash scripts/check-installer.sh`.
- [ ] README updated if features or screenshots changed
- [ ] apps.samhq `releases.json` entry for `switch` (repo `samhq_backend`, `docs/clients.md` "Adding an app")
- [ ] Fresh install check: `install.sh` (and on a minor release `npm install -g @samhq/switch`) report X.Y.Z; the installed app runs
