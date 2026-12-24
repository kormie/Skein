---
title: Runtime
description: The Skein runtime library -- agents, HTTP client, handler dispatch, store, memory, LLM client, queue/schedule dispatch, capability enforcement, trace recording, and HTTP server.
---

## Overview

The Skein runtime (`skein_runtime`) provides the libraries that compiled Skein code calls at execution time. It handles:

- **Agent runtime** -- state machines for Skein agents via `Skein.Runtime.Agent`, built directly on OTP's `:gen_statem` behaviour
- **HTTP client** -- making outbound HTTP requests via `Skein.Runtime.Http`
- **Capability enforcement** -- validating effect calls against declared capabilities
- **Handler dispatch** -- routing HTTP requests to compiled handler functions
- **Queue dispatch** -- subscribing to named queues and dispatching messages via `Skein.Runtime.Queue`
- **Schedule dispatch** -- cron-based scheduling and handler triggering via `Skein.Runtime.Schedule`
- **Store** -- typed, schema-checked in-memory storage with capability enforcement
- **Memory** -- scoped KV storage with namespace isolation via `Skein.Runtime.Memory`
- **LLM client** -- provider-agnostic LLM calls with schema-constrained JSON via `Skein.Runtime.Llm`
- **HTTP server** -- Bandit + Plug HTTP server for serving Skein handlers
- **Event log** -- one log for what the program does: effects, handlers, agents, and its own events, via `Skein.Runtime.EventStore`

The runtime is an OTP application. `skein run` and `skein test` start it before they load your code.

## Runtime Modules

### `Skein.Runtime.Agent`

Runtime support for Skein agent state machines. Wraps `:gen_statem` to manage the agent lifecycle -- starting agents, executing phase handlers, processing transitions, and recording events.

**API:**

```elixir
Skein.Runtime.Agent.start_link(module, args)
#=> {:ok, pid}

Skein.Runtime.Agent.get_phase(pid)
#=> :review

# The fields of `state`, filled from the parameters of `on start`.
Skein.Runtime.Agent.get_state(pid)
#=> %{ticket_id: "t-1"}

# Events are keyed :event with the PascalCase event name from `emit`.
Skein.Runtime.Agent.get_events(pid)
#=> [%{event: "RefundApproved", amount: 100}]
```

**How it works:**

1. `start_link/2` starts a `:gen_statem` process with the agent module and initial args
2. The `init` callback calls the module's `__start_handler__/2` to run the `on start` handler
3. `transition(Phase)` leaves the handler, moves the gen_statem to the new state and queues an `:execute_phase` internal event. In a phase, the step needs an arrow in the phase graph. Without one, the agent crashes
4. The internal event triggers the module's `__phase_handler__/3` for the target phase
5. Phase handlers can transition again, emit events, suspend, or stop the agent
6. `stop()` terminates the agent process normally
7. `emit` appends to the event log at once, queryable via `get_events/1`

`RefundAgent.start(...)` and `RefundAgent.resume(id, Phase.X)` in a Skein module call `start_instance/4` and `resume_instance/5`. Agents started that way run under `Skein.Runtime.AgentSupervisor`.

Each compiled Skein agent generates:
- `start_link/1` -- start the agent with initial params
- `__phases__/0` -- return phase metadata (variants and transitions)
- `__state_fields__/0` -- return the names of the `state` fields that `on start` fills
- `__enums__/0` -- return the JSON Schema of the `Phase` enum
- `__start_handler__/2` -- the `on start(...)` handler
- `__phase_handler__/3` -- phase-specific handlers dispatched by phase name

See the [Agents page](/Skein/runtime/agents/) for detailed documentation.

### `Skein.Runtime.Http`

The HTTP client is the target of compiled `http.get`, `http.post`, etc. calls. A call sends its request once and never repeats it.

**API:**

```elixir
Skein.Runtime.Http.get(url, capabilities)
#=> {:ok, %{status: 200, body: body, headers: headers}} | {:error, http_error}

Skein.Runtime.Http.post(url, body, capabilities)
#=> {:ok, %{status: 200, body: body, headers: headers}} | {:error, http_error}

Skein.Runtime.Http.put(url, body, capabilities)
Skein.Runtime.Http.patch(url, body, capabilities)
Skein.Runtime.Http.delete(url, capabilities)
```

