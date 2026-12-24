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

- A phase limits the order of steps, not what a step may do. Code in an `Analyze` phase can call
  the refund tool. The wait for a person is ordinary code too, and nothing checks that it is there.
- `on start` may enter any phase, so an agent can begin in the last one. Any code in the module may
  call `resume`: Skein cannot tell a person from a timer, and does not record who approved.
- A module that may call a tool is not told what the tool touches.
- A model never picks a tool by itself. `llm.*` returns text or typed JSON, and your code calls
  the tools. The tool schemas are there. The loop is not.
- A target in a variable (`let host = ...`) is checked only when the program runs. So is what you
  pass to `tool.call`, if the compiler does not know its type.
- Some permission arguments are only notes: the route in `http.in`, the names in `queue.consume`
  and `topic.consume`, the time in `schedule.trigger` and the provider in `model`. Nothing
  compares them with the program.
- Some things that you can write are only notes. `@unique` lets duplicates in, and `@default` fills
  nothing in. The `errors { ... }` block of a tool gives names to use in its body, as in
  `Err(NotThere.from(reason))`, and does not limit which errors come out. Data on a phase reaches
  nobody.
- `req.json[T]()` and `llm.json[T](...)` check JSON against a type, and `msg.json[T]()` checks the
  field `body` of a message. The body of an HTTP response cannot be checked that way, and neither
  can what `memory.get` returns. Such a value fits every type when the program compiles. But a JSON
  object is no record, even with the right fields: `fn user(url: String) -> User { http.get(url)!.body }`
  compiles, and `user(url).name` crashes. `http.get(url)!.body.name` works.
- The compiler misses some wrong types. The program then crashes when it uses the value, or gives a
  wrong answer: `5000 > limit` is false if the limit is the text `"100"`. The whole output of a tool
  passes for every record type, also one with other fields. If the tool is in another file, neither
  the names nor the types of the fields that come back are checked. A field that only some of the
  possible values have is accepted. Two arms of a `match` that give lists or maps of different
  contents are compared only where a function returns them.
- A function is no data, but the compiler misses one that is mixed with a value of unknown type, or
  is in the pairs of `List.zip` or `Map.entries`. Nobody can call it on the other side.
- `"hello {x}"` without the `$` is plain text, and nothing warns.
- A handler cannot read the query of an address, which is what comes after `?`.
- There is no remainder operator, no module constant, no way to copy a record with one field
  changed, and no hashing or encoding. You can match on `Some(x)`, but not write it as a value.
- A program cannot call Erlang or Elixir code. There is no package manager.

### Running a program

- Store tables, `memory.kv`, queues, timers and agents live in memory, on one node. A restart
  loses them. Only the event log is saved. It holds prompts, responses, URLs, request bodies, tool
  calls and memory values as plain text, so personal data and keys in them too. `--no-persist`
  turns it off.
- `idempotent(key)` lets one run for each key succeed, on one node, for one hour. A failed run frees
  its key, so a retry can repeat a step that another service already did. That is not "exactly once".
- Nothing is tried again by itself. A message whose handler failed is gone, and an agent that a
  program started is not started again after a crash.
- There is no login. Whoever can reach an HTTP handler can call it, also one that approves.
- `llm.stream` waits for the whole answer before it hands on the pieces, so a program cannot show
  a text while the model writes it.
- Tests control the clock, ids, HTTP and model calls. A `scenario` cannot replace memory, queues,
  topics or timers, and no test controls the order of messages. No test waits for the work of a
  timer or fails with it. A function that calls itself forever in a test hangs `skein test`.
- A program cannot set a header on a request, and cannot read a secret from the environment. A user
  and a password in the URL are sent as basic authentication, and that is all there is.
- `http.out` names a host, not a path, a method or a port.
- A string body goes out with the content type `application/json`. An IPv6 address in a URL does
  not work. A response body has no size limit.
- Only the module that declares an agent can start or resume it. A program cannot ask which agents
  are suspended, so it has to keep their ids.
- A supervisor starts only agents of its own module. If an agent keeps failing fast, the supervisor
  gives up and the whole service stops, unless the agent has `restart: temporary`. One that fails
  slowly is started again without end, and each try can be a paid model call.
- Queue handlers run one after the other, whatever the queue, so a slow one holds up all of them.
  The same goes for topics, and for schedules.
- Nothing limits how many agents run at once. What an agent kept in its `memory` stays there after the
  agent has ended, so a service that runs for months needs more and more of it.
- Skein is not a sandbox. Code from other BEAM languages in the same node can do anything.

### Tooling

- There are binaries for Linux and macOS only.
- With several mistakes on one line, a fix that an editor can apply may still leave another error
  there.
- `skein build` can write `.beam` files, but not an OTP release or a container image.
- CI tests the model backends against stand-ins, not against the real services.
- The [benchmark](/Skein/reference/writability-benchmark/), which asks a
  model to write Skein, is one model and twelve small programs. No other language is next to it.

## Open questions

- Should a permission belong to a phase, so that only `Refund` can refund? A model often decides
  when to enter a phase, and a timer started in one can outlive it. What would the rule be worth?
- Should Skein run the loop in which a model picks tools? What could the compiler still promise?
- A run fails after another service did its part. What may a retry repeat? Can a language help
  with that, or must every program say?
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
