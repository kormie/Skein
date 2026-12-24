---
title: Agent Primer
description: Compact Skein language primer scaffolded into every project as AGENTS.md — syntax cheatsheet, capability rules, agent basics, gotchas, and CLI commands for coding agents.
sidebar:
  order: 2
---

This page is the source of the generated section of `AGENTS.md` that `skein new`
and `skein agents` write into Skein projects. It is a compact primer for coding
agents working inside a Skein project, not a guide to the Skein compiler
codebase itself.

## What Skein Is

Skein is a programming language for cloud services where AI agents are
first-class constructs. It compiles to BEAM bytecode and runs on the Erlang VM.
Source files use the `.skein` extension. Comments start with `--`.

## Project Layout and Commands

```
skein.toml      -- project config
src/*.skein     -- source modules (one module or agent per file)
test/*.skein    -- test modules
```

| Command | Purpose |
|---------|---------|
| `skein build` | Compile all `.skein` files under `src/` (writes `.beam` files only with `--output <dir>`) |
| `skein test` | Run all `test`/`scenario` declarations in `src/` and `test/`, or in one file: `skein test <file>` |
| `skein run` | Start the service (HTTP handlers; `--port <n>`, default 4000), or serve one file: `skein run <file>` |
| `skein compile <file>` | Check a single file |
| `skein trace` | Show the newest events that `skein run` stored (`--last <n>`, `--kind <kind>`, `--run <path or id>`). `--golden <file>` saves a run for a golden test |
| `skein agents` | Regenerate the generated block of this file |
| `skein mcp` | Start the Skein MCP server (stdio) for spec lookup, docs search, and compile checks |

Compiler errors are structured. With `--json`, `skein compile`, `skein build` and
`skein test` give every error a `code`, `message`, `location`, and usually a
`fix_hint` and `fix_code` telling you what to change.
Read them — they are written for agents.

`edit_kind` says if `fix_code` is an edit or a pattern:

- It has a value, such as `"replace"`: put `fix_code` at `span` as it is.
- It is `null`: do not paste `fix_code`. It only shows the form, and `value`,
  `arg1`, `T` or `...` in it stand for something of yours. Do what `fix_hint` says.

`fix_changes` says what the fix, or the hint, changes:

- `"code"`, or `null` if there is only a hint: the code. Go ahead.
- `"rules"`: what the program is allowed to do, that is, a capability or the
  phase graph of an agent. Plain output marks these with a `note:` line, except
  in a syntax error.

Never apply a `rules` fix on your own when you are editing an existing program.
Repair the code, or stop and ask. The rule may be there to stop exactly what you
just wrote. In a new program that you write from a brief, the rules are yours to
write: declare what the task needs and no more.

## Syntax Cheatsheet

```
-- A module: capabilities, types, functions, handlers, tools, tests
module UserService {
  capability http.in
  capability store.table("users", User)

  type User {
    id: Uuid @primary
    email: Email @unique
    name: String
  }

  fn greet(name: String) -> String {
    "Hello, ${name}!"          -- interpolation: ${ident} / ${record.field}
  }

  handler http GET "/users/:id" (req) -> {
    match Uuid.parse(req.params.id) {
      Ok(id) -> match store.users.get(id) {
        Ok(u)  -> respond.json(200, u)
        Err(_) -> respond.json(404, { error: "not found" })
      }
      Err(_) -> respond.json(400, { error: "not a user id" })
    }
  }

  test "greet works" {
    assert greet("World") == "Hello, World!"
  }
}
```

Core forms:

- `let x = expr` — single-assignment binding; type is inferred.
- `match expr { Pattern -> expr ... }` — arms must take every value and all return
  the same type.
- `expr |> fn_name(args)` — pipe. The right side is always a call, and a `!` or
  `?` after it applies to the result: `body |> parse()! |> save()!`.
- `expr!` — unwrap a `Result`, crashing on `Err`. `expr?` — propagate the
  `Err` to the caller (enclosing function must return `Result`). A handler has no
  caller: one that ends in an `Err` failed, and an HTTP handler then answers 500,
  or 400 with the reasons if the `Err` is from `req.json[T]()`.
- Function params and return types are always annotated:
  `fn add(a: Int, b: Int) -> Int { a + b }`.
- Calls may pass arguments by name after any positional ones:
  `add(b: 2, a: 1)`, `llm.chat(model: "...", system: "...", input: t)`.
  Named args work for same-module fns and documented effect signatures;
  stdlib calls, `store.*`, `tool.call` and `tool.schema` are positional only.
  Never put a positional arg after a named one.
