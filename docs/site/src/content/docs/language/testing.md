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

Only `assert` checks something. A comparison without it is a compile error (E0053), because the test would pass whatever the comparison gives.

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

Without a stand-in, `uuid`, `instant` and `model` have a fixed answer in a test, and an HTTP call fails the test. `skein test --allow-live http.out:weather.example` lets it through.

### Testing a tool

A tool runs with what its own *envelope* declares, `capability tool.use(T) { ... }`. A stand-in for a call that the tool makes goes in there. One that is written directly in the scenario is for the calls that the scenario and its functions make. The compiler tells you what an envelope lacks (E0028). There is an example in [Capabilities and Tools](/Skein/language/capabilities-and-effects/#capabilities-and-tools).

### Values with a name

`given` holds values that `expect` can use. It is also the place to fill a store before the test, because it runs first:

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

An agent that a scenario starts gets the stand-ins of the scenario. It is stopped when the scenario ends, and the scenario cannot wait for its phases. See [Testing Agents](/Skein/language/agents/#testing-agents).

## Golden Tests

Golden tests load a recorded trace file and run assertions against it. They are used for regression testing — recording a known-good execution and verifying it still produces the expected outcomes.

### Syntax

```
golden "<description>" from trace "<path>" {
  assert <expr>
  ...
}
```

### Example

```skein
module ApiTests {
  fn ok() -> Bool { true }

  golden "refund flow trace" from trace "traces/refund_001.json" {
    assert ok()
  }
}
```

The trace file must be a JSON array of span objects. At test execution time, the trace is loaded via `Skein.Runtime.Replay.load_trace/1` before the body runs.

Golden tests appear in `__tests__/0` with `kind: :golden`.

### Trace File Format

Trace files contain event objects from the unified event store (`Skein.Runtime.EventStore`). Each event has at minimum a `kind` field:

```json
[
  {"kind": "effect", "method": "get", "url": "https://api.example.com/refund", "status": 200},
  {"kind": "annotation", "key": "decision", "value": "approved"},
  {"kind": "state_change", "namespace": "sessions", "operation": "put", "key": "decision", "value": "approved"},
  {"kind": "user_event", "event": "refund.approved", "data": {"amount": 100}}
]
```

Supported event kinds: `effect`, `state_change`, `user_event`, `annotation`. Legacy span kinds (`handler`, `llm`, `memory`, `http`) are still accepted for traces recorded before the unified event store.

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
