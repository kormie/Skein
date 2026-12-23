# CLAUDE.md

Instructions for coding agents that work on Skein. They hold for people too.

## What this is

Skein is a small programming language that compiles to the BEAM, the virtual machine of Erlang.
It is for services in which AI agents do part of the work: agents are state machines, and a
program declares every kind of outside effect it may have. The compiler, the runtime and the
tools are written in Elixir.

It is an experiment. Nothing is frozen or promised, and breaking changes are allowed. Read
`docs/STABILITY.md` for the status and `docs/ROADMAP.md` for the gaps, the open questions and
what was cut. Do not put anything back that was cut, unless you are asked to.

## Where things are

| Path | What is there |
|---|---|
| `apps/skein_compiler/` | The compiler. In `lib/skein/`: `lexer.ex`, `parser.ex`, `ast.ex`, `analyzer.ex` with `analyzer/`, and `codegen/` |
| `apps/skein_runtime/` | What compiled programs call: agents, handlers, HTTP, models, store, memory, the event log |
| `apps/skein_cli/` | The `skein` command, the MCP server and the benchmark |
| `apps/skein_lsp/` | The language server |
| `editors/vscode/` | The VS Code extension. The docs site uses its grammar too |
| `examples/` | Example programs, all compiled and run by tests |
| `conformance/freeze/` | Snapshots of the public surface, see below |
| `conformance/dogfood/` | Two larger Skein programs that CI runs |
| `conformance/writability/` | Recorded runs of the benchmark that asks a model to write Skein |
| `docs/SKEIN_SPEC.md` | The language. It decides when documents disagree |
| `docs/ARCHITECTURE.md` | How the compiler and the runtime are built |
| `docs/design/` | The original design, and later design notes |
| `docs/history/` | Old audits, designs and plans. Never use them as a description of today |
| `docs/site/` | The documentation site (Astro and Starlight) |

Some modules are the only place for what they know. Change them, not a copy:

- `Skein.EffectABI`: every effect, its capability, types and errors. The analyzer, the code
  generator and the tests of the specification read it.
- `Skein.AST.children/1`: the only list of what is inside each syntax node. A new node needs a
  clause there.
- `Skein.Analyzer.Effects`: finds the effects in a piece of a program, for every check that asks.
- `Skein.Runtime.JsonSchema`: checks and decodes all JSON that enters a program.
- `Skein.Runtime.Capability`: the permission rules at run time. The compiler must give the same
  answer.

## Commands

```bash
mix deps.get
mix test                                            # everything
mix test apps/skein_compiler/test/skein/lexer_test.exs
mix format
mix compile --warnings-as-errors

mix skein.compile examples/hello.skein              # check one file
mix skein.test path/to/project
mix skein.run examples/hello_http.skein
mix skein.test -- --json path/to/project            # flags go after --
mix skein.bench                                     # replays the recordings, calls no model

cd docs/site && bun install && bunx astro build     # the site
```

`skein.new`, `skein.build` and `skein.trace` exist too. All of them run the code of the `skein`
command. In a test or in `iex`, `Skein.Compiler.compile_string/1` gives `{:module, module}` or
`{:error, errors}`, and `check_string/1` gives errors and warnings without loading anything.

## Design constraints

A change to the language must keep these.

1. **One way to do things.** Look in the specification first. If there is a way already, do not
   add another.
2. **The specification stays small.** A model must be able to read all of it next to the task it
   works on. The limit is 128K tokens, and it is far below that.
3. **Types make schemas.** Every named type must become a JSON Schema. If a type cannot, think
   again about the type.
4. **An effect needs a capability.** A call that reaches outside the program must be declared
   (`capability http.out("api.example.com")`). That includes the clock and random ids. The
   compiler checks it and the runtime checks it again. A test must be able to replace or replay
   whatever is not deterministic.
5. **Errors are structured.** Every compiler error is a `Skein.Error` that becomes JSON.
   `fix_hint` says in plain words what to do. `fix_code` is Skein code that repairs the program, or
   a template if it has no `edit_kind`. `fix_changes` says if the fix edits the code or the rules
   of the program (a capability or a phase graph). Never suggest a wider permission than the
   program needs.
6. **Agent transitions are checked when compiling.** A `transition(...)` that the phase graph does
   not allow is an error.

If the compiler does not know something, that is an error, not a pass. Do not add a clause that
silently accepts what it does not recognise.

## How to work

- **Test first.** Write the test, see it fail, then fix. Every fix has a test that fails without
  it. Use a property test (StreamData) where there are many possible inputs, and PropCheck for a
  process with state.
- Never skip or weaken a test to get green. If a test expects the wrong thing, correct it and
  say so.
- Make the smallest change that is right. If you find another bug, report it.
- Write plain English in docs, comments and messages. A comment says why. Leave out issue
  numbers, dates and how the code came to be: that is what git is for.
- Never write that something works, is checked or is safe unless you ran it.

Elixir style: `mix format`; `@spec` and `@doc` on public functions, `@moduledoc` on modules;
pattern matching in function heads; `{:ok, value}` or `{:error, errors}` instead of raising for a
mistake of the user; whole words in names, except `ctx`, `opts` and `acc`.

To change the language, go through the stages in order: specification, lexer, parser and AST,
analyzer, code generator, runtime. The language server and the VS Code grammar may need the change
too. So may `docs/site/src/content/docs/reference/agent-primer.md`, which `skein new` copies into
every new project.

**Read "Things that will trip you up" in `CONTRIBUTING.md` before you start.**

## Documents that tests check

- The programs in section 8 of the specification are copied in `spec_examples_test.exs`. Every
  whole module in a `skein` code block, there and on the site, must compile without a warning,
  unless a comment in it names the error it shows.
- The tables in sections 2.3, 6 and 7 of the specification are compared with the code. A new error
  code goes into section 7, `compiler/errors.md` on the site and
  `conformance/freeze/diagnostics.json`.
- `docs/ROADMAP.md` and `docs/STABILITY.md` are on the site too, with the same words. Change both.
- Links between files, pages and headings must lead somewhere.

## Snapshots

`conformance/freeze/` records what others can see: keywords, error codes, effect signatures, JSON
Schemas, the help text. A test fails when one changes, so that a change is on purpose and shows in
the diff. If you meant it, run this, and commit the new snapshot with the change:

```bash
FREEZE_REGEN=1 mix test apps/skein_compiler/test/skein/freeze/ apps/skein_cli/test/cli/cli_surface_freeze_test.exs
```

That run fails on purpose after it wrote the files. `keywords.json`, `diagnostics.json` and
`cli_surface.json` are edited by hand. If you did not mean the change, the code is wrong, not the
snapshot.

## Git and releases

- Branch from `main`: `<topic>/<short-description>`. Never push to `main`.
- Commit messages: `[component] description`, such as `[parser] accept named arguments in calls`.
- Add a line to `CHANGELOG.md` under "Unreleased" for anything that a user can notice. Leave old
  sections alone.
- **Never change `version:` in a `mix.exs`.** On `main`, a new number publishes a release. The owner
  decides when. The steps are in `.claude/skills/bump-version/SKILL.md`.
- Issues have the labels `type/*`, `area/*` and `priority/*`. New ones start with `status/triage`.
