# Changelog

## Unreleased

- CI runs only programs that are in this repository. It no longer needs a
  token for two private repositories, and it now runs on stacked pull requests.
- **Fixed: a false assertion could pass.** In a test, scenario or golden that
  used `?`, any later failed `assert` was swallowed and the test passed. A
  handler that crashed after a `?` answered 200 with the body `"badarg"`, and an
  agent that crashed there sat idle instead of going down. All three now fail
  the way they do without `?`. If you wrote tests with `?`, run them again.
- **Security: a redirect can no longer take a program to a host it did not
  declare.** `http.get` follows at most five redirects, and each hop is checked
  against `capability http.out(...)` and the `skein test` policy as if the program
  had made that call itself. A hop to an undeclared host, from https to http, or
  past the fifth is `Err(HttpError.Denied(reason))`. The trace has one line for
  each hop.
- **Changed: redirects of writes.** A 303 answer to any method is followed with a
  GET. Every other redirect of a POST, PUT, PATCH or DELETE comes back as
  `Err(HttpError.Status(code, body))`. A 300 answer is never followed.
- **Fixed: `http.patch` sends PATCH.** It sent PUT.
- **Fixed: text in requests and responses is UTF-8.** Accented letters were
  damaged in both directions, and a body with Japanese text was never sent.
- **Fixed: URLs.** After the host, characters that a URL cannot carry are
  percent-encoded, so `/search?q=${query}` works with spaces and accents. `%`,
  `#`, `&` and `+` keep their meaning, so inside a value write `%25`, `%23`, `%26`
  and `%2B`. A URL that cannot be requested is
  `Err(HttpError.InvalidRequest(reason))` with advice.
- Replaying a trace returns the recorded response headers, and it no longer stops
  matching after a call that was denied. Denied calls in older traces still stop it.
- **Fixed: `idempotent(...)` keys are deleted after they expire.** A key that
  was never checked again used to stay in memory for as long as the service ran.
- **Fixed: the editors show only words that Skein has.** The VS Code extension,
  the language server and the docs site no longer colour or suggest `return`,
  `import`, `pub` and others. `idempotent` and the `event`, `process`, `timer`,
  `uuid` and `instant` effects are now coloured. Tests compare the lists with
  the language's own keyword lists.
- **Removed: the unused database storage code** (`StoreEcto`, `EctoSchema`,
  `MigrationGen`). No Skein program could reach it. `store` keeps its records in
  memory, as it always has, and only the event log is saved to disk. The docs now
  say so, and that `@unique` does not reject duplicates.
- **Removed: runtime functions that only tests called**: `EventStore.since/1`,
  `Process.list_children/0`, `Timer.list_timers/0`, `TestPolicy.gatable_effects/0`,
  `Replay.rebuild_memory/2` and `Replay.replay/1`. Packages that nothing used are
  no longer dependencies.
- Old audits and a replaced design moved to `docs/history`. The original design is
  now `docs/design/first-principles.md` and starts with a table of what was kept,
  changed and dropped.
- **Fixed: the permission check sees the whole program.** It now finds effect
  calls in a tool's `implement` block, in `given`, in the fields of `emit`, in
  `suspend(...)` and `idempotent(...)`, and inside longer expressions such as
  `http.get(url)!.status`. Before, these compiled without a capability and were
  refused when the program ran. The unused-capability warning (W0002) uses the
  same search.
- **New: an undeclared target is a compile error (E0013).** If a call names a
  host, model, topic or queue that the declared capabilities do not cover, the
  program does not compile. `http.get("https://api.example.com/users/${id}")` is
  checked too. A target that is computed while the program runs is still checked
  at that moment.
- **New: an unknown capability kind is a compile error (E0044)**, with the closest
  real kind as the fix.
- **Changed: a `test` may not call a store** (E0029). Use a `scenario`.
- **Changed: a tool called from a scenario's `given` needs an envelope** (E0028).
- `capability tool.use` without a name allows any tool when compiling, as it
  already did when running.
- The `market_research` example runs from start to finished report. The refund
  example in the spec declares the host it calls.
- **Fixed: `skein trace` shows what `skein run` recorded.** It always printed
  `Traces (0):`. It now reads the project's stored events, while the service runs
  and after it has stopped. Each line has the time of day (UTC) and what was
  called. It takes a project directory, `--kind` filters before `--last` counts,
  and `--json` has two new fields, `time` and `target`. If there is nothing to
  show, it says why. Without a `.skein/events.db` it exits with status 1.
- **Fixed: `skein run` prints compile errors** and exits with status 1. It used to
  start without the files that did not compile.
- **New: a new project serves a request.** After `skein run`,
  `curl http://localhost:4000/hello/World` answers.
- **New: `skein run <file.skein>` and `skein test <file.skein>`** work on one file,
  with no project around it.
- **New: `skein run` says what it does with your data.** At startup it tells you
  when model calls return canned text because no model is configured, and that
  events, with prompts and responses, are stored as plain text in
  `.skein/events.db`. `--no-persist` turns that off. New projects keep `.skein/`
  out of git.
- **New: `skein <command> --help`** for every command, and `skein --version`.
- `skein build` and `skein compile` say what they checked, or what they wrote and
  where. They said "compiled" when they had written nothing.
- Path parameters are percent-decoded: `/hello/Ada%20Lovelace` gives the handler
  `Ada Lovelace`.
- Events that hold an enum value with fields, or an optional field with a value,
  are stored. They were dropped and their data was printed to the log. Events of
  several runs are in the right order.
- `skein run` no longer prints SQL for every event. A port that is in use, or a
  directory that is not writable, is one plain sentence.
- Options work when they come first, as in `mix skein.trace --last 3`.
- `examples/demo.exs` compiles again.
- **New: every suggested fix says what it changes.** An error with a `fix_code` has
  a new field, `fix_changes`: `"code"` for an edit to the code, `"rules"` for an
  edit to what the program is allowed to do (a capability, or an agent's phase
  graph). Skein's own tools apply only `code` fixes. A `rules` fix needs a person's
  approval: the command line adds a `note:` line, the editor says so in the title
  and does not prefer it, and `AGENTS.md` tells coding agents not to apply it. Run
  `skein agents` to refresh yours.
- `Skein.Error.Edit.apply_fix/3` returns `{:refused, :rules}` for a fix to the rules
  unless you pass `allow: :rules`, and `{:refused, :unlabelled}` for a fix without a
  label.
- **Changed: suggestions are narrower.** The fix for a missing capability (E0012)
  names the host, model, topic, queue or tool in the call: `http.out("api.stripe.com")`
  and not `http.out`. If the call does not show it, the fix is a template. The hint
  for a forbidden phase change (E0030) names the phases that are allowed.
- **Changed: an unknown character has no automatic fix.** In `# capability http.out`
  the `#` may be all that keeps a permission out of the program. A `;` is still
  deleted when it ends a line.
- The writability benchmark reports a second number: 11 of its 12 recorded tasks
  compile with no automatic change to the rules. With them it is 12 of 12.
- **One `http.*` call sends one request.** Skein never repeats a request for you, whatever the server answers and whenever the connection drops. Before, a 503 answer with a short `Retry-After` header made Skein send the request again, also for a POST, until the time ran out, and your program got `Timeout`. Now you get `Err(HttpError.Status(503, body))` at once. A request was also sent twice when the server closed a kept connection; that no longer happens.
- **Connections are not kept between calls.** Each request has a connection of its own, and calls never wait for each other. Many short https calls to one server are slower than before, because each one has its own TLS handshake.
- **An upload stops when the call returns.** If the server answers before the whole body is sent, or the time runs out, the rest is not sent. For https, sending can go on for up to 10 seconds more.
- **Repeated response headers are no longer lost.** Their values are joined with `", "`. The values of `set-cookie` are joined with a line break: `String.split(cookies, "\n")` gives them one by one. Of a repeated `location`, only the first is kept.
- **`http.*` works on a computer without certificate authorities.** Plain http calls crashed there. They now work, and an https call is `Err(HttpError.Denied(reason))`, where the reason tells you to install `ca-certificates`.
- **A recorded `Timeout` or `ConnectionFailed` replays as that error.** Before, it replayed as `Status` without a code.
- **An answer that is not HTTP is `ConnectionFailed` at once.** Before, the call waited 30 seconds and gave `Timeout`.
- **Answers that break the rules of HTTP are refused more often.** These are now `ConnectionFailed`: a repeated `Content-Length`, `Transfer-Encoding: identity` together with a `Content-Length`, an empty or malformed `Connection` header, and a header name with a space or a non-ASCII letter in it.
- A password in a URL may now contain `:`.
- **A model call never follows a redirect.** Before, the prompt went to the address that the redirect named. With the Anthropic backend the API key went with it, and AWS sign-in sent its token there. Now the call is `Err(LlmError.ProviderError("307", message))`. If your model server answers with a redirect, set the final address as `base_url`.
- **Libraries and Erlang/OTP are up to date.** 58 published security problems in the libraries are gone, among them one in the HTTP client where the check of a server's name could be skipped. The standalone binaries will carry Erlang/OTP 28.5.0.6, not 28.1.1.
- `mix test` after `mise install` now runs in the test environment. Before, `.mise.toml` put every command in the development environment.
- **Fixed: an enum has one JSON form, and it is the one in the schema.** A
  variant is read and written by its name in the source: `"InTransit"`, or
  `{"type": "Shipped", "code": "1Z"}` if any variant of the enum has data. Before,
  it could be written as `"in_transit"`, and a name that came in did not match its
  arm. This covers requests, responses, model input and output, tools, `emit`,
  `event.log`, `trace.annotate` and the memory log. A name that is not a variant
  is refused, with a list of the names that are.
- `Result` is written as `{"type": "Ok", "value": ...}` or
  `{"type": "Err", "error": ...}`, and `Duration` as ISO 8601 text such as
  `"PT30S"`. An HTTP handler that ends in a value instead of `respond.*` follows
  the same rules.
- `req.json[T]` and `llm.json[T]` also accept an enum or a list for `T`.
- **New: the fields of an HTTP response body can be read directly**, at any depth,
  as in `r.body.id`. A missing field gives a crash that names it and lists the
  fields that are there. Header names are in lower case. An `HttpResponse` in a
  scenario behaves like one from a server.
- **Fixed: a request body that is a single enum, number, `Duration` or `None`** is
  sent as JSON. A string is sent as it is.
- When the compiler does not know the type of a value, as after `memory.get`, a
  variant is looked up in all loaded modules. If their enums write it
  differently, the program gets an error that names them. A `Duration` of unknown
  type is written as a number of seconds.
- **New: the compiler keeps the type of a value that comes out of a collection, an
  `Option`, a `Result`, a map literal or a tool.** It reports mistakes there that
  used to show up only when the program ran: a misspelled field, a missing variant
  in a `match`, or arms of different types. A program that got away with one of
  these no longer compiles.
- **New E0011 errors**: two variants of one enum, or two phases of an agent, that
  become the same atom (`InReview` and `In_review`), and two data fields with one
  name in one variant.
- In a guard that reads a field of a value of unknown type, `&&` and `||` stop as
  soon as the answer is known.
- Types that contain each other have one definition each in the JSON Schema.
- Compiled modules and agents export `__enums__/0`, the JSON Schemas of their enums.
- **The documents say what Skein is: an experiment.** `docs/STABILITY.md` said that the
  language was frozen and that version numbers kept promises. Nothing is frozen or promised,
  and Skein is not for production. The page now says that, which versions exist, and what has
  to be true before there can be a 1.0. The `v1.0.0-rc.5` prerelease does not mean that 1.0 is
  near.
- **The roadmap is short.** `docs/ROADMAP.md` lists what works, the known gaps, the open
  questions, and what was cut and why. The old one is `docs/history/roadmap-2026-07.md`.
- `CONTRIBUTING.md` and `CLAUDE.md` are shorter and describe the code as it is today.
- Documentation pages no longer show the number that `skein version` prints, which was wrong after
  most releases. A test checks this, and that every link between files, pages and headings leads
  somewhere. The "Distribution" page is gone from the site, and so is the copy of the roadmap in the
  API reference. The quickstart says how to install. The development guide says how to build, and now
  names the tools that a standalone binary needs.
- For maintainers: a release needs a new version in the two `mix.exs` files and a date on the
  changelog section, and nothing else. `scripts/check-release.sh` checks both, and the release
  workflow runs it before it makes a tag.
