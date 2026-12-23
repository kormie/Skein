---
title: Stability and versions
description: Skein is an experiment and promises nothing. Which versions exist, what the snapshot tests are for, and what a 1.0 would need.
---

Skein is an experiment. Nothing in it is frozen or promised. The language, the commands and
every file format can change in any release, without a warning first. Do not use it in
production.

## What you can get today

- **`main`** has the newest code. The specification and all the documentation describe `main`.
- **v0.5.0**, from July 2026, is the last full release at the time of writing (December 2026).
  The install script always gives you the last full release.
- **v1.0.0-rc.5** came out just after it and is a prerelease. The install script skips
  prereleases. The name comes from a plan that was dropped. It does not mean that 1.0 is near.

`main` is ahead of both, so an installed `skein` can lack something that you read about here.
The [changelog](https://github.com/kormie/Skein/blob/main/CHANGELOG.md) says what each version changed, and the
[releases page](https://github.com/kormie/Skein/releases) has them all. A build from `main`
prints the number of the last tag, although its code is newer.

## Snapshots of the public surface

`conformance/freeze/` holds snapshots of what other people and programs can see: the keywords,
the error codes, the signature of every effect (a call that reaches outside the program, such
as `http.get`), the JSON Schemas made from types, the help text, and the versions of the
`--json` output. Two test files hold their snapshots themselves: `metadata_freeze_test.exs` for
the functions that every compiled module has, and `event_store_freeze_test.exs` for the shape
of saved events.

A test fails when one of these changes. That is not a promise of stability. It makes sure that
somebody meant the change, and that it shows in the diff.

If you meant it, update the snapshot in the same commit:

```bash
FREEZE_REGEN=1 mix test apps/skein_compiler/test/skein/freeze/ apps/skein_cli/test/cli/cli_surface_freeze_test.exs
git diff conformance/freeze/
```

The first command writes the files and then fails on purpose, so that nobody leaves it switched
on. It writes the help text, the shell completions, the effect signatures and the JSON Schemas.
Edit the other snapshots by hand; the failing test says which one.

## What a version number means

A higher number is newer. That is all. It does not say what still works, so read the changelog
before you upgrade.

## Before there can be a 1.0

- People who did not write Skein have built something with it, and their problems have changed
  the language.
- The gaps that can lose work or do it twice are closed. The [roadmap](/Skein/roadmap/overview/) lists them.
- The open design questions on that page have answers.
- Someone is ready to keep old programs working, and has written down for how long.

There is no date for any of this.
