---
title: Roadmap
description: What works in Skein today, what does not, what is undecided, and what was cut and why.
---

Skein is an experiment, so this page has no dates and no release plan. It says what works, what
does not, what is undecided, and what was cut. [Stability and versions](/Skein/reference/stability/) says more.

## What works

- **Language.** Modules, functions, records, enums, `match`, `Result` and `Option`. The compiler
  checks types and reports each problem as text or JSON, with a hint and often a fix.
- **Permissions.** An effect is a call that reaches outside the program: HTTP, a model, the
  clock, a random id. It needs a `capability` line in its module. The compiler checks the kind
  of effect, and the target (a host, a model, a queue) when it is written in the call. The
  runtime checks every call again.
- **Agents.** An agent is a state machine on `gen_statem`. Its states are called phases. Each one
  names the phases that may follow it, and the compiler refuses any other move.
- **Services.** Handlers for HTTP requests, queues, topics and cron schedules. Tools with a typed
  input and output. Typed tables in memory.
- **Models.** Anthropic, Amazon Bedrock, and any server with an API like OpenAI's.
- **Tests in the language.** A `scenario` replaces the clock, ids, HTTP and models. A `golden`
  test replays a recorded run. The [examples](https://github.com/kormie/Skein/blob/main/examples/README.md) are tested in CI.
- **Tooling.** One `skein` command to create, check, test, run and trace a project. A language
  server, a VS Code extension, and a server for coding agents (Model Context Protocol).

## Known gaps

### Language and types

- A phase limits the order of steps, not what a step may do. Code in a `Review` phase can call
  the refund tool.
- A model never picks a tool by itself. `llm.*` returns text or typed JSON, and your code calls
  the tools. The tool schemas are there. The loop is not.
- A target in a variable (`let host = ...`) is checked only when the program runs. So are the
  values that you pass to `tool.call`.
- Some permission arguments are only notes: the route in `http.in`, the names in `queue.consume`
  and `topic.consume`, the time in `schedule.trigger` and the provider in `model`. Nothing
  compares them with the program.
- The `errors { ... }` block of a tool and the `@unique` annotation have no effect.
- `req.json[T]` and `llm.json[T]` check JSON against a type. The body of an HTTP response cannot be
  checked that way.
- There is no remainder operator, no module constant, no way to copy a record with one field
  changed, and no hashing or encoding. You can match on `Some(x)`, but not write it as a value.
- A program cannot call Erlang or Elixir code. There is no package manager.

### Running a program

- Store tables, `memory.kv`, queues, timers and agents live in memory, on one node. A restart
  loses them. Only the event log can be saved, and it holds prompts and responses as plain text.
- `idempotent(key)` skips work whose key it has seen. It marks the key before the work is done, in
  memory, for one hour. A crash in the middle loses the work, and two calls at the same moment
  can both run. So it is not "exactly once", and not even a strict "at most once".
- Tests control the clock, ids, HTTP and model calls. A `scenario` cannot replace memory, queues,
  topics or timers, and no test controls the order of messages.
- `http.out` names a host, not a path, a method or a port.
- A string body goes out with the content type `application/json`. An IPv6 address in a URL does
  not work. A response body has no size limit.
- A Skein program cannot start an agent or resume a suspended one. Elixir code can. A supervisor
  starts the agents that it names, and skips every other child, such as `HttpServer`.
- An HTTP handler that passes an error up with `?` answers with status 200.
- Skein is not a sandbox. Code from other BEAM languages in the same node can do anything.

### Tooling

- There are binaries for Linux and macOS only.
- `skein build` can write `.beam` files, but not an OTP release or a container image.
- CI tests the model backends against stand-ins, not against the real services.
- The [benchmark](/Skein/reference/writability-benchmark/), which asks a
  model to write Skein, is one model and twelve small programs. No other language is next to it.

## Open questions

- Should a permission belong to a phase, so that only `Refund` can refund? A model often decides
  when to enter a phase, and a timer started in one can outlive it. What would the rule be worth?
- Should Skein run the loop in which a model picks tools? What could the compiler still promise?
- When should `idempotent` mark a key: before the work, which can lose it, or after, which can do
  it twice? Can a language choose, or must the program say?
- What should survive a restart, and where should it be kept?
- How could a program call Erlang code and keep a list of permissions that is true?

## Cut, and why

- **`if`.** `match` is the only way to choose. One way is easier to read, check and generate.
- **Anonymous functions.** A named function can be tested and traced. `&name` passes it on.
- **Rules inside a tool** (a `policy` block for approval and rate limits). It was parsed and then
  ignored. A rule that nobody enforces is worse than no rule.
- **Test doubles by name** (`via`). A `scenario` lists the permissions of the tool under test, and
  can replace the clock, ids, HTTP and models.
  A [design note](https://github.com/kormie/Skein/blob/main/docs/design/scenario-capability-environments.md) compares the two.
- **Database tables made from types.** The code was built, but no program could reach it.
- **Hot code upgrades, hosting, a tool marketplace.** They do not show if the language is any good.

The [old roadmap](https://github.com/kormie/Skein/blob/main/docs/history/roadmap-2026-07.md) has the details up to July 2026. To suggest a
change, [open an issue](https://github.com/kormie/Skein/issues).
