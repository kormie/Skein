---
title: Testing
description: Built-in test constructs in the Skein language for inline testing of modules.
---

## Overview

Skein has built-in test declarations that live alongside the code they test. Tests are compiled into the module as executable functions and can be run via the CLI.

## Test Declarations

Use the `test` keyword inside a module to declare a test:

```skein
module Math {
  fn add(a: Int, b: Int) -> Int { a + b }
  fn double(x: Int) -> Int { x * 2 }

  test "add returns correct sum" {
    assert add(2, 3) == 5
    assert add(0, 0) == 0
    assert add(-1, 1) == 0
  }

  test "double works" {
    assert double(1) == 2
    assert double(0) == 0
  }
}
```

### Syntax

```
test "<description>" {
  <body>
}
```

The body can contain any expression, including `let` bindings, `match` expressions, function calls, and `assert` statements.

## Assert

The `assert` keyword evaluates an expression and raises a structured `Skein.Runtime.AssertionError` if the result is not `true`:

```skein
assert add(2, 3) == 5     -- passes: 2 + 3 == 5 is true
assert add(2, 3) == 99    -- fails: raises Skein.Runtime.AssertionError
```

The error carries the comparison operator and both operand values (`op`, `left`, `right`), the rendered source expression (`expr`), and the assert's source location (`file`, `line`) — so failures report expected vs actual instead of a bare "Assertion failed".

Assert takes any expression that gives a `Bool`. A value of another type is a compile error (E0020):

```skein
test "comparison operators" {
  assert 5 > 3
  assert 1 == 1
  assert 10 != 5
}
```

What stands behind `assert` is a `Bool`. `assert Int.parse("5")` is an error (E0020), because a `Result` is neither true nor false.

A comparison without `assert` checks nothing. It is a compile error (E0053), because the test would pass whatever the comparison gives. A `Result` on a line of its own is one too, because the test would pass with an `Err`:

```skein
store.orders.put(order)!          -- an Err fails the test
let _ = store.orders.delete(id)   -- here an Err is fine
```

## How Tests Compile

Each `test` declaration compiles to:

1. A **test function** `__test_N__/0` that executes the body and returns `:ok` on success (or raises on assertion failure)
2. An entry in the **test metadata** function `__tests__/0`

```elixir
mod.__tests__()
#=> [
#   %{description: "add returns correct sum", fn: :__test_0__, kind: :test},
#   %{description: "double works", fn: :__test_1__, kind: :test}
# ]

mod.__test_0__()
#=> :ok  (or raises Skein.Runtime.AssertionError)
```

## Running Tests

### Project-Wide

```bash
# Discover and run all tests across src/ and test/ directories
skein test my_project

# Or via Mix:
mix skein.test my_project
```

(`mix skein.compile` only compiles a file — it never runs tests.)

The test runner:
1. Finds the `.skein` files in `src/` and `test/`
2. Compiles and loads all of them, `src/` first, so a test can call the tools of every module. A file that does not compile, or that [disagrees with an earlier one](/Skein/language/modules-and-functions/), is reported and left out, and the others go on
3. Runs the tests that `__tests__/0` of each module lists, one after the other
4. Reports the totals

```
Tests: 4 passed, 1 failed (5 total)
  FAIL: wrong assertion (/home/you/math/src/math.skein:12) — Assertion failed: add(2, 2) == 5
            left:  4
            right: 5
```

Passing tests print no per-test lines; failures go to stderr with their
error, and a failed `assert` with its line too. Files that fail to compile are listed as
`N file(s) failed to compile and were not tested:` followed by their
diagnostics, and the exit code is non-zero when anything failed.

### Programmatically

```elixir
# Single file
{:ok, mod, _warnings} = Skein.CLI.compile(["path/to/module.skein"])
{:ok, results} = Skein.CLI.test(["path/to/module.skein"])

results.total   #=> 2
results.passed  #=> 2
results.failed  #=> 0

# Project-wide
{:ok, results} = Skein.CLI.test_all(["my_project"])

results.total           #=> 5
results.passed          #=> 4
results.failed          #=> 1
results.files           #=> 3
results.compile_errors  #=> 0
```

## Tests Coexist with Code

