# Skein Architecture

## 1. Compilation Pipeline

```
┌──────────────────────────────────────────────────────────────────┐
│                        Skein Compiler                            │
│                                                                  │
│  .skein ──▶ Lexer ──▶ Parser ──▶ Analyzer ──▶ CodeGen ──▶ .beam │
│           (tokens)   (AST)    (typed AST)  (Core Erlang)        │
│                                                                  │
│  Side outputs:                                                   │
│    ├── JSON Schema files (from types)                            │
│    ├── Tool manifests (from tool declarations)                   │
│    └── Structured errors (JSON)                                  │
└──────────────────────────────────────────────────────────────────┘
```

### 1.1 Lexer (`Skein.Lexer`)

**Input:** UTF-8 source text
**Output:** List of `{token_type, location, value?}` tuples

Hand-written tokenizer using binary pattern matching — dependency-free, with precise error positions.

Token categories:

```elixir
# Keywords (reserved, cannot be used as identifiers)
:module, :fn, :let, :match, :type, :enum, :handler, :agent, :tool,
:capability, :supervisor, :test, :scenario, :golden, :on, :emit,
:transition, :stop, :suspend, :implement, :idempotent,
:true, :false

# Operators and punctuation
:eq,          # =
:arrow,       # ->
:pipe,        # |>
:bang,         # !
:question,    # ?
:dot,         # .
:colon,       # :
:comma,       # ,
:lbrace,      # {
:rbrace,      # }
:lparen,      # (
:rparen,      # )
:lbracket,    # [
:rbracket,    # ]
:at,          # @
:ampersand,   # &

# Comparison / arithmetic
:plus, :minus, :star, :slash,
:eq_eq, :neq, :lt, :gt, :lte, :gte,
:and_and, :or_or

# Literals
:int,         # 42
:float,       # 3.14
:string,      # "hello" (with interpolation segments)
:ident,       # variable/function names
:upper_ident, # Type/Module names (start with uppercase)

# Special
:comment,     # -- ...
:newline,     # significant only for error reporting
:eof
```

String tokens with interpolation are represented as a list of segments:

```elixir
# "Hello, ${name}!" becomes:
{:string, {1, 1}, [
  {:literal, "Hello, "},
  {:interpolation, {:ident, {1, 10}, "name"}},
  {:literal, "!"}
]}
```

Location is `{line, column}` — both 1-indexed.

### 1.2 Parser (`Skein.Parser`)

**Input:** Token list
**Output:** `{:ok, [Skein.AST.t()]}` or `{:error, [Skein.Error.t()]}`

Hand-written recursive descent parser. Rationale: better error messages and error recovery than parser generators. The grammar is small enough that hand-writing is tractable.

**Error recovery strategy:** On parse error, skip tokens until the next synchronization point (top-level keyword: `module`, `fn`, `type`, `handler`, `agent`, `tool`). This allows reporting multiple errors per compilation.

**Operator precedence (lowest to highest):**

| Level | Operators | Associativity |
|-------|-----------|---------------|
| 1 | `\|>` | Left |
| 2 | `\|\|` | Left |
| 3 | `&&` | Left |
| 4 | `==`, `!=` | None |
| 5 | `<`, `>`, `<=`, `>=` | None |
| 6 | `+`, `-` | Left |
| 7 | `*`, `/` | Left |
| 8 | `!`, `?` (postfix) | Postfix |
| 9 | `.` (field access) | Left |
| 10 | Function call `f(x)` | — |

### 1.3 AST (`Skein.AST`)

Every AST node is an Elixir struct with a `meta` field for source location. The AST is a direct representation of the source — no desugaring happens in the parser.

```elixir
defmodule Skein.AST do
  # Top-level declarations
  defmodule Module,     do: defstruct [:name, :capabilities, :declarations, :meta]
  defmodule Capability, do: defstruct [:kind, :params, :kind_span, :meta]
  defmodule Fn,         do: defstruct [:name, :params, :return_type, :body, :meta]
  defmodule TypeDecl,   do: defstruct [:name, :fields, :constraints, :meta]
  defmodule EnumDecl,   do: defstruct [:name, :variants, :transitions, :meta]
  defmodule Handler,    do: defstruct [:source, :method, :route, :param, :body, :meta]
  defmodule Agent,      do: defstruct [:name, :capabilities, :state, :phases, :handlers, :fns, :meta]
  defmodule ToolDecl,   do: defstruct [:name, :description, :input, :output, :errors, :implement, :meta]
  defmodule Supervisor, do: defstruct [:name, :children, :strategy, :max_restarts, :meta]
  defmodule Child,      do: defstruct [:target, :options, :restart, :meta]
  defmodule Test,       do: defstruct [:description, :body, :meta]

  # Type nodes
  defmodule TypeRef,       do: defstruct [:name, :params, :meta]  # String, Option[T], Result[T, E]
  defmodule Field,         do: defstruct [:name, :type, :annotations, :meta]
  defmodule Variant,       do: defstruct [:name, :fields, :meta]  # enum variant
  defmodule Annotation,    do: defstruct [:name, :value, :meta]   # @min(0), @unique

  # Expression nodes
  defmodule Let,          do: defstruct [:name, :type, :value, :meta]
  defmodule Match,        do: defstruct [:subject, :arms, :meta]
  defmodule MatchArm,     do: defstruct [:pattern, :guard, :body, :meta]
  defmodule Call,         do: defstruct [:target, :args, :meta]        # fn(args) or module.fn(args)
  defmodule Pipe,         do: defstruct [:left, :right, :meta]
  defmodule FieldAccess,  do: defstruct [:subject, :field, :meta]
  defmodule BinaryOp,     do: defstruct [:op, :left, :right, :meta]
  defmodule UnaryOp,      do: defstruct [:op, :operand, :meta]        # !, ?
  defmodule StringLit,    do: defstruct [:segments, :meta]             # with interpolation
  defmodule IntLit,       do: defstruct [:value, :meta]
  defmodule FloatLit,     do: defstruct [:value, :meta]
  defmodule BoolLit,      do: defstruct [:value, :meta]
  defmodule ListLit,      do: defstruct [:elements, :meta]
  defmodule MapLit,       do: defstruct [:entries, :meta]
  defmodule Block,        do: defstruct [:expressions, :meta]
  defmodule Identifier,   do: defstruct [:name, :meta]
  defmodule FnRef,        do: defstruct [:name, :meta]                 # &function_name
  defmodule Transition,   do: defstruct [:phase, :meta]
  defmodule Emit,         do: defstruct [:event_name, :fields, :meta]
end
```

