# Contributing to Skein

Skein is **pre-1.0** at v0.5.0 (Runtime Contract & Dogfood, shipped 2026-07-02; see the [roadmap](docs/ROADMAP.md)). The spec surface is **frozen at the v1.0.0-rc.5 gate** (Wave F/#332) with executable drift gates — the frozen vectors under `conformance/freeze/` plus the registry drift tests — and changes only for release-blocking defects until GA, which follows after the rc soaks and is **not imminent**. Please report anything that contradicts the spec or docs. This page covers the
workflow; for environment setup, building, and running tests, see the
[development guide](https://kormie.github.io/Skein/contributing/development/).

## Ground rules

- **TDD is mandatory.** Tests land with (or before) the implementation — unit tests for every
  public function, property tests (StreamData/PropCheck) where the input space is wide.
- **One way to do things.** Before proposing a language feature, check the
  [spec](docs/SKEIN_SPEC.md) for an existing way to do it.
- **Errors are structured.** Compiler errors must be JSON-serializable with `fix_hint` and
  `fix_code` — that's a core feature, not polish.
- Run `mix format` and `mix test` before pushing. CI enforces formatting,
  `--warnings-as-errors` compilation, and the full suite.

## Things that will trip you up

Running things:

- `mix test apps/skein_lsp` from the root runs nothing and exits 0. Name the test folder:
  `mix test apps/skein_lsp/test/`.
- Flags for the `mix skein.*` commands go after `--`, or Mix reads them itself:
  `mix skein.test -- --json my_project`.

Tests:

- Loading a module name for the third time kills every process that still runs the first
  version. A test file with `async: true` that calls compiled Skein code needs module names
  that no other file uses.
- Queues, topics, schedules and timers are one global process each. Call `reset_all/0`
  before each test as well as after it, because another file may have left something behind.
- Never pick a random port for a test server. Bind port 0 and read the port back
  (`Skein.Runtime.TestPorts` in the runtime's `test_helper.exs`).
- Drive cron tests with `Schedule.tick_at/1` and a cron tied to a past date, so that the real
  clock cannot fire them too.
- Compiled Skein modules have no `module_info/1`. Use `:erlang.get_module_info/2`.
- The programs in section 8 of the spec are copied into `spec_examples_test.exs`. Change both.

Compiler and runtime:

- An ETS table dies with the process that created it. Create named tables with
  `Skein.Runtime.EtsTables.ensure_table/2`, never with `:ets.new` in a request or a test.
- `idempotent(key)` skips repeated work by throwing `{:idempotent_skip}`. Code that runs
  a handler body has to catch it.
- A string in a Core Erlang pattern must be built with `:cerl.c_binary`. A plain literal
  crashes the Erlang compiler.
- `after` is a reserved word in Elixir. Call the timer as
  `apply(Skein.Runtime.Timer, :after, [...])`.
- A new diagnostic code also goes into section 7 of the spec, `compiler/errors.md` on the docs
  site and `conformance/freeze/diagnostics.json`. Tests compare the three.
- `skein new` and `skein mcp` carry copies of `reference/agent-primer.md` and
  `docs/SKEIN_SPEC.md`, taken when the CLI is compiled. Editing those files changes the CLI.
- `skein lsp` and `skein mcp` speak their protocol on stdout. Log to stderr.

## Filing issues

Use the issue forms (bug / feature / chore). New issues get the `status/triage` label
automatically; a maintainer then sets priority and milestone and removes the triage label.

| Label family | Meaning |
|---|---|
| `type/*` | `bug`, `feature`, `chore` |
| `area/*` | `compiler`, `runtime`, `cli`, `docs`, `ci`, `security` |
| `priority/*` | `p0` (drop everything) → `p2` (scheduled) |
| `status/triage` | Awaiting maintainer triage — the default for new issues |

## Milestones

- **v0.4.0 — Truth & Soundness** — shipped 2026-07-02 (Wave A truth reset + Wave B analyzer/codegen
  soundness, B1–B6, source-verified — plus the Wave B residue, all closed).
- **v0.5.0 — Runtime Contract & Dogfood** — shipped 2026-07-02 (Wave C
  effect-ABI/structured-error/schema/store/EventStore honesty, C1–C6 + supervisor wiring #325;
  Wave D continuous dogfood gate).
- **v1.0.0-rc.5 — True release candidate** — the next active gate; cut only when every 1.0 blocker
  is green; no feature work. (Renamed from v1.0.0-rc.2: tags rc.2–rc.4 exist from the pre-reset
  June train, so the next RC tag is rc.5. The conditional v0.6.0 canonical-substrate milestone was
  retired 2026-07-02 when #300 resolved as Alternative B — the substrate items live in v1.1.)
- **v1.0.0 Release** — GA, after rc.5 soaks (not imminent).
- **v1.1: Hardening & Language** / **v1.2: Interop & Agent Workflows** / **Future: Platform** —
  the post-1.0 backlog, in priority order.
- **v0.1 Alpha Release**, **v0.2 Beta Release**, and **v1.0.0-rc Release** — closed; they gated
  taking the repo public, the post-alpha hardening wave, and tagging v1.0.0-rc.1.

Milestones are defined in [`.github/milestones.json`](.github/milestones.json) and synced by a
workflow — edit that file rather than creating milestones by hand.

[`docs/ROADMAP.md`](docs/ROADMAP.md) is the canonical prioritized work list; every active
roadmap item links its tracking issue. If you change an item's scope, update both.

## Pull requests

- Branch from `main`; name branches `<topic>/<short-description>` (e.g. `compiler/named-args`).
- Commit messages: `[component] description` (e.g. `[parser] accept named arguments in calls`).
- One roadmap item / issue per PR. Reference it with `Closes #NN`.
- Update `docs/SKEIN_SPEC.md`, `docs/ARCHITECTURE.md`, and the docs site when behavior changes.

## Releases

A release is a PR that bumps `version` in `mix.exs` + `apps/skein_cli/mix.exs` and dates the
`CHANGELOG.md` section. Merging it with green CI auto-tags `v<version>`, builds the binary
matrix, and publishes the GitHub Release (`release.yml` → `build.yml`); there is no manual
tag step.

Before merging a bump PR, dispatch the **Release Readiness** workflow (Actions → Release
Readiness) with the intended version for a full dry run — tests, the release gates, real
binaries for all targets, a CLI smoke test against the built binary, and the docs build —
without creating any tag or release. `bash scripts/check-release.sh` runs the release gates
alone, on your machine.

What a version number is allowed to change — stability classes for every
public surface, release cadence, and the deprecation policy — is defined in
[docs/STABILITY.md](docs/STABILITY.md). Check it before merging anything that
touches public surface.

## License

By contributing to Skein, you agree that your contributions will be licensed
under the [MIT License](LICENSE).