Tests are regular module declarations. They can be mixed freely with functions, types, capabilities, and handlers:

```skein
module UserService {
  type User {
    name: String
    email: Email
  }

  fn format_name(first: String, last: String) -> String {
    "${first} ${last}"
  }

  test "format_name joins names" {
    assert format_name("Jane", "Doe") == "Jane Doe"
  }
}
```

## Scenario Tests

A `test` is for pure code. A `scenario` is for code that reaches the outside world: a server, a model, the clock. It says what stands in for that world, so the test needs no network and gives the same result every time.

```skein
module Weather {
  capability http.out("weather.example")

  fn advice(city: String) -> String {
    match http.get("https://weather.example/rain/${city}") {
      Ok(_) -> "Take an umbrella"
      Err(_) -> "Look out of the window"
    }
  }

  scenario "it rains in Bergen" {
    capability http.out("weather.example") {
      implement(req: HttpRequest) -> Result[HttpResponse, HttpError] {
        Ok(HttpResponse { status: 200, body: {}, headers: {} })
      }
    }
    expect { assert advice("Bergen") == "Take an umbrella" }
  }

  scenario "the weather service does not answer" {
    capability http.out("weather.example") {
      implement(req: HttpRequest) -> Result[HttpResponse, HttpError] { Err(HttpError.Timeout) }
    }
    expect { assert advice("Bergen") == "Look out of the window" }
  }
}
```

The `implement` block is the *stand-in*. The program runs as it is, and only the call to `weather.example` gets its answer from the stand-in. The second scenario tests what your users see when the service is down, which is hard to try against a real one.

Four capabilities take a stand-in:

| Capability | The stand-in |
|------------|--------------|
| `http.out("host")` | `implement(req: HttpRequest) -> Result[HttpResponse, HttpError]` |
| `model("provider", "model")` | `implement(req: LlmRequest) -> Result[LlmResponse, LlmError]` |
| `uuid` | `implement() -> Uuid` |
| `instant` | `implement() -> Instant` |

A stand-in answers for the host or model that it names. For several, write one for each: the compiler tells you which one you forgot (E0028). A stand-in that no call uses is a compile error too (E0052), so a slip in the name of a host cannot hide.