- **Fixed: a misspelled name before a dot crashed the compiler.** `repond.json(...)` or `oder.get("a")` is now E0010, with the closest name as the fix when there is one. `users.get(id)` for a declared table suggests `store.users`. `text.length()` is E0020, and says to write `String.length(text)`.
- **Fixed: more programs that crashed the compiler.** A `given` binding can use the ones before it. The whole of `state` can be used as a value, and the bare name of a state field is E0010. Agent calls outside an agent handler are errors everywhere, also inside an expression. One `!` or `?` too many is E0022 or E0023, as in `respond.json(200, "a")!`.
- **New error E0048: a capability that no call can match.** `capability http.out("https://api.example.com/v1")` was accepted, and then every call was refused. It is now an error where it is declared, with `"api.example.com"` as the fix. The same goes for a host with a port, a pattern such as `*.example.com`, an empty text, and a target that is not a fixed text.
- **Host names ignore upper and lower case**, in the compiler, at runtime and in `--allow-live`.
- **Fixed: a string without its closing quote (E0002) is reported at its own line**, not at the end of the file and not as "Unexpected character: $" on a later line that is fine. It is closed automatically only when nothing on the line looks like code after the string.
- **Suggested fixes are real Skein.** Templates no longer contain `//` comments, `<unknown>` types or missing quotes. Adding or removing a capability respects its layout, also over several lines.
- **Editor:** completions show the real signatures, `store.` offers your tables, and `http.patch`, `tool`, `uuid` and `instant` are offered too. Types are shown as `List[T]`. `=>`, `\r` and `\0` are no longer coloured as if Skein had them, and `\$` and `store.users.get` are.
- **Fixed: an HTTP handler that ended in an `Err` answered 200**, with the error as its body. It now answers 500 with `{"error": "Internal Server Error"}`, like a crash, and the log has one line with the method, the path and the error. A request body that does not fit `req.json[T]` still answers 400. The spec has a table of what a failure does for each kind of handler.
- **Fixed: a failed queue, topic or schedule handler stopped the others.** A crash used to take down the dispatcher, with every registration and every waiting message. The failure is now logged and traced, and the next handler runs. Nothing is delivered again. A `timer` or `process.spawn` function that returns an `Err` ends its task as a crash, so the reason is in the log.
- **Security: `GET /__skein/traces` is gone.** Every program that `skein run` started showed its last 50 events there, with prompts, answers and memory, to anyone who could reach the server. `skein trace` still shows them to you.
- **Changed: `idempotent(key)` lets one run for each key succeed.** If the handler fails, the key is free again, so a retry does the work. Before, a retry was told "already processed" although nothing was. An HTTP answer of 400 or more counts as a failure here. Of two requests at the same moment only one runs, and the other gets 409 `{"error": "Already in progress"}`. The docs no longer promise exactly-once processing: this holds on one node, until the key expires or the VM restarts.
- **Fixed: `&&` and `||` stop as soon as the answer is known**, everywhere and not only in guards. `x != 0 && 10 / x > 1` is `false` for `0`, and an effect, a `?` or a `!` on the right happens only when it is reached.
- **Fixed: a `?` inside a comparison leaves the function.** `Ok(Int.parse(text)? > 0)` crashed for a text that is not a number, and now returns the `Err`. `match !!flag { ... }` no longer crashes the compiler.
- **Fixed: a map literal is a map like any other.** `Map.get({ a: 1 }, "a")` gave `None`, and `Map.put({ a: 1 }, "a", 2)` kept both values, so a response had `"a"` twice. If a message or a stored value goes to a function that takes a record, publish or store `Game { ... }` and not `{ ... }`: a map literal no longer passes for a record by luck.
- **Fixed: a store query can filter on `false`.** `store.books.query({ lent: false })` never found anything.
- An enum may have both an `Err` and an `Error` variant, and a handler that ends in your own `Error(...)` value has not failed.
- Docs: every handler of a queue gets each message, as with a topic. The docs said that only one does.
- **Start an agent from Skein.** `RefundAgent.start(ticket_id: "t-1")` works in the functions, handlers, tools and agents of the module that declares the agent. It returns `Result[String, String]`: `Ok` holds the id of the agent, the same id as in the event log and in its memory keys. The call returns when `on start` has run and does not wait for the phases. It needs `capability process.spawn`. Starting an agent that has no `on start` is a new error, E0046. A misspelled agent name is one error that suggests the right name.
- **Resume an agent from Skein.** `RefundAgent.resume(id, Phase.Refund)` sends a suspended agent on. The phase that suspended must have an arrow to the new phase. A wrong phase, an agent that is not suspended, or an id that is not running gives an `Err` that says why. If two people approve at the same moment, the first approval counts. The second gets its `Err` without waiting for the next phase to end.
- **`state` works.** A `state` field gets the value of the `on start` parameter with the same name, and phases read it as `state.ticket_id`. A field whose type differs from its parameter is an error (E0020). Reading a field that no parameter fills is a new error, E0045.
- **`transition`, `stop` and `suspend` work in any expression.** They leave the handler at once, for example from one arm of a `match` in a `let`. Before, the compiler crashed on most of these. The check of the phase graph (E0030) now sees every transition. Code that can never run after one of the three gets warning W0003.
- **`emit` is in the event log at once,** so an event stays there if the handler fails later. An `emit` has no value, and using one where a value is needed is an error (E0020).
- **No silent stop.** A phase handler that ends with an `Err` crashes the agent, and the reason holds the error. A handler that ends with any other value logs one warning that names the agent and the phase.
- **Only `transition` moves an agent.** An enum variant of your own called `Transition` can no longer jump past the phase graph.
- `Skein.Runtime.Agent.resume/2` refuses a phase that the suspended phase has no arrow to.
- `skein test` stops the agents that a test started when that test ends. `skein trace` shows starts and resumes as events of kind `agent`.
- The refund example and section 8.4 of the spec now ask a person before a refund goes out. `examples/refund_agent.skein` is a service that you can run and try with `curl`.
- **Stand-ins work in a scenario itself.** An `implement` block written directly in a scenario now answers the calls that the scenario makes in `given`, in `expect`, and in the functions they use, also in work started with `process.spawn` or `timer`. Before, it was ignored unless it was inside `capability tool.use(T) { ... }`. A tool still gets only what its own envelope declares.
- **A stand-in answers for the host or model that it names, and for no other.** You can write one for each host. If a scenario has a stand-in for one host or model and calls another one, that is a compile error (E0028) with the declaration to add. Where the compiler cannot see the call, the test fails and says so.
- **A scenario must declare every tool it reaches (E0028)**, also when the call is inside a function, and also when one envelope is for several tools that call each other. The error also compares hosts and models, and suggests the exact declaration that is missing.
- **New error E0052: a part of a scenario has no effect.** A stand-in for a host that nothing calls, an envelope for a tool that never runs, a stand-in outside the envelope of the tool it was meant for, and two declarations for the same calls are now errors. When only one correction is possible, the error writes it. It is reported once the rest of the module has no errors, so a misspelled call does not lead to advice to remove a correct stand-in.
- **New error E0053: nothing checks this Bool.** `n() == 1` in a test without `assert` did nothing, and the test passed. Every Bool that is a statement in a test is now an error, also in the arms of a `match` and when it comes from a function. The fix writes `assert`. Only a call to a function that can give nothing but `true` is accepted, which is how a function with its own asserts ends.
- A second `expect` block in a scenario is an error. It used to replace the first one silently. A scenario without `expect` is an error and no longer crashes the compiler.
- `${...}` in the name of a test is an error. The value was left out silently.
- A value in a test or in `given` that nothing uses gets the warning W0001, as in functions.
- **Commas between the variants of an enum are accepted**: `enum Urgency { Now, Soon }`. A comma between statements or between the arms of a `match` is still an error, which now says so and removes it.
- **Fixed: `a` and `_a` were one variable in the compiled program**, and so were `aB` and `ab`. `let _a = 7` changed the value of `a`.
- Two parameters with one name, one name twice in a pattern, two functions of one name in an agent, and one name twice in `given` are error E0011. Most of them printed the internals of the OTP compiler.
- **New error E0054: reserved function name.** Names that start with `__`, `module_info`, and `start_link` where there is an agent belong to the compiled program.
- The page about tests shows how to test with a stand-in.
- **A new README.** It shows one program that the compiler refuses, how to run it, what is
  checked and when, what is not, what the project taught its author, and five questions for
  readers. A test takes the programs, the commands and the compiler output from the page and runs
  them, so they stay true.
- `docs/RELATED_WORK.md` lists about thirty-five projects and papers with the same ideas, and says
  where each goes further.
- The landing page and the overview of the docs site are rewritten. The menu has what you need to
  write Skein first, and how Skein is made last.
- The roadmap names more gaps: `on start` may enter any phase, any code may call `resume`, nothing
  checks that a phase waits for a person, and there is no login.
- **A supervisor starts what it declares.** A `child` must be an agent of the same module. Any
  other name is a new compile error (E0047) that lists the agents the module has. Before, such a
  child was skipped when the service started, and every supervisor in the examples started nothing.
- **The options of a child are the arguments of its agent,** checked like a call to
  `Writer.start(...)` (E0026, E0020). Text, booleans, floats, lists, maps, records and enum variants
  now work. A value must be written out. `child AgentPool(X)` is gone: to start an agent for each
  request, call `X.start(...)` in the handler.
- **An agent that has finished is no longer started again.** The default restart policy of a child
  is now `transient`. Write `restart: permanent` for an agent that should also start again after a
  `stop()`, and `restart: temporary` for one that the service can do without.
- **A service that loses its agents says why.** When a supervisor gives up, or an agent cannot
  start, `skein run` prints one line with the supervisor, the agent and the reason, and exits with
  status 1. `skein trace` shows which supervisor started an agent, and how each agent ended.
- **The docs no longer say that memory survives a restart.** A restarted agent runs `on start` again
  as a new instance, so a crash after a side effect repeats the side effect. `store` is empty after
  the service itself restarts, and `max_restarts` does not stop an agent that takes long to fail.
- `examples/supervisor.skein` replaces `supervisor_pool.skein`. `examples/market_research` is one
  project that you can serve with `skein run examples/market_research`.
- **The specification describes the language as it is.** Release plans, issue numbers, dates and
  stories about earlier drafts are gone from it, from the compiler's comments and from most of the
  docs. No rule changed.
- **Fixed: a wrong word after `strategy:` in a `supervisor` is an E0040**, as the documentation always
  said, with the three valid words and a fix that an editor can apply. It was a general syntax error.
- The language server says that a `Duration` is in whole seconds. It said milliseconds.
- **The log tells what an agent did.** `skein trace` has a line for the start of an agent, each change of phase, each `suspend` with its reason, each resume, the end, and a crash with its reason. Each line ends with the id that `resume` needs. `skein run` also prints a line when an agent starts to wait for a person.
- **Record a golden test with one command.** `skein trace --golden traces/toronto.json` saves the newest run that did something a test can replay. A run is one request, message, tick or timer, with the agents and tasks that it started. A relative path is one in the project's directory, for `skein trace` and for `skein test`.
- **`skein trace --run <what>`** shows only one run, or picks the one that `--golden` saves. `<what>` is the path of a request, also with its method (`POST /notes`), the name of a queue, topic, agent, or task of a timer or of `process.spawn`, a cron expression, or an id.
- **Golden tests replay agents and spawned tasks.** `start`, `resume` and `process.spawn` with work return when the agent or task has nothing left to do, and it gets its own recorded answers.
- **Golden tests fail when the program does something else.** They compare the URL, the model, the system prompt, the input, the body of a request, the name and input of a tool call, the phases of an agent, the reason of a `suspend`, and how an agent or a task ends, with the error of a crash. A call that was not recorded, and a recorded call that the program does not make, fail the test too. The message shows the recorded and the new text. An `Err` arm in the program cannot hide a difference. Before, the program got an `Err` and could go on.
- **Old recordings may have to be made again.** Prompts in them were cut after 200 characters and no longer match. Recorded calls that the test does not use must be deleted from the file.
- **A streamed answer is recorded in its pieces**, and a golden test gives the program the same pieces. A tool that crashed in the recording crashes again.
- **A mistake in a recording that a person wrote is named**, with the event that has it.
- **`queue.publish` and `topic.publish` are in the event log**, without the message. A handler that `idempotent` skipped is there too, with the key.
- **The event of a timer's work is written when the work ends**, so a crash is no longer logged as a success. Work given to `process.spawn` has such an event too.
- **Crashes in the event log use the names of the program**, such as `ProviderError`, and no longer the internal form of the runtime.
- **The event log holds whole prompts, inputs and request bodies as plain text.** Before, prompts were cut after 200 characters. The headers that a request sends are not recorded. A recording holds the same data, so read it before you commit it.
- `skein trace --json` has new fields: `run`, `instance_id`, `supervisor`, `phase`, `to`, `reason` and `error`. `reason` and `error` can quote data of the program.
- `skein test` writes warnings and crash reports to stderr, so standard output has only the result.
- A negative number in `max_restarts` is an `E0041` now, as 0 already was, and no longer a syntax error. The error points at the two numbers, its hint shows the form with real numbers, and its fix can be applied.
- **Breaking:** a second `strategy:` or `max_restarts:` in a supervisor is a syntax error (`E0001`). Before, one of the two won without a word.
- **Breaking:** two supervisors of a module cannot have the same name (`E0011`).
- The specification says that `tool.call` checks the output of a tool too. Output that does not fit is an `Err(ToolError.ValidationError(tool, violations))`, and each message starts with `output:`. The runtime has always done this.
- The specification says that `llm.stream` calls `on_chunk` when the answer is complete, and not while the model writes. The behaviour is the same as before, and the roadmap lists it as a known gap.
- `docs/ARCHITECTURE.md` is a short tour of the code as it is.
- The texts that `skein new` writes are plainer.
- **Changed: the compiler no longer drops parts of a program without a word.** Each of
  these compiled before, and is an error now:
  - Text after the module or agent of a file, except for comments (E0001). A second
    module needs a file of its own.
  - A second `state`, `enum Phase` or part of a tool (E0001), and a second agent, tool,
    handler of a phase, field, map key, annotation or route parameter of one name (E0011).
  - An HTTP handler that never runs, because one above it answers its requests (E0011).
    Write `/users/me` above `/users/:id`.
  - One store table with two record types in a module and its agents (E0043).
  - An annotation that does not exist, such as `@minn`, and any annotation on a field of
    `state`, where it had no effect (E0025).
  - A handler for a phase that the agent does not have (E0030).
  - `${...}` in a route, the name of a queue or topic, a cron expression, the description
    of a tool or the name of a trace file (E0001), and in the parameter of a capability
    (E0048). `memory.kv("cache-${id}")` compiled, and then every call was refused.
  - A type or an enum whose name still means a type of the language, such as `Duration`
    or `HttpError` (E0011).
