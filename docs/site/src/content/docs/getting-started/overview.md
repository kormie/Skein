---
title: Overview
description: The idea behind Skein, the parts of a program, and where to read next.
---

Skein is a small language for services that have AI agents in them. A program says what it may touch, and in which order an agent may act. The compiler refuses code that goes outside those lists, and the runtime checks again.

It compiles to bytecode for the Erlang VM and comes as one binary, so you don't need Erlang or Elixir to use it.

**Skein is an experiment.** Nothing in it is frozen, and it is not for production. This site describes the `main` branch, which is usually newer than the last release. [Stability and versions](/Skein/reference/stability/) says more, and the [roadmap](/Skein/roadmap/overview/) lists what is missing.

## The parts of a program

| Part | What it does |
|---|---|
| [`module`](/Skein/language/modules-and-functions/) | Holds the rest, though an agent can stand alone. Its `capability` lines say what the code inside may touch. |
| [`capability`](/Skein/language/capabilities-and-effects/) | Permits one kind of effect, such as `capability http.out("api.stripe.com")`. |
| [`type` and `enum`](/Skein/language/types/) | Describe data. The JSON Schema for requests, model answers and tools comes from them. |
| [`fn`](/Skein/language/modules-and-functions/) | A function. `match` is the only way to choose between cases. |
| [`handler`](/Skein/language/handlers/) | Runs for an HTTP request, a queue or topic message, or a schedule. |
| [`tool`](/Skein/language/tools/) | A function with a typed input and output, which other modules may call if they declare it. |
| [`agent`](/Skein/language/agents/) | A state machine. Its phases say which phase may follow which. |
| [`supervisor`](/Skein/language/supervisors/) | Starts agents with the program, and restarts them after a crash. |
| [`test`, `scenario`, `golden`](/Skein/language/testing/) | Check a function, a run with stand-ins for the outside world, or a recorded run. |

## Six ideas behind it

1. **One way to do a thing.** There is no `if` next to `match`, for example. The bet is that this is easier to read, and easier for a model to write.
2. **The whole language fits in a prompt.** The specification must stay under 128,000 tokens.
3. **Types are contracts.** The compiler checks code against them. The runtime checks requests, model answers and tool inputs against the schema that is made from them, but not what another service sends back.
4. **Effects are visible.** Anything that reaches outside the program is declared and recorded, the clock and random ids too. A test can replace the model, HTTP, the clock and ids.
5. **Let it crash.** Agents are Erlang processes, and a crash takes down only one. A `supervisor` can start its agents again from the beginning. That is a way to recover, not a way to remember.
6. **People read it, models write it.** Errors come as text or as JSON, with a hint. A suggested fix says if it changes the code or the rules.

## From source to a running program

The [compiler](/Skein/compiler/pipeline/) reads the source, checks types, permissions and phase changes, and writes Core Erlang, which Erlang's own compiler turns into bytecode. `skein run` loads that, starts an HTTP server for the handlers, and records every effect in an [event log](/Skein/runtime/overview/). Both the compiler and the runtime are written in Elixir.

## Where to go next

- **Try it.** The [quickstart](/Skein/getting-started/quickstart/) takes about ten minutes.
- **Look something up.** [Agent primer](/Skein/reference/agent-primer/) is the language on one page, for people too. The [standard library](/Skein/reference/stdlib/) has its own.
- **Point a model at it.** Give it [llms.txt](/Skein/llms.txt), or run `skein agents` in your project.
- **Use an editor.** There is a [VS Code extension](/Skein/editor/vscode/) and a [language server](/Skein/editor/language-server/).