Every call:
1. Percent-encodes characters that a URL cannot carry, and refuses a URL that cannot be requested
2. Checks the URL against `capabilities` via `Skein.Runtime.Capability`
3. If allowed, sends the HTTP request, once
4. Records a trace span with timing and outcome
5. Follows a redirect of a GET, or a 303 answer to any method, by starting again at step 1 with the new URL, at most five times
6. Returns `{:ok, response}` for 2xx responses, `{:error, http_error}` otherwise

A redirected call therefore gives one span for each hop, linked by `redirected_to` and `redirected_from`. The whole call, redirects included, has 30 seconds. Bodies are UTF-8 in both directions; a response that is not valid UTF-8 is read as Latin-1.

For https, the server's certificate and host name are always verified against the operating system's certificate authorities. A computer without them (some small container images) gets `{:error, {:denied, reason}}` for every https call, and nothing is sent; install the package `ca-certificates`. Skein does not bring a list of its own, which would grow old. Plain http needs no certificates.

A response body is never unpacked. The runtime does not ask for a compressed one. If a server sends it all the same, `body` has one character for each byte and `headers` has `content-encoding`.

The client is [Mint](https://hex.pm/packages/mint), because it sends what it is told to send and nothing by itself. Erlang's own `:httpc` sends a request again for as long as the server answers 503 with a short `Retry-After`, and no option turns that off.

Each request has its own connection, which is not kept for the next one. A server may close a kept connection just when the next request goes out, and then a client must either repeat that request or report a failure. With a new connection for each request, neither happens, and calls never wait for each other. The price is a new TCP and TLS handshake for each request.

A call returns as soon as the answer is complete. If the server refuses a large upload before all of it is sent, the rest is not sent. The same is true after a `Timeout`: an upload does not go on behind your program's back. (For https, what is already encrypted can still go out for up to 10 seconds.)

### `Skein.Runtime.Capability`

Provides runtime capability enforcement. The compiler has already rejected undeclared targets that are written in the source, by the same rules. The runtime checks every call, so it also catches the targets that are computed while the program runs.

**API:**

```elixir
Skein.Runtime.Capability.check_http(url, capabilities)
#=> :ok | {:error, reason}

Skein.Runtime.Capability.extract_host(url)
#=> {:ok, host} | {:error, reason}
```

**How checking works:**

1. Extract the host from the URL
2. Filter capabilities to find `http.out` entries
3. If any capability has empty params (wildcard), allow
4. Otherwise, check if the URL host appears in any capability's params. Upper and lower case are the same
5. Return `:ok` or `{:error, "Host 'x' not declared in http.out capabilities"}`

### `Skein.Runtime.Handler`

Dispatches incoming HTTP requests to compiled Skein handler functions. Handles route matching with path parameters, request construction, and response encoding.

**API:**

```elixir
Skein.Runtime.Handler.dispatch(module, method, path, headers, body)
#=> {:ok, status, body, content_type} | {:error, reason}
# content_type is :json, :text, or :html
# {:error, reason}: the module has no handler for this request
```

It raises if the handler fails, and `Skein.Runtime.Router` answers 500. See [When a Handler Fails](/Skein/language/handlers/#when-a-handler-fails).

**Features:**
- Route matching with path parameters (`:id` syntax)
- HTTP method dispatching (GET, POST, PUT, PATCH, DELETE)
- Request map construction with `params`, `headers`, `body`, `method`, `path`
- JSON response encoding via Jason
- Trace span recording for each dispatched request

### `Skein.Runtime.Queue`

In-memory message queue dispatch for compiled Skein queue handlers. Manages subscriptions between queue names and handler functions, dispatching published messages asynchronously.

**API:**

```elixir
Skein.Runtime.Queue.subscribe("order-events", MyModule, :__handler_0__)
#=> :ok

Skein.Runtime.Queue.publish("order-events", %{body: "payload"})
#=> :ok (dispatches asynchronously)

Skein.Runtime.Queue.list_queues()
#=> ["order-events", "priority-events"]
```

Features:
- In-order message delivery within a single queue
- Multiple subscribers per queue
- Trace span recording for each dispatched message
- A handler that crashes or ends in an `Err` is logged and does not stop the others. Its message is not delivered again
- For testing, `subscribe_fn/2` accepts a plain function

### `Skein.Runtime.Schedule`

Cron-based schedule dispatch for compiled Skein schedule handlers. Registered handlers **fire automatically**: a periodic tick (1s by default) evaluates each cron expression against the wall clock and fires matching handlers at most once per cron minute. `Skein.Runtime.Server` registers every `:schedule` entry from a module's `__handlers__/0` at startup, so `skein run` services fire on schedule with no manual intervention.

**API:**

```elixir
Skein.Runtime.Schedule.register("*/5 * * * *", MyModule, :__handler_0__)
#=> :ok

Skein.Runtime.Schedule.trigger("*/5 * * * *")
#=> :ok (triggers all handlers for this expression)

Skein.Runtime.Schedule.parse_cron("0 * * * *")
#=> {:ok, %{minute: "0", hour: "*", day: "*", month: "*", weekday: "*"}}

Skein.Runtime.Schedule.list_schedules()
#=> ["*/5 * * * *", "0 0 * * *"]
```

Features:
- Automatic firing on a configurable tick (`schedule_tick_ms`, default 1s; `schedule_auto_tick: false` disables — the test env does)
- Full 5-field cron matching: `*`, `n`, `a-b`, `*/n`, `a-b/n`, comma lists; weekday 0/7 = Sunday; restricted day-of-month and weekday combine with OR (standard cron rule)
- Per-minute dedup — no duplicate firings within the same cron minute
- Invalid cron expressions are rejected at registration (`{:error, reason}`), and the server then does not start. The compiler uses the same rules, `Skein.Cron`, so a program that compiles has none
- Manual triggering (`trigger/1`) and deterministic clock injection (`tick_at/1`) for testing
- Trace span recording for each fired handler

### `Skein.Runtime.Store`

In-memory key-value storage that compiled `store.table` effect calls target. It is backed by ETS, and its contents are lost when the program stops. Store tables are typed: the capability names the table's record type, the compiler type-checks every operation against it, and writes are schema-checked at runtime.

**API:**

```elixir
Skein.Runtime.Store.get(table, id, capabilities)
#=> {:ok, record} | {:error, :not_found}

Skein.Runtime.Store.put(table, record, capabilities)
#=> {:ok, record}

Skein.Runtime.Store.delete(table, id, capabilities)
#=> {:ok, id}

# Filters are an equality map; the matching records come back wrapped in :ok
Skein.Runtime.Store.query(table, %{status: "active"}, capabilities)
#=> {:ok, [record, ...]}
```

Every operation:
1. Validates `store.table` capability for the target table
2. Performs the ETS operation
3. Records a trace span with timing and outcome
4. Returns `{:ok, _}` / `{:error, _}` — including `query`, whose `:ok` payload is the matching-record list

### `Skein.Runtime.Memory`

Scoped key-value memory for Skein agents and modules. All namespaces share a single ETS table (`:skein_memory`) keyed by `{namespace, agent, key}` -- namespaces are never separate tables. Called by compiled `memory.put`, `memory.get`, `memory.delete`, and `memory.list` effect calls.

**API:**

```elixir
Skein.Runtime.Memory.put("sessions", "key1", %{user: "alice"}, capabilities)
#=> {:ok, %{user: "alice"}}

Skein.Runtime.Memory.get("sessions", "key1", capabilities)
#=> {:ok, %{user: "alice"}}

Skein.Runtime.Memory.delete("sessions", "key1", capabilities)
#=> {:ok, "key1"}

Skein.Runtime.Memory.list("sessions", "user:", capabilities)
#=> ["user:alice", "user:bob"]
```

Every operation:
1. Validates `memory.kv` capability for the target namespace
2. Performs the ETS operation in the shared `:skein_memory` table, keyed by `{namespace, agent, key}` (a single static table — namespace strings are never converted to atoms)
3. Records a trace span with timing and outcome via the unified EventStore
4. A put or a delete also leaves a `:state_change` event, with the value in JSON form
5. Returns `{:ok, _}` or `{:error, _}`

### `Skein.Runtime.Llm`

Calls a model, for text, for JSON that fits a type, for text in pieces, or for an embedding. A backend does the call, and `skein.toml` chooses it.

**API:**

```elixir
Skein.Runtime.Llm.chat("claude-opus-4-8", "You are helpful", "What is 2+2?", capabilities)
#=> {:ok, "4"}

Skein.Runtime.Llm.json("claude-opus-4-8", "Evaluate refund", input, schema, capabilities)
#=> {:ok, %{action: "approve", amount: 100}}

Skein.Runtime.Llm.stream("claude-opus-4-8", "Be helpful", "Hello", on_chunk_fn, capabilities)
#=> {:ok, "Hello, world!"}

Skein.Runtime.Llm.embed("voyage-3-large", "some text", capabilities)
#=> {:ok, [0.013, -0.027, ...]}  (vector dimensionality depends on the model)
```

Every operation:
1. Validates `model` capability for the requested model
2. Asks the backend. Without one in `skein.toml`, that is `TestBackend`
3. For `json/5`, parses the response as JSON and checks it against the schema
4. For `stream/5`, waits for the whole answer, then calls the callback with each chunk in order
5. Records a trace span with the model, the prompt, the answer or error, timing, and outcome
6. Returns `{:ok, _}` or `{:error, error}`, where `error` is one of the tuples below

**Backends** for the `[llm]` section of `skein.toml`:
- `Skein.Runtime.Llm.AnthropicBackend` -- Anthropic Messages API
- `Skein.Runtime.Llm.OpenAiCompatibleBackend` -- any OpenAI-compatible `/chat/completions` server (local model servers, Voyage AI embeddings)
- `Skein.Runtime.Llm.BedrockBackend` -- Amazon Bedrock Converse API (SigV4-signed, with `model_map` remapping to Bedrock model IDs)

**Test backends:**
- `Skein.Runtime.Llm.TestBackend` -- deterministic responses for testing
- `Skein.Runtime.Llm.StreamingTestBackend` -- deterministic streaming chunks for testing

Custom backends implement the `Skein.Runtime.Llm.Backend` behaviour.

**Errors.** An `LlmError` variant in a Skein pattern matches one of these tuples:

| Tuple | Skein variant | Description |
|------|------|-------------|
| `{:parse_failed, raw, expected_type, parse_error}` | `ParseFailed` | Response couldn't be parsed as expected type |
| `{:refused, reason}` | `Refused` | LLM refused to generate a response |
| `{:rate_limit, retry_after_ms}` | `RateLimit` | Rate limited (retry-after in ms) |
| `{:timeout, elapsed_ms}` | `Timeout` | Request timed out |
| `{:content_filtered, filter}` | `ContentFiltered` | Response was filtered by content policy |
| `{:invalid_schema, violations}` | `InvalidSchema` | Response didn't match expected JSON schema |
| `{:provider_error, code, message}` | `ProviderError` | Provider returned an error |
| `{:denied, reason}` | `Denied` | Capability/scope denial |

A backend returns a `Skein.Runtime.Llm.Error` struct, and `Llm.Error.to_abi/1` makes the tuple.

### `Skein.Runtime.Server`

The HTTP server, built on Bandit and Plug. It listens on 127.0.0.1. It also starts the declared supervisors, and registers the schedule, queue and topic handlers.

**API:**

```elixir
Skein.Runtime.Server.start_link(module: MyModule, port: 4000)
#=> {:ok, pid}
```

**Features:**
- One process per connection, so requests of different clients run at the same time
- A router made from the `__handlers__/0` of the module (`Skein.Runtime.Router`)
- Several modules behind one port, with `modules: [...]` in place of `module:`
- A 500 response and a log entry for a handler that crashes or ends in an `Err`
- A 413 response for a request body of more than 8 MB

### `Skein.Runtime.Request`

Provides request body parsing and validation for `req.json[T]()` and `msg.json[T]()` in handlers.

**API:**

```elixir
Skein.Runtime.Request.json(req_map, json_schema)
#=> {:ok, value} | {:error, %Skein.Runtime.ValidationError{}}
```

**Features:**
- Parses JSON request body from the handler's `req` map
- Validates against compile-time JSON Schema derived from Skein type declarations
- Checks required fields and field types (string, integer, number, boolean, array, object), and that an enum holds the name of a variant
- Turns the JSON into a value of the program: atom keys for record fields, variants for enum names, `Some`/`None` for `Option` fields
- Returns a list of what is wrong if the body does not fit. A program sees the error as a `JsonError`

### `Skein.Runtime.EventStore`

The event log. Everything that the program does is written to one ETS table, `:skein_events`, in the order in which it happened. The table keeps the newest 100,000 events; `config :skein_runtime, :event_store_max_events` changes the number.

`skein run` also writes every event to `<project>/.skein/events.db`, a SQLite file, and reads the file back when it starts, so a service sees what it did before a restart. `skein run --no-persist` does not. In Elixir, `Skein.Runtime.EventStore.Persistence.enable(db_path)` does the same.

- The file keeps all events, also those that the table has dropped.
- The program does not wait for the file. If the VM crashes, the last events may not be in it.
- An event that is read back has gone through JSON, so some of its atoms are strings now. The docs of `Skein.Runtime.EventStore.Persistence` say which.

**API:**

```elixir
# Append any event
Skein.Runtime.EventStore.append(%{kind: :http, method: :get, url: "/api"})
#=> :ok (auto-assigns id, timestamp, wall_time, _key)

# What event.log("user.login", ...) in a program calls. The first argument is
# the stream that `capability event.log(...)` names, or nil.
Skein.Runtime.EventStore.log(nil, "user.login", %{user: "alice"}, capabilities)
#=> {:ok, "user.login"}

# Query by kind or any field
Skein.Runtime.EventStore.query(kind: :user_event)
Skein.Runtime.EventStore.query(kind: :state_change, namespace: "sessions")

# Recent events (newest first)
Skein.Runtime.EventStore.recent(10)

# Count events
Skein.Runtime.EventStore.count()
Skein.Runtime.EventStore.count(kind: :llm)

# All events, oldest first
Skein.Runtime.EventStore.snapshot()
#=> [oldest_event, ..., newest_event]

# Clear all events
Skein.Runtime.EventStore.clear()
```

**Event kinds:**

| Kind | Source | Description |
|------|--------|-------------|
| `:http`, `:llm`, `:tool`, `:store`, `:memory`, `:queue`, `:topic`, `:process`, `:timer`, `:uuid`, `:instant` | Effect calls | Effect spans with timing, outcome, method |
| `:handler`, `:schedule`, and `:queue`, `:topic`, `:timer`, `:process` | Handlers and tasks that ran | What came in, and how the work ended |
| `:agent` | [The life of an agent](/Skein/runtime/agents/#the-life-of-an-agent-in-the-event-log) | Start, phase changes, suspend, resume, the end or the crash; carries `agent` and `instance_id` |
| `:idempotent` | `idempotent(key)` | A handler was skipped, because a run with its `key` had succeeded |
| `:annotation` | `trace.annotate(key, value)` | Key-value markers |
| `:user_event` | `event.log(name, data)`, agent `emit` | User-defined structured events; agent emits carry `agent`/`instance_id`/`phase` tags |
| `:state_change` | `memory.put` / `memory.delete` | The key and its new value |
| `:supervisor` | A `supervisor` that gives up | Its name and the reason |

Every event carries: `id` (unique hex), `timestamp` (monotonic microseconds, comparable only until the next restart), `wall_time` (microseconds since the Unix epoch), `kind`, and kind-specific fields. Events from before a restart sort before every event after it.

An effect that runs leaves an event. An `:http`, `:llm` or `:tool` event also has what was sent and what came back, because a [golden test](/Skein/language/testing/#golden-tests) needs both. Two things are not recorded. The headers that a request sends can hold a password. The records of `store.*` and the messages of `queue.publish` and `topic.publish` are of no use to a golden test, and the log should not be one more copy of your data.

An event also says which run it belongs to: `run` is the id of the request, message, tick or timer that caused it, `by` is the id of the agent or task that did it, and `in_tool` is the tool whose implementation did it (`Skein.Runtime.Run`).

### `Skein.Runtime.Trace`

Writes effects to the event log. Each effect (HTTP, memory, LLM, and so on) runs inside `Trace.with_span`, which measures it.

**API:**

```elixir
# Execute a function with automatic tracing
Skein.Runtime.Trace.with_span(%{kind: :http, method: :get, url: url}, fn ->
  {:ok, result}
end)

# Add a trace annotation
Skein.Runtime.Trace.annotate("step", "analysis_complete")

# Query recent events (delegates to EventStore.recent)
Skein.Runtime.Trace.recent_spans(10)

# Record a span manually (delegates to EventStore.append)
Skein.Runtime.Trace.record_span(%{kind: :http, method: :get, url: "/test"})
```

`with_span/2` handles both normal returns and exceptions:
- `{:ok, _}` -> outcome `:ok`
- `{:error, _}` -> outcome `:error`
- Exception -> outcome `:error` with message, then re-raises

### Other Runtime Modules

| Module | Purpose |
|--------|---------|
| `Skein.Runtime.Topic` | In-memory pub/sub topic dispatch — published messages fan out to **all** subscribers of a topic |
| `Skein.Runtime.Timer` | One-shot (`after`) and recurring (`interval`) timers with cancellation, tracked in ETS |
| `Skein.Runtime.Process` | `process.spawn` — short-lived tasks under a DynamicSupervisor with crash isolation and tracing |
| `Skein.Runtime.AgentSupervisor` | Runs the agents that a program starts with `RefundAgent.start(...)`, and finds a running agent by its instance id |
| `Skein.Runtime.Tool` | Tool registry and dispatch — `call/3` executes registered tools with schema-checked input/output |
| `Skein.Runtime.Idempotent` | `idempotent(key)` guard: at most one run per key succeeds. Handlers run inside `run/2`, which frees the key again if the handler fails. The keys are in ETS |
| `Skein.Runtime.Run` | Which run an event belongs to: everything that one request, message, tick or timer caused |
| `Skein.Runtime.Replay` | Runs a golden test against the recording of a run, and makes the recordings. A difference raises `Skein.Runtime.ReplayError` |
| `Skein.Runtime.SupervisorHost` | Starts an OTP supervisor for each `supervisor` declaration, with its agents, and says why when one gives up |
| `Skein.Runtime.JsonSchema` | Reads and writes JSON by walking the derived schema. Shared by `req.json[T]`, `llm.json[T]`, `respond.json`, request bodies, tool input/output, typed stores and the event log |
| `Skein.Runtime.Dynamic` | Field access on a value whose type the compiler does not know, such as a response body |
| `Skein.Runtime.EventStore.Persistence` | Writes the event log to a SQLite file. `skein run` turns it on |

## How Compiled Code Uses the Runtime

The Skein code generator transforms effect calls into runtime calls:

```skein
-- Skein source:
http.get(url)

-- Compiles to (Core Erlang):
call 'Elixir.Skein.Runtime.Http':'get'(Url, Capabilities)
```

```skein
-- Skein source:
store.users.get(id)

-- Compiles to (Core Erlang):
call 'Elixir.Skein.Runtime.Store':'get'("users", Id, Capabilities)
```

```skein
-- Skein source (in a module declaring `capability memory.kv("sessions")`):
memory.put(key, value)

-- Compiles to (Core Erlang) — the namespace comes from the capability
-- declaration, not the call site:
call 'Elixir.Skein.Runtime.Memory':'put'("sessions", Key, Value, Capabilities)
```

```skein
-- Skein source:
llm.chat("claude-opus-4-8", "system prompt", input)

-- Compiles to (Core Erlang):
call 'Elixir.Skein.Runtime.Llm':'chat'("claude-opus-4-8", "system prompt", Input, Capabilities)
```

Where `Capabilities` is a literal list built from the module's `capability` declarations at compile time.

## Dependencies

| Dependency | Purpose |
|-----------|---------|
| `mint` | HTTP client for `http.*` |
| `req` | HTTP client for the model backends |
| `:ssl` (OTP) | HTTPS support |
| `jason` | JSON encoding/decoding |
| `bandit` | HTTP server |
| `plug` | Web framework |
| `ecto_sql`, `ecto_sqlite3` | SQLite, for saving the event log |
| `aws_credentials` | Finding AWS credentials for the Bedrock backend. Started only when that backend needs it |