- Built-in types: `Int`, `Float`, `String`, `Bool`, `Uuid`, `Instant`,
  `Duration`, `Email`, `Url`, `Option[T]`, `Result[T, E]`, `List[T]`,
  `Map[K, V]`, `Set[T]`. Field constraints: `@min(n)`, `@max(n)`,
  `@one_of([...])`. Notes: `@description(s)` (goes into the schema), `@primary`
  (the key of a stored record), `@default(v)` and `@unique` (Skein does not fill
  in a missing field, and a store does not reject duplicates).
  Their values are written out as in JSON: `@min(-5)`, and `@default("Packed")`
  for the variant `Stage.Packed`.
- Stdlib modules (`String`, `Int`, `Float`, `List`, `Map`, `Set`, `Option`,
  `Result`, `Uuid`, `Instant`, `Duration`, `Email`, `Url`) are ambient — no
  capability or declaration needed: `String.upcase(s)`, `List.map(items, &double)`.
- A text is no `Uuid`, `Instant`, `Email` or `Url`: `Email.parse(text)` gives a
  `Result`, and `Email.to_string(email)` the text, as for `http.get(Url.to_string(url))`.

## Capabilities and Effects

Every effect call requires a matching `capability` declaration in the same
module or agent. There are no exceptions. The declaration must also cover the
host, model, topic, queue, or tool that the call names (E0013, E0014).

| Capability | Grants |
|------------|--------|
| `http.in` | Declaring `handler http ...` |
| `http.out("host")` | `http.get/post/put/patch/delete` to that host (its name alone, not a URL or a pattern), on any port; a redirect to another host needs its own declaration |
| `store.table("name", RecordType)` | `store.<name>.get/put/delete/query`, typed against `RecordType` (a declared `type` with exactly one `@primary` field) |
| `memory.kv("namespace")` | `memory.put/get/delete/list` |
| `model("provider", "model")` | `llm.chat/json/stream/embed` |
| `tool.use(Mod.ToolName)` | `tool.call(Mod.ToolName, { ... })` |
| `queue.publish("name")` / `queue.consume("name")` | `queue.publish` / `handler queue` |
| `topic.publish("name")` / `topic.consume("name")` | `topic.publish` / `handler topic` |
| `schedule.trigger("name")` | `handler schedule` |
| `event.log("stream")` | `event.log(name, data)` |
| `process.spawn` / `timer` | `process.spawn("name", &work)` / `timer.after(ms, "name", &work)`, `timer.interval`, `timer.cancel(ref)`. Without `&work` nothing runs |
| `uuid` / `instant` | `uuid.new()` / `instant.now()` — all nondeterminism is capability-gated (deterministic under `skein test`) |

`emit EventName { field: value }` (in the handlers of an agent only; use `event.log`
elsewhere) and `trace.annotate(key, value)` need no capability.
`idempotent(key)` (handlers only) skips the handler if a run with
that key already succeeded. A run that failed can be tried again. Keys are shared
by all handlers and live in memory, so this is not exactly-once processing.

## Modules Are Sealed: Only Tools Can Be Called From Outside

Functions, types, and handlers are private to their module. There is no
`import` and no `OtherModule.fn_name(...)` — that is a compile error (E0016).
To share behavior across modules, declare a `tool` in one module and call it
from another:

```
-- callee module
tool Billing.CreateRefund {
  description: "Issue a refund"
  input  { customer_id: String, amount: Int @min(1) }
  output { id: String, status: String }
  implement { ... }
}

-- caller module (or agent)
capability tool.use(Billing.CreateRefund)
let result = tool.call(Billing.CreateRefund, { customer_id: cid, amount: 500 })!  -- ! unwraps the Result
```

## Agents, Phases, and Transitions

Agents declare state, a `Phase` enum with legal transitions, and `on`
handlers. They can be top-level (one per file) or nested inside a module —
a nested agent compiles to its own BEAM module and sees the enclosing
module's types, capabilities, and functions in addition to its own (a
phase handler may call the module's `fn`s directly). Transitions are
checked at compile time — `transition()` to a phase not listed in the current
phase's `-> [...]` list is an error (E0030), and every phase needs an
`on phase` handler (E0032).

