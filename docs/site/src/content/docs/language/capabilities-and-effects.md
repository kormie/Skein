---
title: Capabilities and Effects
description: How a module declares the side effects it may have, and what checks them.
---

## Overview

A module declares the side effects it may have. Each declaration is called a **capability**. Any function that performs I/O -- HTTP requests, stored records, model calls -- must be authorized by a capability declaration at the module level. The compiler checks this, and the runtime checks it again on every call. [What Gets Checked, and When](#what-gets-checked-and-when) has the details.

A capability is a permission, not a value. A module declares it once, for all the code inside the module. You never pass a capability to a function, return one, or store one.

This design ensures:
- **Visibility:** You can see what a module's own code can do by reading its capability declarations
- **Security:** A call to an effect the module did not declare does not compile
- **Auditability:** Every effect call is traced with timing and outcome

## Capability Declarations

Capabilities are declared at the top of a module with the `capability` keyword:

```skein
module UserService {
  capability http.out("api.example.com")
  capability http.out("auth.example.com")

  fn fetch_user(id: String) -> Result[HttpResponse, HttpError] {
    http.get("https://api.example.com/users/${id}")
  }
}
```

### Syntax

```skein
capability <namespace>.<kind>
capability <namespace>.<kind>(<params>)
```

### Available Capabilities

| Capability | Purpose | Parameters |
|------------|---------|------------|
| `http.out` | Outbound HTTP requests | Host (optional), on any port, over http or https |
| `http.in` | Inbound HTTP handlers | Route prefix (optional, not checked) |
| `store.table` | Access to one table of records kept in memory | Table name, record type (a declared `type` with one `@primary` field) |
| `memory.kv` | Scoped KV memory | Namespace name |
| `model` | LLM model access | Provider (not checked), model identifier |
| `tool.use` | Tool execution | Tool name |
| `queue.publish` | Publish to a named queue | Queue name |
| `queue.consume` | Inbound queue handlers | Queue name (optional, not checked) |
| `topic.publish` | Publish to a named topic | Topic name |
| `topic.consume` | Subscribe to a named topic | Topic name (not checked) |
| `schedule.trigger` | Cron-based schedule handlers | Cron expression (optional, not checked) |
| `process.spawn` | Background tasks, and starting and resuming agents | Pool name (optional) |
| `timer` | One-shot and recurring timers | Timer namespace (optional) |
| `event.log` | Structured event logging | Log namespace (optional) |
| `uuid` | `uuid.new()` — capability-gated randomness | None |
| `instant` | `instant.now()` — capability-gated clock reads | None |

This is the whole list. Any other kind is a compile error, E0044. If a real kind is close to what you wrote, the error offers it as the fix. A parameter marked "not checked" is a note for the reader: nothing compares it with the program.

A parameter is a fixed text between quotes, without `${...}`, so that the source says what the program may do. Anything else is a compile error, E0048. Only `tool.use` has the name of a tool, without quotes, and `store.table` has the name of a type after the name of the table. A table has one record type in the whole module, also if several agents declare it. If another file declares the table too, its record type needs the same fields (E0043).

One parameter too many is E0048 as well. `uuid` and `instant` take none. `memory.kv`, `event.log`, `process.spawn` and `timer` take one. `model` and `store.table` take two, so write one declaration for each model or table. The other kinds take any number: each host, topic, queue or tool is one more that is allowed, and a parameter marked "not checked" stays a note.

### Wildcard Capabilities

A capability without parameters acts as a wildcard:

```skein
module OpenClient {
  capability http.out  -- allows HTTP to any host

  fn fetch(url: String) -> Result[HttpResponse, HttpError] {
    http.get(url)
  }
}
```

Use wildcard capabilities sparingly -- explicit host lists are preferred for security.

### Capabilities and Tools

Calling a tool needs `capability tool.use(ToolName)` and nothing else. The effects inside the tool are covered by the capabilities of the module that declares it, and the compiler does not report them to the caller. So a module's declarations tell you which tools it may call, and the tool's own module tells you what those tools may do.

A `scenario` is the one place that spells out a tool's effects. It declares each tool it calls and, inside that declaration, the effects the tool has and what stands in for them. This is the tool's **envelope**:

```skein
module Warehouse {
  capability http.out("api.warehouse.example")
  capability tool.use(Stock.Reachable)

  tool Stock.Reachable {
    description: "Is the stock service up?"
    input { region: String }
    output { up: Bool }
    implement {
      let answer = http.get("https://api.warehouse.example/health/${region}")
      Ok({ up: Result.is_ok(answer) })
    }
  }

  scenario "the stock service answers" {
    capability tool.use(Stock.Reachable) {
      capability http.out("api.warehouse.example") {
        implement(req: HttpRequest) -> Result[HttpResponse, HttpError] {
          Ok(HttpResponse { status: 200, body: {}, headers: {} })
        }
      }
    }
    expect { assert tool.call(Stock.Reachable, { region: "eu" })!.up }
  }
}
```

If the envelope leaves out a host, a model, `uuid`, `instant`, or another tool that the tool uses, the module does not compile (E0028). The same goes for a scenario that calls a tool without an envelope, also when the call is in a function that the scenario uses.

The other way around, a stand-in or an envelope that no call uses is an error too (E0052). You cannot test against a stand-in for `api.warehouse.example` while the program calls another host, and not notice it.

## Effect Calls

Effect calls look like regular function calls with a namespace prefix.

### HTTP Effects

```skein
http.get(url)
http.post(url, body)
http.put(url, body)
http.patch(url, body)
http.delete(url)
```

A call sends its request once. Skein never repeats it for you, whatever the server answers and whenever the connection drops: a 503 is `Err(HttpError.Status(503, body))` at once, and your program decides what to do. After `Timeout` or `ConnectionFailed` the server may still have received the request, so before you repeat a payment, make sure that the server can tell a repeated one from a new one.

`http.get` follows redirects, at most five in one call. The other methods follow only a 303 answer, with a GET. Every hop is checked as if your program had made that call itself, so an allowed host cannot send your program to a host you did not declare. Any other redirect of a POST, PUT, PATCH or DELETE comes back as `Err(HttpError.Status(code, body))`, because only your program knows if it is safe to write again. That error does not hold the new address. The recorded event does, in `response_headers`, but `skein trace` does not print it.

Text is UTF-8 in both directions. In a URL such as `/search?q=${query}`, characters after the host that a URL cannot carry are percent-encoded for you. Four characters keep their meaning in a query, so write them as escapes when they are part of a value: `%` (`%25`), `#` (`%23`), `&` (`%26`) and `+` (`%2B`). A `%` that does not start an escape, as in `50% off`, is `Err(HttpError.InvalidRequest(reason))`.

Response headers have names in lower case. When a header is repeated, its values are joined with `", "`. The values of `set-cookie` are joined with a line break instead, because a cookie can have a comma inside it: `String.split(cookies, "\n")` gives them one by one. A `location` is one URL, so only the first one is kept.

### Store Effects

```skein
store.users.get(id)
store.users.put(record)
store.users.delete(id)
store.users.query(filter)
```

A filter names fields of the record, each with the value that it has to have: `store.users.query({ role: "admin", active: true })`. `{}` gives every record. For an `Option` field, write the value itself, as in a record literal. A `String` will do for an `Email` or a `Url`, and the other way round. A name that is no field of the record, and a value of another type, are errors (E0020).

### Memory Effects

```skein
memory.put(key, value)
memory.get(key)
memory.delete(key)
memory.list(prefix)
```

Memory is scoped by namespace, but the namespace never appears at the call site: the `capability memory.kv("namespace")` declaration names it, and the compiler adds it to every memory call. Each running agent has a [memory of its own](/Skein/language/agents/#memory) in the namespace, and all other code shares one.

The compiler does not know what a key holds, so it lets a program use the value of `memory.get` as any type, and a wrong one is found only when the program runs.

### LLM Effects

```skein
llm.chat("claude-opus-4-8", "system prompt", input)
llm.json[RefundDecision]("claude-opus-4-8", "system prompt", input)
llm.stream("claude-opus-4-8", "system prompt", input)
llm.embed("voyage-3-large", input)
```

`llm.chat` returns unstructured text. `llm.json[T]` returns a parsed map constrained by a JSON schema derived from type `T` at compile time. `llm.stream` returns the assembled response text after streaming all chunks. `llm.embed` returns a vector (list of floats) for use in semantic search and RAG patterns. All four require a `capability model(...)` declaration.

#### Type-Parameterized JSON (`llm.json[T]`)

The `llm.json[T]` syntax takes a type parameter in square brackets. The compiler looks up the type declaration and generates the corresponding JSON Schema, which is passed to the LLM runtime for schema-constrained decoding:

```skein
module RefundService {
  type RefundDecision {
    action: String @one_of(["approve", "deny", "escalate"])
    amount: Int @min(0)
    reason: String
  }

  capability model("anthropic", "claude-opus-4-8")

  fn decide(ticket: String) -> RefundDecision {
    llm.json[RefundDecision]("claude-opus-4-8", "Decide if this warrants a refund.", ticket)!
  }
}
```

The generated schema for `RefundDecision` includes all type information and constraint annotations:

```json
{
  "type": "object",
  "properties": {
    "action": { "type": "string", "enum": ["approve", "deny", "escalate"] },
    "amount": { "type": "integer", "minimum": 0 },
    "reason": { "type": "string" }
  },
  "required": ["action", "amount", "reason"]
}
```

A call without a type is an error (E0056). If any JSON will do, the type is `Json`:

```skein
llm.json[Json]("claude-opus-4-8", "Return JSON.", input)
```

This uses an empty schema (`{}`) which accepts any valid JSON.

### Request Body Validation (`req.json[T]()`)

Inside HTTP handlers, `req.json[T]()` parses the request body as JSON and validates it against the schema derived from type `T`:

```skein
module UserService {
  capability http.in

  type CreateUser {
    email: String
    name: String
  }

  handler http POST "/users" (req) -> {
    let user = req.json[CreateUser]()?
    respond.json(201, user)
  }
}
```

The compiler generates a JSON Schema from `CreateUser` at compile time. At runtime, `req.json[T]()` parses the request body, validates it, and turns it into a value of type `T`, with enum variants that `match` recognizes. [Values as JSON](/Skein/language/types/#values-as-json) shows what each type looks like in the body. It gives a `Result[T, JsonError]`. With `?` or `!`, a body that does not fit is answered with status 400. [Request Body Validation](/Skein/language/handlers/#request-body-validation) shows what is in the error.

### Tool Effects

```skein
tool.call(CreateRefund, args)
tool.list()
tool.schema(CreateRefund)
```

Tool effects require a `capability tool.use(ToolName)` declaration. See the [Tools](/Skein/language/tools/) page for full documentation on tool declarations and calling.

### Topics

Topics provide pub/sub messaging with fan-out delivery. Every subscriber to a topic receives every published message.

```skein
-- Publishing requires topic.publish capability
capability topic.publish("order.events")

topic.publish("order.events", data)
```

The `topic.publish(name, data)` effect publishes `data` to all handlers subscribed to the named topic.

To consume from a topic, declare a `topic.consume` capability and a `handler topic` block:

```skein
capability topic.consume("order.events")

handler topic "order.events" (msg) -> {
  -- Every subscriber receives every message
  respond.json(200, "processed")
}
```

See the [Handlers](/Skein/language/handlers/) page for full topic handler documentation.

### Trace

`trace.annotate(key, value)` adds key-value metadata to the trace log. Unlike other effects, trace annotations do **not** require a capability declaration -- they are always available in any module, agent, or handler.

```skein
module UserService {
  capability http.in

  handler http GET "/greet/:name" (req) -> {
    let name = req.params.name
    trace.annotate("user", name)
    respond.json(200, "hello")
  }
}
```

Annotations are recorded as trace entries with `kind: :annotation` alongside regular effect spans. They appear in `Skein.Runtime.Trace.recent_spans/1` output interleaved with HTTP, memory, and LLM spans.

In agents, use `trace.annotate` to enrich trace context with business-relevant data:

```skein
agent RefundAgent {
  capability model("claude-opus-4-8")
  capability memory.kv

  enum Phase {
    Review -> [Approved]
    Approved -> []
  }

  on start(order_id: String) -> {
    memory.put("order_id", order_id)
    transition(Phase.Review)
  }

  on phase(Phase.Review) -> {
    let order = memory.get("order_id")!
    trace.annotate("ticket_id", order)
    let decision = llm.chat("claude-opus-4-8", "Evaluate refund", order)!
    trace.annotate("decision", decision)
    memory.put("decision", decision)
    transition(Phase.Approved)
  }

  on phase(Phase.Approved) -> {
    stop()
  }
}
```

### Process Spawning

`process.spawn` spawns a supervised background task. Spawned processes are automatically supervised and traced, providing crash isolation.

```skein
module BackgroundWorker {
  capability http.in
  capability process.spawn("workers")

  fn import_orders() -> String {
    "imported"
  }

  handler http POST "/import" (req) -> {
    process.spawn("import", &import_orders)!
    respond.json(202, "started")
  }
}
```

The text is a name for the trace. The work is the last argument, a function without parameters. Without it nothing runs, and only an event is recorded. `Ok` holds a handle of the task. It is no text, and a program can do nothing with it.

Requires a `capability process.spawn(...)` declaration. Spawned processes run under a DynamicSupervisor with `:temporary` restart strategy -- they are not restarted on crash. A task whose function returns an `Err` [crashes with it](/Skein/language/handlers/#when-a-handler-fails).

Starting an agent with `RefundAgent.start(...)`, or resuming one, needs the same capability. See [Agents](/Skein/language/agents/#starting-an-agent).

### Timer Effects

Timer effects schedule one-shot or recurring callbacks:

```skein
module TimerService {
  capability timer("maintenance")

  fn cleanup() -> String {
    "done"
  }

  fn schedule_task() -> Result[String, String] {
    timer.after(5000, "cleanup", &cleanup)?                -- runs cleanup once, after 5 seconds
    let ref = timer.interval(30000, "cleanup", &cleanup)?  -- runs it every 30 seconds
    timer.cancel(ref)                                      -- cancels a timer by ref
  }
}
```

- `timer.after(delay_ms, name, &work)` returns `Result[String, String]` -- `Ok` carries the timer ref
- `timer.interval(interval_ms, name, &work)` returns `Result[String, String]` -- `Ok` carries the timer ref
- Without `&work` nothing runs, and only an event is recorded each time
- A delay below 0, an interval below 1 and a time above 10^12 milliseconds are an `Err`
- `timer.cancel(timer_ref)` returns `Result[String, String]` -- idempotent; `Ok` carries the ref back, `Err` is a scope-label denial

All three require a `capability timer(...)` declaration.

### Event Logging

`event.log(name, data)` records a structured event to the event log and returns `Result[String, String]` (`Ok` carries the event name; a scope-label denial is an `Err`). Events have automatic timestamps and unique IDs.

```skein
module AuditService {
  capability http.in
  capability event.log("audit")

  handler http POST "/login" (req) -> {
    event.log("user.login", req)
    respond.json(200, "ok")
  }

  handler http POST "/action" (req) -> {
    event.log("user.action", req)
    respond.json(200, "recorded")
  }
}
```

Requires a `capability event.log(...)` declaration. Events are kept in the event store (`Skein.Runtime.EventStore`) with `kind: :user_event`, next to the traces, annotations and changes of memory. `EventStore.query(kind: :user_event)` finds them.

### How They Parse

Effect calls use existing Skein syntax -- no special grammar is needed. `http.get(url)` parses as:

```
Call {
  target: FieldAccess {
    subject: Identifier { name: "http" },
    field: "get"
  },
  args: [Identifier { name: "url" }]
}
```

The analyzer recognizes this pattern and checks it against declared capabilities.

### Return Values

**HTTP** effect calls return `Result[HttpResponse, HttpError]`:
- `{:ok, response}` on success — an `HttpResponse` record with `status`, `body`, and `headers`
- `{:error, <HttpError variant>}` on failure — `Timeout`, `ConnectionFailed`, `Status(code, body)` for non-2xx responses, `InvalidRequest(reason)`, or `Denied(reason)` for a call or a redirect that is not allowed, and for an https call on a computer without a list of certificate authorities; at runtime each is a tuple with its name in snake_case (e.g. `{:status, 404, body}`), which is what the arm `Err(HttpError.Status(code, body))` matches

The compiler knows that `status` is an `Int` and `headers` a `Map[String, String]`. The `body` is what the server sent, and has no type. A JSON object or list is parsed, and anything else is the text as it was sent. Read the fields of an object directly, at any depth:

```skein
module Prices {
  capability http.out("api.example.com")

  fn price(id: String) -> Result[Int, HttpError] {
    let response = http.get("https://api.example.com/items/${id}")?
    Ok(response.body.price.amount)
  }
}
```

A field that is not there crashes with a message that says what was there instead: `There is no field 'price' in this value. Its fields are: cost, id.` If the body is an object and the field may be absent, use `Map.get(response.body, "price")`, which gives an `Option`. The names in `response.headers` are in lower case.

A scenario that answers with `HttpResponse { ... }` in place of the server behaves the same way. Its body is written as JSON and read back, a string is taken as the text of the body, and a status outside 200 to 299 becomes `Err(HttpError.Status(code, body))`.

**Memory** effect calls return `Result` tuples typed `Result[T, MemoryError]`, except `memory.list`:
- `memory.get` returns `{:ok, value}` or `{:error, :not_found}` — matched as `Err(MemoryError.NotFound)` (or the bare `Err(NotFound)`) in Skein
- `memory.put` returns `{:ok, value}`
- `memory.delete` returns `{:ok, key}`
- `memory.list` returns a plain list of matching keys, without a `Result`
- a namespace denial is `{:error, {:denied, reason}}` — `Err(MemoryError.Denied(reason))`

**LLM** effect calls return `Result` tuples typed `Result[_, LlmError]`. Its variants are tuples
with their names in snake_case, too, so `{:provider_error, code, message}` is what the arm
`Err(LlmError.ProviderError(code, message))` matches.
- `llm.chat` returns `{:ok, response_text}` or `{:error, <LlmError variant>}` — e.g. `{:rate_limit, retry_after_ms}`, `{:provider_error, code, message}`, `{:denied, reason}`
- `llm.json` returns `{:ok, parsed_map}` or `{:error, <LlmError variant>}`
- `llm.stream` returns `{:ok, assembled_text}` or `{:error, <LlmError variant>}` (chunks delivered via callback at runtime)
- `llm.embed` returns `{:ok, [float()]}` or `{:error, <LlmError variant>}` (vector dimensionality depends on model)

[Section 6 of the specification](https://github.com/kormie/Skein/blob/main/docs/SKEIN_SPEC.md#6-effects-api) lists
all the variants of `HttpError`, `LlmError`, `ToolError`, `StoreError`, `MemoryError` and `PublishError`.

## Compile-Time Checking

The compiler finds every effect call in a module, in functions, handlers, tools, agents, scenarios, and tests, and checks each one against the module's declarations.

### What Gets Checked, and When

| Check | When |
|-------|------|
| Every effect call and every handler has a declaration of its kind | Always at compile time (E0012) |
| The table in `store.<table>.<method>` is declared | Always at compile time (E0012) |
| The host, model, topic, or queue of a call is declared | At compile time when it is written in the call (E0013), otherwise when the program runs |
| The tool of a call is declared | At compile time when it is written in the call (E0014), otherwise when the program runs |

A target is written in the call when it is a string without `${...}`, or a tool name. A URL with `${...}` in it counts as well, if its host ends before the first `${...}`:

```skein
http.get("https://api.example.com/users/${id}")  -- host known: checked by the compiler
http.get("https://api.example.com${path}")       -- `path` could go on with the host name: checked when it runs
http.get("https://${host}/health")               -- checked when it runs
http.get(url)                                    -- checked when it runs, also if `url` was bound with `let`
```

The compiler and the runtime use the same rule. The host must equal a declared host as a whole: there are no patterns such as `*.example.com`. Upper and lower case are the same in a host, but not in the name of a model, topic, queue or tool. For `model`, the model name counts and the provider does not.

Declare the host alone. `http.out("https://api.example.com")`, `http.out("api.example.com:443")` and `http.out("*.example.com")` could never match a call, so each is an error where it is declared, E0048. When the host is clear from what you wrote, the error offers it as the fix. The declaration covers every path and port of the host.

It does not matter where in an expression the call is. `let` bindings, `match` arms, the arguments of other calls, record fields, and pipes (`url |> http.get()`) are all looked into. The contents of annotations are not, because they never run.

### Error: Missing Capability (E0012)

```skein
module BadService {
  fn fetch(url: String) -> Result[HttpResponse, HttpError] {
    http.get(url)  -- ERROR: E0012
  }
}
```

Produces:

```json
{
  "code": "E0012",
  "severity": "error",
  "message": "Capability 'http.out' required but not declared. Effect calls to 'http' require this capability.",
  "fix_hint": "Add a capability declaration to the module, with the host filled in: capability http.out(\"host\")",
  "fix_code": "capability http.out(\"host\")",
  "fix_changes": "rules"
}
```

The compiler does not know which host `url` will have, so `fix_code` is a template, and you fill in the host. For `http.get("https://api.stripe.com/v1/charges")` it would be the whole declaration, `capability http.out("api.stripe.com")`. It never proposes more than the call needs.

`"fix_changes": "rules"` says that the fix changes what the program is allowed to do, and not its code. A tool must not apply such a fix without a person's approval. See [Code or Rules](/Skein/compiler/errors/#code-or-rules).

### Error: Target Not Declared (E0013)

```skein
module BadHost {
  capability http.out("api.stripe.com")

  fn refund(id: String) -> Result[HttpResponse, HttpError] {
    http.post("https://api.strpe.com/v1/refunds/${id}", {})  -- ERROR: E0013
  }
}
```

Produces:

```json
{
  "code": "E0013",
  "severity": "error",
  "message": "'http.post' may not use host 'api.strpe.com': no 'http.out' capability declares it. Declared: 'api.stripe.com'.",
  "fix_hint": "Use a declared host, or, if this one is meant to be allowed, declare it: capability http.out(\"api.strpe.com\")",
  "fix_code": "capability http.out(\"api.strpe.com\")",
  "fix_changes": "rules"
}
```

Read the hint before you apply the fix. The fix gives the module a new permission, and here the right repair is to correct the typo in the URL.

## Runtime Enforcement

The compiler cannot know a target that is computed while the program runs, so the runtime checks every call.

When compiled code calls `http.get(url)`, the code generator emits a call to `Skein.Runtime.Http.get(url, capabilities)` where `capabilities` is the module's declared capability list. The runtime checks the URL's host against this list before making the request.

```skein
-- This compiles, because the compiler does not know what `url` will be.
-- Called with "https://api.blocked.com/data", it returns Err(HttpError.Denied(reason)).
module Service {
  capability http.out("api.allowed.com")

  fn fetch(url: String) -> Result[HttpResponse, HttpError] {
    http.get(url)
  }
}
```

### How It Works

1. The code generator embeds capabilities in each module via `__capabilities__/0`
2. Effect calls compile to runtime module calls with capabilities as a parameter
3. The runtime validates the URL host against declared hosts
4. Blocked requests return `{:error, {:denied, "Host 'x' not declared in http.out capabilities"}}` — `Err(HttpError.Denied(reason))` in Skein
5. When a server redirects the call, steps 3 and 4 are done again for the new URL. The reason then also names the host that sent the redirect. After a 303 answer to a write, `Denied` means that the redirect was refused, not the write: the reason says which request was answered

## Effect Tracing

Every effect call is automatically traced. The runtime records:

| Field | Description |
|-------|-------------|
| `kind` | Event type: the effect (`:http`, `:llm`, `:tool`, `:store`, `:memory`, `:queue`, `:topic`, `:process`, `:timer`, `:uuid`, `:instant`), or `:idempotent`, `:annotation`, `:user_event`, `:state_change`. The [event store](/Skein/runtime/overview/#skeinruntimeeventstore) has the whole list |
| `method` | Operation (`:get`, `:post`, `:put`, `:chat`, `:json`, `:embed`, `:call`, etc.) |
| `url` | Target URL (HTTP), after percent-encoding. A redirected call has one entry for each hop |
| `redirected_from` | The URL whose answer led to this hop (HTTP redirects only) |
| `redirected_to` | The URL that this answer led to (HTTP redirects only) |
| `request_body`, `status`, `response_body`, `response_headers` | What was sent and what came back (HTTP) |
| `error` | Why it failed. `"Timeout"` or `"ConnectionFailed"` when no complete answer came (HTTP), the `LlmError` or `ToolError` as JSON, or text if the call crashed (LLM, Tool) |
| `not_sent` | `true` when the call was refused before anything was sent (HTTP, LLM, Tool) |
| `namespace` | Memory namespace (Memory) |
| `model`, `system` | LLM model name and system prompt (LLM) |
| `name` | Tool name (Tool) |
| `input`, `response` | What was sent and what came back (LLM, Tool). For `llm.stream`, the list of pieces |
| `key` | Annotation key (Trace annotations) |
| `value` | Annotation value (Trace annotations) |
| `duration_us` | Wall-clock duration in microseconds |
| `outcome` | `:ok` or `:error` |
| `timestamp` | Monotonic timestamp |
| `run`, `by`, `in_tool` | Which run it belongs to, and which agent, task or tool of that run made the call |

So the log holds prompts, answers and data as plain text. It does not hold the headers that a request sends, because they can hold a password, or the records of `store.*` and the messages of `queue.publish` and `topic.publish`.

All events are kept in the event store (`Skein.Runtime.EventStore`) and can be queried via `EventStore.query/1`, `EventStore.recent/1`, or `Trace.recent_spans/1`. A `memory.put` or `memory.delete` also leaves a `:state_change` event, which holds the key and what was put there.

## How Modules Compile (with Capabilities)

A module with capabilities compiles to a BEAM module that includes:

1. All user-defined functions
2. `__info__/1` for Elixir compatibility
3. **`__capabilities__/0`** -- returns the declared capabilities as a list of maps

```elixir
# Calling __capabilities__/0 on a compiled module:
Skein.User.MyService.__capabilities__()
#=> [%{kind: "http.out", params: ["api.example.com"]}]
```

Effect calls in function bodies compile to remote calls:

```skein
-- Skein source
http.get(url)

-- Compiles to (conceptually):
Skein.Runtime.Http.get(url, [%{kind: "http.out", params: ["api.example.com"]}])
```

## Idempotency

The `idempotent(key)` expression is a built-in guard for handler bodies: at most one run per key succeeds. It does not require a capability declaration. It works in every `http`, `queue`, `topic` and `schedule` handler, and nowhere else: `on start` and `on phase` of an agent cannot use it.

```skein
handler queue "events" (msg) -> {
  idempotent(msg.id)
  -- not reached if a run with this msg.id already succeeded
}
```

A run that fails gives its key back, so a retry does the work. This holds on one node, until the key expires (default: 1 hour) or the VM restarts. It is not exactly-once processing: a run that fails halfway may have done part of its work. The guard is backed by `Skein.Runtime.Idempotent`, which keeps the keys in an ETS table. See the [Handlers](/Skein/language/handlers/#idempotent-handlers) page for full details.
