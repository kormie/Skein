# SKEIN_SPEC.md — Complete Language Specification

This is the whole language: its syntax, types, standard library, effects and compiler errors. It
describes the code on the `main` branch, and it is short enough to give to a coding agent together
with the task. Skein is an experiment, so anything here can change
([status](https://github.com/kormie/Skein/blob/main/docs/STABILITY.md)).

---

## 1. Notation

- `monospace` = literal syntax
- `<angle>` = placeholder
- `[optional]` = may be omitted
- `a | b` = alternatives
- `...` = repetition

---

## 2. Lexical Structure

### 2.1 Comments

```
-- This is a comment (to end of line)
```

No block comments.

### 2.2 Identifiers

```
lower_ident  = [a-z_][a-zA-Z0-9_]*   -- variables, functions, fields
UpperIdent   = [A-Z][a-zA-Z0-9_]*    -- types, modules, agents, enum variants
```

Snake_case is the convention for `lower_ident`, but the lexer accepts any
characters from the set above, including a leading underscore (used for a
binding that is not used on purpose, §7 W0001).

### 2.3 Keywords

Reserved words — these cannot be used as identifiers:

```
module  fn  let  match  type  enum  handler  agent  tool  capability
supervisor  test  scenario  golden  on  emit  transition  stop  suspend
true  false  implement  idempotent
```

A reserved word is still the name of a field, because `type` and `match` are common keys of JSON:
before a `:` in a `type`, a record, a map, an `emit` and the input and output of a tool, and after a
dot. `Hook { type: "paid" }` has `hook.type`, and the route `/:type` has `req.params.type` (§3.6).
A parameter, a field of `state` and the data of a variant cannot have such a name.

> `resume` is not reserved. An agent is resumed with a call on its name,
> `RefundAgent.resume(id, Phase.Refund)` (§6.8), so `resume` is an ordinary
> identifier.

**Contextual keywords.** The following words have meaning only inside their
construct and are ordinary identifiers everywhere else (`let input = 1` is
valid Skein). This is the complete list:

```
input  output  errors  description  state  strategy  child
restart  given  expect  assert  start  phase  from  trace  per  max_restarts  if
```

Positions: `input`/`output`/`errors`/`description` head tool sections (§3.8);
`state` heads the agent state block and `start`/`phase` head `on` handlers
(§3.7); `strategy`/`child`/`restart`/`max_restarts`/`per` appear in supervisor
bodies (§3.9), whose strategy *values* (`one_for_one`, `one_for_all`,
`rest_for_one`) and restart policies (`permanent`, `transient`, `temporary`)
are likewise positional identifiers; `given`/`expect` head
scenario blocks and `assert` introduces assertions (§3.10); `from`/`trace`
join a `golden` declaration to its trace (§3.10); `if` introduces a guard in
match arms (§3.11).

### 2.4 Operators

```
=    ->    |>    !    ?    .    :    ,    @    &
+    -    *    /
==   !=   <    >    <=   >=
&&   ||
```

### 2.5 Delimiters

```
{  }  (  )  [  ]
```

A comma may stand between the names or values of any list, such as fields, variants, arguments, or
elements. Between pieces of code (statements, the arms of a `match`, declarations) there is none.

### 2.6 Literals

```
integer     = [0-9][0-9_]*                        -- 42, 1_000_000
float       = [0-9]+\.[0-9]+                      -- 3.14
string      = "..." with ${ident} interpolation    -- "hello ${name}", "${user.id}"
              (an identifier with optional dot access; not arbitrary expressions)
boolean     = true | false
```

String literals support exactly five escape sequences: `\n` (newline), `\t`
(tab), `\\` (backslash), `\"` (double quote), and `\$` (literal dollar sign,
suppressing interpolation). Any other `\x` pair is two literal characters.
Raw newlines inside a string literal are allowed and kept verbatim.

Number literals are unsigned; negative numbers use the prefix `-` operator
(`-3`, `-1.5`), which is part of the expression grammar (§3.11), not the token.

**Interpolation is typed.** `${...}` takes the types that have one obvious
form as text: `String`, `Int`, `Float`, `Bool`, `Uuid`, `Instant`, `Email`, and `Url`. Any
other type is a compile error (`E0020`) with a hint: a record, map, list,
`&fn` reference, `Option`, `Result`, enum (it would show the name that the
variant has in the compiled program), or `Duration` (it is a bare number when
the program runs; use `Duration.to_string`). Match or convert the value first.

---

## 3. Grammar

### 3.1 Program Structure

```
file        = module | agent
module      = "module" UpperIdent "{" declaration* "}"
declaration = capability | fn_decl | type_decl | enum_decl | handler
            | agent | tool_decl | supervisor | test_decl
```

A program may have several files. Each file holds one module or one agent (§3.7), and
nothing after it but comments and white space: anything else is an error (`E0001`).

**The files of a project** run as one program, so `skein build`, `skein test` and
`skein run` also compare them with each other. The files of `src/` come first, in the
order of their paths, and then those of `test/`. These are errors in the later of two
files:

- a module with the name of the module in the earlier file. The same goes for two agents
  that each have a file of their own (`E0011`).
- a tool with the name of a tool in the earlier file (`E0011`)
- an HTTP handler that never runs, because one in an earlier file of `src/` answers all
  its requests (`E0011`, §3.6). The handlers in `test/` are not compared, because nothing
  serves them.
- a store table that holds other records in the earlier file (`E0043`, §6.2)

A `tool.call` whose input does not have the fields of a tool in another file is an error in
the file with the call (`E0020`, §6.5).

The editor and `skein compile` look at one file at a time, so they do not find two files
that disagree.

#### Module Boundaries: Tools Are the Only Cross-Module Seam

A module's functions, types, enums, and handlers are **private to that module**.
There is no `import`, no `use`, and no qualified cross-module function call —
`OtherModule.fn_name(args)` is not Skein. The only way for code in one module to
invoke code in another is a tool call:

```
-- Module A: declare the grant, then call
capability tool.use(Billing.CreateRefund)
let result = tool.call(Billing.CreateRefund, { ticket_id: id })

-- Module B: declare and implement the tool
tool Billing.CreateRefund { input { ... } output { ... } implement { ... } }
```

Dotted calls with an uppercase head (`String.upcase(s)`) are reserved for the
standard library (§5), which is available in every module with no declaration
and no capability. It is part of the language, not a way to reach another
module: user modules cannot define functions in its namespaces or expose their
own.

**Why only tools.**

1. **Capability propagation stays explicit.** If module A could call
   `B.fetch_data()` and that function performs `http.out`, either A must
   re-declare B's capabilities (implementation details leak across the
   boundary; refactoring B breaks A's declarations) or the effect travels
   silently under B's declarations (reading A's source no longer tells you what
   effects a call can perform). Tools dissolve the dilemma:
   `capability tool.use(B.FetchData)` *is* the explicit cross-module grant,
   checked at the call site.
2. **Schemas at every boundary.** Tool inputs and outputs are typed and derive
   JSON Schema; every cross-module payload is validated.
3. **Everything is traceable.** Every tool call produces a trace span, so
   cross-module behavior is auditable from the event store.
4. **One way to do things.** Calls between modules for pure functions only would
   still be a second way.

**What it costs.** Wrapping a pure helper (a string formatter, a validator) in a
tool is heavy: schema, registry, `Result`, trace span. Skein accepts this cost.
Pure functions are shared through the standard library, and by keeping a module
and its helpers in one file. A module is meant to fit in one context window:
code, capabilities, tools, and tests together.

**In the compiler.** A qualified call whose head is not a stdlib module is a
compile-time error (`E0016`) with a hint to use a tool.

**Testing.** Unit tests are co-located: `test`, `scenario`, and `golden` are
module-body declarations that live next to the code they exercise (§3.10,
§8.5). Cross-module (integration) tests exercise tools via `tool.call`, exactly
as production callers do, with `capability tool.use(...)` declared on the test
module.

**Packages.** There are none. A program has its own files and the standard
library.

### 3.2 Capabilities

```
capability  = "capability" cap_kind [ "(" cap_params ")" ]
              -- the parenthesized params are optional: `capability uuid`,
              -- `capability instant`, and an unscoped `capability memory.kv`
              -- are written bare
cap_kind    = "http.out" | "http.in" | "store.table" | "memory.kv"
            | "event.log" | "topic.publish" | "topic.consume"
            | "queue.publish" | "queue.consume" | "schedule.trigger"
            | "model" | "tool.use" | "process.spawn" | "timer"
            | "uuid" | "instant"
cap_params  = (string | identifier) ("," (string | identifier))*
              -- tool.use params are dotted identifiers: tool.use(Stripe.CreateRefund)
              -- store.table takes the table name AND its record type: store.table("users", User)
              -- other capabilities use strings: model("anthropic", "claude-opus-4-8")
identifier  = dotted_name
```

A capability is a permission. A module or an agent declares it for all the code
written inside it. It is not a value: it is never passed to a function, returned,
or stored. The `cap_kind` list above is complete, and any other kind is a compile
error (`E0044`).

For `http.out`, `model`, `topic.publish`, `queue.publish`, and `tool.use`, the
parameters name the target that may be used: a host, a model, a topic, a queue, a
tool. Declarations add up, so two `http.out` declarations allow both hosts. A
declaration without parameters allows any target. An agent inside a module has the
module's capabilities as well as its own.

**A caller sees the tool, not its effects.** Calling a tool needs
`capability tool.use(T)` and nothing else. The effects in the tool's `implement`
block are covered by the capabilities of the module that declares the tool, and
the compiler does not report them to the caller. A scenario is the one place that
spells them out, in the tool's envelope (§3.10).

**What is checked, and when.**

| Check | When |
|---|---|
| Every effect call has a declaration of its kind | Always at compile time (`E0012`) |
| Every handler has a declaration of its kind | Always at compile time (`E0012`) |
| The table in `store.<table>.<method>` is declared | Always at compile time (`E0012`) |
| The host, model, topic, or queue of a call is declared | At compile time when it is written in the call (`E0013`), otherwise when the program runs |
| The tool of a call is declared | At compile time when it is written in the call (`E0014`), otherwise when the program runs |

A target is *written in the call* when it is a string without `${...}`, or a tool
name. A URL with `${...}` in it counts as well if its host ends before the first
`${...}`:

```
http.get("https://api.example.com/users/${id}")  -- host known: checked by the compiler
http.get("https://api.example.com${path}")       -- `path` could go on with the host name: checked when it runs
http.get("https://${host}/health")               -- checked when it runs
http.get(url)                                    -- checked when it runs, also if `url` was bound with `let`
```

The compiler and the runtime use the same rule. For a URL, only the host counts,
and it must equal a declared host as a whole: there are no patterns. The letters A
to Z are the same in upper and lower case in a host, but not in the name of a
model, topic, queue or tool. For `model(provider, name)`, the name counts. The
runtime checks every call again. If it refuses the target, the call is not made and
returns the `Denied(reason)` error of its effect (§6), such as
`Err(HttpError.Denied(reason))`.

The parameter of `http.in`, `queue.consume`, `topic.consume`, and
`schedule.trigger`, and the provider in `model(provider, name)`, are notes for the
reader. Nothing compares them with the program. They are still fixed texts, like the
parameter of every other capability.

**Scoped capability labels.** For `memory.kv`, `event.log`, `process.spawn`,
and `timer`, the capability parameter names a *scope label* — a memory
namespace, event stream, process pool, or timer group. Call sites never
repeat the label: the compiler puts the declared label into every call that
it generates, and the runtime enforces it and records it on the trace span.
Because the label comes from the declaration, at most one capability of
each of these kinds may be declared per module or agent — a second
declaration is a compile error (E0017). A nested agent's declaration
overrides the enclosing module's for calls inside the agent. Declaring
the capability with no parameter leaves the effect unscoped
(presence-only enforcement).

**Typed store tables.** `store.table` takes two parameters: the table
name and the record type it stores (`capability store.table("games", Game)`,
§6.2). Both are required — a missing or unknown record type, or a type
without exactly one `@primary` field, is `E0043`.

**HTTP hosts.** `http.out("api.stripe.com")` allows every request to that host,
on any port, over http or https. A subdomain is
another host. `capability http.out` with no parameter allows any host. When a
server redirects a call, the host of every hop is checked in the same way, so an
allowed host cannot send the program to a host it did not declare (§6.1). A URL that
is written in a call and has no host, or one that no capability can name, is an `E0013`
whatever the program declares.

A declaration that no call could ever match is a compile error (`E0048`). For
`http.out` that is everything but a plain host name or IP address: a URL
(`"https://api.stripe.com"`), a host with a port or a path, a pattern
(`"*.stripe.com"`), an empty text. An IPv6 address is written without its brackets,
and an international name in its `xn--` form.

A parameter that is not a string, or one with `${...}` in it, is an `E0048` in every
capability: nobody could read from the source what it allows. So is an empty namespace,
`memory.kv("")`. The two exceptions are `tool.use`, which has the names of tools
(quotes around one change nothing, and a number or a variable is an `E0048` as well),
and `store.table` (`E0043`).

One parameter too many is an `E0048` too. `uuid` and `instant` take none, a kind with a
scope label takes at most one, and `model` and `store.table` take at most two. Every
other kind takes any number of targets or notes.

### 3.3 Functions

```
fn_decl     = "fn" lower_ident "(" params ")" "->" type_expr block
params      = (param ("," param)*)?
param       = lower_ident ":" type_expr
```

No two parameters have the same name (`E0011`). A function cannot have a name that the compiled module
uses itself (`E0054`): one that starts with `__`, `module_info`, and `start_link` in an agent or in a
module with an agent, which gets the functions of the module.

### 3.4 Types

```
type_decl   = "type" UpperIdent "{" field* "}"
field       = field_name ":" type_expr annotation* [","]
field_name  = lower_ident | keyword              -- §2.3
annotation  = "@" lower_ident ["(" expr ")"]     -- the value is written out, see §4.2

type_expr   = UpperIdent                              -- simple type: String, Int
            | UpperIdent "[" type_expr ("," type_expr)* "]"  -- parameterized: Option[T], Result[T, E]
```

No two fields of a type have the same name, and a field has an annotation at most once
(`E0011`). There are no annotations but those of §4.2 (`E0025`). A type or an enum
cannot have the name of a type of the language (`E0011`). Those are the built-in types
(§4.1), the types and errors of the effects, such as `HttpResponse` and `HttpError` (§6), and
`JsonError` (§3.6).

`Option`, `List` and `Set` take one type parameter, `Map` and `Result` take two, and no other
type takes any. Another number is an error (`E0056`). So is a type parameter on a call: only
`req.json[T]()`, `msg.json[T]()` and `llm.json[T](...)` have one, and they always do. Where any
JSON will do, it is `Json`.

### 3.5 Enums

```
enum_decl   = "enum" UpperIdent "{" (variant [","])* "}"
variant     = UpperIdent ["(" plain_field* ")"]
plain_field = lower_ident ":" type_expr annotation* [","]    -- no reserved word (§2.3)
```

Only the phases of an agent have arrows between them (§3.7). In any other enum an arrow is
an error (`E0001`).

A variant is a snake_case atom in the compiled program, so two variants of one
enum may not share a name, nor have names that become the same atom, such as
`InReview` and `In_review` (`E0011`). The same goes for the phases of an agent,
which may not differ only in upper and lower case either. As JSON a variant keeps
the name it has in the source, and its data becomes an object, so the data fields
of one variant need different names too (`E0011`). See §4.4.

### 3.6 Handlers

```
handler     = "handler" handler_source handler_route? "(" lower_ident? ")" "->" block
handler_source = "http" http_method | "queue" | "topic" | "schedule"
http_method = "GET" | "POST" | "PUT" | "PATCH" | "DELETE"
handler_route = string
```

The route is a fixed text, without `${...}` (`E0001`). For `http` it is a path, where
`:id` is a parameter that the handler reads as `req.params.id`; for `queue` and `topic`
it is a name, and for `schedule` a cron expression. The name in the parentheses is what
the handler got. A `schedule` handler gets nothing, so its parentheses are empty.

A cron expression has five fields with spaces between them: minute, hour, day of the month,
month and weekday (0 and 7 are Sunday). Each is a list, with commas, of `*`, `n`, `a-b`,
`*/n` or `a-b/n`. A step has `*` or a range before it: `*/15`, not `0/15`. The time is UTC.
If both the day of the month and the weekday are given, one of them is enough.

A handler that can never run is an error (`E0057`). For `schedule` that is an expression
that is wrong (`"99 * * * *"`) or names a day that never comes (`"0 0 31 2 *"`). For `http`
it is a route with a character that the path of a request cannot have: white space, a
control character, `?` or `#`. So `"/search?q=1"` is wrong, and `"/search"` answers a
request whatever its query is.

**The request.** The parameter of an `http` handler has these fields. Any other is an
error (`E0020`):

| Field | Type | What it is |
|---|---|---|
| `params` | one `String` field for each `:name` in the route | the text in its place in the path, percent-decoded |
| `headers` | `Map[String, String]` | the headers, with their names in lower case |
| `body` | `String` | the body as it was sent |
| `method` | `String` | `"GET"`, `"POST"` and so on |
| `path` | `String` | the path as it was sent, without the query |

`req.json[T]()` reads the body as a `T`. It gives a `Result[T, JsonError]`: an `Err` if the
body is not JSON or does not fit `T`.

```
type JsonError {
  message: String            -- all violations as one text
  violations: List[String]   -- one for each thing that is wrong: "age: expected integer"
}
```

`Err(why) -> respond.json(400, { error: why })` sends it to the client. A `?` in place of the
`match` answers 400 as well (below). There are no query parameters: what comes after `?` in an address
does not reach the handler. The type of a request has no name in the language, so a function
takes the parts of it that it needs.

**A message.** The parameter of a `queue` or `topic` handler is the value that some program
published. The compiler cannot know its type, and lets every part of it be used as any type.
`msg.json[T]()` checks the field `body` of a message as `req.json[T]()` does.

**Which handler runs.** Every handler of a queue, a topic or a time runs. Of the `http`
handlers only one does: the first in the source with the method and the path of the
request. A handler that is left with nothing to answer is an error (`E0011`).
`/users/:name` below `/users/:id` is one, for the name of a parameter makes no
difference. `/users/me` below `/users/:id` is another: write it above. `skein run`
serves the files of `src/` together, and there a handler in an earlier file is one above.

An HTTP handler answers with `respond.json(status, body)`, `respond.text(status, body)` or
`respond.html(status, body)`. The status is an `Int`, and one that is written out is from 100
to 599. The body of `text` and `html` is a `String`, `Email` or `Url`, and that of `json` is any
value (§4.4). Anything else is an error (`E0020`). If the body of the handler ends in another
value, the answer is that value as JSON, with status 200. A request body of more than 8,000,000
bytes gets status 413, and no handler runs.

**A handler that ends in an `Err` failed.** It makes no difference if the `Err` was
passed up with `?` or is the last value of the body. A failed handler is treated as
one that crashed:

| Kind | What happens |
|---|---|
| `http` | The answer is 500 with the body `{"error": "Internal Server Error"}`. It does not say why. The one exception is a `JsonError`, from `req.json[T]()` or made by the program: the answer is 400 with the body `{"error": "validation_failed", "violations": [...]}`. |
| `queue`, `topic` | The other handlers of the queue or topic still get the message, and later messages are handled as usual. |
| `schedule` | The handler runs again at its next time. |
| a function given to `timer.*` or `process.spawn` (§6.11) | The task ends. `timer.interval` still starts the next one. |

The log names the handler and the error, and for the first three kinds the trace
records an error. A 400 is the mistake of the caller, so it is not in the log, and the
trace says `ok`. The runtime does not try anything again: a message that a handler
failed on is not delivered to it a second time.

### 3.7 Agents

```
agent       = "agent" UpperIdent "{" agent_body "}"
agent_body  = (capability | state_decl | phases | on_handler | fn_decl)*
state_decl  = "state" "{" plain_field* "}"
phases      = "enum" "Phase" "{" (phase [","])* "}"
phase       = UpperIdent ["->" "[" (UpperIdent ("," UpperIdent)*)? "]"]
              -- the phases that the agent may go to from this one
on_handler  = "on" on_trigger "(" params ")" "->" block
on_trigger  = "start" | "phase" "(" UpperIdent "." UpperIdent ")"
```

Agents may be declared at the top level (one per file) or nested inside a
module's body. Agents do not declare `type` blocks — to use named types in an
agent (e.g. `llm.json[Decision]`), nest the agent inside the module that
declares them; the module's types and capabilities apply to the nested agent
(section 8.4). A nested agent compiles to its own BEAM module, namespaced
under the parent.

**State.** `state` lists the parameters of `on start` that every phase can
read, as `state.ticket_id`. A field takes the value of the `on start` parameter
with the same name, and must have the same type (`E0020`). A field without such a
parameter can never have a value, so reading it is an error (`E0045`). `state`
does not change while the agent runs: what one phase works out for a later one
goes into `memory.kv`. The `fn`s of an agent do not see `state`; pass them what
they need. A field of `state` has no annotations, because they would have no effect
there (`E0025`).

An agent has `state` and `enum Phase` at most once (`E0001`), one `on start`, and one
handler for each phase (`E0011`). A handler for a phase that is not in `enum Phase` would
never run, so it is an error too (`E0030`). A phase also never runs if `on start` does not
go to it and no arrows lead to it from a phase that `on start` goes to. That is a warning
(`E0031`). If `on start` suspends, a resume can go to any phase (§6.8), so none gets it.

An agent is started and resumed with calls on its name (§6.8), in the module that
declares it. Another module can call a tool of that module which does it. An agent at
the top level has no such module, so only Elixir code can start it, or the agent itself.

### 3.8 Tools

```
tool_decl   = "tool" dotted_name "{" tool_body "}"
dotted_name = UpperIdent ("." UpperIdent)*
tool_body   = description_block? input_block output_block errors_block? implement_block
description_block = "description:" string
input_block   = "input" "{" field* "}"
output_block  = "output" "{" field* "}"
errors_block  = "errors" "{" UpperIdent* "}"
implement_block = "implement" block
```

The blocks can be in any order, and each is there at most once (`E0001`). The
description is a fixed text, without `${...}`. The whole program knows a tool by its name
alone, so two modules cannot both have a tool `Refund` (`E0011`).

The code in `implement` has each field of the input as a variable: `amount`, and not
`input.amount`. Only a field whose name is a reserved word is read as `input.type`.

A tool has no `policy` block for approval or rate limits. Writing one is an
error (`E0001`), because nothing would enforce it.

### 3.9 Supervisors

```
supervisor   = "supervisor" UpperIdent "{" sup_body "}"
sup_body     = (child_decl | strategy_decl | max_restarts_decl)*
child_decl   = "child" UpperIdent ["{" (child_option [","])* "}"]
child_option = "restart:" ("transient" | "permanent" | "temporary")
             | lower_ident ":" expr
strategy_decl = "strategy:" ("one_for_one" | "one_for_all" | "rest_for_one")
max_restarts_decl = "max_restarts:" integer "per" integer "s"
```

A supervisor starts agents together with the service, and starts them again when
they crash. It is an OTP supervisor. Nothing else needs one: the HTTP server and the
handlers start by themselves, and an agent for each request is started with
`<Agent>.start(...)` (§6.8).

```skein
module HelpPages {
  capability store.table("pages", Page)

  type Page {
    topic: String @primary
    text: String
  }

  supervisor Writers {
    child Writer { topic: "refunds" }
    child Writer { topic: "shipping" }
    child Writer { topic: "history", restart: temporary }
    strategy: one_for_one
    max_restarts: 5 per 60s
  }

  agent Writer {
    capability model("anthropic", "claude-opus-4-8")

    state { topic: String }
    enum Phase { Writing -> [] }

    on start(topic: String) -> {
      transition(Phase.Writing)
    }

    on phase(Phase.Writing) -> {
      let text = llm.chat("claude-opus-4-8", "Write a help page.", state.topic)!
      store.pages.put(Page { topic: state.topic, text: text })!
      stop()
    }
  }
}
```

**Children.** A child is an agent of the same module. Any other name is an error
(`E0047`). The options are the parameters of its `on start`, checked like a call to
`<Agent>.start(...)`: one that is unknown, missing or given twice is an `E0026`, a
value of the wrong type an `E0020`. A value is written out: a literal, a list, map,
record or enum variant, or a standard library call such as `Duration.minutes(5)`. A
variable, a function of the module or an effect is an `E0020`, because the agents
start before anything else runs. The only other option is `restart`. The declaration
itself is the permission to start the agent, so it needs no
`capability process.spawn`.

**Start.** Under `skein run` the children start in the order of the source, each after
`on start` of the one before has ended, and the HTTP server starts after them. If an
`on start` fails, the service does not start, and the error says which agent failed
and why. Only an agent with `restart: temporary` is left out instead, with a warning.
`skein test` starts no supervisors.

**Restart.** An agent crashes when a `!` meets an `Err`, when a handler ends with an
`Err`, or on any other failure at runtime (§6.8).

| `restart` | After a crash | After `stop()` |
|-----------|---------------|----------------|
| `transient` (default) | started again | not started again |
| `permanent` | started again | started again |
| `temporary` | not started again | not started again |

`strategy` says what happens to the others: nothing (`one_for_one`, the default), all
are started again (`one_for_all`), or those declared after it are
(`rest_for_one`). This includes agents that had already finished their work, but not a
`temporary` one, which is stopped with the others and does not come back.

**A restarted agent begins from the beginning.** It is a new instance: `on start` runs
again with the same arguments, and the instance id is a new one. The phase of the old
instance is not saved. What the old one had in `memory` is still in the table, but
under the old id (§6.3), so the new one cannot see it. What it has to know goes into
`store`, which the agents of a module share. `store` is in memory: it outlives an agent,
but not the service.

So a crash after a side effect repeats the side effect. An agent that asks a payment
service for a refund and then crashes asks for it again, unless the request has an
idempotency key that the service checks. Such a key has to be the same at the next
attempt: made from the arguments of `on start`, not from `uuid.new()`. A note in `store`
that the work is done helps against a restart of the agent only. When the service itself
starts again, `store` is empty and every child does its work again.

**Giving up.** Restarts come at once, without a pause, and `max_restarts: N per M s` is
the limit for all agents of the supervisor together (3 in 5 seconds when it is left
out). After more than that the supervisor gives up, and the service ends with it, as in
OTP, where a supervisor that gives up is a failure for the level above. `skein run`
prints one line that names the supervisor, the agent and the reason, and exits with
status 1, so that whatever started it can start it afresh. For an agent that the service
can do without, use `restart: temporary`.

The limit catches only agents that fail fast. One that alone takes longer than M / N
seconds to fail never reaches it, and is started again without end. Each attempt repeats
its model calls. So a failure to expect, such as an outage of another service, is better
handled with a `match` in the agent than with a crash.

A count or a period that is not a positive number is an `E0041`, and a supervisor
without children a warning (`E0042`). `strategy` and `max_restarts` are written at most
once: a second one is a syntax error (`E0001`). No two supervisors of a module have the
same name (`E0011`). The event log has each start and each end of an agent,
with the name of its supervisor, and an event when a supervisor gives up.

### 3.10 Tests

A `test` is a unit test of pure code and has no effects (`E0029`). A `scenario` tests code that
has them, and declares what stands in for the outside world. A `golden` test replays a recorded
trace.

```
test_decl     = "test" string block
              | "scenario" string "{" scenario_item* "}"
              | "golden" string "from" "trace" string block
scenario_item = capability_envelope | given_block | expect_block
capability_envelope = "capability" cap_kind [ "(" args ")" ] [ "{" envelope_item* "}" ]
envelope_item = capability_envelope | implement_block
implement_block = "implement" "(" params ")" "->" type block
given_block   = "given" "{" (lower_ident ":" expr)* "}"   -- seed bindings (see below)
expect_block  = "expect" "{" assertion* "}"
assertion     = "assert" expr
```

A scenario has one `expect` block, and its items can be in any order.

A Bool that is written as a statement of its own, such as `n == 1` or `is_even(n)`, checks nothing. The
test would pass whatever it is, so it is an error (`E0053`). So is a `Result`, such as
`store.games.delete(id)`: write `!` after it, or `let _ =` in front of it if an `Err` is fine. The arms
of a `match` that is a statement follow the same rule. A call to a function of the module that can only
give `true` is accepted, because that is how a function with asserts of its own ends. An `assert` takes
a Bool, and any other type is an error (`E0020`).

`given` seeds the scenario: its bindings are evaluated **in order, before `expect`**, in the same
scope (an `expect` body can reference them), and a `?` in `given` fails the test like one in
`expect`. Each has a name of its own (`E0011`). `store`, `memory` and `event.log` belong to the
scenario under `skein test` (they are empty before each test, see the table below), so `given` is the
place to **fill them**: `given { seeded: store.games.put(Game { ... })! }` puts the record there that
the tool under test will read. Without the `!`, a `Result` that nothing uses gets a warning (`W0001`).
A plain value in `expect` can use an ordinary `let`.

**Stand-ins.** A capability in a scenario may hold one `implement` block, its *stand-in*. It answers
the calls that need the capability, in place of the real service. Where it is written says whose
calls it answers:

- Directly in the scenario: the calls that the scenario makes itself, in `given`, in `expect`, in
  the functions they use, and in the agents they start.
- Inside `capability tool.use(T) { ... }`, the *envelope* of the tool `T`: the calls that `T` makes.

```
scenario "each part has its own ids" {
  capability uuid { implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-0000000000aa")! } }
  capability tool.use(Ids.New) {
    capability uuid { implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-0000000000bb")! } }
  }
  expect { ... }                 -- uuid.new() here gives ...aa, and inside Ids.New ...bb
}
```

A tool gets what its own envelope declares and nothing else. It does not get a stand-in that is
written outside the envelope, because the scenario then would not show what the tool runs with. A tool
that calls another one has the envelope of that one inside its own, and a tool that calls itself keeps
its envelope. Work that is started with `process.spawn` or `timer` keeps the stand-ins of the code that
started it.

A stand-in answers for the target that its capability names, and for no other:
`capability http.out("api.stripe.com") { ... }` answers for that host. Without a target it answers every
call of its kind. For several hosts or models, write a capability for each. No two capabilities in one
place can be for the same call: one for a host next to one for every host is an error (`E0052`), so
which of them answers is never a question.

**What must be declared (`E0028`).** Every tool that a scenario calls has an envelope. The envelope
declares each host and model that the tool uses, each tool that it calls, and `uuid` and `instant`.
A call counts wherever it is written, also in the functions of the module that the scenario or the tool
uses, and in every phase of an agent that it starts. The effects that a scenario has itself need no declaration, with one exception: if it has a
stand-in for a host or a model, it declares each other host or model that it calls. Only `llm.embed`
needs none, because it does not ask a stand-in.

**What is declared must count (`E0052`).** A capability or an envelope that no call can use is an error.
A test would otherwise pass without the thing that its text says it depends on. It is an error when:

- no call in its place is for it: the host or the model is another one, the tool is never called, or
  the call is made in a tool and the stand-in is outside the envelope of that tool;
- another one in the same place is for the same calls;
- it is a stand-in for a model that is only used by `llm.embed`, which does not ask a stand-in;
- it is an envelope that does not name its tool;
- it is inside a capability that is not `tool.use`.

A call that does not name its host, model or tool itself, but gets it from a variable, may be for any of
them. So may the calls of a tool of another module, which the compiler does not see. The error waits until
the module has none left but `E0028` and this one, because a call with a mistake in its name looks as if it
were not there.

A capability without an `implement` block gets the default of the test runner (below). A default never
takes the place of a stand-in by accident: if there are stand-ins for some hosts or models, a call to
one that is not declared next to them fails the test. A tool without an envelope does too. Where the
compiler sees the call, it has already refused it (`E0028`). It does not see the calls of a tool of
another module, or which host, model or tool a variable names.

A capability cannot name its stand-in with `via`: that is an error, and the fix shows the block.

A stand-in is also called a *provider*. It replaces a specific effect, so its signature is fixed by
the capability it controls and is checked at compile time (`E0038`, §4.3 rule 13): `uuid` providers
are `implement() -> Uuid`, `instant` providers `implement() -> Instant`, `http.out` providers
`implement(req: HttpRequest) -> Result[HttpResponse, HttpError]`, and `model` providers
`implement(req: LlmRequest) -> Result[LlmResponse, LlmError]`. An `implement` under any other
capability is an error, because nothing would ever call it. Provider bodies are typed like fn bodies
and must be pure, transitively: an effect reached through a local helper fn is the same `E0029` as a
direct call.

**Test-runner default policy.** Under `skein test`, a `scenario` or `golden` gives the same result
in every run and never reaches the network by accident. An effect is answered by the first of these
that has an answer: `implement → replay → test-default → live`. The defaults are:

| Effect | Default under `skein test` |
|---|---|
| `uuid` | deterministic, incrementing from `00000000-0000-4000-8000-000000000001` |
| `instant` | deterministic, stepping +1 s from `2026-01-01T00:00:00Z` |
| `model` (LLM) | a deterministic test backend (or a golden replay); a *live* backend is blocked |
| `http.out` | **blocked** |
| `store` / `memory` / `event.log` | empty at the start of each test |

A blocked live effect (`http.out`, or a live `model` backend) raises
`Skein.Runtime.LiveEffectError` and fails the test. It is never an `Err`, so no code in the program
can take "this test tried to reach the network" for an ordinary failure and go on. The flag
`skein test --allow-live <effect>[:<scope>]`, which can be given more than once, allows a live
effect: `--allow-live http.out:api.stripe.com` allows exactly that host, and `--allow-live model`
every model. The effects that it takes are `http.out`, `model`, `uuid` and `instant`. Under
`skein run` there are no defaults, and every effect is live.

**What a test starts.** `start`, `resume` and `process.spawn` with work return in a `scenario` when the
agent or the task has nothing left to do: it has ended or crashed, or the agent waits for a `resume`. So
the next line of the test sees what it did:

```
let id = RefundAgent.start(ticket_id: "t-1")!     -- returns when the agent waits for a person
assert RefundAgent.resume(id, Phase.Refund) == Ok(id)
```

What is still at work after 5 seconds fails the test, or after 5 minutes if `--allow-live` allows `model`
or `http.out`. A blocked live effect or a false `assert` in an agent or a task fails the test too. A
crash does not, because a program can go on after one (§6.11): `skein test` prints it, and the test can
check what comes after. The ids and times in the table above are counted for the test and all that it
starts together, so no two of them get the same id.

The work of a timer is different. It runs next to the test, when its time comes, so nothing waits for it
and nothing that goes wrong in it fails the test, also not in an agent that it starts or resumes. To test
that work, call its function.

When a test ends, its agents, tasks and timers end with it.

**Golden tests.** `golden "..." from trace "<file>" { ... }` runs its body against the recording
of an earlier run, which `skein trace --golden <file>` takes out of the event log (§6.10). A
relative path is one in the project's directory. The body, and the agents and `process.spawn` tasks
that it starts, get what the recording has:

| Effect | In a golden test |
|---|---|
| `http.*`, `llm.*`, `tool.call` | the recorded answer or error, if the program asks for what was recorded: the same method and URL, model, tool, system prompt, input and request body. The implementation of a tool does not run |
| `uuid.new`, `instant.now` | the recorded value |
| `Agent.start`, `Agent.resume` | an agent with the recorded id. It must go through the recorded phases, suspend for the recorded reason, and end or crash as recorded |
| `process.spawn` with work | the work runs. It must end or crash as recorded |
| everything else | as in a `scenario` |

Agents and tasks have the same time limit as in a `scenario`. Timers and the handlers of messages are
runs of their own: a golden test gives them no answers. A call that crashed in the run crashes in the
test too, and so does a false `assert` in an agent or a task.

A difference fails the test. So does a call that the recording does not have, and a recorded call
that the program does not make. Like a blocked live effect, a difference is raised
(`Skein.Runtime.ReplayError`) and is never an `Err`, so a fallback in the program cannot hide it.

The file is a JSON array of events, oldest first. A field that is left out is not compared, so a
person can write or shorten one. A mistake in it fails the test, also a field or a kind of event that
nobody knows. It holds prompts, answers and data as plain text.

### 3.11 Expressions

```
expr        = let_expr | match_expr | pipe_expr | emit_expr
            | transition_expr | lifecycle_expr | respond_expr | call_expr
            | binary_op | unary_op | field_access | literal | record_lit
            | map_lit | ident | fn_ref | block

let_expr      = "let" pattern "=" expr
match_expr    = "match" expr "{" match_arm+ "}"
match_arm     = pattern [ "if" expr ] "->" expr
pipe_expr     = expr "|>" call_expr ("!" | "?")*
                -- a "!" or "?" after the call belongs to the whole pipe:
                -- a |> f()! is (a |> f())!, and a |> f()!.b is (a |> f())!.b
emit_expr     = "emit" UpperIdent "{" (field_name ":" expr)* "}"
                -- agent handlers only (E0039 elsewhere, §6.7)
transition_expr = "transition" "(" ["phase" ":"] "Phase" "." UpperIdent ")"
lifecycle_expr  = "stop" "(" ")" | "suspend" "(" ["reason" ":"] expr ")"
              | "idempotent" "(" ["key" ":"] expr ")"   -- handlers only (§6.9)
respond_expr  = "respond" "." lower_ident "(" expr* ")"
record_lit    = UpperIdent "{" (field_name ":" expr)* "}"
map_lit       = "{" (field_name ":" expr)* "}"
call_expr     = (ident | field_access) ["[" type_expr "]"] "(" args ")"
                -- only json has a type_expr, and it always does (§3.4)
                -- the "(" must be on the same line as the callee's final
                -- token; a "(" starting a new line begins a new expression
                -- (grouping), never a call of the previous one
binary_op     = expr op expr
unary_op      = ("-" | "!") expr | expr ("!" | "?")
                -- postfix "!"/"?" must start on the same line as the
                -- expression's final token (§3.12); a line-initial "!"
                -- is the prefix form
field_access  = expr "." (lower_ident | keyword) -- a keyword only on the line of the "."
fn_ref        = "&" lower_ident
block         = "{" expr* "}"

args          = (arg ("," arg)*)?               -- positional args first, then named
arg           = named_arg | expr
named_arg     = lower_ident ":" expr
pattern       = ident | pattern_literal | UpperIdent ["(" pattern* ")"]
             | "_"                               -- wildcard
pattern_literal = int_literal | string_literal | "true" | "false"
```

Records are **nominal** and `TypeName { field: expr, ... }` is the one way to
construct them. The literal is checked against the type's declaration: unknown
fields, missing required fields, and per-field type mismatches are compile
errors (`E0020`; an unknown type name is `E0024`). A plain `{ ... }` literal
is a `Map`, never a record — it does not coerce to a nominal type. Its keys are names
without quotes (`E0001`). `Map.put(map, "content-type", value)` puts any other text
into a map as a key (§5.5). `Option`
fields may be omitted (the constructed field is `None`); a present `Option[T]`
field takes the bare inner `T` value, and presence implies `Some` — exactly as
JSON decode treats a present optional field. There is no `Some(...)`
constructor: an existing `Option` value must be matched (or unwrapped) before
it can fill an optional field.

Float literals are deliberately **not** patterns: matching on exact float
equality is a reliability trap (computed floats rarely equal a literal
bit-for-bit), so `match x { 3.14 -> ... }` is a parse error. Bind and guard
instead: `t if t == 3.14 -> ...`.

A pattern has the shape of its variant. A variant with data has parentheses with one
pattern for each field, `Paid(_)` or `Paid(amount)`, and a variant without data has
none: `Open`, not `Open()`. The same goes for `Some`, `None`, `Ok` and `Err`, at any
depth. The type can stand before the name, as in `Order.Paid(_)`. Another shape is an
error, and so is a literal or a variant of another type than the value (`E0020`), and
a name that is no variant (`E0010`). A text is also a pattern for an `Email` or a
`Url`. A `Uuid`, an `Instant` or a `Duration` is converted first:
`match Uuid.to_string(id) { ... }`.

Prefix operators bind tighter than binary operators: `-2 + 3` is `(-2) + 3`,
and `-(2 + 3)` negates the sum. There is no negative-literal token; negative
numbers are written with prefix `-` applied to a literal. Negation requires an
`Int` or `Float` operand and preserves its type.

Call arguments may be passed by name: `f(name: value)`. Named arguments must
come after all positional arguments; together they must cover each remaining
parameter exactly once, in any order. The compiler resolves named arguments
against the callee's declared parameter names at compile time — there is no
runtime cost. Named arguments work for calls to functions in the same
module/agent, for calls from an agent to the functions of its module, and for
the calls that have a signature in section 6, except `store.*`, `tool.call` and
`tool.schema`. The value before a `|>` is the first argument, so `x |> f(b: 2)`
leaves only the others to name.
Unknown or duplicate names, a positional argument after a named one, and named
arguments on a callee without a known signature are all compile errors
(`E0026`). Patterns never use named arguments.

A pattern gives each value a name of its own. The same name twice in one pattern
is an error (`E0011`). It does not compare the two values. A guard does that:
`Move(a, b) if a == b -> ...`.

Match arms may carry a guard: `pattern if expr -> body`. The arm is selected
only when the pattern matches **and** the guard evaluates to `true`; a failing
guard falls through to the later arms. Guard expressions see the pattern's
bindings, must have type `Bool`, and are restricted to a guard-safe subset —
literals, bindings, field access, comparisons (`==`, `!=`, `<`, `<=`, `>`,
`>=`), boolean operators (`&&`, `||`, `!` prefix), and `+`/`-`/`*` arithmetic.
Calls, effects, division, string interpolation, and blocks in a guard are
compile errors (`E0027`); compute such values in a `let` before the match.
`if` is contextual — it is only meaningful between an arm pattern and its
`->`, and remains usable as an ordinary identifier elsewhere.

```skein
match order.total {
  t if t > 1000 -> "review"
  t if t > 0    -> "approve"
  _             -> "reject"
}
```

A guard can be false, so an arm with one does not count when the compiler checks
that the `match` takes every value (§4.3 rule 4).

The first arm that fits a value takes it. An arm that never runs, because one arm
above it takes all its values, gets a warning (`W0009`): it is below `_` or a plain
name, it is the second one for the same literal, or it is for a variant and the arm
above takes all its data. Below `Ok(_)` an arm `Ok(1)` never runs, but below `Ok(1)`
an arm `Ok(2)` does. An arm above that has a guard does not count. An arm that only
several others cover together, such as `_` below `true` and `false`, gets no warning.

`&&` and `||` stop as soon as the answer is known, in a guard and everywhere
else. The left side is evaluated first. The right side is evaluated only when
the left side does not decide the answer, so `x != 0 && 10 / x > 1` is `false`
for `0`, and an effect or a `?` on the right happens only when it is reached.

A guard may read a field of a value whose type is not known, such as a response
body, and then a field that is not there crashes the `match`, as it does anywhere
else. So check for it first: `k if k == "sale" && r.body.amount > 5 -> ...`.

### 3.12 Expression Termination

Skein has no statement terminator; a block is a sequence of expressions
and newlines are ordinarily insignificant. The rules for when an
expression *continues* across a newline depend on the token:

**These continue across a newline, on either side of the operator:**

| Production | Example |
|---|---|
| Field access `.` | `u`↵`.name` and `u.`↵`name` |
| Pipe `\|>` | `items`↵`\|> List.map(&f)` |
| Binary operators `+ - * / == != < > <= >= && \|\|` | `a +`↵`b` and `a`↵`+ b` |

Note the corollary: a line beginning with `-` continues the previous
expression as *subtraction* (there is no line-initial unary-minus
statement; negative literals appear after `=`, `(`, `,`, or an operator).

**These never continue across a newline** — the token must start on the
same line as the token it follows, because each has a different
line-initial meaning:

| Token | Line-initial meaning |
|---|---|
| Call `(` | grouping paren of the next expression |
| Type-argument `[` | list literal of the next expression |
| Unwrap `!` | prefix `not` of the next expression |
| Propagate `?` | nothing — a line-initial `?` is a parse error |

So `memory.get(k)!` unwraps, but `memory.get(k)`↵`!flag` is two
expressions: the call with its `Result`, then `not flag`.

Skein has no index. A `[` directly behind a value, as in `xs[0]`, is an error (`E0001`)
unless it holds the type of a call, `json[T]()`. A list that starts there has a space or
a line break in front of it. The key of a map is read with `Map.get(m, "k")`, and an
element of a list with the functions of §5.4.

---

## 4. Type System

### 4.1 Built-in Types

| Type | Description | JSON Schema |
|------|-------------|-------------|
| `Int` | Integer of any size | `{"type": "integer"}` |
| `Float` | 64-bit float | `{"type": "number"}` |
| `String` | UTF-8 string | `{"type": "string"}` |
| `Bool` | true/false | `{"type": "boolean"}` |
| `Uuid` | UUID of any version | `{"type": "string", "format": "uuid"}` |
| `Instant` | UTC timestamp | `{"type": "string", "format": "date-time"}` |
| `Duration` | Time span | `{"type": "string", "format": "duration"}` |
| `Email` | Email address | `{"type": "string", "format": "email"}` |
| `Url` | URL | `{"type": "string", "format": "uri"}` |
| `Option[T]` | T or absent | field not in `required` |
| `Result[T, E]` | Ok(T) or Err(E) | as an enum with data (§4.4) |
| `List[T]` | Ordered list | `{"type": "array", "items": {...}}` |
| `Map[K, V]` | Key-value map | `{"type": "object"}`, with the texts that are a `K` in `propertyNames` (§4.4) |
| `Json` | Any JSON value; decode it with `req.json[T]`/`llm.json[T]` before typed use | `{}` (permits anything) |
| `Set[T]` | Unique set | `{"type": "array", "uniqueItems": true}` |

### 4.2 Constraint Annotations

| Annotation | Applies to | JSON Schema Effect |
|------------|-----------|-------------------|
| `@min(n)` | Int, Float | `"minimum": n` |
| `@max(n)` | Int, Float | `"maximum": n` |
| `@one_of([...])` | String | `"enum": [...]` |
| `@default(v)` | Any but a record, a `Result`, or an enum with data | `"default": v` (a note to readers: Skein does not fill in a missing field) |
| `@primary` | Field of a type | — (storage: primary key) |
| `@unique` | Field of a type | — (a note to readers: the store does not reject duplicates) |
| `@description(s)` | Any | `"description": s` |

The value of an annotation is always in the JSON Schema. A value that an annotation cannot use
is an error (`E0025`), and so are two annotations of a field that do not agree:

- A value is written out, in its JSON form (§4.4): a number such as `-90.0`, a text without
  `${...}`, `true` or `false`, or a list or map of these. It is not a name or a calculation.
  A variant is the text of its name, `@default("Packed")`, and a `Duration` is `"PT30S"`.
- `n` and `v` have the type of the field. A `Float` takes a whole number too, because JSON does
  not tell `1` from `1.0`. An `Int` takes no other number. An `Option[T]` has a `T` as its default.
- `@one_of` has at least one text, and none twice.
- `@min` is not above `@max`, and the other annotations of a field allow its default.
- `@primary` and `@unique` have no value, and are an error on a field of a tool and on the data
  of a variant, because these are no records of a table. On a type that no table keeps, they do
  nothing.

### 4.3 Type Checking Rules

1. All function parameters and return types must be explicitly annotated.
2. `let` bindings infer their type from the right-hand side.
3. `match` arms must all return the same type. An arm that leaves an agent handler with `transition`, `stop` or `suspend` has no value, so it does not count.
4. A `match` takes every value of its type. If not, it is an error that names what is missing: `E0021` for a `Bool`, `E0024` for every other type. This holds at every depth: `Ok(Some(_))` and `Err(_)` leave out `Ok(None)`, and `Err(NotFound)` leaves out the other errors of a store. A type with too many values to list, such as `Int`, `String` or `Json`, needs an arm with `_` or a name, and so does a value whose type the compiler does not know. An arm with a guard does not count. So at run time one arm fits every value that is of its type. The compiler does not know the type of a message, of a response body or of what `memory.get` returns. If such a value is passed on as a `Bool`, an `Option` or an enum and is not one, no arm fits, and the program crashes.
5. `!` can only be applied to `Result[T, E]` — produces `T`.
6. `?` can only be applied to `Result[T, E]` — the enclosing function must return `Result[_, E2]` with `E` compatible with `E2` (`E0023` otherwise). On `Ok(v)` the expression produces `v`; on `Err(e)` the **enclosing body exits immediately** with that `Err` — no following expression executes. In a `test`/`scenario`/`golden` body a propagated `Err` fails the test, and in a handler it makes the handler fail (§3.6). In an agent handler it ends the agent with that error (§6.8).
7. `Option[T]` fields are not included in the `required` list of generated JSON schemas.
8. Pipe `|>` passes the left expression as the first argument to the right function call. A `!` or `?` after that call applies to the result of the pipe, so `body |> parse()! |> save()!` is `save(parse(body)!)!`. The right side is a call and nothing else (`E0001`). To go on with an operator, put the pipe in parentheses: `(x |> f()) + 1`. The same goes for a field, except after a `!` or `?`: `(x |> f()).name`, but `x |> f()!.name`.
9. Call arguments are type-checked against the callee's declared parameters — local `fn` calls, stdlib calls, and the documented effect signatures (§6) alike; a wrong-typed argument is `E0020`. The whole output of a tool is an object, so it is no `Int`, `String`, `List` or `Map`: read the field that is needed, as in `result.id`. That is so for what a function returns, for an operator and for `${...}` too. If the tool is in the same file, a field that its `output` block does not have is an `E0020`, and the type of a field is checked. If it is in another file, neither is, and the program crashes when it uses such a value. A `&fn` reference carries the referenced signature as a callable type, so a higher-order slot (`List.map`/`filter`/`reduce`, `process.spawn`/`timer` work bodies, ...) rejects a callback of the wrong arity, parameter type, or return type at compile time. Only a function of this module can be called or handed over. A value whose type is not known, such as a message, is no function (`E0020`): it could come from another module, and would run with the permissions of that module. To run code of another module, call a tool of it (§6.5). A letter in a signature of §5 is one type in the whole call, see there.
10. Records are **nominal** (§3.11): `TypeName { ... }` is the one construction form, checked field-by-field, and a plain map literal never coerces to a record type (`E0020`). A map literal is a `Map[String, T]`, and the names in it are its keys: `Map.get({ a: 1 }, "a")` is `Some(1)`. Its values may have several types, and then it is a `Map[String, Json]`: `{ a: 1, b: "x" }` does not fit a `Map[String, Int]`. A `String` in it fits where the map has an `Email` or a `Url`, and the other way round. `{}` fits every `Map`. The compiler does not know the type of a message or of what `memory.get` returns, so there it cannot report a map in the place of a record, and the program crashes when it reads a field. If the reader takes a record, publish or store `TypeName { ... }`.
11. Records are **total**: every declared field exists at runtime. An absent `Option` field is `None` and a present one is `Some(value)` — identically for nominal construction, `req.json[T]`/`llm.json[T]` decode, store round-trips, and tool outputs, so `Some`/`None` matches behave the same wherever the record came from. As JSON, `Some(v)` is the bare `v` and a `None` field is left out (§4.4).
12. A tool `implement` body must evaluate to `Result[output, error]` — the runtime invokes it and matches on `Ok`/`Err`, so a bare value is `E0020`. `Ok({ ... })` inside an implement body constructs the tool's declared output and is checked field-by-field against the `output { ... }` shape (unknown fields, missing required fields, and per-field type mismatches are `E0020`; a present `Option` field takes the bare inner value, as in rule 11). If a variable or a function makes the value in the `Ok`, its type is compared with the `output` block by the rules for the input of a call (§6.5): a record may have more fields, for example.
13. A scenario `implement` provider must match its capability's provider contract exactly — `uuid`: `implement() -> Uuid`, `instant`: `implement() -> Instant`, `http.out`: `implement(req: HttpRequest) -> Result[HttpResponse, HttpError]`, `model`: `implement(req: LlmRequest) -> Result[LlmResponse, LlmError]`; any other signature, or an `implement` under a capability with no provider contract, is `E0038`. The provider body is fully type-checked against the declared return type (`E0020`). Purity of pure contexts (`test` bodies and providers, `E0029`) is transitive through local fn calls and `&fn` references.
14. Every unresolved reference is an error **at the site itself**: an unknown identifier, an unknown `&fn` reference, a call to an undeclared fn, an unknown name before a dot (`repond.json(...)`, `Staus.Open`), and an unknown function of an effect, a store table, a standard library module or `respond` are all `E0010`; a bare fn name used as a value (`&name` is the one reference form), a variant with data used as a value without it (`Ok`, `Order.Paid`: they must be called), the name of an enum or a tool used as a value (`"Shop.Price"` is the text that a variable can hold for `tool.call`), an effect or a stdlib function without its call (`uuid.new`, `&http.get`: to pass one on, call it in a fn and pass `&name`; `&String.upcase` and `&tool.call` are no names of a fn, so they are `E0001`), calling a non-function value, and calling `x.name(...)` when `x` is a value or a type (`text.length()`: a value has no functions of its own, so this is `String.length(text)`) are `E0020`. What a handler gets is the one exception, for `req.json[T]()` and `msg.json[T]()`. Calling a fn-typed binding (`let g = &f` then `g(...)`) is legal and checked like a local call (arity and argument types). The purpose of this rule: **a program that the compiler accepts always becomes a BEAM module that loads**.

### 4.4 Values as JSON

A value has one JSON form: the one that the JSON Schema derived from its type
describes. The same form is read and written everywhere: `req.json[T]`,
`msg.json[T]`, `llm.json[T]`, `respond.json`, `http.*` request bodies, `llm.*`
input, tool input and output, and the data in the event log.

| In a program | As JSON |
|---|---|
| Record | object with the same field names |
| Enum, if no variant has data | string: the name of the variant |
| Enum, if any variant has data | object: `"type"` is the name of the variant, and its data fields are next to it |
| `Result[T, E]` | the same: `{"type": "Ok", "value": ...}` or `{"type": "Err", "error": ...}` |
| `Some(v)` | `v` |
| `None` | the field is absent; `null` in a `List`, and in a `Map` that is declared with `Option` values |
| `Map[K, V]` | object. A key is the JSON form of its value, as a text: `12` is `"12"` |
| `Set[T]` | array |
| `Duration` | ISO 8601 text in whole seconds: `"PT30S"` |
| `Float` | number; a whole number is read as a `Float` too, so `5` is 5.0 |
| `Uuid` | text. It is read as `Uuid.parse` gives it, in lower case |
| `Instant` | ISO 8601 text. It is read as `Instant.parse` gives it, in UTC: `"2026-07-02T14:00:00+02:00"` is `"2026-07-02T12:00:00Z"`. The digits of a fraction stay as they are |

```
enum Stage { Packed InTransit }
enum Event { Placed Shipped(code: String, stage: Stage) }
type Order { id: String, first: Event, last: Event, note: Option[String] }

Order { id: "o1", first: Event.Placed, last: Event.Shipped("1Z", Stage.InTransit) }
```

```json
{
  "id": "o1",
  "first": {"type": "Placed"},
  "last": {"type": "Shipped", "code": "1Z", "stage": "InTransit"}
}
```

A name that is not a variant of the enum is a validation error, and the error
lists the names that are. An integer that is too large for a `Float` is a validation
error too.

A field that the type does not have is left out when JSON is read, and is no error. So a
record has the fields of its type and no others. A `Map`, a `Json` and the body of an HTTP
response have no declared fields, so they keep everything. No type says that a number in a
`Json` or in such a body is a `Float`, so a `5` there is an `Int`. `response.body.price * 1.0`
is a `Float` in any case.

**The keys of a `Map`** are read as their type too, so after `req.json[Map[Int, String]]()!` a
program finds the key `"12"` as `12`. A text that is no `K`, such as `"abc"` or `"012"` for an
`Int`, is a validation error, and so are two texts that are one key (`"PT1M"` and `"PT60S"`). No
text stands for a record, a list, an `Option` or a variant with data, and a `Float` has several. A
`T` with such a key in it is an error in `json[T]` (`E0020`). Read a list of records instead.

**When the type is not known.** The compiler does not know the type of a value
that

- came from `memory.get` or from a message,
- is declared as `Json`,
- comes out of a `List` or `Map` that holds values of different types, or
- was taken out of a `List`, `Map` or `Option` in the output of a tool in another
  module. The rest of such an output is known, but only for writing it as JSON (§4.3 rule 9).

Such a value is written by looking at the value itself:

- A variant is looked up in the enums of every module that is loaded. An enum of
  the program goes before an error enum of §6, such as `HttpError`.
- If several enums have that variant and write it differently, there is no right
  answer, so none is given. `respond.json` and `llm.*` crash with a message that
  names them all, and `http.*` returns `Err(HttpError.InvalidRequest(reason))`.
  A variant called `None` or `Some` is in the same position, because it cannot be
  told from an `Option`. Writing to the event log never fails: it records a
  description in place of the part that could not be written.
- A `Duration` is a number of seconds inside a program, and nothing tells it from
  an `Int`. It is written as that number.
- The keys of a `Map` are written as they are in the program (`in_transit`).
- A function is the one value that has no JSON form, so it is no `Json` and no data.
  It is an `E0020` where a `Json` is declared, in a field of `emit`, and in
  `respond.json`, `http.*`, `llm.*`, `memory.put`, `topic.publish`, `queue.publish`,
  `event.log` and `trace.annotate`. The compiler misses a function that is mixed with a
  value of unknown type, as in the arms of a `match`, and one in the pairs of `List.zip`
  or `Map.entries`. Whoever gets such a value cannot call it (§4.3 rule 9).

So give such a value a type before it leaves: put it in a record field, or return
it from a function, that declares the type.

---

## 5. Standard Library

A letter in a signature stands for one type in the whole call. The first argument that has the
letter says which type it is, and the others have to fit (`E0020`):

```
List.map([1], &shout)         -- E0020 if shout takes a String: it is called with an Int
List.concat([1], ["a"])       -- E0020: a List[Int] and a List[String]
List.reduce(xs, 0, &longer)   -- longer takes an Int and an element of xs, and gives an Int
```

- A value whose type is not known, such as what `memory.get` gives, fits every letter. So does a
  `Json` that comes out of a list, a map or an `Option`: a program has no way to check it there.
  Neither fits where a function belongs (§4.3 rule 9).
- A `String`, an `Email` and a `Url` are texts, and fit each other here: `String.trim(user.email)`
  and `List.contains(user.emails, "a@b.c")` are right. If a letter stands for two of them, it is a
  `String`. So `Option.unwrap(user.second_email, "none")` is one, and no `Email`.
- A list with a `Json` in it is a `List[Json]`, and takes values of every type.
- What `Map.put`, `Map.merge`, `Map.delete` and `Map.filter` make of a map literal can hold values
  of several types too (§4.3 rule 10), also if the program computes a name:
  `{ a: 1 } |> Map.put(key, "x")`. In a `Map[K, V]`, `Map.put` and `Map.merge` take only a `K` and
  a `V`.
- `_` is a type that is not known. The pairs that `List.zip` and `Map.entries` give are lists. If
  both halves have the same type, that is the type of what is in them.

### 5.1 String

```
String.length(s: String) -> Int
String.slice(s: String, start: Int, length: Int) -> String
String.contains(s: String, sub: String) -> Bool
String.split(s: String, delimiter: String) -> List[String]
String.trim(s: String) -> String
String.upcase(s: String) -> String
String.downcase(s: String) -> String
String.starts_with(s: String, prefix: String) -> Bool
String.ends_with(s: String, suffix: String) -> Bool
String.replace(s: String, pattern: String, replacement: String) -> String
```

### 5.2 Int

```
Int.parse(s: String) -> Result[Int, String]
Int.to_string(n: Int) -> String
Int.abs(n: Int) -> Int
Int.min(a: Int, b: Int) -> Int
Int.max(a: Int, b: Int) -> Int
Int.clamp(n: Int, low: Int, high: Int) -> Int
```

### 5.3 Float

```
Float.parse(s: String) -> Result[Float, String]
Float.to_string(f: Float) -> String
Float.round(f: Float, decimals: Int) -> Float
Float.ceil(f: Float) -> Int
Float.floor(f: Float) -> Int
```

### 5.4 List

```
List.length(l: List[T]) -> Int
List.map(l: List[T], f: &(T -> U)) -> List[U]
List.filter(l: List[T], f: &(T -> Bool)) -> List[T]
List.reduce(l: List[T], init: U, f: &(U, T -> U)) -> U
List.find(l: List[T], f: &(T -> Bool)) -> Option[T]
List.first(l: List[T]) -> Option[T]
List.last(l: List[T]) -> Option[T]
List.head(l: List[T]) -> Option[T]
List.tail(l: List[T]) -> List[T]
List.take(l: List[T], n: Int) -> List[T]
List.drop(l: List[T], n: Int) -> List[T]
List.sort(l: List[T]) -> List[T]
List.sort_by(l: List[T], f: &(T -> U)) -> List[T]
List.reverse(l: List[T]) -> List[T]
List.flatten(l: List[List[T]]) -> List[T]
List.concat(a: List[T], b: List[T]) -> List[T]
List.contains(l: List[T], item: T) -> Bool
List.any(l: List[T], f: &(T -> Bool)) -> Bool
List.all(l: List[T], f: &(T -> Bool)) -> Bool
List.none(l: List[T], f: &(T -> Bool)) -> Bool
List.zip(a: List[T], b: List[U]) -> List[List[_]]   -- pairs are two-element lists [a_i, b_i]
List.uniq(l: List[T]) -> List[T]
List.count(l: List[T], f: &(T -> Bool)) -> Int
List.group_by(l: List[T], f: &(T -> K)) -> Map[K, List[T]]
```

### 5.5 Map

```
Map.get(m: Map[K, V], key: K) -> Option[V]
Map.put(m: Map[K, V], key: K, value: V) -> Map[K, V]
Map.delete(m: Map[K, V], key: K) -> Map[K, V]
Map.keys(m: Map[K, V]) -> List[K]
Map.values(m: Map[K, V]) -> List[V]
Map.entries(m: Map[K, V]) -> List[List[_]]   -- entries are two-element lists [key, value]
Map.size(m: Map[K, V]) -> Int
Map.has(m: Map[K, V], key: K) -> Bool
Map.merge(a: Map[K, V], b: Map[K, V]) -> Map[K, V]
Map.map_values(m: Map[K, V], f: &(V -> U)) -> Map[K, U]
Map.filter(m: Map[K, V], f: &(K, V -> Bool)) -> Map[K, V]
```

### 5.6 Set

```
Set.from(l: List[T]) -> Set[T]
Set.add(s: Set[T], item: T) -> Set[T]
Set.remove(s: Set[T], item: T) -> Set[T]
Set.contains(s: Set[T], item: T) -> Bool
Set.size(s: Set[T]) -> Int
Set.union(a: Set[T], b: Set[T]) -> Set[T]
Set.intersection(a: Set[T], b: Set[T]) -> Set[T]
Set.difference(a: Set[T], b: Set[T]) -> Set[T]
Set.to_list(s: Set[T]) -> List[T]
```

### 5.7 Option

```
Option.unwrap(o: Option[T], default: T) -> T
Option.map(o: Option[T], f: &(T -> U)) -> Option[U]
Option.flat_map(o: Option[T], f: &(T -> Option[U])) -> Option[U]
Option.is_some(o: Option[T]) -> Bool
Option.is_none(o: Option[T]) -> Bool
```

### 5.8 Result

```
Result.unwrap(r: Result[T, E], default: T) -> T
Result.map(r: Result[T, E], f: &(T -> U)) -> Result[U, E]
Result.map_err(r: Result[T, E], f: &(E -> F)) -> Result[T, F]
Result.flat_map(r: Result[T, E], f: &(T -> Result[U, E])) -> Result[U, E]
Result.is_ok(r: Result[T, E]) -> Bool
Result.is_err(r: Result[T, E]) -> Bool
Result.ok(value: T) -> Result[T, E]
Result.err(error: E) -> Result[T, E]
```

### 5.9 Uuid

```
Uuid.parse(s: String) -> Result[Uuid, String]
Uuid.to_string(u: Uuid) -> String
```

> Generating a UUID is nondeterministic, so `uuid.new()` is a capability-gated
> effect (§6.12), not a stdlib function.

### 5.10 Instant

```
Instant.parse(s: String) -> Result[Instant, String]
Instant.to_string(i: Instant) -> String
Instant.add(i: Instant, d: Duration) -> Instant
Instant.subtract(i: Instant, d: Duration) -> Instant
Instant.diff(a: Instant, b: Instant) -> Duration
Instant.is_before(a: Instant, b: Instant) -> Bool
Instant.is_after(a: Instant, b: Instant) -> Bool
```

> Reading the current time is nondeterministic, so `instant.now()` is a
> capability-gated effect (§6.12), not a stdlib function.

### 5.11 Duration

```
Duration.seconds(n: Int) -> Duration
Duration.minutes(n: Int) -> Duration
Duration.hours(n: Int) -> Duration
Duration.days(n: Int) -> Duration
Duration.to_seconds(d: Duration) -> Int
Duration.to_string(d: Duration) -> String
```

### 5.12 Email

```
Email.parse(s: String) -> Result[Email, String]
Email.to_string(e: Email) -> String
```

### 5.13 Url

```
Url.parse(s: String) -> Result[Url, String]
Url.to_string(u: Url) -> String
```

> `parse` takes the same texts as JSON that is read into the type (§4.4), and changes nothing in
> them. A `Url` has a scheme: `https://example.com`. The effects take a URL as a `String`:
> `http.get(Url.to_string(link.url))`.

---

## 6. Effects API

All effect functions require a matching capability declaration. `Map` in a signature below is
a map with any keys and values. A program always writes both, as in `Map[String, Json]` (§3.4).
What `tool.schema` gives is read with a dot, as in `tool.schema(Shop.Price)!.input_schema`:
`Map.get` finds nothing in it.

### 6.1 HTTP Client

```
-- Requires: capability http.out(host)
http.get(url: String) -> Result[HttpResponse, HttpError]
http.post(url: String, json: Map) -> Result[HttpResponse, HttpError]
http.put(url: String, json: Map) -> Result[HttpResponse, HttpError]
http.patch(url: String, json: Map) -> Result[HttpResponse, HttpError]
http.delete(url: String) -> Result[HttpResponse, HttpError]

type HttpRequest  { method: String, url: String, headers: Map[String, String], body: Json }
type HttpResponse {
  status: Int
  body: _                                 -- what the server sent, see below
  headers: Map[String, String]
}
enum HttpError {
  Timeout
  ConnectionFailed
  Status(code: Int, body: String)
  InvalidRequest(reason: String)
  Denied(reason: String)
}
```

`HttpRequest` is the provider contract type a scenario `implement` block receives when
controlling `http.out` (§3.10). Its `url` is the URL as the program wrote it, before
percent-encoding. `Json` is an arbitrary JSON value (object/array/string/number/
bool/null); it derives to the permissive JSON Schema `{}`. `Json` is directional: any value may
be used where `Json` is expected, but a `Json` value cannot flow into a concretely-typed
position without an explicit decode (`req.json[T]` / `llm.json[T]`) — it is not a type-system
wildcard. Once a `Json` value is taken out of a `List`, `Map` or `Option` it is no longer checked,
since a program has no way to decode it there.

A string in a request is sent as it is, and any other value as §4.4 says. A response is an
`HttpResponse`, so `r.status` is an `Int`, and `r.status_code` is an error (`E0020`). Its `body` is
whatever the server sent: a JSON object or list is parsed, and anything else is the text as it was
sent. The compiler does not know the type of the body, so a program can read its fields directly, at
any depth, as in `r.body.id`. Reading a field that is not there crashes with a message that names
the field and lists the ones that are. If the body is an object, `Map.get(r.body, "id")` gives an
`Option` instead. The names in `headers` are in lower case.

The response of a scenario provider takes the same path as one from a server. Its body is written
as JSON and read back, a string is taken as the text of the body, and a status outside 200 to 299
becomes `Err(HttpError.Status(code, body))`. A redirect is the exception: a stand-in's redirect is
not followed, and the program gets `Err(HttpError.Status(302, body))`. A `golden` test shows a real one.

**One call, one request.** A call sends its request once; Skein never repeats it for you, whatever
the server answers and whenever the connection drops. `Timeout` (a call has 30 seconds) and
`ConnectionFailed` mean that no complete answer came. They do not say if the server received the
request. For https, nothing is sent to a server that cannot prove who it is with a certificate: that
is `ConnectionFailed`, or `Denied(reason)` if this computer has no list of certificate authorities
to check it with.

**Redirects.** `http.get` follows a redirect (301, 302, 303, 307 or 308), at most five times in
one call. The other methods follow only a 303, and the next request is then a GET. Each hop is
treated as a call that the program made itself: it has the same capability check, the same
`skein test` policy and its own trace span. A hop to an undeclared host, a hop from https to http
and a sixth hop are `Err(HttpError.Denied(reason))`. Every other 3xx answer is
`Err(HttpError.Status(code, body))`, like any answer that is not 2xx.

**Text.** Bodies are sent and received as UTF-8. After the host, a URL may contain any text except
a `%` that does not start an escape. Characters that a URL cannot carry are percent-encoded
(`/café` is sent as `/caf%C3%A9`), and `%XX` escapes are not encoded a second time. `%`, `#`, `&`
and `+` keep their meaning in a URL, so inside a value write them as `%25`, `%23`, `%26` and `%2B`.
A URL that cannot be requested is `Err(HttpError.InvalidRequest(reason))`.

**Response headers.** Header names are in lower case. When a header is repeated, its values are
joined with `", "`. There are two exceptions. A cookie can have `", "` inside it, so the values of
`set-cookie` are joined with a line break, `"\n"`. A `location` is one URL, so only the first one is
kept.

### 6.2 Store

```
-- Requires: capability store.table(name, RecordType)
store.<table>.get(id: Uuid) -> Result[T, StoreError]
store.<table>.put(record: T) -> Result[T, StoreError]
store.<table>.delete(id: Uuid) -> Result[Uuid, StoreError]
store.<table>.query(filters: Map) -> Result[List[T], StoreError]

enum StoreError { NotFound Failed(reason: String) Denied(reason: String) }
```

**Store tables are typed**: the capability names both the table and
its record type — `capability store.table("games", Game)` — where the record
type is a declared `type` with exactly one `@primary` field (any scalar key
type; `Uuid` and `String` are the common choices). `T` in the signatures above
is that type: `put` takes a `Game` (nominally constructed, argument-checked at
compile time), `get`/`delete` take the `@primary` field's type, and
`get`/`query` return `Game` values. A declaration missing the record type, or
naming an unknown type, or whose type does not have exactly one `@primary`
field, is `E0043`. At runtime every `put` is additionally schema-checked
against the record type's derived JSON Schema — a violating write is
`Err(StoreError.Failed(reason))`.

**One name is one table**, in the whole program. So it is an `E0043` too if a module and
its agents declare one table with two record types. Two files of a project that declare
one table each have a type of their own for it, as types are private to a module. The
names of the two do not matter, but both must hold the same records: the same fields with
the same types, `@primary` on the same one, and the same `@min`, `@max` and `@one_of`
(`E0043`).

**A filter** names fields of the record, each with the value that it has to have, and the answer
of `query` has the records that fit all of them: `store.games.query({ level: 3, won: true })`.
`{}` gives every record. For an `Option` field the value is the one inside, as in a record
literal (§3.11). A `String`, an `Email` and a `Url` do for each other. A name that is no field of
the record, and a value of another type, are `E0020`.

There are no separate `get!`/`put!` methods: the postfix `!`/`?`
operators (§3.11) unwrap any `Result`-returning effect — `store.users.get(id)!`
crashes on miss, `store.users.put(r)?` propagates the error.

### 6.3 Memory

```
-- Requires: capability memory.kv(namespace)
memory.put(key: String, value: T) -> Result[T, MemoryError]
memory.get(key: String) -> Result[T, MemoryError]
memory.delete(key: String) -> Result[String, MemoryError]
memory.list(prefix: String) -> List[String]

enum MemoryError { NotFound Failed(reason: String) Denied(reason: String) }
```

As everywhere, unwrap with the postfix operator: `memory.get("k")!`.

**Whose memory.** Each running agent has a memory of its own, which no other code can read
or list. All other code with the same namespace shares one: handlers, the functions that
they call, and tools. In the event log, the name and the id of the agent are in front of
its keys.

- Work that an agent gives to `process.spawn` or `timer.*` uses the memory of that agent,
  also after the agent has ended.
- The `implement` block of a tool uses the shared memory, also when an agent calls the
  tool. So a tool finds the same keys whoever calls it. What it has to know about its
  caller goes into its input.
- An agent that is started by another agent, a task, a timer or a tool has its own memory.

### 6.4 LLM

```
-- Requires: capability model(provider, model_name)
llm.chat(model: String, system: String, input: T) -> Result[String, LlmError]
llm.json[T](model: String, system: String, input: U) -> Result[T, LlmError]
llm.stream(model: String, system: String, input: T) -> Result[String, LlmError]
llm.stream(model: String, system: String, input: T, on_chunk) -> Result[String, LlmError]
llm.embed(model: String, input: String) -> Result[List[Float], LlmError]

type LlmRequest  { model: String, system: String, prompt: String }
type LlmResponse { text: String }

enum LlmError {
  ParseFailed(raw: String, expected_type: String, parse_error: String)
  Refused(reason: String)
  RateLimit(retry_after_ms: Int)
  Timeout(elapsed_ms: Int)
  ContentFiltered(filter: String)
  InvalidSchema(violations: List[String])
  ProviderError(code: String, message: String)
  Denied(reason: String)
}
```

`LlmRequest`/`LlmResponse` are the provider contract types a scenario `implement` block uses when
controlling `model(...)` (§3.10). `LlmResponse.text` carries the raw completion; `llm.json[T]`
decodes that text against the target schema, exactly as the live backend does.

The optional `on_chunk` argument to `llm.stream` is a `&fn` reference to a
one-parameter local function. It is called with each piece of the text (a `String`),
in order, when the answer is complete and not while the model writes. With or
without `on_chunk`, the call returns the whole text.

Under a scenario `model` envelope (§3.10), `llm.chat`/`llm.json`/`llm.stream`
resolve to the envelope's `implement` provider. `llm.embed` has **no provider
form** — `LlmResponse` is text-only — so it resolves *past* the provider
through the normal order (replay → deterministic test backend → live, with
live blocked under `skein test` unless `--allow-live model`), staying
deterministic offline.

### 6.5 Tools

```
-- Requires: capability tool.use(ToolNames)
tool.call(name: ToolName, args: Map) -> Result[<output>, ToolError]
tool.list() -> Result[List[ToolInfo], ToolError]
tool.schema(name: ToolName) -> Result[Map, ToolError]

enum ToolError {
  NotFound(name: String)
  ValidationError(tool: String, violations: List[String])
  ExecutionError(tool: String, error: String)
  Denied(reason: String)
}
```

**What a call gives** (`<output>`) is an object with the fields of the `output` block. Read them, as in `result.id`. Like a record it is no `Map`, so `Map.get(result, "id")` is an `E0020`. It fits a `Json`, and a record type. The compiler does not compare the fields of the two, so give the type only fields that the output has. If the call fails, a map literal with the fields that you read can take its place: `Result.unwrap(tool.call(Shop.Buy, order), { total: 0 }).total`.

**The input of a call** has the fields that the `input` block of the tool declares. The compiler checks that if it knows the tool: `skein build`, `skein test` and `skein run` know the tools of all files of the project, and `skein compile` and the editor know those of the file. The rules are those of a record (§3.11): a field that the tool does not have, a missing field that is not an `Option`, and a value of the wrong type are `E0020`. Four things are different, because the input is data for another module:

- A record, the `state` of an agent or the `params` of a request can be the input too, and can have more fields than the tool needs.
- For a field with a record type, a map literal with the right fields will do.
- A `String`, an `Email` and a `Url` do for each other.
- The types of another file are compared by what is in them. For an enum there, give a value of an enum of your own file. Every variant of yours has to be one of the tool, with the same data. If a variant is written out in the call, only that one counts. If no variant of the tool has data, a `String` with the name of one will do too.

If the input can be one of several maps, as in the arms of a `match`, each of them has to fit.

The compiler does not check a `Json`, what `memory.get` gives, or another value whose type it does not know. Nor does it check the names in a `Map[String, V]` that stands for the input or for a record, unless it is a map literal, or a text that stands for a variant and is not written out in the call.

**Input validation:** When the program runs, `tool.call` checks every input against the `input` block before the tool runs. That finds the rest: what the compiler could not know, and what no type says, such as a number below its `@min`. Arguments that do not fit are `Err(ToolError.ValidationError(tool, violations))`, where `violations` is a list of messages for a person. A field that the tool does not declare is no error then, and the tool does not get it (§4.4).

**Output validation:** What the `implement` block returns is checked against the `output` block in the same way, before the caller gets it. The compiler has compared the types that it knows (§4.3 rule 12), so this finds the rest, such as a number below its `@min`. The call is then an `Err(ToolError.ValidationError(tool, violations))` too, and each message starts with `output:`. The tool has done its work by then.

Elixir code can register a tool too, with `Skein.Runtime.Tool.register(name, schema, function)`. The input part of its schema is JSON Schema, `%{"input_schema" => %{"type" => "object", "properties" => ..., "required" => [...]}}`, or a short form, `%{input: %{field_name => type}}` with the types `:int`, `:string`, `:float` and `:bool`. The output part is JSON Schema, `"output_schema"`. A part that is missing is not checked.

### 6.6 Topics and Queues

```
-- Requires: capability topic.publish(name) / queue.publish(name)
topic.publish(name: String, data: T) -> Result[String, PublishError]
queue.publish(name: String, data: T) -> Result[String, PublishError]

enum PublishError { Denied(reason: String) Failed(reason: String) }
```

### 6.7 Events

```
-- Inside agent handlers only; no capability required
emit <EventName> { field: value, ... }
```

`emit` is an **agent construct**: emitted events are tagged with the
agent/instance/phase. An event is in the event log as soon as its `emit` has
run, so it stays there when the handler fails later. An `emit` has no value:
where a value is needed, such as an argument or an arm of a `match` whose value is
used, it is an error (`E0020`). Using `emit` in a module function, module handler, or
tool `implement` body is a compile error (`E0039`) — module code records
events with `event.log(name, data)` (§6.10) instead.

### 6.8 Agent Lifecycle

```
-- Inside agent handlers only
transition(phase: Phase)      -- go to another phase
stop()                        -- end the agent
suspend(reason: String)       -- wait until somebody resumes the agent

-- In the module that declares the agent, and in the agents of that module
-- Requires: capability process.spawn
<Agent>.start(<the parameters of on start>) -> Result[String, String]
<Agent>.resume(id: String, phase: Phase.<Name>) -> Result[String, String]
```

**Leaving a handler.** `transition`, `stop` and `suspend` leave the handler at
once, from any place in an expression, the way `?` leaves a function. They have no
value. Below, `text` is a `String`, and nothing after the `match` runs if the call
fails:

```
let text = match llm.chat("claude-opus-4-8", "Summarize.", ticket) {
  Ok(answer) -> answer
  Err(_)     -> transition(Phase.Failed)
}
```

Code that can never run because of this gets a warning (`W0003`). A handler that
ends without any of the three has forgotten what comes next:

- If it ends with an `Err`, also one that `?` passed up, the agent crashes, and the
  reason holds the error. A supervisor sees the crash, and the log says why.
- If it ends with any other value, the agent stays in its phase and does nothing
  more. The log gets a warning that names the agent and the phase.

The compiler checks that each `transition` in a phase follows an arrow of the phase graph
(`E0030`), and the runtime checks it again. A step without an arrow would be a mistake of
the compiler. It crashes the agent, and the log names the step.

**Starting.** `start` takes the parameters of `on start`, by position or by name.
`Ok` holds the instance id, which is also on every event of the agent.
`on start` has run when the call returns, and an `Err`
says why it failed. The phases run after that, so a handler can start an agent and
answer before the agent has asked a model anything. (In a test the call waits for the
phases, §3.10.) The agent is not linked to the
code that started it, and it is never started again. An agent that starts with the
service belongs in a `supervisor` (§3.9). Starting an agent without an `on start`
handler is an error (`E0046`).

**Resuming.** `resume` sends the suspended agent with this id on, in the given
phase. The phase is written out as `Phase.Name`, and one that the agent does not
declare is an error (`E0030`). When the call runs, the phase that suspended must
have an arrow to it: a person has to follow the phase graph like the agent itself.
An agent that `on start` suspended can go to any of its phases. It is an `Err`,
with a reason, if the arrow is missing, if the agent is not suspended, or if no
agent with this id is running, because it has finished or crashed, or the service
was restarted.

**In the event log** (§6.10) is the whole life of an agent: the start, each change of
phase, each `suspend` with its reason, each resume, and the end, or the crash with its
reason. Every one of these events has the name and the id of the agent, so `skein trace`
tells a person what an agent waits for and which id to resume. An agent that is killed, or
that runs when the service stops, leaves no last event.

Both calls are effects like `process.spawn` (§6.11), and
a `test` body cannot make them (`E0029`). Elixir code resumes an agent by process
id, under the same rule, with `Skein.Runtime.Agent.resume(pid, :refund)`.

### 6.9 Idempotency

```
idempotent(key: String) -> ()   -- skip handler if key already processed
```

It belongs in the body of a handler of a module (§3.6). Anywhere else it is an error
(`E0035`): in a function, a tool, an agent or a test. To start one agent for each key,
put it in the handler that starts the agent.

At most one run per key succeeds, on one node, until the key expires (after an
hour, unless configured) or the VM restarts:

| A run with the key before this one | This run |
|---|---|
| none, or it failed (§3.6) | goes on |
| succeeded | is skipped. An HTTP request is answered with 200 `"already processed"` |
| is still going on | fails. An HTTP request is answered with 409, so that the caller tries again |

A handler may claim more than one key. If it is skipped at a later one, the ones before
it are free again, because their work was not done.

Claiming the key is atomic. For an HTTP handler, an answer with a status of 400 or
more is a failure here too: the caller was told that it did not work, so a retry
must not be skipped.

The key is a `String`, `Email` or `Url` (`E0020`). A number or an id goes into a text: `"${order.id}"`.

This is not exactly-once processing. A run that fails halfway does not undo what it
did before that, and the retry starts at the beginning. A key is a plain string that
all handlers of a node share, so two handlers of one queue or topic need different keys:
`idempotent("billing:${msg.id}")`.

### 6.10 Trace and Event Store

Everything that a running program does is written to one event log: its effects, the runs of
its handlers, the lives of its agents (§6.8), its annotations, its own events (`event.log`) and the
changes of its memory. The log in memory keeps the newest 100,000 events. `skein run` also writes
all of them to `.skein/events.db` in the project, where `skein trace` reads them.

An effect that runs leaves an event, with what was called and how it ended. What a program
writes itself (`emit`, `event.log`, `trace.annotate`) is there as it was written, and
`idempotent` leaves an event when it skips a handler. The events of `http.*`, `llm.*` and
`tool.call` also have what was sent and what came back, because a golden test (§3.10) needs
both. Two things are left out on purpose. The headers of a request can hold a password. The
records of `store.*` and the messages of `queue.publish` and `topic.publish` are of no use to a
golden test, and the log should not be one more copy of the data.

A **run** is everything that one HTTP request, message, tick of a schedule or firing of a
timer caused, with the agents and tasks that it started. Its events have the same `run`.

```
trace.annotate(key: String, value: T) -> ()                  -- add metadata to current span
event.log(name: String, data: T) -> Result[String, String]   -- record structured user event
```

`trace.annotate` needs no capability and cannot fail, so it has no `Result` and takes no
`!` or `?`. `event.log` needs `capability event.log(...)`. The parameter of the capability
names the stream that the events go to (a scoped capability label, §3.2), so a call has only
the name of the event and the data. `Ok` holds the name of the event. A stream that is not
declared is an `Err`.

`memory.put` and `memory.delete` also leave a `:state_change` event with the key and the new
value. The log holds every value in its JSON form (§4.4).

### 6.11 Background Work

```
-- Requires: capability process.spawn(pool)
-- Ok payload is an opaque process handle
process.spawn(task: String) -> Result[_, String]         -- run a named supervised background task (no-op body)
process.spawn(task: String, work) -> Result[_, String]   -- run `work` (a &fn reference) in the background

-- Requires: capability timer(group)
-- Ok payload is the timer ref accepted by timer.cancel
timer.after(delay_ms: Int, task: String) -> Result[String, String]           -- one-shot
timer.after(delay_ms: Int, task: String, work) -> Result[String, String]     -- one-shot with a task body
timer.interval(every_ms: Int, task: String) -> Result[String, String]        -- repeating
timer.interval(every_ms: Int, task: String, work) -> Result[String, String]  -- repeating with a task body
timer.cancel(ref: String) -> Result[String, String]
```

`timer.cancel` is idempotent: cancelling an unknown or already-fired ref
still succeeds, and `Ok` carries the ref back. `Err` is a scope-label
denial, exactly as for `timer.after`/`timer.interval`. These two also give
an `Err` for a time that no timer can wait: `delay_ms` is 0 or more,
`every_ms` is 1 or more, and both are at most 10^12, about 31 years.

The pool/group capability parameter is a scoped capability label (§3.2):
the compiler puts it into each call and it appears on the trace span.
Crashes in spawned tasks are isolated by the runtime supervisor and never
take down the caller. A task whose function returns an `Err` crashes with it
(§3.6). Starting or resuming an agent needs `process.spawn` too (§6.8).

The optional `work` argument is a `&fn` reference to a zero-parameter
function in the same module; the function runs inside the supervised
task, and a second event says how it ended. Without `work`, the task is a
named no-op recorded in the trace.
The same applies to timers: with `work`, the function runs in a
supervised task each time the timer fires; without it, each fire records
a named no-op span.

### 6.12 Nondeterminism

```
-- Requires: capability uuid
uuid.new() -> Uuid

-- Requires: capability instant
instant.now() -> Instant
```

A new UUID and the time differ between two runs of the same program. So
`uuid.new()` and `instant.now()` are **effects, not stdlib functions**: each
requires a capability, so a program's dependence on randomness or the clock is
explicit, and each is **controllable** — live in production, deterministic under
test overrides, and recorded/replayed under `Replay` so a trace that minted an
id or timestamp reproduces exactly. (The clock capability is named `instant`,
not `clock`; the `timer` effect (§6.11) is Skein's sleeping/scheduling clock.)
Unlike most effects these return their value directly rather than a `Result` —
neither can fail — so no `!`/`?` is needed. The pure operations (`Uuid.parse`,
`Instant.add`, `Instant.diff`, …) are part of the standard library (§5) and need
no capability.

---

## 7. Compiler Errors

All errors are JSON-serializable with this structure:

```json
{
  "code": "E0012",
  "severity": "error",
  "message": "Human-readable description",
  "location": { "file": "service.skein", "line": 12, "col": 5 },
  "context": "The source line or expression in question",
  "fix_hint": "Explanation of how to fix",
  "fix_code": "Exact code to add or change",
  "span": { "start": { "line": 2, "col": 3 }, "end": { "line": 2, "col": 3 } },
  "edit_kind": "insert_line",
  "fix_changes": "rules"
}
```

`span` and `edit_kind` are present when the `fix_code` is an exact,
machine-applicable edit (they are `null` when `fix_code` is an
illustrative template). `fix_code` itself is `null` when no concrete
snippet or template can be derived — the guidance then lives in
`fix_hint`; `fix_code` is never prose. `span` is 1-based with an
exclusive end column;
`edit_kind` is one of `replace` (swap the spanned text for `fix_code`;
empty `fix_code` deletes it), `insert_before` / `insert_after` (insert
`fix_code` at the span's start/end), `insert_line` (insert `fix_code` as
a new line at the span's start line, indented to its start column), or
`delete_line` (remove the spanned lines).

`fix_changes` says what the fix would change. It is set whenever there is a
`fix_code`. Without a `fix_code` it is `"rules"` when the `fix_hint` tells the
reader to change a rule, and `null` when the hint is about the code:

- `"rules"`: the fix edits a declaration that limits what the program may do. That
  is a capability (of a module, an agent, or a scenario) or the phase graph of an
  agent.
- `"code"`: the fix edits anything else.

A tool applies a `code` fix freely, if it is an exact edit. It never applies a
`rules` fix without a person's approval, and it says which kind it offers. The
compiler sees that the code and the rule disagree. It cannot know which of the
two is wrong, and a tool that always changes the rule makes every error go away
and the rule with it.

The compiler never proposes a wider permission than the code needs. A missing
capability (E0012) is proposed for the exact target when the source gives it, for
example `capability http.out("api.stripe.com")`. When the target is computed, `fix_code`
is a template that names what to fill in, `capability http.out("host")`, and has
no `edit_kind`. A forbidden transition (E0030) has a `fix_hint` about the code,
with the phases that are allowed, and the wider arrow is only in `fix_code`.

### Error Codes

| Code | Category | Severity | Meaning |
|------|----------|----------|---------|
| E0001 | Syntax | error | Unexpected token. Also text after the end of the module or agent (§3.1), a part that a declaration has once and that is there twice, `${...}` in a text that has to be fixed, such as a route, `json[T]` without the `()` of a call, a step of a pipe that is not a call, a `[` directly behind a value (§3.12), and an arrow in an enum that is not the `enum Phase` of an agent |
| E0002 | Syntax | error | Invalid string: unterminated string literal (reported at the first string that is still open at the end of its line), an expression inside `${...}` interpolation (only an identifier with optional dot access is allowed), an empty interpolation (`${}`), or an unterminated interpolation |
| E0003 | Syntax | error | Invalid number literal (e.g. underscore grouping in a float: `1_000.5`) |
| E0010 | Name | error | Undefined identifier, unknown `&fn` reference, call to an undeclared fn, unknown name before a dot (`repond.json(...)`, `Staus.Open`), unknown function of an effect, a store table, a standard library module or `respond`, or a variant that its enum does not have (§4.3 rule 14) |
| E0011 | Name | error | Duplicate definition: one name for two things where there is room for one. Such things are the functions, types, agents, tools and supervisors of a module, the variants of an enum, the fields of a type, a record or a map, the parameters of a function or a route, the annotations of a field, the values in a pattern or in `given`, and the handlers of an agent. Also an HTTP handler that never runs (§3.6), and a type or an enum with the name of a type of the language (§3.4). In two files of a project it is one name for two modules, for two tools, or for two agents that each have a file of their own (§3.1) |
| E0012 | Capability | error | Missing capability declaration |
| E0013 | Capability | error | Target not declared: an effect call names a host, model, topic, or queue that no declared capability covers, or a URL has no host that can be requested (§3.2) |
| E0014 | Tool | error | Tool name not declared in `capability tool.use` params |
| E0015 | Tool | error | Duplicate short tool name in `capability tool.use` params |
| E0016 | Name | error | Cross-module function call (functions are module-private; expose a tool instead), or `start` or `resume` of an agent that this module does not declare |
| E0017 | Capability | error | Duplicate scoped capability declaration (`memory.kv`, `event.log`, `process.spawn`, `timer` allow one per module or agent) |
| E0020 | Type | error | Type mismatch (including wrong argument counts or types for fn, stdlib, effect, `respond` and fn-typed-variable calls, a pattern of another type or shape than the value (§3.11), an `emit` where a value is needed, wrong-shape callbacks in higher-order slots, interpolation in string patterns, non-scalar interpolation segments (§2.6), tool `implement` bodies vs the `Result[output, error]` contract, provider bodies vs their declared return, a bare fn name, an enum name, the name of a tool, a variant without its data, or an effect or a stdlib function without its call used as a value, calling a value that is no function of the module, a function used as data (§4.4), `x.name(...)` where `x` has no functions of its own, a field that a record, the output of a tool, a request (§3.6) or its `params` does not have, a tool input without the fields of the tool (§6.5), a wrong field or value in the filter of a query (§6.2), an `assert` of a value that is no Bool (§3.10), a status that HTTP does not have (§3.6), a `T` in `json[T]` with a `Map` whose keys JSON cannot have (§4.4), and an option of a supervisor's child that is not written out) |
| E0021 | Type | error | Non-exhaustive match on a `Bool`: no arm takes `true`, or none takes `false` (§4.3 rule 4) |
| E0022 | Type | error | Invalid `!` on non-Result |
| E0023 | Type | error | Invalid `?` on non-Result, enclosing fn doesn't return Result, or the propagated error type is incompatible with the enclosing Result's error type |
| E0024 | Type | error | Unknown type name; or non-exhaustive match on a value of any type but `Bool`: no arm takes some of its values (§4.3 rule 4) |
| E0025 | Type | error | Constraint annotation on wrong type, one with a value that it cannot use, two that do not agree, an annotation that does not exist (§4.2), or one in the wrong place: any on a field of `state` (§3.7), `@primary` and `@unique` on a field of a tool or the data of a variant |
| E0026 | Type | error | Invalid named argument (unknown/duplicate name, positional after named, callee without named-argument support), or an option of a supervisor's child that is unknown, missing or given twice (§3.9) |
| E0027 | Type | error | Invalid guard expression (guards allow literals, bindings, field access, comparisons, boolean operators, and `+`/`-`/`*` arithmetic) |
| E0028 | Capability | error | A tool or an effect in a scenario is not declared: a tool that the scenario calls, itself or through a function, has no `capability tool.use(T)` envelope, the envelope lacks a host, model, tool, `uuid`, or `instant` that the tool uses, or the scenario has a stand-in for one host or model and calls another one (§3.10) |
| E0029 | Capability | error | Effect in a pure context: a `test` body or a scenario `implement` provider block reaches a capability-gated effect, directly or transitively through local fn calls/`&fn` references — effects belong in `scenario`, and providers must be pure (§4.3 rule 13) |
| E0030 | Agent | error | Invalid phase transition, or a phase that the agent does not have, in `on phase(...)` or in a call to `resume` |
| E0031 | Agent | warning | Phase that is never reached: `on start` does not go to it, and no arrows lead to it from where `on start` goes (§3.7) |
| E0032 | Agent | error | Phase handler missing |
| E0033 | Agent | error | `transition()` outside an agent, or in an agent that declares no `Phase` enum |
| E0034 | Agent | error | `suspend()` outside agent handlers |
| E0035 | Agent | error | `idempotent()` outside an `http`, `queue`, `topic` or `schedule` handler (§6.9) |
| E0036 | Agent | error | `stop()` outside agent handlers |
| E0037 | Type | error | Unverified type at a declared boundary: a value whose type is unknown, or whose branches produced incompatible types, cannot cross a declared fn return |
| E0038 | Type | error | Provider contract violation: a scenario `implement` block whose signature does not match its capability's provider contract, or an `implement` under a capability with no provider contract (§4.3 rule 13) |
| E0039 | Agent | error | `emit` outside agent handlers (module code records events with `event.log`) |
| E0040 | Supervisor | error | Invalid supervisor strategy: a word other than `one_for_one`, `one_for_all` or `rest_for_one` (§3.9) |
| E0041 | Supervisor | error | The count or the period of `max_restarts` is not a positive number (§3.9) |
| E0042 | Supervisor | warning | Supervisor has no children |
| E0043 | Store | error | Invalid `store.table` declaration — tables are typed: the capability must name a declared record type with exactly one `@primary` field (`capability store.table("games", Game)`), and a table has one record type, with the same fields in every file of a project (§6.2) |
| E0044 | Capability | error | Unknown capability kind (§3.2) |
| E0045 | Agent | error | Reading a field of `state` that never has a value: `on start` has no parameter of that name (§3.7) |
| E0046 | Agent | error | Starting an agent that has no `on start` handler (§6.8), also as the child of a supervisor |
| E0047 | Supervisor | error | A child of a supervisor is not an agent of this module (§3.9) |
| E0048 | Capability | error | Capability limited to a target that no call can name: a host written as a URL, with a port or a path, or as a pattern. Also a parameter that is not a fixed text, or not the name of a tool in `tool.use`, and one parameter more than the capability can use (§3.2) |
| E0052 | Capability | error | Part of a scenario that has no effect: a stand-in, a capability, or a tool envelope that no call in its place uses, a second one for the same calls, an envelope without the name of its tool, or a capability inside one that is not `tool.use` (§3.10) |
| E0053 | Test | error | A Bool or a `Result` in a `test`, `scenario`, or `golden` that nothing checks: a comparison or another condition without `assert`, or a call without `!` (§3.10) |
| E0054 | Name | error | Reserved name: a function called `module_info`, or with a name that starts with `__`, or `start_link` in an agent or in a module that has one (§3.3) |
| E0055 | Compiler | error | A bug in the Skein compiler: the Erlang compiler refused the code that it made. Nothing in the program explains this error. The hint says where to report it |
| E0056 | Type | error | Wrong number of type parameters: a type that has more or fewer than it takes, a call that takes none and has one, or a call of `json` without one (§3.4) |
| E0057 | Handler | error | Handler that can never run: the cron expression of a `schedule` is wrong or names a day that never comes, or the route of an `http` handler has white space, a control character, `?` or `#` (§3.6) |
| W0001 | Warning | warning | Unused binding, in a function, a handler or a test, a call of `json` in a function or a handler whose result nothing looks at, or a value in `given` that is not used and is a `Result` or has no effect of its own |
| W0002 | Warning | warning | Unused capability |
| W0003 | Warning | warning | Unreachable code after `stop()`, `transition()` or `suspend()` |
| W0009 | Warning | warning | A `match` arm that never runs, because an arm above it takes all its values: it is below `_` or a plain name, the second for one literal, or for a variant below an arm that takes all its data (§3.11) |

---

## 8. Canonical Examples

### 8.1 Hello World

```
module Hello {
  fn greet(name: String) -> String {
    "Hello, ${name}!"
  }
}
```

### 8.2 HTTP API with Types

```
module UserService {
  capability http.in
  capability store.table("users", User)
  capability uuid
  capability instant

  type User {
    id: Uuid @primary
    email: Email @unique
    name: String
    created_at: Instant
  }

  type CreateUserInput {
    email: Email
    name: String
  }

  handler http GET "/users/:id" (req) -> {
    match Uuid.parse(req.params.id) {
      Ok(id) -> match store.users.get(id) {
        Ok(u)         -> respond.json(200, u)
        Err(NotFound) -> respond.json(404, { error: "not found" })
        Err(_)        -> respond.json(500, { error: "the store failed" })
      }
      Err(_) -> respond.json(400, { error: "not a user id" })
    }
  }

  handler http POST "/users" (req) -> {
    let data = req.json[CreateUserInput]()?
    let user = store.users.put(User {
      id: uuid.new(),
      email: data.email,
      name: data.name,
      created_at: instant.now()
    })!
    respond.json(201, user)
  }
}
```

### 8.3 Queue Worker

```
module BillingWorker {
  capability queue.consume("billing.events")
  capability http.out("api.stripe.com")
  capability store.table("transactions", Transaction)
  capability uuid
  capability instant

  type Transaction {
    id: Uuid @primary
    charge_id: String
    amount: Int
    created_at: Instant
  }

  enum BillingEvent {
    ChargeSucceeded(charge_id: String, amount: Int)
    DisputeCreated(dispute_id: String, charge_id: String)
  }

  handler queue "billing.events" (msg) -> {
    idempotent(msg.id)

    match msg.json[BillingEvent]()? {
      BillingEvent.ChargeSucceeded(charge_id, amount)   -> record_charge(charge_id, amount)
      BillingEvent.DisputeCreated(dispute_id, charge_id) -> handle_dispute(dispute_id, charge_id)
    }
  }

  fn record_charge(charge_id: String, amount: Int) -> Result[Transaction, StoreError] {
    store.transactions.put(Transaction {
      id: uuid.new(),
      charge_id: charge_id,
      amount: amount,
      created_at: instant.now()
    })
  }

  fn handle_dispute(dispute_id: String, charge_id: String) -> Result[String, HttpError] {
    let charge = http.get("https://api.stripe.com/v1/charges/${charge_id}")?
    trace.annotate("dispute_charge", charge.body)
    Ok("resolved")
  }
}
```

### 8.4 Agent with LLM and Tools

A model suggests, a person approves, and the phase graph enforces the order: no
arrow leads from `Analyze` to `Refund`, so whatever the model answers, the refund
goes out only after a `POST /refunds/:id/approve`.

The agent is nested inside the module. It shares the module's types
(`RefundAdvice`), and the module-level capabilities (`store.table`,
`tool.use`) apply to it in addition to its own (`model`, `memory.kv`).
`http.out` covers the request that the `Stripe.CreateRefund` tool makes. The
agent compiles to its own BEAM module,
`Skein.Agent.RefundService.RefundAgent`.

```
module RefundService {
  capability http.in
  capability process.spawn
  capability store.table("tickets", Ticket)
  capability tool.use(Stripe.CreateRefund)
  capability http.out("api.stripe.com")

  type Ticket {
    id: String @primary
    customer_id: String
    subject: String
  }

  type RefundAdvice {
    action: String @one_of(["approve", "deny"])
    amount: Int @min(1)
    reason: String
  }

  tool Stripe.CreateRefund {
    description: "Issue a refund via Stripe"

    input {
      customer_id: String @description("Stripe customer ID")
      amount: Int @description("Amount in cents") @min(1)
    }

    output {
      id: String
      amount: Int
      status: String
    }

    errors { StripeError }

    implement {
      let response = http.post("https://api.stripe.com/v1/refunds", {
        customer: customer_id,
        amount: amount
      })
      match response {
        Ok(r)  -> Ok({ id: r.body.id, amount: r.body.amount, status: r.body.status })
        Err(e) -> Err(StripeError.from(e))
      }
    }
  }

  handler http POST "/tickets/:id/refund" (req) -> {
    let id = RefundAgent.start(ticket_id: req.params.id)!
    respond.json(202, { id: id })
  }

  handler http POST "/refunds/:id/approve" (req) -> {
    match RefundAgent.resume(req.params.id, Phase.Refund) {
      Ok(id)   -> respond.json(202, { id: id })
      Err(why) -> respond.json(409, { error: why })
    }
  }

  agent RefundAgent {
    capability model("anthropic", "claude-opus-4-8")
    capability memory.kv("refund_sessions")

    state {
      ticket_id: String
    }

    enum Phase {
      Analyze -> [Review, Denied]
      Review  -> [Refund, Denied]
      Refund  -> [Review]
      Denied  -> []
    }

    on start(ticket_id: String) -> {
      transition(Phase.Analyze)
    }

    on phase(Phase.Analyze) -> {
      let ticket = store.tickets.get(state.ticket_id)!
      let advice = llm.json[RefundAdvice](
        model: "claude-opus-4-8",
        system: "Decide if this ticket warrants a refund, and of how many cents.",
        input: ticket
      )!
      memory.put("advice", advice)
      match advice.action {
        "deny" -> transition(Phase.Denied)
        _      -> transition(Phase.Review)
      }
    }

    -- Only a person gets the agent past this phase, with a resume.
    on phase(Phase.Review) -> {
      let advice = memory.get("advice")!
      suspend("Refund ${advice.amount} cents for ticket ${state.ticket_id}?")
    }

    on phase(Phase.Refund) -> {
      let ticket = store.tickets.get(state.ticket_id)!
      let advice = memory.get("advice")!
      let result = tool.call(Stripe.CreateRefund, {
        customer_id: ticket.customer_id,
        amount: advice.amount
      })
      match result {
        Ok(refund) -> {
          emit RefundIssued { ticket_id: state.ticket_id, refund_id: refund.id }
          stop()
        }
        Err(_) -> {
          emit RefundFailed { ticket_id: state.ticket_id }
          transition(Phase.Review)
        }
      }
    }

    on phase(Phase.Denied) -> {
      emit RefundDenied { ticket_id: state.ticket_id }
      stop()
    }
  }
}
```

### 8.5 Tests

Tests are co-located with the code they exercise (§3.1 Module Boundaries):
`test`, `scenario`, and `golden` are declarations in the module body, so the
function under test is in scope directly.

```
module RefundService {
  fn eligible(amount: Int) -> Bool {
    amount <= 5000
  }

  fn greeting(name: String) -> String {
    "Hello, ${name}!"
  }

  test "greeting returns hello message" {
    let result = greeting("world")
    assert result == "Hello, world!"
  }

  test "small refunds are eligible" {
    assert eligible(2500) == true
    assert eligible(9900) == false
  }

  scenario "high-value refund requires manual review" {
    given {
      ticket_id: "abc-123"
    }

    expect {
      -- `given` bindings are in scope in the expect block.
      assert ticket_id == "abc-123"
    }
  }
}
```

Tests across modules do what production code does: declare
`capability tool.use(Other.Tool)` on the test's module and exercise the tool
with `tool.call` — there is no cross-module function access to test against.

---

*End of the Skein language specification.*