```
agent RefundAgent {
  state { ticket_id: String }          -- filled from `on start(ticket_id: ...)`

  enum Phase {
    Analyze -> [Review]
    Review  -> [Refund]
    Refund  -> []
  }

  on start(ticket_id: String) -> {     -- typed params, NOT `on start(ctx)`
    transition(Phase.Analyze)
  }

  on phase(Phase.Analyze) -> {
    -- decide, then:
    transition(Phase.Review)
  }

  on phase(Phase.Review) -> { suspend("Refund ${state.ticket_id}?") }

  on phase(Phase.Refund) -> {
    emit RefundIssued { ticket_id: state.ticket_id }
    stop()                             -- stop() needs the parens
  }
}
```

`transition(Phase.X)`, `stop()` and `suspend(reason)` work only in agent
handlers. They leave the handler at once, from any expression, and every handler
should end in one of them. `state` never changes: put what a phase works out for a
later one in `memory.kv`, whose keys are scoped per agent instance. A task or timer
of the agent sees them. A tool does not, so pass it what it needs.

The module that declares the agent starts and resumes it. Both calls need
`capability process.spawn` and return `Result[String, String]`:

```
let id = RefundAgent.start(ticket_id: "t-1")!    -- does not wait for the phases
RefundAgent.resume(id, Phase.Refund)             -- only along an arrow of the graph
```

In a `scenario` or a `golden` both calls do wait, until the agent waits for a `resume`
or has ended. So a test can start an agent and resume it on the next line.

## Known Gotchas

- **Effects return a `Result` — unwrap it.** `llm.chat`, `llm.json[T]`,
  `req.json[T]()`, `store.<t>.get/put/delete/query`, `http.get/post/...`,
  `memory.get/put/delete`, `queue.publish`, `topic.publish`, and `tool.call`
  all return `Result[T, E]`. (`memory.list` gives a plain `List[String]`.)
  Use `expr!` (crash on `Err`), `expr?` (propagate) or a `match` before you
  use the value. Without it the compiler refuses the program (E0020). The
  trap is a call whose value nobody uses: a line with only
  `store.<t>.put(...)` compiles, and its `Err` is lost. Write the `!` there
  too.
- **No `if`/`else`.** Conditionals are `match` on a `Bool`:
  `match cond { true -> ... false -> ... }`.
- **`store.<t>.get` not-found is a named variant**: match it as
  `Err(StoreError.NotFound) -> ...` (or the bare `Err(NotFound)`), and add an
  `Err(_)` arm for the other errors.
- Tool `implement` bodies see their input fields directly in scope
  (`amount`, not `input.amount`) and must return the output shape wrapped
  in `Ok({ ... })`; `input`/`output` are contextual keywords only inside
  tool declarations. A field whose name is a reserved word is read as `input.type`.
- The keys of a map literal have no quotes: `{ type: "a" }`, not `{ "type": "a" }`.
  For a key that is no name: `Map.put(map, "content-type", value)`.
- There is no `m["key"]` or `xs[0]`. Write `Map.get(m, "key")` and `List.first(xs)`,
  which give an `Option`, and `req.params.id` for a field.
- `stop()` must be called with parentheses.
- `on start` takes typed parameters (`on start(order_id: String)`), not a
  bare context argument.
- Match arms must all return the same type, and a `match` must take every value,
  at every depth. A match on an `Int`, a `String` or a value of unknown type
  needs a `_` arm.
- A variant with data has parentheses in a pattern (`Paid(_)`), and one without
  data has none (`Open`).
- One top-level module (or agent) per file; agents may be nested inside a
  module's body.
- `handler queue`/`handler topic` take the queue/topic name as a string route;
  `handler schedule "30 9 * * 1-5" () -> { ... }` takes a cron expression and no
  payload parameter.
- String interpolation takes identifiers and field access only —
  `${name}`, `${user.name}`; bind any other expression with `let` first.
  Comments are `--` (not `//` or `#`).

## Going Deeper

- Full language spec, examples, and stdlib reference (agent-friendly):
  - https://kormie.github.io/Skein/llms.txt (entry point)
  - https://kormie.github.io/Skein/llms-small.txt (compact)
  - https://kormie.github.io/Skein/llms-full.txt (full corpus)
- On-demand spec lookup, docs search, and structured compile checks without
  leaving your editor: register the Skein MCP server. It speaks MCP over
  stdio:

  ```bash
  # Claude Code
  claude mcp add skein -- skein mcp
  ```

  Tools: `skein_spec_lookup` (fetch a spec section), `skein_docs_search`
  (search the spec corpus), `skein_compile_check` (compile a file or project
  and get structured JSON errors with fix hints).