- Named arguments work in a pipe (`"widget" |> describe(count: 3)`) and in calls from an
  agent to the functions of its module.
- **Fixed: `List.flatten` takes away one level of lists**, as documented, and the compiler
  knows the type of the result. A list without lists in it is an error (E0020).
- **Fixed: a large request body is not dropped.** Up to 8 MB (8,000,000 bytes) always
  reach the handler in full. A larger body gets status 413, and no handler runs. Before,
  the handler ran with an empty body.
- If the compiler makes code that Erlang refuses, the error (E0055) says that this is a bug
  in Skein and where to report it.
- The editor offers `start` and `resume` after the name of an agent, and the language
  server reports the version of Skein.
- Removed `Skein.Runtime.Memory.rebuild_from_events/1`, an Elixir function that nothing
  used.
- `skein trace` says why a call failed, as in `[llm] json claude-opus-4-8 error: InvalidSchema`. With
  `--json`, the `error` of a model or a tool is the name of the error. It was left out before.
- An error about a reserved word used as a name says that the word is reserved.
- `examples/semantic_search.skein` and `examples/background_tasks.skein` do what their endpoints say.
  Before, they answered with fixed texts, and the endpoint that cancels a timer cancelled nothing.
- The pages about local models and tests say when a test reaches a model: only with
  `--allow-live model`. The file that `skein new` writes said otherwise.
- **Changed: the files of a project are compared with each other.** `skein build`, `skein test`,
  `skein run` and the compile check for coding agents refuse the later of two files that disagree.
  Before, one of the two won without a word. These are errors now:
  - Two modules with one name, or two agents with one name that each have a file of their own (E0011).
  - Two tools with one name, also in different modules (E0011). A name that starts with the module,
    such as `Billing.CreateRefund`, avoids this.
  - An HTTP handler that never runs, because one in an earlier file of `src/` answers all its
    requests (E0011).
  - A store table that holds other records in another file (E0043). The names of the two record
    types do not matter. Their fields, limits and key do.
- A file that is refused for this reason is left out as a whole, like a file that does not compile.
  The editor and `skein compile` still look at one file at a time, so they do not find this.
- **Fixed: requests from `http.*` carry the version of Skein in their `User-Agent`.** It was always
  `skein/0.1.0`.
- **Fixed: negative numbers work in annotations.** `latitude: Float @min(-90.0) @max(90.0)` now
  limits the field to that range. Before, a negative limit became 0 and a negative default `null`.
- **Changed: a value that an annotation cannot use is an error (E0025).** `@min(limit)`,
  `@min("a")`, `@one_of("a")`, `@one_of([])`, `@description("${x}")` and `@default("a")` on an `Int`
  compiled, and the value got lost. So are `@max` below `@min`, a `@default` that the other
  annotations do not allow, a value on `@primary` or `@unique`, and either of these on a field of
  a tool.
- **A default is written as in JSON.** The default of an enum is the text of its name,
  `@default("Packed")`, and a `Duration` is `"PT30S"`. `@default(Stage.Packed)` became `null`, and is
  now an error that shows the right form. Lists and maps work too, such as `@default([])`.
- A `Float` takes a whole number in an annotation (`@min(0)`). An `Int` takes no other number.
- **Changed: the wrong number of type parameters is an error at the type (E0056)**, wherever you
  write it: `Int[String]`, `Result[Int]`, a bare `List` or `Map`. So is a type parameter on a call that
  takes none, such as `List.length[String](x)`. In a signature, write `Map[String, Json]` for `Map`.
- **Changed: no type or enum can have the name of a built-in type (E0011),** also not `List`, `Set`,
  `Option` or `Result`.
- Unknown types in an agent are reported (E0024) in the parameters and results of its functions
  and in `on start`. Nothing checked them before.
- `String[]`, and an annotation without its closing `)`, are syntax errors. They were read as
  `String`, and as no annotation.
- **`!` and `?` after a piped call apply to the result of the pipe**, so `body |> parse()! |> save()!`
  works. Before, it was refused with a wrong number of arguments.
- **Changed: the right side of `|>` has to be a call.** `1 |> 5` and `x |> f` are syntax errors (E0001)
  and no longer crash when the program runs. An operator after the call is an error too: write
  `(x |> f()) + 1`.
- **Changed: only the phases of an agent have arrows.** `Draft -> [Sent]` in any other enum is an
  error (E0001). It was read and thrown away. A list of phases without its closing `]`, or with
  anything but names in it, is an error as well.
- **Changed: a capability with a parameter too many is an error (E0048):** a second label, as in
  `memory.kv("a", "b")`, any parameter of `uuid` or `instant`, and a third one of `model` or
  `store.table`.
- **New error E0057: a handler that can never run.** This is a `handler schedule` with a wrong cron
  expression (`99 * * * *`) or a day that never comes (`0 0 31 2 *`), or a `handler http` whose route
  has white space, a control character, `?` or `#`.
- **Changed: a step in a cron expression needs `*` or a range before it.** `0/15` ran once an hour,
  and is now an error that says to write `0-59/15`.
- A server does not start if it cannot register a schedule handler. Before, it started without the
  handler and said nothing.
- **New warning W0009: an arm of a `match` that never runs,** because an arm above it takes all its
  values. If that arm is a plain name, the hint explains that a name in a pattern does not compare.
- The VS Code snippets for `enum`, `fn` and pipes write code that parses.
- **Changed: a `match` that compiles has an arm for every value of its type.** The compiler looks for
  a value that no arm takes, at every depth, and names it: `Ok(Some(_))` and `Err(_)` leave out
  `Ok(None)`, and `Err(NotFound)` leaves out the other errors of a store. This is E0021 for a `Bool`
  and E0024 for every other type. The warning W0004 is gone, because what it warned about is now this
  error. One limit stays: the compiler does not know the type of a message, of a response body or of
  what `memory.get` returns. If such a value is passed on as a `Bool`, an `Option` or an enum and is
  not one, no arm fits and the program crashes.
- **Changed: a match on an `Int`, a `String`, a `Uuid`, a `Json` value or a value of unknown type needs
  an arm with `_` or a name** (E0024). Before, it stopped the program at the first value without an
  arm. An arm with a guard does not count, because the guard can be false.
- **Changed: a pattern has the shape and the type of the value.** `Order.Paid` for a variant with
  data, `Order.Open()` or `None()` for one without, and a literal or a variant of another type are
  errors (E0020), and so is a name that is no variant (E0010). A misspelled variant used to fit every
  value for the compiler, and none when the program ran. A text is still a pattern for an `Email` or
  a `Url`. For a `Uuid`, an `Instant` or a `Duration`, convert the value first:
  `match Uuid.to_string(id) { ... }`.
- **Changed: the name of an enum, or a variant without its data, is not a value** (E0020).
- **Changed: `tool.call`, `tool.list`, `tool.schema` and `respond.*` with the wrong number of arguments
  are an error** (E0020), as for every other call. They compiled, and failed when they ran.
- **Changed: the request of an HTTP handler has a type.** `req.params` has one `String` for each
  `:name` in the route, `req.headers` is a `Map[String, String]` with its names in lower case, and
  `req.body`, `req.path` and `req.method` are `String`. Any other field is an error (E0020) that lists
  the fields there are, or has the near one as a fix. Before, `req.nope` or `req.params.idd` compiled
  and failed when a request came in. `let r = req` keeps the type, and a reserved word can be the name
  of a field: `req.params.type` on the route `/:type`.
- **Changed: a route parameter is a `String`, and the compiler holds you to it.** Where a function, a
  record or a store key needs a `Uuid` or an `Int`, read it first, and match on the result:
  `match Uuid.parse(req.params.id) { Ok(id) -> ... Err(_) -> respond.json(400, "not an id") }`. A `?`
  or `!` there answers a wrong address with status 500.
- **Changed: `req.json[T]` and `msg.json[T]` need their `()`** (E0001, with a fix). Without it the
  check of the body looked as if it was there, and nobody saw its result.
- **Changed: `json` needs its type** (E0056). If any JSON will do, write `llm.json[Json](...)`.
- **Fixed: `req.method` is text,** `"GET"`, `"POST"` and so on. `req.method == "POST"` was always false.
- **Added: W0001 for an unused name in a handler or an agent,** as in a function, and for the result of
  a `json` that nothing looks at.
- **Fixed: an error about a field in a text,** such as `"${user.nam}"`, points at the field and not at
  the start of the name.
- **Added: the editor offers the parts of a request** after `req.` and the parameters of the route after
  `req.params.`.
- **Changed: a tool finds the same `memory` whoever calls it.** Called by an agent, it used to read and
  write the memory of that agent, so a tool that says yes once for each customer said yes to every
  agent. A tool no longer sees the memory of its caller: pass it what it needs in its input.
- **Changed: no other code can reach the memory of an agent.** `memory.list` in a handler or a tool
  used to return the keys of every agent too, and they could be read and written. If a handler has to
  see what an agent found out, put it in a `store`.
- **Fixed: the work that an agent gives to `process.spawn` or `timer.*` uses the memory of that agent.**
  It did not find what the agent had written, and two agents overwrote each other there.
- **Changed: `idempotent()` is an error (E0035) everywhere but in a handler of a module.** In an agent,
  a tool, a test or a scenario it was accepted, and a second run with the same key crashed there. To
  start one agent for each key, put it in the handler that starts the agent.
- **Added: the runtime checks the arrow of every `transition` too,** as the compiler does. If a step
  without an arrow ever gets through, the agent crashes and the log says why.
- **Fixed: a phase can be called `Start` or `On_Start`.** The runtime took such a phase for `on start`,
  in the log and when an agent was resumed.
- **Fixed: the warning about a phase that is never reached (E0031)** starts from the phases that
  `on start` goes to. It finds phases that lead only to each other, and it no longer warns about a
  second phase that `on start` can go to.
- **Changed: clearer errors around agents.** `on start -> { }`, `on phase Phase.Review -> { }` and `stop`
  say which parentheses are missing, with a fix. The error for an agent that the module does not
  declare says what is possible.
- **Added: `transition(phase: ...)`, `suspend(reason: ...)` and `idempotent(key: ...)`** take the name of
  their argument, as other calls do.
- **Fixed: a `Float` that JSON writes as `5` is the Float 5.0 in the program,** in requests, messages,
  model answers, embeddings, tools, store tables, stand-ins and golden tests. `Float.to_string` and its
  like crashed on it. An integer that no `Float` can hold is a validation error. In a `Json` and in
  the body of an HTTP response a `5` stays an `Int`, for no type says otherwise there.
- **Changed: a field that the type does not have is left out when JSON is read,** so a client cannot slip
  `"is_admin": true` into a typed table. A `Map`, a `Json` and an HTTP body keep everything.
- **Added: the error of `req.json[T]()` and `msg.json[T]()` has a type, `JsonError`,** with `message` and
  `violations`. `Err(why) -> respond.json(400, { error: why })` sends it to the client. That answered
  500 before.