### 1.4 Analyzer (`Skein.Analyzer`)

**Input:** AST
**Output:** Annotated AST (same structure, with type information added to `meta`) + collected errors

The effect surface the analyzer checks against is not hand-maintained: `Skein.EffectABI`
(C1/#296) is the single registry of every effect/store method signature, provider
contract, and builtin error enum. The analyzer's effect tables and codegen's dispatch
maps are derived from it, the spec §6 signature lines are drift-tested against it in
both directions, and the runtime ABI matrix pins each method's live shapes — so
analyzer/spec/runtime drift is a CI failure, not a doc bug. A snapshot
(`conformance/snapshots/effect_abi.json`) records the registry itself, so that a change to it
is on purpose and shows in the diff.

The analyzer runs multiple passes (the pass groups live in submodules since #315:
`Skein.Analyzer.Purity`, `.Capabilities`, `.AgentChecks`, `.Warnings`):

**Pass 0: Named argument resolution (desugaring)**
- Validate named call arguments (`f(b: 2, a: 1)`) against the callee's declared parameter names (same-module/agent fns and documented effect signatures)
- Rewrite every call into positional order — later passes and codegen only ever see positional arguments
- Error (E0026) on unknown/duplicate names, a positional argument after a named one, or named arguments on a callee without a known signature

**Pass 1: Name resolution**
- Build symbol table of all modules, types, enums, functions, agents, tools
- Resolve identifiers to their declarations
- Error on undefined references

**Pass 2: Type checking**
- Infer types for `let` bindings using local inference
- Check function call argument types against declared parameter types
- Check function return expressions against declared return types
- Validate `match` arm patterns against the subject type
- Check `match` guards: guard-safe expression subset (E0027) and `Bool` type, with pattern bindings in scope
- Check `match` exhaustiveness (all enum variants covered; guarded arms don't count as coverage)
- Validate `!` and `?` operators are used on `Result` types
- Validate constraint annotations against field types (`@min` only on numeric, etc.)
- Reject a Bool that is a statement of its own in a test, where nothing checks it (E0053, `Skein.Analyzer.Assertions`)

**Pass 3: Capability checking**
- Find every effect call in every declaration (`http.*`, `store.*`, `memory.*`, `llm.*`, `tool.*`, `topic.*`, `queue.*`, and the rest of the registry)
- For each one, verify that the module or agent declares a capability of the kind it needs (E0012)
- When the call spells out its target (a host, model, topic, queue, or tool name), verify that a declaration covers it (E0013, E0014). The rule is the runtime's own, and a property test compares the two. Other targets are left to the runtime
- A declaration of a kind that does not exist (E0044), or limited to a target that no call can name (E0048), is rejected before the first pass. Every pass then reads it as its fix would leave it, and a target that has no fix as any target, so that one mistake is one error

**Pass 4: Transition checking (agents only)**
- Extract phase enum with transition declarations
- For each `transition(Phase.X)` call in an `on phase(Phase.Y)` handler, wherever it is, verify `X` is in `Y`'s transition list
- Warn on unreachable phases

**Finding effects.** Five checks need to know where a program calls effects: capability
checking, the unused-capability warning (W0002), the purity of `test` bodies and providers
(E0029), what a scenario declares (E0028, E0052), and the warning about an unused value in
`given` (W0001). All five ask `Skein.Analyzer.Effects`, which walks the tree with
`Skein.AST.children/1`. That function has one clause per AST struct and no fallback, so a new
struct without a clause raises instead of hiding the effects inside it. A test lists every
struct in `Skein.AST` and checks each one.

**Nested agents.** Agents declared inside a module are analyzed with the
full agent pass suite using an env enriched with the module's types, enums,
and capabilities (module-level capabilities apply to the nested agent; the
agent's own declarations win on name collisions).

### 1.5 Code Generator (`Skein.CodeGen.CoreErlang`)

**Input:** Annotated AST
**Output:** Named BEAM binaries (via `:cerl` AST nodes) — one for the module
plus one per nested agent (`module Foo { agent Bar }` produces
`Skein.User.Foo` and `Skein.Agent.Foo.Bar`)

The code generator translates Skein constructs to Core Erlang + Skein runtime calls:

| Skein Construct | Core Erlang / Runtime Target |
|-----------------|------------------------------|
| `module` | Core Erlang module |
| `fn` | Core Erlang function |
| `let` | Core Erlang `let` binding |
| `match` | Core Erlang `case` |
| `match` arm guard (`if`) | Core Erlang clause guard, or a `case` in the arm if it reads a field of a value whose type is not known |
| `pipe` | Nested function calls |
| `!` (unwrap) | `case` with error branch calling `:erlang.error/1` |
| `?` (propagate) | `case` with error branch returning `{:error, e}` |
| String interpolation | Binary construction (`<<>>`) |
| `type` fields | Erlang map construction |
| `handler http` | Function registered with `Skein.Runtime.Handler` |
| `handler queue` | Function dispatched by `Skein.Runtime.Queue` |
| `handler schedule` | Function triggered by `Skein.Runtime.Schedule` |
| `agent` | Module driven by `Skein.Runtime.Agent` (gen_statem) |
| `tool` | `__tools__/0` metadata + `__tool_impl_N__/1` exports, registered via `Skein.Runtime.Tool.register_module/1` |
| `capability` | Metadata stored in module attributes |
| `emit` | Call to `Skein.Runtime.Agent.emit/2`, which appends to `Skein.Runtime.EventStore` |
| `transition`, `stop`, `suspend` | Call to `Skein.Runtime.Agent.leave_handler/1`, a throw that the runtime catches around the handler |
| `RefundAgent.start`, `.resume` | Calls to `Skein.Runtime.Agent.start_instance/4` and `resume_instance/5` |
| `store.*` | Calls to `Skein.Runtime.Store` |
| `memory.*` | Calls to `Skein.Runtime.Memory` |
| `http.*` | Calls to `Skein.Runtime.Http` |
| `llm.*` | Calls to `Skein.Runtime.LLM` |
| `tool.call` | Call to `Skein.Runtime.Tool.call/3` |
| `req.json[T]` | Call to `Skein.Runtime.Request.json/2` with compile-time JSON Schema |

**Core Erlang generation uses the `:cerl` module** to build AST nodes programmatically. This is safer than generating text. The final step calls `:compile.forms/2` to produce `.beam` bytecode.

```elixir
defmodule Skein.CodeGen.CoreErlang do
  def generate(annotated_ast) do
    core_module = to_core_module(annotated_ast)
    {:ok, _, beam_binary} = :compile.forms(core_module, [:from_core, :binary, :return_errors])
    {:ok, beam_binary}
  end
end
```

### 1.6 Schema Generator (`Skein.CodeGen.SchemaGen`)

A separate code generation pass produces JSON Schemas from type declarations and tool manifest files from tool declarations.

```elixir
# Type -> JSON Schema
Skein.CodeGen.SchemaGen.to_json_schema(%AST.TypeDecl{
  name: "RefundRequest",
  fields: [
    %AST.Field{name: "amount", type: %AST.TypeRef{name: "Int"}, annotations: [%AST.Annotation{name: "min", value: 0}]},
    %AST.Field{name: "reason", type: %AST.TypeRef{name: "Option", params: [%AST.TypeRef{name: "String"}]}}
  ]
})

# Produces:
%{
  "type" => "object",
  "required" => ["amount"],
  "properties" => %{
    "amount" => %{"type" => "integer", "minimum" => 0},
    "reason" => %{"type" => "string", "x-skein-optional" => true}
  }
}
```

The schema is the contract for JSON in both directions. `Skein.Runtime.JsonSchema` walks it to turn JSON into program values and back, so no other module converts between the two. Keywords that start with `x-skein-` carry what standard JSON Schema cannot say: `x-skein-optional` marks an `Option`, `x-skein-variants` maps the name of each variant to its atom and its data fields, and `x-skein-tool-output` stands for the output of a tool in another module, whose schema the runtime finds in the tool registry.

Codegen emits the call that writes a value as JSON, because a compiled program holds the atom of a variant and not its name. The analyzer notes the types that codegen needs for this on the AST (`Call.arg_types`, `Emit.field_types`, `RecordLit.field_types`, `FieldAccess.subject_type`, `Handler.body_type`). Every module exports the schemas of its own enums as `__enums__/0`. Where a type is not known, the runtime looks a variant up by its atom in the enums of all the modules that are loaded.

---

## 2. Runtime Architecture

The Skein runtime is an OTP application that provides behaviours, services, and infrastructure for compiled Skein programs.

```
┌─────────────────────────────────────────────────────────┐
│                    Skein Runtime                         │
│                                                         │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  │
│  │ HTTP Server   │  │ Agent Pool   │  │ Queue/Topic  │  │
│  │ (Bandit+Plug) │  │ (DynSuperv)  │  │ Consumer     │  │
│  └──────┬───────┘  └──────┬───────┘  └──────┬───────┘  │
│         │                 │                  │          │
│  ┌──────▼─────────────────▼──────────────────▼───────┐  │
│  │              Handler / Agent Dispatch              │  │
│  └──────┬─────────────────┬──────────────────┬───────┘  │
│         │                 │                  │          │
│  ┌──────▼───────┐  ┌──────▼───────┐  ┌──────▼───────┐  │
│  │ Capability   │  │ Trace        │  │ Tool         │  │
│  │ Enforcer     │  │ Collector    │  │ Registry     │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  │
│                                                         │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  │
│  │ Store (ETS)  │  │ Memory (KV)  │  │ LLM Client   │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  │
└─────────────────────────────────────────────────────────┘
```

### 2.1 Agent Behaviour (`Skein.Runtime.Agent`)

Compiled Skein agents are driven by `Skein.Runtime.Agent`, a `gen_statem` that calls into the generated module's exports:

```elixir
# Generated surface of a compiled agent module
start_link(args)                        # start the gen_statem with initial params
__phases__()                            # phase metadata: variants + valid transitions
__state_fields__()                      # the state fields that on start fills
__enums__()                             # JSON Schema of the Phase enum
__start_handler__(args, state)          # the on start(...) body
__phase_handler__(phase, state, events) # the on phase(Phase.X) bodies, dispatched by phase atom
```

A handler returns `{outcome, events}`. The outcome tells the state machine what to do next: go to a phase, suspend until somebody resumes the agent, or stop. `transition`, `suspend` and `stop` leave the handler with a throw whose tag only the runtime makes, so they work in any expression. A handler that ends without one returns its value as `{:value, value}`, so no value of a program can be taken for a transition. An `Err` there crashes the agent with the error in the reason. Any other value leaves the agent idle, with a warning in the log.

**Starting:** `RefundAgent.start(...)` in Skein source starts the process under `Skein.Runtime.AgentSupervisor`, not linked to the caller and `:temporary`. The process runs `on start` as its first event and not in `init`, so that one slow start does not hold up the supervisor. The caller waits for that event, and not for the phases after it.

**Resuming:** every agent registers its instance id, its module and its current suspension. `RefundAgent.resume(id, Phase.X)` looks them up, so a resume of a busy agent is refused without asking the agent. The agent itself then checks that the phase which suspended has an arrow to `X`, and that it is still in the suspension that the caller saw. When two people resume it at the same moment, the second is refused within a fraction of a second, and does not wait for the phase that the first one started. `Skein.Runtime.Agent.resume/2` is the same for Elixir code that has the process id.

**Durability:** agent state lives only in the gen_statem process. An agent that a supervisor starts again is a new instance: it begins with `on start`, has a new instance id, and so cannot see what the old one wrote with `memory.put`. There is no automatic state checkpoint/resume. What a new instance has to know goes into `store`, which is in memory and lasts as long as the service. Only the event log, which also has the events that agents `emit`, can be saved to disk.

**Instance ID:** Each agent instance gets a unique 16-byte hex ID (via `:crypto.strong_rand_bytes/16`) stored in the process dictionary as `:skein_agent_instance_id`. The `Memory` module reads this transparently to prefix keys with `{agent_name}:{instance_id}:`, providing automatic isolation between concurrent instances. The `list` operation filters and unscopes keys so callers see only their own unprefixed key names.

### 2.2 Capability Enforcer (`Skein.Runtime.Capability`)

Runtime capability enforcement as a second layer behind compile-time checking.

```elixir
defmodule Skein.Runtime.Capability do
  # Called by runtime wrappers before executing effects
  def check!(module, capability_kind, params) do
    declared = get_capabilities(module)
    unless covers?(declared, capability_kind, params) do
      raise Skein.Runtime.CapabilityViolation,
        module: module,
        kind: capability_kind,
        params: params
    end
  end
end
```

Every runtime effect wrapper (HTTP, store, memory, LLM, tool) calls `Capability.check!/3` before executing.

**What a scenario declares (`Skein.Runtime.CapabilityStack`).** A `scenario` declares the
capabilities of its own code, and inside `capability tool.use(T) { ... }` those of each tool it calls.
Each can have a stand-in, `implement(...) -> T { ... }`. The compiler turns the scenario into one
envelope: a map with a closure for each stand-in, keyed by capability kind and target, and the
envelopes of the tools inside it. The test function runs the whole body in
`CapabilityStack.with_envelope/2`. `Tool.call` pushes the envelope that the active one has for the
tool while the tool runs. Only the top of the stack counts, so a tool never uses a stand-in from
outside its envelope. A tool without an envelope is refused, and so is a call to a host or model that
has no stand-in while others have one. Each nondeterministic/external effect resolves in order:
**(1)** a scenario `implement` provider in the active envelope → **(2)** replay (golden trace) →
**(3)** the deterministic test-runner default → **(4)** live (only if explicitly allowed) → **(5)** a
structured failure. `uuid`/`instant` resolve through `Skein.Runtime.Nondeterminism` and `http` through
`Skein.Runtime.Http`, both consulting the stack first; in production the stack is empty.
`Skein.Runtime.Http` follows redirects itself, so every hop passes the capability check and these same
steps. Each hop is one request over a connection of its own (`Skein.Runtime.Http.Exchange`, on Mint),
which is never sent again. The analyzer follows each scenario and each tool through the functions they
use, and rejects a scenario that lacks a declaration it needs (E0028), or that declares something no
call can use (E0052, only when the other passes found no error). Both are in `Skein.Analyzer.Scenarios`.
`implement` providers and `test` bodies must be pure (E0029). The earlier process-dictionary override
(`Skein.Runtime.Dependencies`) is retired.

**Test-runner default policy (`Skein.Runtime.TestPolicy`, #283).** The `skein test` runner installs a
process-scoped policy around each scenario/golden, supplying resolution step **(3)** above. With no
`implement`/replay, `uuid`/`instant` get deterministic generators (incrementing UUID; instant stepping
+1 s from a fixed base, reset per test); a `model` call defaults to a deterministic test backend, but a
*live* backend and any `http.out` request are **blocked** — raising `Skein.Runtime.LiveEffectError`,
which fails the test rather than returning a swallowable `Err`. Live calls are opt-in via the repeatable
`skein test --allow-live <effect>[:<scope>]` flag (gatable tokens `http.out`/`model`/`uuid`/`instant`;
host-scoped for `http.out`; parsed by `TestPolicy.parse_allow_live/1`). Scenario-local
`store`/`memory`/`event.log` state is reset (`TestPolicy.reset_scenario_state/0`) before each test so it
never leaks. Outside the runner (production `skein run`) the policy is inactive and effects resolve
straight to live.

**Context propagation to spawned work (`Skein.Runtime.SpawnContext`).** The capability stack and
the test policy live in the process dictionary, which does not cross a process boundary, so
`process.spawn` and `timer` task bodies would otherwise lose them and silently use the live effects.
`SpawnContext.bind/1` captures both in the process that starts the work (for a timer, the one that
sets it) and returns a wrapper that installs them in the new process before the work runs.
`Skein.Runtime.Timer` binds every work body with it. In production both are empty.

`Skein.Runtime.Process` and `Skein.Runtime.Agent` use `SpawnContext.bind_part/2`, because a task or an
agent is part of the run that starts it. It also takes the run (`Skein.Runtime.Run`, section 2.3) and the
replay of a golden test with it. A replay is a table with one queue of recorded events for each part of
the run, so a task or an agent takes only the events that it made itself, and no event is given out
twice (section 2.12).

**Scoped capability labels (spec §3.2):** for `process.spawn`, `timer`, and `event.log` the capability parameter names a scope label (pool/group/stream). Codegen threads the declared label into every generated runtime call as the first argument — `Process.spawn(pool, task, caps)`, `Timer.after(group, delay, task, caps)`, `EventStore.log(stream, name, data, caps)` — mirroring the `memory.kv` namespace threading. The shared `Capability.check_scoped/3` enforces the label: no capability of the kind blocks the call; a parameterless declaration is unscoped (presence-only); otherwise the call's label must exactly match a declared param (`nil` labels are blocked). The label is recorded on the trace span (`pool:`/`group:`) or stored event (`stream:`). The first declared capability of the kind wins; nested agents list their own capabilities before the module's, so an agent-level label overrides the module's inside the agent (E0017 forbids two declarations in one scope).

### 2.3 Unified Event Store (`Skein.Runtime.EventStore`)

All runtime events — effect spans, trace annotations, user-defined events, and memory state changes — flow through a single append-only event log backed by one ETS ordered set (`:skein_events`), with opt-in SQLite persistence on the ordinary append path (C6/#299): when `Skein.Runtime.EventStore.Persistence` is enabled, every `append/1` write-through-persists asynchronously to `events.db`, `enable/1` reloads persisted history into ETS on restart (deduplicated by event id), and `skein run` enables it by default at `<project>/.skein/events.db` (`--no-persist` opts out). `event_store_snapshot_test.exs` records what each kind of event looks like after it was saved and loaded again. A test there fails when a shape changes, so that a change is on purpose.

```elixir
defmodule Skein.Runtime.EventStore do
  # Append any event (auto-assigns id, timestamp, wall_time, _key);
  # write-through-persists when Persistence is enabled
  @spec append(map()) :: :ok
  def append(event)

  # User-event entry point for compiled event.log() calls; the stream is
  # the scoped capability label threaded in by codegen (nil = unscoped).
  # Ok carries the event name (C1); a scope denial is a visible Err.
  @spec log(String.t() | nil, String.t(), term(), list()) ::
          {:ok, String.t()} | {:error, String.t()}
  def log(stream, event_name, data, capabilities)

  # Query by kind, namespace, or any field
  @spec query(keyword()) :: [map()]
  def query(filters)

  # All events, oldest first
  @spec snapshot() :: [map()]
  def snapshot()
end
```

Event kinds:
- `:http`, `:llm`, `:tool`, `:store`, `:memory`, `:queue`, `:topic`, `:process`, `:timer`, `:uuid`, `:instant` — effect spans with timing. `effects_are_logged_test.exs` calls every effect of the registry and fails if one leaves no event
- `:handler`, `:schedule`, and `:queue`, `:topic`, `:timer`, `:process` for a handler or a task that ran: what came in, and how the work ended. The event is written when the work ends
- `:agent`: the life of an agent, with its name and instance id: `start`, `transition`, `suspend` with the reason, `resume`, `idle`, `stop`, and `crash` with the error
- `:idempotent`: a handler was skipped, because a run with its key had succeeded
- `:annotation` — `trace.annotate(key, value)` markers
- `:user_event` — `event.log(name, data)` user-defined events
- `:state_change` — memory mutation audit trail (put/delete with key/value data)

Every event carries: `id` (unique hex), `timestamp` (monotonic µs, comparable only until the next restart), `wall_time` (µs since the Unix epoch), `kind`, and kind-specific fields. Order across restarts is the order in which events were written: reloaded events sort before every event after the restart. `SqliteBackend.read_recent/2` reads the newest events of a database file over a read-only connection of its own, which is how `skein trace` looks at a running or stopped service.

**Runs (`Skein.Runtime.Run`).** A run is everything that one trigger caused: a request, a message, a tick of a schedule, a firing of a timer, or an agent that a supervisor or Elixir code started. The entry points start one (`Run.new/1`), and `append/1` puts the context of the calling process on every event: `run`, the id of the agent or task that did it (`by`, absent in the process that started the run), and the tool whose implementation did it (`in_tool`). `skein trace --run` and `--golden` take one run out of the log with these. A later request that resumes an agent is a run of its own, but what the agent then does belongs to the run that started it.

Two modules provide domain-specific APIs on top of this store:
- **`Skein.Runtime.Trace`** — timing/instrumentation facade (`with_span/2`, `annotate/2`, `recent_spans/1`). All effect wrappers (HTTP, LLM, etc.) call `Trace.with_span` which delegates to `EventStore.append`.
- **`Skein.Runtime.Memory`** — scoped KV state with capability checking and ETS caching. Each mutation also appends a `:state_change` event, enabling event-sourced reconstruction via `Memory.rebuild_from_events/1`.

### 2.4 LLM Client (`Skein.Runtime.LLM`)

Provider-agnostic LLM client with schema-constrained decoding.

Backends are pluggable: a module implementing `Skein.Runtime.Llm.Backend`, or a `{module, config}` tuple for parameterized backends. `AnthropicBackend` is the production backend; `BedrockBackend` serves AWS Bedrock (Converse API with SigV4 request signing; credentials from config/env or the AWS credential chain — `AWS_PROFILE` files, IAM Identity Center / SSO via `Skein.Runtime.Llm.AwsSsoProvider` (the `aws sso login` token cache + `GetRoleCredentials`), EKS IRSA via `Skein.Runtime.Llm.AwsWebIdentityProvider`, ECS task roles, EC2 IMDSv2 — started on demand, cached, and refreshed; real token streaming via `converse-stream`, decoding AWS's binary event-stream framing with the pure `Skein.Runtime.Llm.EventStream` codec; `region`/`base_url` config, and a `model_map` for inference-profile IDs — ARN-form model IDs are rejected with a structured error); `OpenAiCompatibleBackend` serves dev traffic from any local server speaking `POST {base_url}/chat/completions` (oMLX, Ollama, LM Studio, llama.cpp, vLLM), with a `model_map` remapping capability model names to locally hosted ones so source never changes between environments. The active backend comes from the project's `skein.toml` `[llm]` / `[env.<name>.llm]` profile, resolved by `skein run`/`skein test` via `--env` or `SKEIN_ENV` (`Skein.CLI.Config`). Every llm trace span records the `backend` (and `base_url` for local servers) that served the call.

```elixir
defmodule Skein.Runtime.LLM do
  @callback chat(opts :: keyword()) :: {:ok, String.t()} | {:error, LlmError.t()}
  @callback json(schema :: map(), opts :: keyword()) :: {:ok, map()} | {:error, LlmError.t()}
  @callback stream(opts :: keyword()) :: {:ok, Enumerable.t()} | {:error, LlmError.t()}
end
```

The `json` function:
1. Generates a JSON Schema from the Skein type parameter
2. Includes the schema in the LLM prompt (provider-specific format)
3. Parses the response as JSON
4. Validates against the schema and turns the JSON into a program value
5. Returns `{:ok, decoded}` or `{:error, %LlmError{...}}` with rich error detail

```elixir
defmodule Skein.Runtime.LLM.Error do
  defstruct [:kind, :detail]

  @type t :: %__MODULE__{
    kind: :parse_failed | :refused | :rate_limit | :timeout |
          :content_filtered | :invalid_schema | :provider_error,
    detail: map()
  }
end
```

### 2.5 Tool Registry (`Skein.Runtime.Tool`)

Compiled tool declarations register with the tool registry (an ETS table owned by `EtsTables`) when their module is loaded — the CLI's compile/build/test/run paths call `register_module/1` after loading each module.

```elixir
defmodule Skein.Runtime.Tool do
  # Reads __tools__/0 metadata and registers each tool (idempotent)
  def register_module(mod)

  # Register a single tool by name/schema/implementation
  def register(name, schema, impl)

  # Callers invoke tools through this (capability-checked)
  def call(name, input, capabilities)

  # Registry reads
  def list(capabilities)
  def schema(name, capabilities)
end
```

Tool execution is wrapped in:
1. Capability check (is the caller allowed to use this tool?)
2. Trace span (recorded, so live traces are replayable)
3. Scenario capability envelope (scenario-provided `implement` providers, if any — a transparent no-op in production)
4. Replay interception (an active replay context serves recorded results instead of executing the implementation)
5. Input validation (against the declared schema), and conversion to program values for the `implement` block
6. Output validation and conversion in the same way, and result return

(Tool `policy { ... }` blocks were removed from the language in #319 — there is no rate-limit/approval policy layer.)

### 2.6 Store (`Skein.Runtime.Store`)

ETS-backed dynamic store providing the `store.*` API — typed since C5 (#255).

Every `store.table` capability names a record type — `capability store.table("games", Game)` where `Game` is a declared type with exactly one `@primary` field (violations are E0043). The analyzer types the methods against it (`get`/`put` as `Result[Game, StoreError]`, `delete` as `Result[PK, StoreError]`, `query` as `Result[List[Game], StoreError]`) and argument-checks records and keys (E0020).

Codegen emits calls like `Skein.Runtime.Store.get("games", id, capabilities)` — table names are plain strings (never converted to atoms, since they can come from arbitrary program input and atoms are not garbage-collected). For `put`, codegen additionally threads the record type's derived JSON Schema — `Store.put(table, record, schema, capabilities)` — and the runtime schema-checks every write (a wrong-shaped record is `Err(StoreError.Failed(reason))`, defense in depth behind the compile-time check). All logical tables share a single ETS table (`:skein_store`, owned by `EtsTables`) keyed by `{table_name, id}`. Every operation is:

1. Checked against the caller's declared `store.table(...)` capabilities — a denial is `{:error, {:denied, reason}}` (`Err(StoreError.Denied(reason))`)
2. Wrapped in a trace span (timing, metadata, outcome)
3. Returned as `{:ok, result}` or a structured error — a `get` miss is `{:error, :not_found}` (`Err(StoreError.NotFound)`)

The store is in memory only: its contents are lost when the node stops. The event log is the only thing the runtime saves to disk (section 2.3).

### 2.7 Memory (`Skein.Runtime.Memory`)

Scoped key-value store for agent working memory.

```elixir
defmodule Skein.Runtime.Memory do
  # The namespace comes from the memory.kv capability declaration;
  # codegen threads it into every call along with the capability list
  def put(namespace, key, value, capabilities)
  def get(namespace, key, capabilities)
  def get!(namespace, key, capabilities)   # raises on missing
  def delete(namespace, key, capabilities)
  def list(namespace, prefix, capabilities)
end
```

Backed by a single ETS table (`:skein_memory`, keyed `{namespace, key}`, owned by `EtsTables`) — fast and ephemeral. Inside a running agent, keys are additionally prefixed with the agent name and instance ID (read from the process dictionary) for isolation between concurrent instances. Each `memory.put`/`memory.delete` also appends a `:state_change` event to the EventStore, with the value in JSON form, so memory state can be reconstructed from the event stream (`Memory.rebuild_from_events/1`); there is no durable database-backed memory in 1.0.

### 2.8 Queue Dispatch (`Skein.Runtime.Queue`)

GenServer-based in-memory message queue for compiled `handler queue` declarations. Manages subscriptions between queue names and handler functions, dispatching published messages asynchronously.

```elixir
defmodule Skein.Runtime.Queue do
  def subscribe(queue_name, module, handler_fn)
  def subscribe_fn(queue_name, fun)  # for testing
  def publish(queue_name, message)
  def list_queues()
  def reset_all()
end
```

**How it works:**
1. At startup, compiled queue handlers register via `subscribe/3`
2. `publish/2` dispatches messages to all subscribers asynchronously via GenServer cast
3. Each dispatch is wrapped in a trace span
4. A handler that crashes, or ends in an `Err`, is logged and traced as an error, and the dispatcher goes on (`Skein.Runtime.BackgroundHandler`, shared with topics and schedules). The message is not delivered again
5. Messages are delivered in order within a single queue
6. Messages to unsubscribed queues are silently dropped

### 2.9 Schedule Dispatch (`Skein.Runtime.Schedule`)

GenServer-based cron-style scheduling for compiled `handler schedule` declarations.

```elixir
defmodule Skein.Runtime.Schedule do
  def register(cron_expr, module, handler_fn)
  def register_fn(cron_expr, fun)  # for testing
  def trigger(cron_expr)
  def parse_cron(expr)
  def list_schedules()
  def reset_all()
end
```

**How it works:**
1. At startup, compiled schedule handlers register with their cron expression
2. `trigger/1` fires all handlers registered for a given expression (used in tests)
3. `parse_cron/1` validates 5-field cron expressions (minute, hour, day, month, weekday)
4. Each triggered handler is wrapped in a trace span

### 2.10 HTTP Server (`Skein.Runtime.Router` + Bandit)

Production-grade HTTP serving using Bandit + Plug.

- `Skein.Runtime.Router` dynamically builds a Plug module from compiled handler metadata (`__handlers__/0`)
- Routes HTTP requests to `__handler_N__/1` functions with parameter extraction
- Answers 500 and logs the reason when a handler crashes or ends in an `Err` (`Skein.Runtime.HandlerError`)
- `Skein.Runtime.Request.json/2` parses and validates request bodies against compile-time JSON Schema, and turns them into program values

### 2.11 LLM Streaming (`Skein.Runtime.Llm.stream/5`)

Streaming extension to the LLM client. Uses a callback-based API where chunks are delivered to the caller as they arrive, then assembled into the final response.

```elixir
Skein.Runtime.Llm.stream(model, system, input, on_chunk_fn, capabilities)
#=> {:ok, "assembled response text"}
```

The backend behaviour defines an optional `stream/3` callback returning `{:ok, [chunks]}`. For testing, `StreamingTestBackend` returns a fixed sequence of chunks.

The event is written before the callback gets the first piece, because the callback can make calls of its own, and a golden test needs the events in the order of the calls. Its `response` is the list of the pieces, so that the test delivers the same ones.

### 2.12 Replay (`Skein.Runtime.Replay`)

Runs a golden test against the recording of a run, and makes such recordings.

```elixir
defmodule Skein.Runtime.Replay do
  # The events of a run, reduced to what a test needs, and the text of the file
  # (`skein trace --golden`)
  @spec recording([map()]) :: [map()]
  @spec to_json([map()]) :: String.t()

  # Reads such a file, or raises
  @spec load_trace(String.t()) :: [map()]

  # Runs the body of a golden test with a recording
  @spec with_replay([map()], (-> result)) :: result when result: var

  # The next recorded answer for a call of this kind. Raises
  # Skein.Runtime.ReplayError if the recording has another call here, or none
  @spec next_response(atom(), map()) :: {:ok, term()} | :no_replay

  # The same for what is known only when a step ends, such as how it failed
  @spec compare(map() | nil, map()) :: :ok

  # In a golden test, waits until an agent or task has nothing left to do
  @spec settle((-> term())) :: :ok
end
```

A compiled golden test calls `load_trace/1` and then its body in `with_replay/2`.

**Which event comes next.** The recording is split into one queue for each part of the run (the process that started it, and each agent and task, by `by`) and each kind of effect. All queues are in one ETS table that the processes of the test share. A part takes only its own events, because the order of the calls of one process is the same in each run, and the order of the calls of two processes is not. An agent or a task finds its events by its id, so it gets the recorded id when it starts.

**What each effect does:**

- **LLM:** `Skein.Runtime.Llm` uses `Skein.Runtime.Llm.ReplayBackend` in place of the configured backend. The answer is recorded as the model gave it, so `llm.json[T]` decodes it by the type that the program has now
- **HTTP:** `Skein.Runtime.Http` gives the recorded `status`, `response_body` and `response_headers`. A redirected call was recorded as one span for each hop, and replays through the same checks, one recorded event for each hop. A span whose redirect was followed carries `redirected_to`; a recorded redirect without it replays as `Status`, which is what the program got. A call that got no complete answer has no `status`; its `error` (`"Timeout"` or `"ConnectionFailed"`) replays as itself. Recordings from before `error` was kept replay as `Timeout` if the call took 30 seconds, otherwise as `ConnectionFailed`
- **Tool calls:** `Skein.Runtime.Tool.call/3` gives the recorded `response` or `error` without executing the implementation. An `error` that is text and not JSON means that the call crashed, and it crashes again. The same goes for a model call. The events of the implementation have `in_tool`, and are not part of a recording. `tool.list` and `tool.schema` read the local registry
- **`uuid` and `instant`:** the recorded value
- **Agents:** each step of the life of the agent is compared with the recorded one
- **`process.spawn` with work:** the task runs, and how it ends is compared with the recorded end

`start_instance/4`, `resume_instance/5` and `spawn/4` wait until the agent or task has come to rest (`settle/1`), so that the body of the test sees what it did and nothing runs on after it. Timers and messages are not replayed: each firing and each message is a run of its own.

**Differences.** A call is compared by its name and then by what it sends (`model`, `system`, `input`, `method`, `url`, `request_body`, `name`). A step of an agent or the end of a task is compared by its phases, `reason`, `outcome` and `error`. A field that the recording leaves out is not compared. JSON is compared as JSON, and a recorded `url` is percent-encoded first, so a hand-written recording may hold it as the program wrote it. The first difference raises `Skein.Runtime.ReplayError`, which no program can catch, and `with_replay/2` raises it again if it happened in an agent or a task. An `http`, `llm`, `tool`, `agent` or `process` event that is left over at the end is a difference too, and so is a mistake in the recording that shows only when its event is needed. A test never falls back to a real call. Capability checks run exactly as in live mode, before the recording is consulted. A call marked `not_sent` was refused by them; it has no answer, so it is not part of a recording, and the check refuses the call again.

---

## 3. Supervision Tree

```
SkeinRuntime.Application (Application)
└── SkeinRuntime.Supervisor (Supervisor, one_for_one)
    ├── Skein.Runtime.EtsTables (GenServer — owns ALL named runtime ETS
    │     tables: memory, store, event store, timers, tool registry, ...)
    ├── Skein.Runtime.EventStore.Persistence (GenServer: saves the event log
    │     to SQLite when saving is turned on)
    ├── Skein.Runtime.Process (DynamicSupervisor — process.spawn tasks)
    ├── Skein.Runtime.AgentSupervisor (Supervisor, one_for_all: the agents that
    │     a program starts, and the registry of all running agents)
    ├── Skein.Runtime.Queue (GenServer — queue dispatch)
    ├── Skein.Runtime.Topic (GenServer — pub/sub fan-out)
    ├── Skein.Runtime.Schedule (GenServer — cron dispatch)
    ├── Skein.Runtime.Timer (GenServer — timers)
    └── Skein.Runtime.Idempotent (GenServer: deletes expired keys)
```

`EtsTables` starts first so sibling processes (and everything after app
start) can request named tables that outlive their callers. Store, Memory,
EventStore, and Tool are plain modules over those ETS tables, not
supervised processes of their own; `Skein.Runtime.Capability` checks are
pure functions over the capability lists codegen threads into each call.

Outside this tree:

- **Agents** that Elixir code starts with the compiled module's `start_link/1`,
  or that are children of a declared supervision tree (below).
- **Declared supervisors** (`supervisor` blocks): `Skein.Runtime.Server` starts
  them before the HTTP server and is linked to them. For each entry of
  `__supervisors__/0`, `Skein.Runtime.SupervisorHost` starts one OTP `Supervisor`
  with the agents that the entry names. The compiler has checked these, so there is
  no child that could be left out. When a supervisor gives up, the server ends with
  `{:shutdown, {:supervisor_gave_up, message}}`, and `skein run` prints the message
  and exits with status 1. An agent whose `on start` fails keeps the server from
  starting, unless it is `temporary`.
- **HTTP serving** is started by `skein run` via `Skein.Runtime.Server`
  (Bandit + the Plug router built from `__handlers__/0` metadata).

---

## 4. Build Output for a Compiled Skein Service

`skein build <project> --output <dir>` compiles every `.skein` file under `src/` and writes one `.beam` file per generated module into the output directory (a source file with nested agents produces several). Without `--output` it only checks the files:

```
_build/beam/
├── Elixir.Skein.User.MyService.beam
├── Elixir.Skein.Agent.MyService.MyAgent.beam
└── ...
```

That is the entire build artifact — there is no OTP release assembly (no `bin/` start scripts, no `releases/<vsn>/sys.config`, no `vm.args`). To run a service, `skein run <project>` (or `skein run <file.skein>`) compiles the source, stops with the diagnostics if a file does not compile, and starts the runtime in the foreground (Bandit HTTP server plus queue/schedule/timer dispatch). Packaging a self-contained OTP release around the compiled `.beam` files is future work, not a current capability.

---

## 5. Test Infrastructure

Skein supports three built-in test constructs that compile to BEAM alongside application code:

### 5.1 Unit Tests (`test`)

```skein
test "addition works" {
  assert 1 + 1 == 2
}
```

Compiles to `__test_N__/0` functions. The `__tests__/0` metadata includes description and kind (`:test`).

### 5.2 Scenario Tests (`scenario`)

```skein
scenario "refund flow" {
  given {
    ticket_id: "t-123"
    amount: 100
  }
  expect {
    assert ticket_id == "t-123"
    assert amount == 100
  }
}
```

Variables from the `given` block are in scope during the `expect` block. Kind: `:scenario`.

> **Scenario-scoped capability environments (shipped — #282/#283).** The 2026-06-15 reset replaced
> the superseded `via &stub` override design with **nested capability envelopes** scoped to the tool
> under test:
>
> ```skein
> scenario "refund sends id header" {
>   capability tool.use(Billing.Refund) {
>     capability http.out("api.stripe.com") {
>       implement(req: HttpRequest) -> Result[HttpResponse, HttpError] { ... }
>     }
>     capability uuid    { implement() -> Uuid { ... } }
>     capability instant { implement() -> Instant { ... } }
>   }
>   expect { let r = tool.call(Billing.Refund, { ticket_id: "t_123" })!  assert r.status == "ok" }
> }
> ```
>
> A scenario declares the **complete** capability environment a tool may exercise; nested
> capabilities are scoped to that tool's execution, and those written directly in the scenario to its
> own calls; `implement` blocks are local, typed, and pure;
> production callers still declare only `capability tool.use(T)`. The analyzer computes a tool
> **effect summary** (transitive) and rejects incomplete envelopes; the runtime maintains a
> **dynamic capability stack** resolving each effect `implement → replay → test-default → live →
> structured failure` (the former `Skein.Runtime.Dependencies`/`with_overrides` mechanism was
> retired). Full design:
> [`docs/design/scenario-capability-environments.md`](https://github.com/kormie/Skein/blob/main/docs/design/scenario-capability-environments.md).

### 5.3 Golden Tests (`golden`)

```skein
golden "a refund that a person approves" from trace "traces/refund.json" {
  let id = RefundAgent.start(ticket_id: "t-1")!
  assert RefundAgent.resume(id, Phase.Refund) == Ok(id)
}
```

Runs the body against the recording of an earlier run (section 2.12). `skein trace --golden traces/refund.json`
makes the recording. Kind: `:golden`.

### 5.4 CLI Integration

`skein test` discovers all compiled test functions, runs them, and reports results grouped by kind with pass/fail counts.

---

## 6. Language Server (`skein_lsp`)

The `skein_lsp` application provides IDE integration via the Language Server Protocol:

| Feature | Description |
|---------|-------------|
| Diagnostics | Real-time error reporting from the compiler pipeline |
| Completions | Keyword, type, function, and capability completions |
| Hover | Type information and documentation on hover |
| Semantic Tokens | Syntax highlighting via semantic token classification |
| Document Symbols | Outline view of modules, functions, types, agents, etc. |

Built on the `gen_lsp` library. The server re-compiles on document change and pushes diagnostics to the editor.

---

## 7. Distribution

The CLI (`skein_cli`) supports building standalone binaries via Burrito, a cross-compilation framework that packages BEAM releases into single executables.

**Supported targets:**
- Linux x86_64
- Linux aarch64
- macOS x86_64
- macOS aarch64 (Apple Silicon)

Build workflow: `mix release` + Burrito wrapping → single binary per platform. CI (GitHub Actions) automates this on version tags.
