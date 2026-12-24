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

Assert works with any expression that returns a boolean:

```skein
test "comparison operators" {
  assert 5 > 3
  assert 1 == 1
  assert 10 != 5
}
```

## How Tests Compile

Each `test` declaration compiles to:

1. A **test function** `__test_N__/0` that executes the body and returns `:ok` on success (or raises on assertion failure)
2. An entry in the **test metadata** function `__tests__/0`

```elixir
mod.__tests__()
#=> [
#   %{description: "add returns correct sum", fn: :__test_0__},
#   %{description: "double works", fn: :__test_1__}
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
1. Walks `test/` and `src/` directories for `.skein` files
2. Compiles each file (skipping files with compile errors)
3. Discovers test declarations via `__tests__/0`
4. Runs each test function and reports aggregate results

```
Tests: 4 passed, 1 failed (5 total)
  FAIL: wrong assertion (src/math.skein:12) — Assertion failed: expected 5, got 4
```

Passing tests print no per-test lines; failures go to stderr with their
location and error, files that fail to compile are listed as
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

Scenario tests provide structured BDD-style testing with explicit `given`/`expect` blocks. The `given` block establishes variable bindings, and the `expect` block contains assertions that run with those bindings in scope.

### Syntax

```
scenario "<description>" {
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

### Example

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

The `given` variables (`amount`, `rate`) are accessible in the `expect` block. The scenario compiles to a test function just like `test` — it appears in `__tests__/0` with `kind: :scenario`.

### When to Use Scenarios

- Testing with explicit, named inputs for readability
- BDD-style specifications where setup and assertions are cleanly separated
- Anything with effects, such as calling a tool or starting an agent. An agent that a scenario starts is stopped when the scenario ends, and the scenario cannot wait for its phases. See [Testing Agents](/Skein/language/agents/#testing-agents)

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
compared. Two things to know:

- The `response` of `llm.stream` is the list of its pieces.
- `by` says which agent or task made a call, and `instance_id` says which one an event is
  about. Keep both. An event without `by` is a call of the test itself.

### Agents in a golden test

An agent gets the recorded answers too. `start` and `resume` return when the agent has done
all it can, so the test sees what it did. This one goes with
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

All three test forms (`test`, `scenario`, `golden`) compile to `__test_N__/0` functions and appear in `__tests__/0` metadata. Each entry includes a `:kind` field:

```elixir
mod.__tests__()
#=> [
#   %{description: "unit test", fn: :__test_0__, kind: :test},
#   %{description: "scenario", fn: :__test_1__, kind: :scenario},
#   %{description: "trace check", fn: :__test_2__, kind: :golden}
# ]
```

The CLI test runner uses this field to report which type of test passed or failed.
