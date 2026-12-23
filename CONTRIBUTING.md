# Contributing to Skein

Skein is an experiment. Nothing in it is frozen, so a pull request may change the language, and
your own programs may break with the next one. [Stability and versions](docs/STABILITY.md) says
what to expect. The [roadmap](docs/ROADMAP.md) lists the known gaps and the open questions.

## Build and test

You need Git, Erlang/OTP 28 and Elixir 1.19. With [mise](https://mise.jdx.dev), `mise install`
gets the versions in `.mise.toml`.

```bash
git clone https://github.com/kormie/Skein.git
cd Skein
mix deps.get
mix test
```

The whole suite takes a minute or two. To run one file, use
`mix test apps/skein_compiler/test/skein/lexer_test.exs`.
In a checkout, `mix skein.compile`, `skein.new`, `skein.build`, `skein.test`, `skein.run` and
`skein.trace` do what the `skein` command does.

| Folder | What it is |
|---|---|
| `apps/skein_compiler` | Source text to BEAM code |
| `apps/skein_runtime` | What compiled programs call: agents, HTTP, models, storage, the event log |
| `apps/skein_cli` | The `skein` command |
| `apps/skein_lsp`, `editors/vscode` | The language server and the VS Code extension |
| `conformance` | Snapshots of the public surface, two larger programs, benchmark recordings |

The [development guide](https://kormie.github.io/Skein/contributing/development/) says more about
each part. [CLAUDE.md](CLAUDE.md) has the same rules in short form, for coding agents.

## Report a bug

Use the [bug form](https://github.com/kormie/Skein/issues/new?template=bug_report.yml). The most
useful report is a small program, the command you ran, and all of its output. A program that
compiles and then breaks a rule that the documents promise is a bug. So is a sentence in the
documents that is not true. Report a security problem [in private](SECURITY.md).

## Propose a change

For a fix, open a pull request. For a change to the language, open an
[issue](https://github.com/kormie/Skein/issues/new?template=feature_request.yml) first and show the
program that you want to write. Expect these questions:

- Can Skein do this already? There should be one way to do each thing.
- Can a new type become a JSON Schema? Does a new effect need a capability?
- Is it worth the space? The [specification](docs/SKEIN_SPEC.md) must stay short enough to read
  in one go.

A pull request

- holds one change, on a branch from `main`, with commit messages like
  `[parser] accept named arguments in calls`;
- has a test that fails without the change, and a property test where the input space is wide;
- gives a new compiler error a `fix_hint` that says what to do;
- updates the specification and the documentation that it makes wrong, and adds a line to
  `CHANGELOG.md` under "Unreleased";
- updates a [snapshot](docs/STABILITY.md#snapshots-of-the-public-surface) only for a change that
  you meant;
- leaves the `version:` in every `mix.exs` alone. A new number on `main` publishes a release.

Before you push, run `mix format`, `mix compile --warnings-as-errors` and `mix test`. CI runs the
same three.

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
- A new diagnostic code also goes into section 7 of the spec, `compiler/errors.md` on the docs
  site and `conformance/freeze/diagnostics.json`. Tests compare the three.
- `skein new` and `skein mcp` carry copies of `reference/agent-primer.md` and
  `docs/SKEIN_SPEC.md`, taken when the CLI is compiled. Editing those files changes the CLI.
- `skein lsp` and `skein mcp` speak their protocol on stdout. Log to stderr.

## Releases

The owner makes a release by merging a pull request that changes the version in `mix.exs` and
`apps/skein_cli/mix.exs` and puts a date on the changelog section. `scripts/check-release.sh` checks
both. When CI is green on `main`, a workflow makes the tag, builds the binaries and publishes them.

By contributing, you agree that your work is under the [MIT License](LICENSE).
