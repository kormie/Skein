---
title: Quickstart
description: Build and run your first Skein program in about ten minutes.
---

## Install

One command — detects your platform, verifies the SHA-256 against the
release checksums, and installs to `~/.local/bin` (no root):

```bash
curl -fsSL https://kormie.github.io/Skein/install.sh | sh

skein version
```

This installs the last release. This site describes the `main` branch, which is
usually newer, so a step below may work differently for you or not at all. To
follow every step, [build `skein` from source](/Skein/contributing/development/#building-a-standalone-binary).
[Stability and versions](/Skein/reference/stability/) has the details.

To install another version or to another folder, set `SKEIN_VERSION` or
`SKEIN_BIN_DIR` for `sh`, not for `curl`:

```bash
curl -fsSL https://kormie.github.io/Skein/install.sh | SKEIN_VERSION=0.4.0 sh
```

The script is [`install.sh`](https://github.com/kormie/Skein/blob/main/install.sh)
if you want to read it first.

Prefer manual installation? Grab the binary for your platform from the
[Releases page](https://github.com/kormie/Skein/releases)
(`skein-{linux,macos}-{x86_64,aarch64}`), `chmod +x` it, and put it on your
PATH.

No Erlang, Elixir, or other dependencies required — it's a self-contained binary.

## Create a Project

```bash
skein new hello_world
cd hello_world
```

This gives you:

```
hello_world/
  skein.toml            # project config (incl. LLM backend)
  src/main.skein        # module with an HTTP handler, a tool and a test
  test/main_test.skein  # integration test through the module's tool
  AGENTS.md             # Skein primer for coding agents
  CLAUDE.md             # one-line pointer to AGENTS.md
  README.md
  .gitignore
  .gitattributes
  .mcp.json             # lets a coding agent start `skein mcp`
```

The scaffold already runs: `src/main.skein` declares a function, an HTTP
handler that serves it, a `test` block next to it, and a tool, which is how
other modules and agents call this one. `test/main_test.skein` calls that tool
the way another service or agent would.

Outside a git repository, `skein new` also runs `git init` (skip with `--no-git`).
`--no-agents` leaves out `AGENTS.md` and `CLAUDE.md`. `skein agents` writes or
refreshes `AGENTS.md` later, in any project.

## Write Your First Program

Add functions to the `HelloWorld` module in `src/main.skein` (keep the
scaffolded handler, tool and test, because the steps below use them):

```skein
module HelloWorld {
  capability http.in

  fn hello(name: String) -> String {
    "Hello, ${name}!"
  }

  fn add(a: Int, b: Int) -> Int {
    a + b
  }

  fn classify(n: Int) -> String {
    match n > 0 {
      true  -> "positive"
      false -> "non-positive"
    }
  }

  -- `skein run` serves this route: curl http://localhost:4000/hello/World
  handler http GET "/hello/:name" (req) -> {
    respond.json(200, { greeting: hello(req.params.name) })
  }

  -- Tools are how other modules and agents call into this one.
  tool HelloWorld.Greet {
    description: "Greet a person by name"

    input {
      name: String
    }

    output {
      greeting: String
    }

    implement {
      Ok({ greeting: hello(name) })
    }
  }

  -- Tests live with the code they exercise.
  test "hello returns greeting" {
    assert hello("World") == "Hello, World!"
  }
}
```

## Compile

```bash
skein compile src/main.skein
# → Checked Skein.User.HelloWorld, wrote nothing.
```

This checks one file and reports its errors and warnings.

## Build the Whole Project

```bash
skein build
# → Checked 1 module, wrote nothing. Use --output <dir> to write .beam files.
```

This compiles every `.skein` file in `src/`. It keeps the result only when you
say where: `skein build --output out` writes the `.beam` files to `out/`.
`skein test` and `skein run` compile the source themselves, so they do not need
a build first.

## Run Tests

```bash
skein test
```

Compiles and loads everything in `src/` and `test/` first, then runs every
`test` block found — co-located tests in `src/` and integration tests in
`test/` alike. On a fresh scaffold that's two tests: the module's own
`test` block and the cross-module `tool.call` test.

To run the tests of one file, name it: `skein test src/main.skein`.

## Start a Server

```bash
skein run
```

The command compiles the project, starts the service on port 4000 by
default (change with `--port`), and stays in the foreground while it runs.
Call it from a second terminal:

```bash
curl http://localhost:4000/hello/World
# → {"greeting":"Hello, World!"}
```

If a file does not compile, `skein run` prints the same errors as `skein build`
and does not start. If your code calls a model and `skein.toml` configures none,
it says so at startup, because every answer is then canned test text. A new project
is set to Anthropic, so a model call in it needs `ANTHROPIC_API_KEY`. For canned text,
write `backend = "test"` in `skein.toml`.

`skein run hello_http.skein` serves a single file without a project around it
([this one](https://github.com/kormie/Skein/blob/main/examples/hello_http.skein)
is among the examples).

## Inspect Traces

Every effect (LLM calls, HTTP requests, store operations) is automatically
traced. `skein run` stores the events in `.skein/events.db`, and `skein trace`
reads them from there, newest first, while the service runs and after it has
stopped. In the project directory:

```bash
skein trace --last 5
```

```
Traces (1):
  2026-01-15T09:30:12.076Z [handler] get /hello/World ok (4.5ms)
```

`skein trace --kind llm` shows only the model calls, and `skein trace --run /hello/World`
everything that happened in one request. `skein trace --golden <file>` saves such a run for
a [golden test](/Skein/language/testing/#golden-tests).

A failed model or tool call has the name of the error in its line, such as
`error: InvalidSchema`. A failed store or memory call only says `error`. What was wrong with the answer of a model is in the `data` column of `.skein/events.db`, a SQLite file.

The events hold prompts, model responses and other data as plain text. The
scaffolded `.gitignore` keeps `.skein/` out of git, and `skein run --no-persist`
stores nothing.

## All Commands

```bash
skein help
```

```
Skein <version> — AI-native language for the BEAM

Usage: skein <command> [options]
       skein <command> --help

Commands:
  compile <file.skein>          Check one .skein file (writes nothing)
  new <project-dir>             Scaffold a new Skein project
  build [project-dir]           Compile the files of a project (default: .)
  test [project-dir|file.skein] Test a project (default: .) or one file
  run [project-dir|file.skein]  Serve a project (default: .) or one file
  agents [project-dir]          Create or refresh AGENTS.md (default: .)
  mcp                           Start the MCP server (stdio, for coding agents)
  lsp                           Start the language server (stdio, for editors)
  trace [project-dir]           Show the newest events that skein run stored
  completions zsh               Print the zsh completion script
  version                       Print version
  help                          Show this help

Options:
  new --backend <name>          LLM backend in skein.toml: anthropic (default),
                                bedrock, openai_compatible, test
  new --no-agents               Skip generating AGENTS.md / CLAUDE.md
  new --no-git                  Skip git init (a .gitignore is always written)
  build --output <dir>          Write .beam files to this directory
                                (default: write nothing)
  test --allow-live <effect>    Let tests use a real effect, such as model or
                                http.out:api.example.com (can be repeated)
  test --env <name>             LLM profile from skein.toml (or set SKEIN_ENV)
  run --port <port>             Server port (default: 4000)
  run --no-persist              Do not store events (default: all, with model
                                prompts and responses, go to .skein/events.db)
  run --env <name>              LLM profile from skein.toml (or set SKEIN_ENV)
  trace --last <n>              Number of events (default: 10)
  trace --kind <kind>           Only this kind: handler, http, llm, agent, ...
  trace --run <what>            Only one run: the path of a request, or an
                                agent id (default: the events of all runs)
  trace --golden <file>         Save one run for a golden test
                                (default: the newest, or the one of --run)
  --json                        JSON output in a versioned, documented envelope
                                (compile, build, test, trace)
```

## Building from Source

If you want to hack on the compiler itself:

```bash
git clone https://github.com/kormie/Skein.git
cd Skein

# mise reads .mise.toml for the right Erlang/Elixir versions
mise install

mise exec -- mix deps.get
mise exec -- mix compile
mise exec -- mix test
```

The project is an Elixir umbrella with four apps:

```
apps/
  skein_compiler/    # Lexer, parser, analyzer, code generator
  skein_runtime/     # Agents, HTTP, store, memory, LLM, tracing
  skein_cli/         # CLI tooling (new, build, test, run, trace, agents, mcp, ...)
  skein_lsp/         # Language Server Protocol implementation
```

## Next Steps

- [Language Guide](/Skein/language/syntax/) — every construct explained
- [Overview](/Skein/getting-started/overview/) — full feature inventory
- [Editor Support](/Skein/editor/vscode/) — VS Code extension with LSP