- **Added: a reserved word can be the name of a field,** in a type, a record, a map, an event, and the
  input and output of a tool: `{ type: "mrkdwn", text: text }`. In the code of a tool, such an input is
  read as `input.type`. A key in quotes has an error that says what to write.
- **Added: `Email.parse`, `Email.to_string`, `Url.parse` and `Url.to_string`,** and both types can stand
  in `${...}`. Before, no program could make or print one. Where a `String` is needed, the hint names
  the function that gives it.
- **Added: annotations on the data of a variant:** `Refund(cents: Int @min(1) @max(5000))`. They are in
  the JSON Schema and are checked when JSON is read.
- **Fixed: a line that starts with `(` after a line that ends with `!` or `?`** starts a new expression,
  as the spec says.
- **Fixed: `llm.embed` gives an `Err`** if the answer is not a list of numbers.
- **Changed: a scenario waits for the agents and tasks that it starts.** `RefundAgent.start(...)`,
  `RefundAgent.resume(...)` and `process.spawn` return when the agent or task has ended, has crashed, or
  waits for a `resume`. So a test can start an agent and approve on the next line. Such a test passed
  or failed by chance before. A running service still does not wait.
- **Added: an agent that never comes to an end fails its test** after 5 seconds, by name, also a golden
  test. With `--allow-live model` or `--allow-live http.out` the limit is 5 minutes.
- **Fixed: a blocked call or a false `assert` in an agent or a task fails the test.** It passed before.
  The work of a timer is the exception: no test waits for it or fails with it.
- **Changed: a `Result` that nothing looks at is an error in a test** (E0053), because the test would pass
  with an `Err`. The fix writes `!` after it. If an `Err` is fine, write `let _ = ` in front. In `given`
  it is a warning (W0001).
- **Changed: `assert` takes a `Bool`.** Any other type is an error (E0020), with a hint for a `Result`
  and an `Option`.
- **Fixed: one test that throws or exits no longer takes the results of the others with it,** also with
  `--json`. `skein test` prints the crash of a task, as `skein run` did already.
- **Fixed: `uuid.new()` and `instant.now()` are counted for the whole test,** so two agents of one test
  never get the same id. Agents, tasks and timers end with the test that started them.
- **Changed: a slip in a golden recording fails the test.** An unknown kind of event, or a field that the
  event cannot have, such as `sytem`, is named. It was ignored before.
- **Added: `examples/refund_agent.skein` has a scenario** that starts the agent and approves the refund.
- **Changed: `tool.call` checks its input when the program is compiled.** An unknown field, a missing
  field and a value of the wrong type are errors (E0020). `skein build`, `skein test` and `skein run`
  know the tools of all files of a project and compare types and enums by what is in them.
  `skein compile` and the editor know the tools of one file.
- **Changed: a function that you hand to the standard library has to fit.** `List.map([1], &shout)` is
  an error if `shout` takes a `String`. So are `List.concat([1], ["a"])`, and `Map.get(m, 1)` on a map
  with `String` keys. These ran, and crashed or gave `None`.
- **Changed: a map literal with values of several types is a `Map[String, Json]`.** It had the type of
  one of its values.
- **Changed: a `String`, an `Email` and a `Url` fit each other** in the standard library, in the input
  of a tool, in the filter of a query and in map literals. `String.trim(user.email)` works.
- **Changed: `req.headers["host"]` and `xs[0]` are syntax errors** (E0001) that say what to write. Such a
  `[` began a new list, and nothing looked at it. A list that starts behind a value needs a space or a
  line break in front of it.
- **Changed: the status of `respond.*` is an `Int`** from 100 to 599. The body of `respond.text` and
  `respond.html`, and the key of `idempotent`, are texts. The whole output of a tool is no number, text
  or list, so read one of its fields.
- **Changed: `store.<table>.query` checks its filter.** The names are fields of the record, and the
  values have their types. **Fixed:** a filter on an `Option` field finds the records with that value.
  It found nothing.
- **Fixed: the keys of a `Map` from JSON are read as their type.** After `req.json[Map[Int, V]]()`,
  `Map.get(m, 1)` finds its entry. A text that is no such key is a validation error. A key that JSON
  cannot have, such as a record, is an error in `json[T]`.
- **Fixed: a `Uuid` from JSON is read in lower case, and an `Instant` in UTC,** as `Uuid.parse` and
  `Instant.parse` give them. So an id in capitals finds its record.
- **Fixed: `{ ... } |> tool.call(Shop.Buy)` crashed the compiler.** It says now that the name of the
  tool comes first.
- **Changed: hints lead to a program that compiles.** The advice for an `Option` or a `Result` in the wrong
  place, for an `Err` in a function that gives a plain value, for a comparison of two types, for an effect
  without its parentheses and for the name of a tool now says what to write, with the names of your program
  where the compiler knows them.
- **Added: advice for habits of other languages.** `return`, `if`, `for`, `null`, `throw`, `try`, `await`,
  `print`, `struct`, `def`, `import`, `new P(...)`, `List<Int>`, `a ? b : c`, `fn(n) -> n`, a default value and a
  `//` comment each say what Skein uses instead. `and`, `or`, `not`, `when`, `do`, `end`, `case`, `mut`, `with`,
  `:` or `=>` for `->`, and `=` for `:` have a fix that an editor can apply.
- **Fixed: far guesses.** The compiler offers another name only if it is similar to yours. For a type it has an
  exact edit only for a clear slip, or for a known name such as `int`, `str` or `Boolean`. For any other unknown
  type it says how to declare it. Before, a safe edit could turn `Customer` into `Bool`, and the program compiled.
- **Changed: a type with a small letter is an unknown type** (E0024, before E0001), and all of them are
  reported at once.
- **Fixed: a name that does not exist is not called an effect.** `http.fetch` and `process.env` are E0010, with
  the list of what exists.
- **Fixed: a hint that changes a rule says so**, also when it has no code to paste. `fix_changes` is `"rules"`,
  and plain output has a `note:` line, except in a syntax error.
- **Fixed: an edit is offered only if it helps.** An edit of a syntax error is exact only if the rest of the line
  is right after it. A missing word such as `module` goes in with a space behind it.
- **Changed: a URL without a host, or with a host that no capability can name, is a compile error** (E0013),
  whatever the module declares. The error is about the URL and does not propose a capability.
- **Fixed: second errors.** An unknown type causes no further type errors. An unknown type at the end of a
  function (E0037) and an unused capability (W0002) are not shown when they may only be the result of another
  error.
- Syntax errors show the text that they found (`got 'x'`) and not the name of the token (`got 'ident'`). The
  refusal of a model lists the model names that a call can use.
- **Changed: the output of a tool in the same file has the type that the tool declares.** A field that is not
  in the `output` block is an error (E0020) that lists the fields.
- **Changed: the whole output of a tool is an object, like a record.** It can be returned as a record type or as
  `Json`, and no longer as a `String`, an `Int`, a `List` or a `Map`. `Map.get(result, "id")` always gave `None`,
  and is an error now. Read the field that is needed, as in `result.id`. This holds for tools of other files
  too. A map literal can take the place of an output if the call fails:
  `Result.unwrap(tool.call(Shop.Buy, order), { total: 0 }).total`.
- When an `implement` block gives its result through a variable, a function or another tool, the compiler
  compares that result with the `output` block, by the same rules as the input of a tool.
- **Changed: `http.get` and the other http calls give `Result[HttpResponse, HttpError]`.** A program that returned
  the whole response as a `String` compiled before and gave the wrong value. It is now an error; use
  `response.body`.
- **Changed: only a function of the module itself can be called or handed over as a function.** A value whose
  type is not known, such as one from `memory.get`, a message or a tool output, cannot be called.
- **Changed: a function is no data.** To store, publish, log, emit or return one as `Json` is an error (E0020).
  The compiler misses a function that is mixed with a value of unknown type, as in the arms of a `match`, and
  one in the pairs of `List.zip` or `Map.entries`. Whoever gets such a value cannot call it.
- **Fixed:** `None -> None` in a `match` is accepted when the other arm gives any `Option`.
- **Fixed:** `List.first([])`, `List.find([], ...)` and `Map.get({}, ...)` give a `None` that fits every `Option`.
  `Option.unwrap(List.first([]), "")` is a `String`, and is no longer accepted as an `Int`.
- **Fixed:** `timer.after` and `timer.interval` give an `Err` with a clear message when the time is negative or
  longer than 1,000,000,000,000 milliseconds (about 31 years). Before, the call crashed. The shortest interval is
  1 millisecond.
- **Fixed:** `Uuid.parse` gives an `Err` for a text that ends in a line break.
- **Errors know more habits from other languages.** `{:ok, n}`, `[first | rest]`, `<>`, `++`, `::`,
  `x => ...`, `fn x -> ... end`, `String?`, `r.json()`, `order.tags.length()`, `Instant.now()` and
  `IO.puts(...)` get a hint that says what Skein has instead. So do `return` and `raise` in an arm of
  a `match`, `case` and `switch`, a value without its `Ok(...)`, and a function that is still empty.
  `(a, b) => ...`, `String | null`, `List.take names, 2` and `Enum.count(...)` get one too.
- **Exact edits that changed what a program means are gone.** `{ id, name }` became a block that
  drops the `id`, a `? :` in a map became two fields, `id` became `ids`, and `"${name || ""}"` got a
  `}` in its answer. All of them compiled. Now they have a hint and no edit.
- **`Staus.Open` is an unknown enum**, and not an unknown name.
- **New errors:** a `!` or `?` after `trace.annotate(...)` or `idempotent(...)`, which used to compile
  and crash, is an `E0022` or `E0023`. A message without a field `body` tells `msg.json[T]()` so.

## v1.0.0-rc.5 (2026-07-02)

**The true release candidate.** The Wave F stability freeze: every surface
`docs/STABILITY.md` promises is now declared frozen and guarded by an
executable gate, agent-writability is measured rather than asserted, and the
release-blocking contract mismatches found on the way are fixed. From here the
candidate soaks; the semver promises bind when v1.0.0 tags.

### Stability Freeze (Wave F, #332)

- Frozen vectors under `conformance/freeze/` with exact-equality drift gates,
  regenerated only deliberately (`FREEZE_REGEN=1`): reserved + contextual
  keywords (`Skein.Lexer.keywords/0` is new; spec §2.3 is drift-tested in both
  directions), the diagnostics registry (39 codes, append-only from
  E0044/W0005, plus the structured-error field set and `edit_kind` inventory),
  the full effect ABI (every effect/store method signature, provider contract,
  and error enum), JSON Schema derivation vectors for a canonical declaration
  set, the CLI surface (help text + zsh completions verbatim, `--json` schema
  versions, `skein.toml` keys), compiled-module metadata classes, EventStore
  persisted event shapes (Pre-stable → **Stable**), and the dogfood pins.
- Spec §2.3's contextual-keyword inventory corrected to the complete
  parser-matched set (gains `start`/`phase`/`from`/`trace`/`per`/`max_restarts`,
  drops `replay`, which no construct recognizes); `Json` added to the §4.1
  built-in types table; §6.2's store capability header shows the typed two-arg
  form.
- `docs/STABILITY.md`, the docs-site stability page, and the spec
  banner/footer flipped from "nothing is frozen yet" to the frozen-at-rc.5
  state; release-readiness runs the freeze suites as a mechanical gate.

### Agent-Writability Benchmark (#320)

- `mix skein.bench` runs a 12-task generate-compile-fix loop spanning the
  language surface: generate a module from the scaffolded AGENTS.md primer,
  compile, mechanically apply machine-applicable fixes
  (`Skein.Error.Edit.apply_fix/2`), feed the structured diagnostics back, and
  iterate to green. The report carries first-try compile rate, mean
  iterations-to-green, mechanical-fix work, and non-converging diagnostics.
- Replay mode (the default) re-runs checked-in recordings
  (`conformance/writability/recordings.json`) deterministically — pinned on
  every PR by `bench_replay_test.exs` and reported by release-readiness; live
  runs (`-- --live`, or the on-demand Writability Bench GitHub workflow)
  re-measure and refresh the recordings, append to the run history, and
  regenerate the trend chart embedded in the README and the new
  `reference/writability-benchmark` docs page.
- Measured (live, claude-opus-4-8): 12/12 tasks green, 9/12 first-try, mean
  1.17 iterations-to-green — after fixing the diagnostics defects the first
  run exposed.

### Language & Compiler

