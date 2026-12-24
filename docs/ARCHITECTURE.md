# Skein Architecture

This is a tour of the code for somebody who knows OTP and has just found the project. It says how the parts fit together, what each part promises the next, and which limits come from the design.

It does not repeat what is written elsewhere:

- What the language means: [the specification](https://github.com/kormie/Skein/blob/main/docs/SKEIN_SPEC.md)
- What one runtime module does: its `@moduledoc`, and [the runtime pages](https://kormie.github.io/Skein/runtime/overview/) of the site
- What works and what does not: [the roadmap](https://kormie.github.io/Skein/roadmap/overview/)

There are four OTP applications in one umbrella:

| Application | What it is |
|---|---|
| `skein_compiler` | Turns source text into BEAM modules. Starts no process |
| `skein_runtime` | What a compiled program calls: agents, handlers, effects, the event log |
| `skein_cli` | The `skein` command, and the MCP server `skein mcp` |
| `skein_lsp` | The language server `skein lsp` |

The runtime depends on the compiler, for the schemas of the error types that its effects return.

## 1. The compiler

```
source ─▶ Lexer ─▶ Parser ─▶ Analyzer ─▶ CodeGen ─▶ :compile ─▶ .beam
          tokens   AST       the same    Core
                             AST, with   Erlang
                             types noted
```

`Skein.Compiler` runs the stages. `compile_file/1` and `compile_string/1` load the result, `compile_to_binary/1` returns it for `skein build --output`, and `check_file/1` and `check_string/2` throw it away and return only the errors and warnings. All of them return errors as data (`Skein.Error`), with a code, a span, a hint and often the text of a fix. Nothing is raised for a mistake in a program.

Files are compiled one at a time, and no file sees another. One file is one module, or one agent. Modules reach each other at run time only, by the names of their tools, so there is no build order.

The commands that compile a project first compare its files (`check_project/2`, in `Analyzer.Project`). They run in one VM, with one table of tools, one store and one server, so one file can take the place of another: two modules or two tools with one name, one route in two files, or one store table with different records. The later file gets the error and is not loaded. A file with a `tool.call` whose input does not fit a tool in another file is not loaded either. To find that out, the analyzer gets the tools of the other files. The language server looks at one file only.

### Lexer and parser

Both are written by hand. The lexer matches on the binary. A string with `${...}` is one token, and the names in it are already parsed there, with their positions in the file. Only a name can stand in a `${...}`, such as `${order.id}`, so the lexer can do that.

The parser is a recursive descent parser. It stops at the first error. What it builds looks like the source: named arguments, pipes and `?` are still there. The nodes are the structs in `Skein.AST`, each with its position in `meta`.

### Analyzer

`Skein.Analyzer.analyze/2` collects every error and warning of a file that parses. It works on one environment: the types, enums, functions, tools and capabilities that the file declares. The order matters in a few places:

1. **Capabilities are read first** (`Capabilities.resolve_declarations/1`). A misspelled one is reported and then read as it was meant. Otherwise every call that needs it would be an error too.
2. **Named arguments are put in order.** From here on, every call has positional arguments only.
3. **Declarations, then bodies.** Types and enums come before the functions, handlers, tests and tools that use them. A type is inferred from the inside out, within one function. Parameters and results always have a written type. What a call to the standard library takes and gives follows from its signature (`Analyzer.Library`). That a `match` has an arm for every value of its type is checked in `Analyzer.Patterns`.
4. **What a body may do.** Capabilities (`Analyzer.Capabilities`), purity of tests and stand-ins (`Analyzer.Purity`), agents (`Analyzer.AgentChecks`: the phase graph, and where `transition` and `emit` may stand), supervisors (`Analyzer.SupervisorChecks`) and warnings (`Analyzer.Warnings`).
5. **Scenarios come last** (`Analyzer.Scenarios`). They follow each call through functions and tools. That a scenario declares something that its code does not use (E0052) is reported only if there is no other error.

An agent inside a module goes through the same checks as one in a file of its own, and it sees the types, functions and capabilities of the module too.

The analyzer also leaves notes for the code generator on the AST: the type of an argument that is written as JSON (`Call.arg_types`, `Emit.field_types`, `Handler.body_type`), and which fields of a record literal are options (`RecordLit.some_fields`). The code generator does not infer types itself.

### Code generator

`Skein.CodeGen.CoreErlang` builds Core Erlang with `:cerl` and gives it to `:compile.forms/2` with `:from_core`. OTP does the optimising.

| Source | Becomes |
|---|---|
| `module Billing` | the module `Skein.User.Billing` |
| `agent Refund` inside it | the module `Skein.Agent.Billing.Refund`, with its own copy of the functions of `Billing` |
| `agent Refund` in a file of its own | the module `Skein.Agent.Refund` |
| `fn` | an exported function with the same name |
| a record | a map with atoms as keys |
| `Active`, `Shipped("1Z")` | `:active`, `{:shipped, "1Z"}` (`Skein.CodeGen.Variant`) |
| `Ok(v)`, `Err(e)` | `{:ok, v}`, `{:error, e}` |
| `x!` | `v`, or `erlang:error(e)` |
| `x?` | `v`, or a throw that the enclosing function, handler or test catches. The `Err` is then the value of the function or handler, and a test fails |
| an effect, `http.get(url)` | `'Elixir.Skein.Runtime.Http':get(Url, Capabilities)`, with the capabilities that the module declares |

[The page about code generation](https://kormie.github.io/Skein/compiler/codegen/) shows what comes out for each kind of expression.

A compiled module describes itself, and the runtime reads that. Nothing is registered at compile time:

| Function | Read by |
|---|---|
| `__handlers__/0`, with one `__handler_N__/1` for each | `Skein.Runtime.Server` |
| `__supervisors__/0` | `Skein.Runtime.SupervisorHost` |
| `__tools__/0`, with one `__tool_impl_N__/1` for each | `Skein.Runtime.Tool.register_module/1` |
| `__tests__/0`, with one `__test_N__/0` for each | `skein test` |
| `__enums__/0` | `Skein.Runtime.JsonSchema` |
| `__capabilities__/0`, `__info__/1` | anybody who wants to look |

An agent module has `start_link/1` and the functions listed in the documentation of `Skein.Runtime.Agent`.

### Three things that are written only once

If you find yourself writing one of these down a second time, use it instead.

- **The effects.** `Skein.EffectABI` lists them all: for each one its signature, its capability, its errors and the runtime function that does it. The analyzer and the code generator read it. Tests compare it with section 6 of the specification in both directions, and with what the runtime really returns.
- **The children of a node.** `Skein.AST.children/1` returns them. It has one clause for each struct and no fallback, so a new struct without a clause raises, and cannot hide an effect from a check. All searches for effects go through it, by way of `Skein.Analyzer.Effects`.
- **The JSON form of a value.** `Skein.Runtime.JsonSchema` turns JSON into values of a program and back. It walks the schema that `Skein.CodeGen.SchemaGen` derives from a type. Keywords that begin with `x-skein-` say what JSON Schema cannot: that a field is an `Option`, or which atom belongs to which variant.

## 2. The runtime

### Processes

```
SkeinRuntime.Supervisor (one_for_one)
├── EtsTables                 owns the ETS tables, and does nothing else
├── EventStore.Persistence    writes events to SQLite, if switched on
├── Process                   DynamicSupervisor for the tasks of process.spawn
├── AgentSupervisor           one_for_all
│   ├── AgentRegistry         every running agent, by its id
│   └── AgentInstances        DynamicSupervisor for agents that a program starts
├── Queue                     runs the queue handlers
├── Topic                     runs the topic handlers
├── Schedule                  runs the schedule handlers
├── Timer                     starts a task under Process when a timer fires
└── Idempotent                deletes expired keys

Skein.Runtime.Server          started by skein run, linked to:
├── one Supervisor for each `supervisor` of the program, with its agents
└── Bandit                    one process for each connection
```

The names are short for `Skein.Runtime.*`. `Store`, `Memory`, `Tool` and `EventStore` are not processes. They are functions that work on public ETS tables in the process of the caller. `EtsTables` owns the tables, because a table ends with the process that made it.

`skein run` compiles the project and starts `Skein.Runtime.Server`. The server registers the queue, topic and schedule handlers, starts the declared supervisors, and opens the port last. When a supervisor gives up, the server ends too, and `skein run` prints why and exits with status 1.

### Handlers

HTTP handlers run in the processes that Bandit makes for the connections, so requests do not wait for each other.

Queue, topic and schedule handlers run inside `Queue`, `Topic` and `Schedule`, one after the other. This keeps messages in order, and it has a price: **one slow handler holds up all queues**, and the same is true for all topics and for all schedules. The messages that wait are in the mailbox of the process, so they are lost when the node stops. If a handler has long work to do, it should hand it to an agent or to `process.spawn`.

A handler fails if it crashes or ends in an `Err`. An HTTP client then gets a 500 that does not say why, with two exceptions. A `JsonError`, for a body that does not fit the `T` of `req.json[T]`, is a 400 with a list of what is wrong, and an `idempotent` key that another run holds is a 409. If the handler of a message fails, this is logged, and the message is not delivered again.

### Agents

An agent is a `:gen_statem` (`Skein.Runtime.Agent`). The state is the phase, and the data is what `state { ... }` declares.

- **A handler says how it ended.** `transition`, `suspend` and `stop` throw, and the runtime catches that around the handler. A program has no throw of its own, so no value can be mistaken for a transition. An `Err` at the end of a handler crashes the agent, with the error as the reason. So does a `transition` from one phase to another without an arrow in the phase graph. The compiler refuses one too, so this check is for its mistakes.
- **A phase runs as an internal event.** The process answers nobody while a handler runs. A resume therefore looks in the registry first, and is refused at once if the agent is not suspended.
- **`Refund.start(...)` starts it under `AgentSupervisor`**, as `:temporary` and not linked to the caller. The caller waits for `on start`, and not for the phases after it. An agent that crashes is not started again, because only the program can know if its work may be done twice.
- **`supervisor` starts it under a real OTP supervisor**, which does start it again. The new process is a new agent: it has another id, begins with `on start`, and does not see what the old one wrote with `memory.put`.

### What happens in an effect

Each call of an effect goes through the same steps, in the process of the caller:

1. **The capability is checked.** The compiler has already refused what the source names and the module does not declare. What a variable holds is known only here. A refusal is a value of the program, such as `Err(HttpError.Denied(reason))`, and not an exception. Only `uuid.new()` and `instant.now()` raise, because they return no `Result`.
2. **An answer is looked for**, and the first that exists is taken:
   1. the stand-in of the scenario (`CapabilityStack`)
   2. the recording of the golden test (`Replay`)
   3. in any other test, what `TestPolicy` says: `uuid` and `instant` give the same values in every run, and a call to a real model or a real host is refused, unless `--allow-live` names it
   4. the real thing

   `store`, `memory` and messages never leave the node, so for them it is always the real thing. The store and the memory are empty when a test starts.
3. **The call is written to the event log** when it ends, with what was called, how long it took and how it went (`Skein.Runtime.Trace`). A refused call is written too, but not one of `process`, `timer`, `event`, `uuid` or `instant`.

`skein run` has no scenario, recording or policy, so there it is always the last one. A call that a test refuses raises `LiveEffectError`, and one that is not in the recording raises `ReplayError`. These are exceptions on purpose: if they were an `Err`, a program that handles errors would pass its test.

Stand-ins, policy and recording are in the process dictionary. `SpawnContext` carries the stand-ins and the policy over to each agent, task or timer that a program starts. The recording goes to agents and tasks only, because a timer starts a run of its own. Code that starts a process in some new way must use `SpawnContext` too, or the new process will reach for the real network in a test. The ids and times of a test are counted in one place for all its processes.

Which agent the code works for is in the process dictionary as well, and `memory` keeps the keys of the agents apart by it. `Memory.bind/1` hands it on to a task or timer of the agent. `tool.call` takes it away while the `implement` block runs, so a tool finds the same memory whoever calls it.

Some effects have rules of their own:

- **`http`** sends each request once, over a new connection, and follows redirects itself. Each hop goes through all the steps above.
- **`llm`** has a backend for each provider (the behaviour `Skein.Runtime.Llm.Backend`). `skein.toml` says which one is used, so the source stays the same between environments. If it names none, `TestBackend` gives a fixed answer, also under `skein run`, which prints a note about it.
- **`tool.call`** checks the input against the schema of the tool, runs its `implement` block, and checks the output in the same way.
- **`process`, `timer`, `event` and `memory`** get the pool, group, stream or namespace of the capability as their first argument. The program does not write it in the call.

### The event log

All events are in one ETS table, ordered by monotonic time (`Skein.Runtime.EventStore`). It holds the newest 100,000. `skein run` also writes them to `.skein/events.db`, a SQLite file that keeps them all. It does that in a process of its own, and the program does not wait for it, so a crash of the node can lose the last few. `skein trace` reads the file, so it works on a running service and on one that has stopped.

An event belongs to a **run** (`Skein.Runtime.Run`): everything that one request, message, tick or timer caused, with the agents and tasks that it started. With this, one run can be taken out of the log of a busy service. `skein trace --golden` does this to make the recording for a golden test.

`Replay` cuts a recording into one queue of answers for the process that began the run, and one for each agent and task in it. Their calls mix in another order each time, but the order of the calls of one process does not change. The first difference between the recording and the program fails the test.

### What survives

| | When its process ends | When the node stops |
|---|---|---|
| State of an agent | lost | lost |
| What an agent wrote to `memory` | kept under the id of that agent, so another agent does not find it | lost |
| What a handler or tool wrote to `memory` | kept | lost |
| `store` | kept | lost |
| Messages sent, timers set | kept | lost |
| Event log | kept | in the SQLite file, unless `--no-persist` |

There is no database behind `store` or `memory`, and nothing restores an agent. SQLite is used for the event log only.

## 3. Tests

`skein test` compiles the files in `src/` and `test/` and calls every `__test_N__/0`. A test fails if its function raises. Tests run one after the other, because `store`, `memory` and the log are shared tables, which are emptied before each test.

- `test` has no effects at all. The compiler refuses them (E0029).
- `scenario` compiles to a function that pushes its stand-ins onto `CapabilityStack` and runs its body.
- `golden` compiles to a function that loads the recording and runs its body in `Replay.with_replay/2`.

In a `scenario` and a `golden`, `start`, `resume` and `spawn` wait until the agent or task has nothing left to do (`TestPolicy.settle/2`), and raise `EndlessWorkError` if that takes too long. An error that has to fail the test, such as a blocked call or a false `assert`, happens in the process of the agent or task. `TestPolicy` sends it to the process of the test, which raises it. Nobody waits for the work of a timer, and its errors stay in the log. When a test ends, the runner stops all that it started.

[The page about tests](https://kormie.github.io/Skein/language/testing/) has examples of all three.

The tests of Skein itself are in `apps/*/test`. Two kinds are worth knowing before you change something.

- The snapshots in [`conformance/snapshots`](https://github.com/kormie/Skein/tree/main/conformance/snapshots) record what other programs rely on, such as the error codes and the options of the command line, so that a change shows in the diff.
- The examples in the specification are compiled, so the document cannot show code that does not work.

## 4. Around the compiler

**`skein build --output <dir>`** writes one `.beam` file for each generated module. That is all it writes: no release, no boot script. The files run on any node that has the `skein_runtime` application.

**The language server** (`skein_lsp`, on `gen_lsp`) gets the whole text on each change, runs it through the compiler up to the analyzer, and sends the errors to the editor. It also offers completion, hover, go to definition, an outline, syntax colours, and the fixes that come with an error.

**The MCP server** (`skein mcp`) has three tools for an AI agent that writes Skein: look up a section of the specification, search it, and compile a file or a project.

**The binary.** `mix release` uses Burrito to make one file that has the Erlang VM in it, for Linux and macOS on x86_64 and arm64. A GitHub workflow builds it for each version tag, and sends requests to the one for Linux on x86_64.