`HttpRequest` has the fields `method`, `url`, `headers` and `body`. `LlmRequest` has `model`, `system` and `prompt`, and `LlmResponse` has `text`. The variants of the errors are in [section 6 of the specification](https://github.com/kormie/Skein/blob/main/docs/SKEIN_SPEC.md#6-effects-api).

Without a stand-in, `uuid` and `instant` give the same values in every run: the ids count up, and each reading of the clock is one second after the last. An HTTP call without a stand-in fails the test. So does a model call if `skein.toml` names a backend, as it does in a new project. If it names none, the answer is a fixed text. `skein test --allow-live http.out:weather.example` or `--allow-live model` lets a call through.

### Testing a tool

A tool runs with what its own *envelope* declares, `capability tool.use(T) { ... }`. A stand-in for a call that the tool makes goes in there. One that is written directly in the scenario is for the calls that the scenario and its functions make. The compiler tells you what an envelope lacks (E0028). There is an example in [Capabilities and Tools](/Skein/language/capabilities-and-effects/#capabilities-and-tools).

### Values with a name

`given` holds values that `expect` can use. It is also the place to fill a store before the test, because it runs first. Write `!` after a `put` there too, or the test runs without the record when the `put` fails:

```skein
module RefundService {
  fn calculate_refund(amount: Int, rate: Int) -> Int {
    amount * rate
  }

  scenario "high-value refund calculation" {
    given {
      amount: 50000
      rate: 2
    }

    expect {
      assert calculate_refund(amount, rate) == 100000
      assert amount > 10000
    }
  }
}
```

### Syntax

```
scenario "<description>" {
  capability <kind>(<target>) {
    implement(<params>) -> <type> { <body> }
  }
  given {
    <name>: <expr>
    ...
  }
  expect {
    assert <expr>
    ...
  }
}
```

A scenario has one `expect` block. The capabilities and `given` can be left out. It compiles to a test function just like `test`, and appears in `__tests__/0` with `kind: :scenario`.

### Agents, tasks and timers

An agent or a task that a scenario starts gets the stand-ins of the scenario. `start`, `resume` and `process.spawn` with work return when it has nothing left to do: it has ended or crashed, or the agent waits for a `resume`. So the test goes on when there is something to check. [Testing Agents](/Skein/language/agents/#testing-agents) has an example.

- **It never ends.** An agent whose phases go round in a circle fails the test after 5 seconds, and the message names it. If `--allow-live` allows `model` or `http.out`, the test waits up to 5 minutes, because a real model takes its time.
- **It calls something that the test may not call, or a false `assert` is in it.** That fails the test, as if the test had done it itself.
- **It crashes.** That does not fail the test, because a program may be made for it. `skein test` prints the crash, and the test can check what your users would see after one.
- **A timer** runs its work next to the test, when its time comes. The test does not wait for that, and nothing that goes wrong in it fails the test, also not in an agent that the timer starts or resumes. Call the function of the timer from the test instead.

When the test ends, all of them end with it.

## Golden Tests

A golden test runs your code against a recording. The service did something once, with a
real model and real data, and you were happy with it. From then on the test does the same
again and gets the recorded answers. It needs no network and no key, it costs nothing, and
it fails when the program asks for something else than it did then.

```
golden "<description>" from trace "<file>" {
  <body>
}
```

The body may call effects, as the `expect` of a `scenario` may. `<file>` is a path in the
project.

### Record, test, change

This program makes one HTTP call and one model call. Save it as `weather.skein`:

```skein
module Weather {
  capability http.in
  capability http.out("api.open-meteo.com")
  capability model("anthropic", "claude-opus-4-8")

  fn advice(latitude: String, longitude: String) -> String {
    let place = "latitude=${latitude}&longitude=${longitude}"
    let url = "https://api.open-meteo.com/v1/forecast?${place}&current=temperature_2m,rain"
    let weather = http.get(url)!
    llm.chat("claude-opus-4-8", "Say in one sentence what to wear.", weather.body)!
  }

  handler http GET "/advice/:latitude/:longitude" (req) -> {
    respond.json(200, { advice: advice(req.params.latitude, req.params.longitude) })
  }
}
```

Without a model, `skein run` answers every model call with fixed test text. To ask a real one,
put a `skein.toml` next to the program:

```toml
[llm]
backend = "anthropic"
```

Start the service with your key and send it a request:

```bash
export ANTHROPIC_API_KEY=sk-ant-...
skein run weather.skein

# in a second terminal
curl http://localhost:4000/advice/43.7/-79.4
```

```json
{"advice":"Take a warm coat and an umbrella."}
```

You like the answer, so you save that request for a test:

```bash
skein trace --golden traces/toronto.json
```

```
Saved this run to traces/toronto.json. A golden test needs 2 of its 3 events:
  2026-03-02T14:05:09.120Z [http] get https://api.open-meteo.com/v1/forecast?latitude=43.7&longitude=-79.4&current=temperature_2m,rain -> 200 ok (180.4ms)
  2026-03-02T14:05:10.532Z [llm] chat claude-opus-4-8 ok (1411.0ms)
  2026-03-02T14:05:10.533Z [handler] get /advice/43.7/-79.4 ok (1592.8ms)
The file holds prompts, answers and data as plain text. Read it before you commit it.
```

Add the test to the module. It calls the function that the request called, with the same
values, and needs no key:

```skein
  golden "what to wear in Toronto" from trace "traces/toronto.json" {
    assert advice("43.7", "-79.4") == "Take a warm coat and an umbrella."
  }
```

```bash
skein test weather.skein
```

```
Tests: 1 passed, 0 failed (1 total)
```

Now change the system prompt to `"Say in ten words what to wear."`. The recorded answer is
not an answer to that, so the test fails and says what differs:

```
Tests: 0 passed, 1 failed (1 total)
  FAIL: what to wear in Toronto — llm.chat with model 'claude-opus-4-8' has another system prompt than in the recording.
      recorded: "Say in one sentence what to wear."
      now:      "Say in ten words what to wear."
    If this is what you want, record the run again with 'skein trace --golden'.
```

If you did not mean to change what the model is asked, you have found a mistake. If you did,
send the request again, look at the new answer, and save it to the same file.

### What a golden test checks

| In the recording | What the test does with it |
|---|---|
| `http.*` | Compares the method, URL and body, and gives the recorded response |
| `llm.*` | Compares the model, system prompt and input, and gives the recorded answer |
| `tool.call` | Compares the name and input, and gives the recorded result. The tool does not run |
| `uuid.new`, `instant.now` | Gives the recorded value |
| An agent | Starts it with the recorded id. It must go through the same phases, suspend for the same reason, and end the same way |
| `process.spawn` with work | Runs the work, with the answers that it got. It must end the same way |

An agent or a task that crashed must crash again, with the same error. A tool call that
crashed in the run crashes in the test too.

A call that is not in the recording fails the test, and so does a recorded call that the
program does not make. No `Err` arm of your program can hide that. An answer that was an
error is given again as the same error.

Everything else works as in a `scenario`. The store and the memory are empty at the start, so
put there what the run found there. An answer is read by the types that the program has
now, so a test of `llm.json[T]` fails when `T` no longer fits.

### Choose what to record

A recording is one run: one HTTP request, one message of a queue or topic, one tick of a
schedule or one firing of a timer, with the agents and tasks that it started.
`skein trace --golden <file>` takes the newest run that did something a test can replay. To
take another one, name what started it (a request, a queue, a topic, a schedule or a timer),
or an agent or a task that it started:

```bash
# The newest such request
skein trace --golden traces/toronto.json --run "GET /advice/43.7/-79.4"

# The run in which this agent was started
skein trace --golden traces/refund.json --run 8e4c51b0a7d94f3e8a1b6c2d9f0e7a35
```

`skein trace --run <what>` without `--golden` shows the events of the newest run with that
name. A run that is still at work cannot be saved. As in the test, a relative path is one in
the directory of the project.

A golden test calls all that the run did. If the handler makes a call of its own, either
move it into the function that you test, or delete its event from the file.

### What is in the file

The file is a JSON array with the calls of the run, what they sent and what they got.
Nothing else of the event log is in it. It usually gets committed with the code, so **read it
first: prompts, answers and data are in it as plain text**, also the names and addresses of
your customers if the run had them. The headers that a request sends are never recorded.
A key in the URL or the body is, and so are the headers of a response.

You can edit the file, or write one:

```json
[
  {"kind": "http", "method": "get", "url": "https://api.example.com/health", "status": 200, "response_body": "fine"},
  {"kind": "llm", "method": "chat", "model": "claude-opus-4-8", "response": "All is well."}
]
```

What a test compares, such as the `system` and `input` here, can be left out. Then it is not
compared. A mistake in the name of a field or a kind fails the test, which says where it is. Two
more things to know:

- The `response` of `llm.stream` is the list of its pieces.
- `by` says which agent or task made a call, and `instance_id` says which one an event is
  about. Keep both. An event without `by` is a call of the test itself.

### Agents in a golden test

An agent gets the recorded answers too, and the test waits for it as a `scenario` does. This one
goes with
[`refund_agent.skein`](https://github.com/kormie/Skein/blob/main/examples/refund_agent.skein),
recorded after a person approved the refund:

```skein
  golden "a refund that a person approves" from trace "traces/refund.json" {
    store.tickets.put(Ticket { id: "t-1", details: "It arrived broken" })!

    let id = RefundAgent.start(ticket_id: "t-1")!
    assert RefundAgent.resume(id, Phase.Refund) == Ok(id)
  }
```

The test fails if the agent asks the model something else, takes another way through its
phases, or does not stop for the person.

An agent that a tool started is not in the test, because the tool does not run. If your code
resumes that agent, the test has nothing to resume. Test the agent on its own.

A run contains all that an agent did, also after it was resumed by a later request. The work
of a timer and the handler of a message are runs of their own. A golden test does not wait
for them and gives them no answers.

## Test Kind Field

A `scenario` and a `golden` compile to `__test_N__/0` functions too. In `__tests__/0` their `:kind` is `:scenario` and `:golden`. `skein test --json` prints it with each result.
