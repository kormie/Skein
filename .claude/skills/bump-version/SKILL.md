---
name: bump-version
description: Cut a new Skein release by bumping the version. Use only when the user asks to release a new version, bump the version, or prepare a release PR (e.g. "bump to 0.1.6", "cut a release", "prepare the next version"). Updates both mix.exs files and the CHANGELOG, runs the release check, and opens the release PR.
allowed-tools: Read, Write, Edit, Bash, Grep, Glob
---

# Bump the Skein release version

Releasing Skein is **"merge one PR that bumps the version."** Merging that PR to
`main` with green CI is what triggers the automated tag + four-target binary
build + GitHub Release (`.github/workflows/release.yml` → `build.yml`). There is
no manual `git tag` step.

So never change a `version:` for any other reason: on `main`, a new number
publishes a release.

This skill prepares that PR and runs the **same check that the release workflow
runs after the merge**, so nothing half-releases. A release changes three files:
the two `mix.exs` files and `CHANGELOG.md`. No page has to change:
`docs/STABILITY.md` names two old versions with their dates, so it stays true.

## Inputs

- **Target version** (e.g. `0.1.6`). If the user didn't specify one, show them
  the current version and the newest tags, propose a number, and confirm it before
  proceeding. No `v` prefix in the files; the tag will be `v<version>`. A number
  with `-`, such as `1.2.0-rc.1`, publishes a prerelease, which the install script
  skips.

## Steps

1. **Confirm the target version.** Read the current version:
   ```bash
   grep -m1 -E '^\s*version:' mix.exs
   ```
   Establish `PREV` (current) and `NEW` (target).

2. **Bump both mix.exs files — they MUST match** (the release job fails if they
   disagree):
   - `mix.exs` (root) → `version: "<NEW>"`
   - `apps/skein_cli/mix.exs` → `version: "<NEW>"`

   Leave the per-app `skein_compiler` / `skein_runtime` / `skein_lsp` versions
   alone — `skein version` and the tag come from the root and `skein_cli`.

3. **Date the CHANGELOG section.** Turn the `## Unreleased` heading into
   `## v<NEW> (YYYY-MM-DD)` with today's date, or add that heading above the
   previous version if there is none. Compare it with the work merged since the
   last release, and add what is missing:
   ```bash
   git log --no-merges "v<PREV>..HEAD" --pretty='- %s'
   ```
   Write for a person who uses Skein: what changed for them, in plain words. Don't
   dump raw commit subjects.

4. **Run the check:**
   ```bash
   bash scripts/check-release.sh
   ```
   It must print `Release check PASSED for v<NEW>`. Fix anything it flags. If it
   prints a `NOTE` that the tag already exists, the version wasn't actually bumped
   — pick a new one.

5. **Branch, commit, push, and open the PR:**
   - Branch: `release/v<NEW>` (or the session's designated branch, if one is
     set — never push straight to `main`).
   - Commit: `[release] v<NEW>`
   - Push with `-u`, then open a PR titled `Release v<NEW>` whose body is the
     new changelog section.

6. **Hand off the last step.** Tell the user: review and merge the PR. On a green
   merge, `release.yml` tags `v<NEW>` and `build.yml` publishes the binaries, the
   VS Code extension, the docs snapshot, and the `llms*.txt` files — automatically.

## Notes

- `release.yml` runs `scripts/check-release.sh` **after** the merge; step 4 is how
  you catch problems **before** it.
- For a full pre-release pass (tests, the release check, real binaries for all
  targets, a CLI smoke test on the built binary, docs + llms*.txt build), dispatch
  the **Release Readiness** workflow (`.github/workflows/release-readiness.yml`)
  on the bump branch or main with `expected_version: <NEW>`. It runs everything
  the post-merge flow will, without tagging or publishing anything.
- Don't create or push the `v<NEW>` tag yourself — the workflow owns tagging. A
  human-pushed tag still works (it triggers `build.yml` directly) but skips the
  check.
