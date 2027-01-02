---
name: release
description: >-
  Prepares and publishes a Seam release: updates Changelog.md, verifies the
  compiler and release build (including embedded changelog), tags vX.Y.Z, and
  triggers the CI release workflow. Use when asked to cut, prepare, or publish
  a release.
---

# Release

Every Seam release must carry a changelog in `Changelog.md`. A release build embeds `Changelog.md` into the `seam` binary so users can read it with `seam changelog`, copies `Changelog.md` into the release archive, and uses the matching `## vX.Y.Z` section for the GitHub release notes.

## 1. Check repository state

Confirm the working tree is clean on `master` and up to date with `origin/master`:

```powershell
git status
git fetch origin --tags
git log --oneline origin/master..HEAD
```

Stop if there are uncommitted changes or if the branch is not `master`.

## 2. Choose the release version

Inspect the latest tag and all commits since that tag:

```powershell
$last = git tag --sort=-v:refname | Select-Object -First 1
git log --oneline "$last..HEAD"
```

Pick the next semantic version `v<major>.<minor>.<patch>`. If the user did not specify the version, propose one based on the commits and confirm before tagging.

## 3. Update Changelog.md

Edit `Changelog.md` at the repository root:

- Move items from `## Unreleased` and add any unrecorded user-visible changes since `$last` into a new section `## vX.Y.Z (YYYY-MM-DD)` directly below `## Unreleased`.
- Leave `## Unreleased` empty for subsequent work.
- Write entries in ASD-STE100 Simplified Technical English without em dashes.
- Keep the exact heading prefix `## vX.Y.Z` (the CI release job extracts the section that starts with `## $GITHUB_REF_NAME` and fails if it is missing or empty).

## 4. Verify the compiler and release binary

Run the `verify` skill (stage 1 build, compiler unit tests, `test-suite`, `check examples`, stage 2 self-build, and `wsl-linux-test` if ABI, layout, linking, runtime, `Thread`, or atomics changed).

Then build a release binary and verify both `version` and `changelog`:

```powershell
build/stage2/seam.exe build compiler/Build.sm - release version=vX.Y.Z out=build/release
build/release/seam.exe version
build/release/seam.exe changelog
```

Confirm that:
- `seam version` prints `seam vX.Y.Z (...)`.
- `seam changelog` prints `Changelog.md` including the `## vX.Y.Z` section.
- No leak warning appears in debug builds.

## 5. Commit, tag, and push

Commit `Changelog.md` (and any release documentation updates) on `master`:

```powershell
git add Changelog.md
git commit -m "Release vX.Y.Z"
git tag vX.Y.Z
```

Ask the user for confirmation before pushing, because pushing a `v*` tag starts the CI release workflow and publishes the GitHub release:

```powershell
git push origin master vX.Y.Z
```

## 6. Confirm CI release

The `v*` tag triggers `.github/workflows/ci.yml`:
- Builds and tests Windows x64 and Linux x64 packages with `Changelog.md` embedded in `seam` and included in the archive.
- Publishes the GitHub release with the `## vX.Y.Z` section from `Changelog.md`.