- Benchmark-found diagnostics fixes (#336): `Some(...)`/`None` in construction
  position teach the bare-inner-value/omit-the-field rule instead of a wrong
  machine-applicable variant replacement; unknown-constructor suggestions are
  levenshtein-gated; `input.<field>` in tool `implement` bodies names the
  in-scope input fields; E0029 and the scenario-body E0001 steer to the
  `expect { ... }` block with valid Skein fix templates.
- Typed store tables key rows by the declared `@primary` field (#340): codegen
  threads the record type's primary-field name into every compiled `put`
  alongside the C5 schema (`Store.put/5`), so a `sku: String @primary` table
  round-trips instead of failing at runtime on a hard-coded `id` lookup.

### Runtime

- `llm.stream` verified against the live Anthropic backend (#334): the
  dogfood-reported 120s timeout does not reproduce — the original hang was
  fixed by the `AsyncBody` receive-loop rework and is regression-pinned by the
  stub SSE tests. Live runs stay manual; CI remains stub/replay only.

### Docs

- Release-readiness sweep corrections across the README, CONTRIBUTING, spec,
  ARCHITECTURE, and the docs site: current release posture (v0.5.0 shipped,
  rc.5 gate active), the frozen-inventory keyword lists, E0021/E0024 severity,
  the full annotation and LLM-effect inventories, honest ETS-only store
  language, the real `skein test` output format, `uuid`/`instant` capability
  rows, `:gen_statem` (not GenStateMachine) agent runtime wording, and the
  agent primer's tool-input/interpolation guidance.

## v0.5.0 (2026-07-02)

**Runtime Contract & Dogfood.** The complete **v0.5.0 — Runtime Contract &
Dogfood** milestone: Wave C makes the runtime expose exactly the contract the
analyzer and spec claim (C1–C6), Wave D adds a continuous executable dogfood
gate, and `supervisor` declarations become real OTP supervision. The runtime
contract drift found by the 2026-06-19 audit is closed; the structured-error
ABI is the first frozen surface on the road to 1.0.

### Language & Compiler

- **One authoritative effect ABI (C1):** `Skein.EffectABI` is the single
  registry for every effect method signature, store method, scenario provider
  contract, and effect error enum. The analyzer's effect/store/provider tables
  and codegen's dispatch maps are derived from it, spec §6 signature lines are
  drift-tested in both directions, and a runtime ABI matrix pins every
  method's live success/failure shape with registry-enforced completeness —
  editing any copy alone fails CI. Contract fixes shipped by the registry:
  `timer.cancel` returns `Result[String, String]` (`Ok` = the ref, idempotent)
  and `event.log` returns `Result[String, String]` (`Ok` = the event name, so
  a scope denial is visible).
- **Typed store tables (C5):** `capability store.table("games", Game)` names a
  declared record type with exactly one `@primary` field (violations are the
  new **E0043**). Store methods are typed against it — `get`/`put` as
  `Result[Game, StoreError]`, `delete` as `Result[PK, StoreError]`, `query` as
  `Result[List[Game], StoreError]` — with records and keys argument-checked
  (E0020). Codegen threads the record's derived JSON Schema into every `put`
  and the runtime schema-checks each write (defense in depth behind the
  compile-time gate). **Breaking:** untyped `store.table("name")` declarations
  no longer compile.
- **Analyzer factoring (#315):** the contiguous pass groups are real
  submodules (`Purity`, `Capabilities`, `AgentChecks`, `Warnings`), the
  hand-maintained registries ride the C1 registry, and `assert` is a
  first-class `AST.Assert` node (the `__assert__` parser desugar — the one
  "no desugaring in the parser" violation — is gone).
- **Wider soundness property gate (#314):** the B4 analyzer-accept ⇒
  BEAM-load generator now also produces guarded match arms, typed string
  interpolation, `Float` arithmetic, `?`-propagating `Result` fns,
  capability-gated `memory`/`uuid` effects, nested agents with generated
  phase enums, tools with randomized I/O, and HTTP handlers.

### Runtime

- **One structured-error ABI (C2, frozen):** every effect error is matchable
  from Skein. The builtin error enums (`HttpError`, `LlmError`, `ToolError`,
  `StoreError`, `MemoryError`, `PublishError`, `NotFound`) are real enum
  declarations materialized from the C1 registry; variants lower to
  snake_case atoms/tuples and the runtime converts its internal error structs
  at every public boundary — `Err(LlmError.RateLimit(ms))`,
  `Err(ToolError.ValidationError(t, violations))`, and
  `Err(HttpError.Status(code, body))` arms really match. Store/memory write
  failures are structured (`Failed(reason)`/`Denied(reason)`), never bare
  strings. The variant registry is frozen (see `docs/STABILITY.md`), and the
  blocked-live `LiveEffectError` raise is documented and frozen as
  intentionally uncatchable.
- **One recursive schema engine (C3):** `req.json[T]`, `llm.json[T]`, and
  tool input **and output** all validate through the same recursive
  validator/decoder (`Skein.Runtime.JsonSchema`) — nested objects/arrays,
  `required`, `enum`, min/max, `uniqueItems`, string formats, `oneOf`,
  `additionalProperties`. `llm.json[T]` schema violations are
  `Err(LlmError.InvalidSchema(violations))`; a wrong-shaped tool
  implementation result is `Err(ToolError.ValidationError)` with
  `output:`-prefixed violations.
- **EventStore persistence (C6):** the SQLite backend is wired onto the
  ordinary append path. Opt-in via `Persistence.enable/1`; `skein run`
  enables it by default at `<project>/.skein/events.db` (`--no-persist` opts
  out) and reloads persisted history on restart (deduplicated). Restart
  durability is tested; persisted shapes stay Pre-stable until the Wave F
  freeze.
- **Real OTP supervision (#325):** `supervisor` declarations boot real
  supervisors under `skein run` (`Skein.Runtime.SupervisorHost`). Children
  resolve to compiled nested agents by convention, brace-block entries are
  `on start(...)` args with `restart:` selecting the OTP policy, declared
  strategy and `max_restarts` intensity are enforced, every (re)start appends
  a `:supervisor`/`:child_started` event, and `memory.kv` state survives
  restarts.
- **C4 remainder (#279):** `llm.embed` resolves past a scenario `model`
  provider to the deterministic backend (there is no embed provider form —
  `LlmResponse` is text-only, spec §6.4), and `given` is confirmed as the
  home for seeding stateful scenario fixtures with its evaluation
  order/scoping specified (§3.10).

### Testing & CI

- **Continuous dogfood gate (Wave D/#262):** both external dogfood ports
  (skein-testing's Dungeon, FablePool) were migrated to current Skein and
  pass against main. Checked-in reduced ports run inside every `mix test`
  with exact pinned test counts (`conformance/dogfood/`,
  `conformance/dogfood.json`), and a dedicated CI job additionally clones
  both upstream repos at machine-readable pins and executes their suites
  (external half armed by the `DOGFOOD_GITHUB_TOKEN` secret).
- Every complete-module ` ```skein ` fence in the docs site and spec now
  compiles in CI (`docs_fences_test.exs`), error-demo fences must emit their
  annotated codes, and the negative corpus asserts the complete diagnostic
  set per fixture plus the structured-diagnostic contract.

### Spec & Docs

- Spec §6 signatures are registry-pinned; §6 documents the frozen effect
  error enums; §3.10 specifies `given` and the frozen `LiveEffectError`
  decision; §3.9 documents live supervisor semantics; §3.2 documents typed
  `store.table` params and the full capability-kind list (including
  `uuid`/`instant`); §2.6 documents the five string escape sequences; §7
  gains the E0043 row.
- The docs site, README, ROADMAP, ARCHITECTURE, STABILITY, and CONTRIBUTING
  were release-readiness-swept: every page that described the pre-C1–C6
  contracts (string HTTP errors, unvalidated `llm.json`, unwired
  persistence, metadata-only supervisors, untyped store) now documents the
  landed behavior, and the broken canonical examples were fixed
  (`skein_assistant` route is `POST /ask/:session_id`; the README RefundAgent
  snippet genuinely compiles; `hello_http`'s `/echo` and `/classify` do what
  their comments say).

## v0.4.0 (2026-07-02)

**Truth & Soundness.** This release *renumbers downward on purpose*: the
2026-06-15/19 audits found the rc line was tagged prematurely (analyzer/
codegen soundness was not established; runtime contracts had drifted), so
the release train was reset to development releases — v0.4.0, then v0.5.0
(Runtime Contract & Dogfood), then a true v1.0.0-rc.2. v0.4.0 packages the
complete **v0.4.0 — Truth & Soundness** milestone: the Wave A truth reset,
the full Wave B analyzer/codegen soundness program (B1–B6, adversarially
audit-verified), its residue, and the pre-freeze surface cuts.

### Language & Compiler

- **Soundness (Wave B, B1–B6):** `?` truly early-returns from every user
  body with the propagated error type checked (E0023); internal
  `:unknown`/widened types can no longer cross declared boundaries
  (new E0037) and `Json` no longer downcasts silently; call arguments are
  type-checked for local, effect, and callback calls in every body kind,
  with a real `{:fn, params, ret}` callable type for `&fn` references;
  analyzer acceptance now guarantees Core Erlang generation, BEAM
  compilation, and load (unknown references are site errors in every body
  kind; codegen's unbound-variable fallbacks became compiler-bug
  invariants; a StreamData property gate plus a positive conformance
  corpus pin the bridge); records are nominal (`TypeName { ... }` is the
  one construction form) with total `Option` handling across
  construction, JSON, store, and tool boundaries; tool `implement` bodies
  are checked against `Result[output, error]` field-by-field, scenario
  provider bodies against exact per-capability contracts (new E0038), and
  purity checking is transitive through local calls and `&fn` references
  (E0029 reports the call chain).
- **Effect honesty:** effect calls are typed as `Result`, so a missing
  `!`/`?` is a compile error instead of a runtime crash; `String +
  String` is a compile error (build strings with interpolation);
  `uuid.new()` / `instant.now()` are capability-gated effects — ambient
  `Uuid.new()` is gone; non-exhaustive matches on closed types are
  errors; the type lattice is invariant (#259). **Breaking:**
  `List.reduce` now calls its callback as `f(acc, element)`, matching
  spec §5.4 (it previously passed the arguments reversed). `emit` is
  agent-only (new E0039) — module code records events with `event.log`.
- **Interpolation is typed:** `${...}` renders exactly the canonical
  scalars (`String`, `Int`, `Float`, `Bool`, `Uuid`, `Instant`); records,
  fn references, `Option`/`Result`, enums, and `Duration` are compile
  errors with conversion hints instead of runtime
  `:unsupported_interpolation` crashes. Bare `Ok`/`Err` used as a value
  is rejected instead of silently lowering to an atom.
- **Expression termination is specified (new spec §3.12):** field access,
  `|>`, and binary operators continue across newlines on either side; a
  line-initial call `(`, type-argument `[`, and postfix `!`/`?` never
  continue the previous expression (a line-initial `!` used to be
  silently stolen as an unwrap — prefix not is also `!`). Parser property
  tests pin every rule.
- **Surface cuts (pre-freeze, breaking):** the pre-paren unwrap spellings
  `method!(args)` / `method?(args)` were deleted — `get(k)!` is the one
  spelling, postfix `!`/`?` now continue the postfix chain
  (`get(id)!.name`), and the vestigial `get!`/`put!` methods are gone
  from the registries, runtime, and spec; tool `policy` blocks were cut
  from the grammar (parsing one is a targeted error); `resume` is
  de-reserved and usable as an ordinary identifier (agents remain resumed
  host-side via `Agent.resume/2`). `supervisor` stays: its declaration
  contract is pinned in spec §3.9 as the frozen surface, with runtime
  wiring tracked for v0.5.0 (#325).
- **Agent-writability:** `fix_code` is never a prose placeholder — it is
  applicable Skein or `nil` (guidance lives in `fix_hint`); the E0028/
  E0029 registry rows exist in spec §7 and the docs site; a newline-`(`
  no longer parses as a call of the previous expression (#311).

### Runtime

- **Scenario-scoped capability environments are real:** a dynamic
  capability-context stack resolves every effect
  (`implement → replay → test-default → live`), scenario `implement`
  providers compile into capability envelopes, spawned work inherits the
  scenario context, and blocked live effects raise a deliberate
  `LiveEffectError`. The old `Dependencies`/`with_overrides` override
  plane is retired.
- **Deterministic test runner:** `skein test` runs every
  `scenario`/`golden` under a conservative effect policy (no accidental
  network; `--allow-live` opts in), with scenario-local state isolation;
  golden bodies genuinely replay recorded traces.
- HTTP non-2xx responses are `Err(Status(code, body))` per spec §6.1;
  store/memory misses return `Err(NotFound)`-matchable results;
  `req.json[T]` enforces `@`-constraints and coerces `Option` fields.
- EventStore durability language is honest: the log is in-memory only
  (the SQLite backend is not wired into the append path — #299 tracks
  persistence), and the docs/STABILITY classification says so.

### CLI

- Versioned `--json` output for `compile`/`build`/`test`/`trace` — the
  stable agent contract for driving Skein from tooling (#284) — plus a
  framework-neutral `skein trace` renderer (and a crash fix).

### Testing

- The negative conformance corpus (pinned diagnostics per fixture) and a
  positive corpus (compile → load → run) gate the GA invariants; the
  suite grew to ~2,400 tests + 210 properties. Schedule auto-fire tests
  are immune to wall-clock ticks (crons pinned to a simulated past date)
  and the Topic state-leak flake is fixed.

### Spec & Docs

- Truthful pre-1.0 posture everywhere: the spec banner, README,
  CONTRIBUTING, STABILITY, and the roadmap all state that GA is not
  imminent and nothing is frozen yet; the roadmap is re-planned around
  contract-first waves (A–F) with v0.4.0/v0.5.0 development milestones
  (the conditional canonical-substrate milestone was retired — #300
  resolved as Alternative B).
- New: first-principles P4 ("all nondeterminism is controlled"), the
  scenario-capability-environments design doc, the post-Wave-B sanity
  check audit (`docs/audits/`), spec §3.12, and the pinned supervisor
  declaration contract (§3.9).

## v1.0.0-rc.4 (2026-06-14)

Completing two rc.3 findings that shipped only partially (the
v1.0.0-rc.4 milestone on the *Skein Post MVP Tracker*).

### Runtime

- `req.json[T]` and `llm.json[T]` now coerce **nested** object-typed
  fields recursively, not just top-level keys. A declared nested record
  field (e.g. `body.address.city`) previously came back as a string-keyed
  map and crashed with a `KeyError` on the atom field; the JSON Schema
  derived from `T` now inlines nested record/enum types, so the shared
  `Skein.Runtime.JsonSchema` atomizer descends into them and the test LLM
  backend shapes nested fields too (skein-testing#2, #30).
- `store.<table>.query(filter)` returns `Err(StoreError)` for an unknown
  filter field instead of silently returning `Ok([])`, so typos and bad
  column names fail loudly through `!`/`?` rather than masquerading as "no
  results". Valid filters are unchanged (skein-testing#24).

## v1.0.0-rc.3 (2026-06-13)

The **third 1.0 release candidate** — burning down the tractable runtime,
correctness, and agent-writability findings from exercising rc.2 (the
*Skein Post MVP Tracker*; reports filed in `kormie/skein-testing`). The
deeper language-design items surfaced (effect Result typing, matchable
`Err(NotFound)`/`HttpError` enums, `handler timer`, `resume`, event
read/export, constraint enforcement) are scoped to the next rc.

### Runtime

- `queue.publish` / `topic.publish` / `store.<table>.query` return a
  proper `Result` instead of a bare `:ok` / bare list, so `!`/`?` unwrap
  them instead of crashing with an opaque `Erlang error: :if_clause`
  (skein-testing#17, #24). `publish` returns `{:ok, name}` (matching the
  spec's `Result[String, PublishError]`); the spec's `store.query`
  signature is corrected to `Result[List[T], StoreError]` (query can fail
  on an unknown filter field, which `List[T]` could not represent).
- `req.json[T]` atomizes schema-declared keys via a shared
  `Skein.Runtime.JsonSchema` module, so typed field access (`body.field`)
  works like the `llm.json[T]` path instead of crashing with a `KeyError`
  on the string-keyed map (skein-testing#2).
- `skein run` mounts every module's HTTP handlers behind one server
  (`Router.build_multi`) and registers all background handlers, instead of
  picking a single module and 404-ing the rest of a multi-module project
  (skein-testing#21).

### Compiler

- A module-level `fn` called from a nested agent's phase handler (or helper
  `fn`) now compiles: module fns are inherited as local functions of the
  agent's BEAM module, rather than lowering to an unbound variable and
  crashing `core_lint` (skein-testing#8).
- `if`/`else` (and `elif`/`then`/`switch`/`case`/`cond`/`unless`) emit a
  dedicated E0010 pointing at `match` on `Bool`, instead of the misleading
  "Unknown identifier — did you mean to declare this variable?"
  (skein-testing#5).

### Test LLM backend

- `llm.json[T]` synthesizes a value conforming to the requested schema `T`
  (was a fixed `{action, amount, reason}` map), so structured output is
  testable for any type (skein-testing#4).
- `llm.stream` is implemented on the test backend, so streaming runs
  offline like `chat`/`embed` (skein-testing#19).
- `llm.json` recovers JSON wrapped in a code fence or surrounding prose
  before failing with `:parse_failed` (skein-testing#27).

### CLI & DX

- `skein new` scaffolds a `.gitattributes` Linguist override so `.skein`
  renders with highlighting on GitHub (skein-testing#7) and a project
  `.mcp.json` so MCP-aware agents pick up the Skein server zero-config
  (skein-testing#12).

### Docs

- The generated `AGENTS.md` / `llms.txt` primer stops teaching patterns
  that crash (store not-found now matches `Err(_)`; `tool.call` is shown
  unwrapped) and promotes the highest-impact gotchas — effects return a
  `Result`, no `if`/`else`, `store.get` not-found is `Err(_)`; the false
  "agent fns callable from external code" claim is corrected
  (skein-testing#10).

## v1.0.0-rc.2 (2026-06-12)

The **second 1.0 release candidate** — the rc.1 soak audit (`/release-readiness`) plus an adversarial code review of its own fix PR (#230), closing the entire v1.0.0 Release GA milestone. The soak continues on this rc, which actually contains the fixes.

### Language & Compiler

- A guarded match arm with a block body no longer crashes the analyzer with a raw `ArgumentError` (improper list in the unused-binding walker) (#231)
- `"${Foo}"` — an uppercase identifier in string interpolation — is a structured E0010 with a bind-it-first fix hint instead of an unstructured codegen `FunctionClauseError` reaching MCP/LSP (#232)
- W0001 (unused binding) no longer false-positives on bindings referenced only via string interpolation (#196), or only inside list/map literals (#233) — the old warnings carried a `_name` fix_code that would have broken the program
- Float literals with underscore grouping (`1_000.5`) emit structured **E0003** "Invalid number literal" with a fix_code stripping the underscores, instead of crashing the whole compile (#197); E0003 is now an emitted code (spec §7 updated; E0013 stays reserved)
- Dropped the unused `nimble_parsec` dependency — the lexer is, and always was, hand-written binary matching (#228)

### Examples

- All sixteen examples now check **diagnostic-clean**, enforced by a new test guard over `examples/**/*.skein` (#199)
- `semantic_search` performs a real RAG flow (stores the vector, grounds the answer in retrieved context); `refund_agent`/`incident_triage` decide phases by exact match on the LLM's one-word reply, so Denied/Failed and Escalate/Ignore are reachable and negated wordings can't mis-route; `skein_assistant` actually remembers conversation context (history fed into the prompt and appended); `stdlib_demo` tours List/Map/Option/Result and `word_count` counts words; `market_research/service` drops its unused `tool.use` declarations (#199)

### Spec & Docs

- Spec §7's E0002 row covers all three lexer emissions (unterminated string, expression in interpolation, unterminated interpolation); the spec banner reads **Version 1.0** for the frozen spec (#224)
- Runtime docs show the real API shapes: `get_state` starts `%{}`, events are keyed `:event`, `Store`/`StoreEcto.query` take filter maps and return bare lists (#223)
- README's flagship capability block compiles (unimplemented `methods:` removed) and the demo transcript uses `claude-opus-4-8` (#225)
- Compiler pages document the real generated surface (`__handler_N__` + `__handlers__/0` shape, queue namespace, actual parser messages, five analyzer passes) without the NimbleParsec myth (#226, #228)
- Language pages match the implementation: `Skein.CLI.compile/1`'s 3-tuple, test blocks live in modules, the W0004 value-level exhaustiveness warning, supervisor metadata semantics, float/int division dispatch, and a diagnostic-clean pubsub example (#227)
- Meta-docs caught up with the release: roadmap pages regenerated from `docs/ROADMAP.md`, the installer and auto-tagging marked shipped, ARCHITECTURE gains the Bedrock backend and the Linux aarch64 target, CONTRIBUTING/CLAUDE.md milestone lists synced, and the v1.0.0-rc milestone closed in `milestones.json` (#200)
- STABILITY's trace-export sentence reads as English again, in both copies (#229)

### Testing

- New guard: every example must compile with zero errors **and zero warnings**
- Example handler tests resolve handlers by route from `__handlers__/0` metadata instead of brittle positional `__handler_N__` names

## v1.0.0-rc.1 (2026-06-12)

The **first 1.0 release candidate**. The `/release-readiness` audit adversarially swept every docs page, spec section, and example against the implementation; both resulting milestones of findings — the readiness pass (#182–#195) and the v1.0.0-rc burndown (#205–#220) — are fixed. The language surface, the frozen spec, and the documentation now describe the same system.

### Language & Compiler

- List literal expressions compile: `[1, 2]`, `[]`, nested lists, and literals as call arguments — previously every list literal crashed codegen with a raw `FunctionClauseError` that escaped into the MCP/LSP diagnostic paths (#205)
- Pipe expressions compile per spec §4 rule 8: the analyzer and codegen both desugar `x |> f(args)` into `f(x, args)`, so pipes into local functions, stdlib calls, and chains all work end-to-end (#206)
- `queue.publish` is wired end-to-end (analyzer, codegen, scoped runtime capability checks)
- `llm.stream` accepts an optional `on_chunk` function-reference callback receiving `String` chunks
- Effect calls are arity-checked against their documented parameter lists (E0020), including inside agent handler bodies, which previously skipped inference entirely
- `transition()` and `stop()` outside agent handlers are structured compile errors (E0033, new E0036)
- String interpolation rejects `${expr}` with a clear structured error and a bind-it-first fix hint — the supported surface is `${ident}` with optional dot access (#209)
- Removed the uncallable `Map.get!` from the spec and stdlib reference; the fallback-lookup pattern is `Option.unwrap(Map.get(m, key), default)` (#208)
- Stdlib/spec alignment: `Instant.diff` returns a `Duration`, `Option.unwrap`/`Result.unwrap` are the non-raising two-arity forms, `process.spawn`'s named parameter is `task:`

### Runtime

- A duplicate `idempotent()` key in a schedule handler now skips silently as documented, instead of crashing the Schedule GenServer and dropping every schedule registration in the node (#207)

### CLI

- `skein.toml` parsing tolerates unknown keys, value forms, and table forms wherever they appear — the STABILITY.md forward-compatibility promise ("unknown keys are never errors") now holds, so config written for future 1.x versions parses on 1.0; parse errors remain for the known `[llm]` profile keys only (#220)
- `mix skein.*` aliases route through the CLI dispatcher: real error/warning output and non-zero exit codes on failure (#198)

### Spec & Docs

- Spec corrections to match the implementation: §6.5 `tool.list`/`tool.schema` and §6.11 `timer.*`/`process.spawn` return Result-wrapped values (#216, #217); the four `*.parse` signatures use `String` error sides instead of the never-defined `ParseError` (#218); §2.3's keyword list, the §7 error-code registry (now with a severity column), and §2.6's interpolation grammar are accurate; in-agent `resume()` removed (resume is the host-side `Agent.resume/2`)
- Every docs-site page audited and corrected against the implementation: agents.md documents the real state semantics (agent data flows through `memory.kv`; all examples compile-verified) (#210); supervisors are compile-time declarations emitting `__supervisors__/0` metadata for the host (#211); the stdlib reference's examples compile and their shown outputs are true (#212); compiler pages use the real APIs and call forms (#213, #214); ARCHITECTURE.md shows the actual supervision tree and drops the unimplemented checkpointing claim (#219)
- The stability policy no longer designates the unshipped `trace export` command as the trace interchange form (#215)

### CI & Tooling

- On-demand **Release Readiness** workflow plus the `/release-readiness` Claude Code dynamic workflow: the full pre-release pass (gates, toolchain e2e, adversarially verified docs/spec/example sweep) without tagging or publishing
- Release gates are prerelease-safe, so `-rc.N` versions flow through the same tag-and-build automation
- New **v1.0.0-rc Release** milestone (this candidate); the **v1.0.0 Release** milestone is re-pointed at the GA gate

## v0.3.0 (2026-06-11)

The **v1.0.0 Release milestone is complete** — this release packages every item that gated 1.0: the spec freeze, match guards, a production embeddings path, runtime reliability fixes, and the written stability policy — plus an Amazon Bedrock LLM backend. The release train continues to a 1.0 release candidate from here.

### Language & Compiler

- **Spec freeze for 1.0** (#155): every "Planned" annotation resolved — timer task bodies implemented (below); tuple destructuring removed from the grammar (typed records remain the way to bundle values; revisit in a 1.x revision); the planned-testing block (`Agent.run_sync()`, stub declarations, `agent.events`/`agent.final_phase`, anonymous fns) removed, returning in a 1.x revision with its own design pass; the §8.5 scenario example now asserts on its `given` binding instead of carrying a placeholder
- Guard expressions in match arms: `pattern if expr -> body` with contextual `if`; guard-safe expression subset enforced as the new `E0027`, non-Bool guards are `E0020`, and guarded arms no longer count toward exhaustiveness (#147)

### Runtime

- Timer task bodies (#155, spec §6.11): `timer.after(delay, "task", &fn)` / `timer.interval(every, "task", &fn)` run the referenced zero-parameter fn inside a supervised task on each fire (crash-isolated, like `process.spawn` bodies); named no-ops remain the no-`work` behavior; `timer.*` now supports named arguments (`delay_ms`/`every_ms`, `task`, optional trailing `work`)
- **Removed** the deprecated `Skein.Runtime.EventLog` facade (superseded by `Skein.Runtime.EventStore` since the unified event store shipped); compiled code already called EventStore directly — external callers should use `EventStore.log/4`, `EventStore.query/1`, and `EventStore.clear/0` (#156)
- `llm.json[T]` results are usable from compiled code: schema-declared keys atomize at the decode boundary (nested objects, arrays, enum-variant `oneOf` branches; `Map[K, V]` keys stay strings), fixing the runtime crash on field access like spec §8.4's `d.action` (#154)
- **Amazon Bedrock LLM backend** (#173): `Skein.Runtime.Llm.BedrockBackend` serves `llm.chat`/`llm.json`/`llm.stream` through the Bedrock Converse API (one wire shape across Bedrock-hosted model families) and `llm.embed` through InvokeModel for Titan/Cohere embedding models. Requests are SigV4-signed; credentials resolve from backend config, then the standard AWS env vars. Capability declarations keep the canonical model name and `model_map` remaps to the Bedrock model ID or inference profile. `skein.toml` accepts `backend = "bedrock"` with `region` and optional `base_url` for VPC endpoints
- `llm.embed` is production-ready through the OpenAI-compatible backend's `/embeddings` endpoint (Voyage AI in production, local embedding models in dev, selected per environment in `skein.toml`); embed trace spans now record `backend`/`base_url` (#146)
- Queue and topic handlers from compiled modules are subscribed at server startup, so `queue.publish`/`topic.publish` reach declared handlers in a running service (#121)
- All named runtime ETS tables are owned by the supervised `Skein.Runtime.EtsTables` process instead of whichever process touched them first, eliminating mid-run table loss (#118)

### CLI

- `skein new <dir> --backend anthropic|openai_compatible|test|bedrock` (default: `anthropic`) selects the `[llm]` profile written to the scaffolded `skein.toml`, so projects targeting a local OpenAI-compatible server, the deterministic test backend, or Bedrock start runnable without hand-editing config; help text and zsh completions cover the flag

### Documentation

- `docs/STABILITY.md`: the versioning and stability policy for 1.0 — stability classes for every public surface (language, error codes, metadata contracts, EventStore schema, `skein.toml`, schema derivation), release cadence, spec versioning, and the deprecation policy; linked from the README, CONTRIBUTING, and the docs site (#157)

### Editor & Tooling

- LSP annotation completions offer exactly the implemented spec §4.2 set (`@one_of` added; unimplemented `@pattern`/`@optional`/`@deprecated` removed) (#156)
- VS Code extension 0.1.4: the Skein logo is the file icon for `.skein` files under icon themes that support language icons (#162)

## v0.2.0 (2026-06-11)

The **Beta Release milestone is complete** — replay-driven testing, scope-enforced capabilities, local-model development, and editor quickfixes — plus the public-repo essentials (license, security policy, one-line installer) and a string-interpolation correctness fix.

### Language & Compiler

- **String interpolation coerces values to their text form** (#114) — `"value: ${n}"` with an Int now renders decimal digits instead of inserting the raw codepoint byte into the binary (`42` → `"42"`, not `"*"`). Non-String interpolated values coerce through a runtime to-string helper.
- **Scoped capability labels** (#69, #57) — for `memory.kv`, `event.log`, `process.spawn`, and `timer`, the capability parameter names a scope label (namespace/stream/pool/group) that the compiler threads into runtime calls; call sites are unchanged. Declaring the same scoped capability twice in a module or agent is the new structured **E0017**, and an agent's label overrides its module's inside the agent (spec §3.2). At runtime, calls outside the declared label are denied — parameterless declarations stay presence-only — and labels are recorded on trace spans (`pool:`, `group:`) and stored events (`stream:`). Spec §6.11 now documents the `process.spawn`/`timer` surface.
- **Enum value-level exhaustiveness warning** (#76) — new **W0004** fires when a variant arm matches on literal field values and no wildcard or bindings-only arm covers that variant. Enum-typed function parameters now reach exhaustiveness checking at all (previously skipped entirely), and dotted variant patterns (`Event.Charge(n)`) count as coverage.

### Runtime

- **Replay backend injection** (#73) — `Replay.with_replay/2` now actually intercepts LLM, HTTP, and tool-call effects, serving recorded responses with **zero live calls**. Recorded events are validated against the live call (model, method, URL, tool name) so out-of-sequence replays produce clear errors instead of wrong answers, and an exhausted trace is an error — never a fallback live call. LLM/HTTP/tool spans now record full response payloads, so live traces are replayable; record → JSON export → replay round-trips are proven end-to-end.
- **`process.spawn` task bodies** (#74) — `process.spawn("name", &some_fn)` runs the referenced zero-parameter local fn inside the supervised task; crashes stay isolated by the supervisor. `work` is the first optional effect parameter (trailing optionals can be omitted). Timer task bodies remain Planned.
- **Local LLM backends for dev** (#107) — the new OpenAI-compatible backend speaks `POST {base_url}/chat/completions` (Ollama, LM Studio, llama.cpp, vLLM, …). `[llm]` and `[env.<name>.llm]` profiles in `skein.toml` select the backend per environment and remap capability model names via `model_map` — source and capability declarations never change between environments. `skein run`/`skein test` resolve `--env`/`SKEIN_ENV`; LLM spans record `backend` and `base_url`; a down server is a structured `LlmError` naming the base URL. Docs: the new runtime/local-models page.

### Editor & Tooling

- **LSP code actions from structured errors** (#108) — diagnostics now carry `code`/`fix_hint`/`fix_code`, and quickfixes apply them in the editor: insert a missing token (E0001), add a missing capability line (E0012), delete an unused capability (W0002), rename an unused binding to `_name` (W0001).

### Distribution & Repo

- **One-line installer** — `curl -fsSL https://kormie.github.io/Skein/install.sh | sh`: platform detection, sha256 verification against the release `checksums.txt`, installs to `~/.local/bin`; `SKEIN_VERSION` pins a release and `SKEIN_BIN_DIR` overrides the destination.
- **MIT license, code of conduct, and security policy** are in place for public consumption.
- The post-MVP backlog is fully scoped into issues and milestones (#78), and the CI session-start hook tolerates a flaky hex.pm proxy.

### Testing

- Suite grew from 1,651 tests + 198 properties to **1,774 tests + 202 properties** at the beta milestone's close, including properties for replay sequencing, scoped-label permit/deny, and W0004 coverage; the interpolation fix added further coercion tests on top.

## v0.1.7 (2026-06-11)

The **Alpha Release milestone is complete** — this release packages everything that gated taking the repo public: the last spec-vs-implementation gaps in the language, runtime completeness for schedules and agent events, and a first-five-minutes DX pass across the CLI, test runner, and MCP server.

### Language & Compiler

- **Agents nest inside modules** (#63) — `module RefundService { agent RefundAgent { ... } }` compiles to its own BEAM module (`Skein.Agent.RefundService.RefundAgent`). The nested agent sees the module's `type` declarations (so `llm.json[Decision]` works in phase handlers — the derived JSON Schema verifiably reaches the LLM request, #70) and module-level capabilities apply to it. Agents never declare their own `type` blocks; nesting is the route (spec §3.7). The compiler now emits one BEAM module per construct in a file, and `skein build` writes each. `examples/market_research/single_file.skein` ships the single-file shape alongside the two-file one.
- **Enum variant construction completeness** (#96) — zero-field variants construct in expression position (`Status.Active`, bare `Active`, and `Status.Active()` all lower to `:active`, matching patterns). Unknown variants, wrong constructor arity, and wrong argument types are structured E0010/E0020 errors with closest-name fixes — no `core_lint` crashes remain.
- **Structured assertion failures** (#105) — a failing `assert` raises `Skein.Runtime.AssertionError` carrying the operator, both inspected operands, the rendered expression, and the assert's `file:line`; `skein test` FAIL lines print all of it. Scenario and golden tests inherit the behavior.
- **Capability checks cover test blocks** (#104) — `test`/`scenario`/`golden` bodies are now part of E0012 coverage and capability-usage accounting, so the fresh scaffold no longer warns on its own `tool.use` and missing capabilities in tests fail at compile time.
- **Effect error types are language surface** — `HttpError`, `StoreError`, `NotFound`, `LlmError`, and the other spec §6 types are known type names (`Result[String, HttpError]` was a false E0024); `store.<table>` usage now counts toward unused-capability analysis.

### Runtime

- **Schedule handlers auto-fire** (#71) — full 5-field cron matching (`*`, `n`, `a-b`, `*/n`, lists; weekday 0/7 = Sunday; standard DOM/DOW OR rule) on a configurable 1s tick, deduped to once per cron minute. Invalid cron expressions are rejected at registration. `skein run` services register schedule handlers at startup; `trigger/1` and a deterministic `tick_at/1` remain for tests.
- **Agent `emit` events persist** (#72) — events flush to the EventStore as `:user_event` records (tagged agent/instance/phase) after each handler completes and *before* the result is acted on, so events emitted ahead of a crash survive and `EventStore.query/1` sees them.

### CLI & Tooling

- **`skein new` initializes git** (#106) — cargo-style: `git init` by default (never nested inside an existing work tree; `--no-git` to skip; missing git doesn't fail the scaffold) and a baseline `.gitignore` always written.
- **`skein completions zsh`** (#101) — tab-completion for every subcommand, flag, `.skein`/directory positionals, and `trace --kind` span kinds, drift-tested against the help text. Install snippet in the README.
- **MCP `skein_compile_check` matches `skein test`** (#109) — warnings are included (new `Compiler.check_file/1` API), project mode checks `src/` and `test/`, and `ok` stays errors-only.

### Spec & Docs

- **Every spec section 8 example compiles with zero diagnostics** (#77), enforced by `spec_examples_test.exs` at full-compile strength. The sweep fixed real bugs in 8.4's phase machine (undeclared `Analyze -> Failed` transition, missing `Done` handler). Tuple destructuring is explicitly annotated Planned. Spec 8.4 now shows the nested-agent shape.

### Testing

- Suite grew from 1,547 tests + 195 properties to **1,651 tests + 198 properties**, including properties for cron firing counts and agent event flushing.

## v0.1.6 (2026-06-10)

Named arguments land in the language, and the project itself gets release and triage automation: green version-bump merges now tag and publish on their own, and issues/milestones are managed as code.

### Language & Compiler

- **Named arguments in calls** (#56) — `f(name: value)`, with named arguments allowed in any order after any positional ones: `describe(suffix: "three", name: "widget")`, `llm.chat(model: "claude-opus-4-8", system: "...", input: question)`. The analyzer validates names against the callee's declared parameters — same-module/agent functions plus the documented effect signatures (`llm.*`, `http.*`, `memory.*`, `topic.publish`, `trace.annotate`, `process.spawn`, `event.log`) — and rewrites every call into positional order at compile time, so there is no runtime cost. Misuse is the new structured `E0026` error family: unknown names (the `fix_hint` lists valid ones), duplicates, a positional argument after a named one, parameters filled twice, missing parameters, and callees without a known signature. The spec grammar, section 8 examples, language docs, and agent primer all teach the form.

### CI & Release

- **Releases are "merge one PR"** (#100) — merging a green version-bump PR to `main` now auto-tags `v<version>` and publishes the four-target binaries, the VS Code extension, a per-release docs snapshot, and the `llms*.txt` files. No manual tag step. Release runs only trigger from `main`; superseded PR runs auto-cancel while `main`/release builds never do. README gained build/release badges.
- **`bump-version` repo skill** — preflights the exact gates the release workflow enforces (version match across `mix.exs` files, dated changelog section, doc version banners) before the release PR is opened.

### Project & Triage

- **Issues and milestones as code** — bug/feature/chore issue forms auto-label `type/*` and `status/triage`; milestones are defined in `.github/milestones.json` and synced by workflow (Alpha Release = the public-repo gate, Beta Release = post-alpha hardening). `CONTRIBUTING.md` documents the triage flow and label glossary; PRs get a template.
- v0.1.5 field-testing feedback triaged into the roadmap (#101, #104–#109); removed a legacy hooks archive.

### Testing

- Fixed a flaky analyzer property test (`uniq_list_of` exhausting its retry budget on small candidate spaces).

## v0.1.5 (2026-06-10)

Cross-module tools work end-to-end, and the toolchain meets AI agents halfway: `skein new` scaffolds agent context, `skein mcp` serves the spec and compile checks over MCP.

### Language & Compiler

- **Cross-module `tool.call` works end-to-end** — tools are the one cross-module seam (spec §3.1), and the whole chain now functions: each tool's `implement` block compiles to a callable entry point (`__tool_impl_N__/1`, named in `__tools__/0` metadata), and `skein build` / `skein test` / `skein run` register every declared tool at module load. `examples/market_research`'s agent→service call — previously a guaranteed runtime tool-not-found — now executes.
- **Result and enum variant construction in expression position** — `Ok(x)`, `Err(e)`, `Event.Charge(n)`, and the spec §8.4 `ErrName.from(cause)` error conversion now compile (implement blocks use all four). `Err` patterns lower to `:error`, so pattern matching, construction, and the runtime's `{:ok, _} | {:error, _}` convention finally agree.
- **E0016: cross-module function calls are rejected at compile time** — functions are module-private; a qualified call like `Hello.greet(...)` from another module is now a structured error whose fix points at the tool seam. Stdlib calls, enum variant constructors, and declared tool error names are exempt.
- **Prefix unary minus** — `-x` parses, type-checks (Int→Int, Float→Float), and compiles.
- **Targeted parser errors for known names missing their token** — e.g. a tool `description` without its `:` now says `Missing ':' after 'description'` with the token as `fix_code`, instead of a generic unexpected-token error.

### CLI

- **`skein test` is a two-phase runner** — every file (`src/` before `test/`) is compiled and loaded before any test runs, so tests in `test/` can exercise tools declared in `src/`. Previously test files ran immediately after compiling, before the modules they depended on existed.
- **`skein new` scaffolds tests that actually test** — `src/main.skein` ships a co-located `test` block plus a `{Module}.Greet` tool, and `test/main_test.skein` exercises that tool through `tool.call(...)!`. The old scaffold duplicated the function under test, so breaking `src/` left the test green; now it turns both tests red.
- **`skein new` scaffolds agent context** — generates `AGENTS.md` with a compact Skein primer plus a `CLAUDE.md` pointer (`--no-agents` to skip); `skein agents` (re)generates the marker-delimited block in place without touching user content.
- **`skein mcp`** — an MCP server (JSON-RPC 2.0 over stdio) exposing `skein_spec_lookup`, `skein_docs_search`, and `skein_compile_check` (structured JSON errors with `fix_hint`/`fix_code`), so coding agents can look up the language and check sources without a checkout.

### Runtime

- **`http.post` / `put` / `patch` accept map bodies** — JSON-encoded automatically, matching the spec §8.4 implement pattern (`http.post(url, { customer: id })`), which previously crashed on a binary guard before the capability check.
- **Tool registry hardening** — registration from compiled metadata is idempotent, string input keys normalize to the declared atom fields, and non-map input against a schema with required fields is a validation error instead of a crash.

### Testing

- **Examples are executed, not just compiled** — the suite drives the `market_research` cross-module path end-to-end (registration → implement execution → agent suspend flow, fully offline via deterministic capability denial), so a registration regression turns CI red instead of failing in user demos.

### Spec & Docs

- **Module boundaries documented** (§3.1): tools are the only cross-module mechanism; §8.5 shows the co-located test pattern. The docs site covers tool registration, the new scaffold, and registering the MCP server with Claude Code and Cursor.

### CI

- **Node 24-ready GitHub Actions** — every workflow action bumped to its latest major (`checkout` v6, `setup-node` v6, `cache` v5, `upload-artifact` v7, `download-artifact` v8, `upload-pages-artifact` v5, `deploy-pages` v5, `action-gh-release` v3) ahead of GitHub forcing actions onto the Node 24 runtime on 2026-06-16. The release job's artifact-name -> file-path mapping is unchanged across the artifact-action majors.

### VS Code Extension (0.1.3)

- **Bundled with esbuild** — `src/extension.ts` is now compiled to a single `out/extension.js` (with `vscode-languageclient` inlined), so the `.vsix` no longer ships `node_modules`: 9 files / ~120 KB instead of 211 files, with faster activation. `tsc` remains as a typecheck-only `npm run check`.

## v0.1.4 (2026-06-10)

Fixes from v0.1.3 field testing.

### CLI

- **`skein new my-app` generates a valid module name** — hyphens (or anything else that isn't a letter/digit/underscore) in the project directory name produced `module Skein-tests {`, which doesn't compile. Names are now sanitized (`skein-tests` -> `SkeinTests`) and prefixed with `Skein` when they don't start with a letter.
- **Ctrl+C exits cleanly** — long-running commands (`skein lsp`, `skein run`) no longer drop into the BEAM `BREAK:` menu on Ctrl+C (`+Bd` in vm.args).

### CI

- **Prebuilt VS Code extension** — CI packages `skein-vscode.vsix` and attaches it to releases, so installing the extension is a download + `code --install-extension` instead of a local npm build.

### VS Code Extension (0.1.2)

- **The packaged extension actually loads** — `.vscodeignore` excluded `node_modules`, so the `.vsix` shipped without `vscode-languageclient`; the extension module failed to load, which broke activation, the palette commands ("command 'skein.restartServer' not found"), and the language client. Production dependencies are now packaged.
- **Supervised language server** — the GenLSP process tree (buffer, assigns, task supervisor, server) now runs under a `:one_for_all` supervisor, so a crash in a handler restarts the server instead of killing the whole VM.

## v0.1.3 (2026-06-10)

First-run UX release: fixes for the CLI paper cuts hit in real first-use sessions, plus `skein lsp` so editor support works with just the standalone binary.

### CLI

- **`skein lsp`** — the standalone binary now embeds the language server (stdio transport). The VS Code extension no longer needs an Elixir checkout.
- **Errors name the file** — compiler errors print `src/main.skein:3:` instead of `unknown:3:`, and CLI output includes each error's `fix_hint`.
- **Readable file errors** — `File not found: …` and `… is a directory — pass a .skein file, or use 'skein build …'` instead of raw `:enoent` / `:eisdir`.
- **`skein build` / `skein test` / `skein run` default to the current directory** — matching the README that `skein new` generates.
- **Unknown flags are rejected** — `skein build -v .` now errors with `Unknown option: -v` instead of treating `-v` as the project directory.
- **`skein build` prints the actual compile errors** for failing files (with hints), not just the file name.
- **`skein test` reports files that fail to compile** — previously a broken file was silently skipped and the run reported `0 passed, 0 failed`. Compile failures are now printed and fail the run.
- **Stray-source hint** — when `src/` has no sources but `.skein` files sit in the project root, the error says so and points at `skein compile <file>`.

### Compiler

- **Targeted hints for habits from other languages** — `;` explains that Skein has no semicolons; `return` explains that a function returns the value of its last expression.

### CI

- **Lighter PR binary builds** — pull requests build only the native Linux target (release-assembly smoke test) and skip artifact uploads; docs-only PRs skip the job entirely. The full four-target matrix still runs on `main` pushes and `v*` tags.

### VS Code Extension (0.1.1)

- **Command palette entries actually appear** — `Skein: Restart Language Server` and `Skein: Show Language Server Output` were registered but never declared in the manifest. They also work (with a warning) when the server is disabled.
- **Standalone-binary language server** — the extension launches `skein lsp` by default and only uses `mix skein.lsp` inside a Skein compiler checkout. New settings: `skein.lsp.serverCommand` (`auto`/`skein`/`mix`) and `skein.lsp.skeinPath`.

## v0.1.2 (2026-06-10)

Hardening release: full codebase audit resolution plus demo-readiness fixes across the compiler, runtime, examples, and docs.

### Compiler

- **String-literal match patterns** — `match s { "approve" -> ... }` previously crashed the BEAM compiler (`core_to_ssa` on OTP 28). String patterns now compile to proper Core Erlang binary patterns, and matches without a catch-all arm get an explicit `case_clause` failure clause.
- **`method!(args)` / `method?(args)` parsing** — the bang/question mark now binds to the call result, so `store.users.get!(id)` parses as unwrap-of-call. Previously every `.get!(...)` form in the docs produced a mangled parse.
- **Agent `state.field` access** — works in nested expression positions (let values, call arguments, match subjects), not just at the top level of a phase handler.
- **`store.<table>.get!` / `put!`** — let-it-crash store accessors, in the analyzer, codegen, and runtime (`Store.get!/3`, `Store.put!/3`).
- **Capability rename** — queue handlers require `queue.consume` and schedule handlers `schedule.trigger` (aligned with the spec). Declaring the old `queue.in` / `schedule.in` produces a targeted rename hint on E0012.
- **`fix_code` everywhere** — all parser, lexer, and analyzer errors now carry machine-applicable `fix_code` (audit follow-up).

### Runtime

- **Audit resolutions (2026-06-09)** — atom-exhaustion and ETS race fixes, supervised GenServer startup, HTTP method whitelisting, size-bounded EventStore, query filter validation, CLI structured errors. See `docs/AUDIT_2026-06-09.md`.
- **`process.spawn("name")` no longer crashes** — compiled task-name spawns run as supervised, traced no-op tasks (task bodies are a planned extension).
- **Anthropic backend honesty** — removed the silent `gpt-*` → Claude model rewrite; the requested model is passed through unchanged. Replaced the deprecated default model with current model IDs.
- **Timer hardening** — `Timer.reset_all/0` no longer stops the supervised GenServer.

### Examples & Docs

- `examples/README.md` — a guided index of all fourteen examples with run instructions.
- All examples use current Anthropic model IDs (`claude-opus-4-8`); `semantic_search` documents that `llm.embed` needs an embeddings-capable backend.
- README flagship agent example rewritten to code that compiles as-is (and is kept compiling by tests for the constructs it uses).
- Install instructions point at GitHub Releases (binaries are published automatically on `v*` tags).
- `docs/ROADMAP.md` rewritten against a source-verified status pass; the docs site roadmap matches.
- Docs-site freshness pass: current model IDs, capability names, test counts, and the four-app umbrella layout.

### Test Suite

- **1,413 tests + 189 property-based tests**, 0 failures (up from 1,343 + 182). CI enforces format, `--warnings-as-errors`, and the full suite.

## v0.1.1 (2026-02-16)

### Features
- **Real type inference** — field access on typed records now resolves types; `user.email + 42` correctly produces type errors. Pattern bindings extract inner types from Result/enum variants.
- **Schema derivation** — nested user types generate fully resolved JSON Schema. Enum variants produce `oneOf` schemas. `Map[K,V]` generates `additionalProperties`.
- **Capability enforcement** — all 6 effect subsystems (HTTP, store, memory, LLM, tool, topic) now check capabilities at runtime.
- **Production LLM backend** — Anthropic integration with `llm.chat`, `llm.json`, `llm.stream`. Token-level usage tracking. Anti-corruption layer for provider-agnostic response format.
- **Enriched traces** — every effect call produces structured trace spans with timing, outcome, and token usage.
- **Persistent EventStore** — SQLite backend for events (opt-in, ETS remains default).
- **Replay engine** — recorded response injection for deterministic golden tests.
- **Agent memory isolation** — instance-scoped memory prevents concurrent agents from overwriting each other.
- **Tool input validation** — tool calls validated against declared schemas.
- **Error context enrichment** — structured error contexts with source locations.
- **Source text wiring** — `compile_file`/`compile_string` thread source text through for better error reporting.
- **Linux ARM64 builds** — `aarch64` added to distribution targets.

### Fixes
- Float division codegen generates correct Core Erlang
- Contextual keywords (`input`, `from`, `trace`) no longer reserved — usable as variable names
- Multiple `emit` in a single handler now collects all events (previously only the last was kept)
- Capability params codegen handles `ToolRef` and `Identifier` nodes
- Compiler test suite cross-app dependency resolved (181 failures fixed)

### Docs & Spec
- Spec sections 8.2–8.5 rewritten to use implemented syntax
- Landing page, quickstart, and overview rewritten for binary distribution
- Prebuilt binary install instructions added to README
- Comprehensive coverage for Tier 2 features in docs and tests

### Examples
- `market_research_agent.skein` — 5-phase competitive analysis agent with gather↔analyze loop
- `skein_assistant.skein` — stateful conversational agent for Skein code help

### Test Suite
- **1,316 tests + 182 property-based tests**, 0 failures (up from 1,176 + 182 in v0.1.0)

## v0.1.0

Initial release. Full compilation pipeline, 12 language constructs, stdlib, CLI, LSP, docs site.
