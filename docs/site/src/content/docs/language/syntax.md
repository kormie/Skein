---
title: Syntax Overview
description: The syntax of Skein, one construct after another.
---

## Universal Pattern

Every Skein construct follows the same structural pattern:

```
<keyword> <name> <signature>? <block>
```

This regularity is a deliberate design choice for agent-writability -- an LLM that learns the pattern once can generate any construct.

## Modules

Modules are the top-level organizational unit. A Skein file holds one module, or one [agent](/Skein/language/agents/), and nothing after it but comments:

```skein
module Hello {
  fn greet(name: String) -> String {
    "Hello, ${name}!"
  }
}
```

Module names must start with an uppercase letter (`[A-Z][a-zA-Z0-9_]*`).

## Functions

Functions use `fn`. They are always named (no anonymous lambdas). Parameters have explicit types, and a return type is required.

```skein
fn calculate(a: Int, b: Int) -> Int {
  let sum = a + b
  sum * 2
}
```

The last expression in the block is the return value. There is no `return` keyword.

Zero-parameter functions omit the parens content:

```skein
fn get_version() -> String {
  "0.1.0"
}
```

## Let Bindings

All bindings use `let`. Bindings are immutable -- there is no `mut`, `var`, or reassignment.

```skein
fn example(x: Int) -> Int {
  let doubled = x + x
  let result = doubled * 3
  result
}
```

These words are reserved, so no variable, parameter or function can have them as its name: `module`, `fn`, `let`, `match`, `type`, `enum`, `handler`, `agent`, `tool`, `capability`, `supervisor`, `test`, `scenario`, `golden`, `on`, `emit`, `transition`, `stop`, `suspend`, `true`, `false`, `implement` and `idempotent`.

A field can, because `type` and `match` are common keys of JSON. That goes for a type, a record, a map, an `emit` and the input and output of a tool:

```skein
type Hook {
  id: String @primary
  type: String
}

fn paid(id: String) -> Hook {
  Hook { id: id, type: "paid" }
}

fn is_paid(hook: Hook) -> Bool {
  hook.type == "paid"
}
```

A key in a map literal has no quotes: `{ type: "mrkdwn", text: text }`. A key that is no name, such as `content-type`, goes in with `Map.put(map, "content-type", value)`.

## Match Expressions

`match` is the **only** conditional construct in Skein. No `if/else`, no ternary, no `cond`.

```skein
fn classify(n: Int) -> String {
  match n > 0 {
    true  -> "positive"
    false -> "non-positive"
  }
}
```

Match arms use the `pattern -> expression` syntax. Each arm body can be a single expression or a block:

```skein
match status {
  "active" -> handle_active()
  "paused" -> {
    let reason = get_reason()
    handle_paused(reason)
  }
  _ -> "unknown"
}
```

## Pipe Operator

The pipe `|>` threads the result of the left side as the first argument of the right side:

```skein
fn process(data: String) -> String {
  data |> transform() |> validate() |> format()
}
```

A `!` or `?` after a step applies to the result of the pipe up to there, so a chain with steps that return a `Result` reads from left to right:

```skein
body |> parse()! |> save()!     -- the same as save(parse(body)!)!
```

The right side of a pipe is a call. `x |> f` and `x |> 5` are syntax errors (E0001), and so is an operator after the call. To go on with the result, put the pipe in parentheses: `(x |> f()) + 1`.

## String Interpolation

Strings use double quotes with `${}` for interpolation:

```skein
fn greet(name: String) -> String {
  "Hello, ${name}!"
}
```

Plain strings without interpolation are also supported:

```skein
fn label() -> String {
  "no interpolation here"
}
```

## Comments

Comments use `--` (double dash). There are no block comments.

```skein
-- This is a comment
fn add(a: Int, b: Int) -> Int {
  a + b  -- inline comment
}
```

## Operators

### Arithmetic
| Operator | Meaning |
|----------|---------|
| `+` | Addition |
| `-` | Subtraction |
| `*` | Multiplication |
| `/` | Division |
| `-` (prefix) | Negation (`-3`, `-x`) |

There is no negative-literal token: negative numbers are written with prefix
`-`, which requires an `Int` or `Float` operand and preserves its type.

### Comparison
| Operator | Meaning |
|----------|---------|
| `==` | Equal |
| `!=` | Not equal |
| `<` | Less than |
| `>` | Greater than |
| `<=` | Less than or equal |
| `>=` | Greater than or equal |

### Logical
| Operator | Meaning |
|----------|---------|
| `&&` | Logical AND; the right side is evaluated only when the left is `true` |
| `\|\|` | Logical OR; the right side is evaluated only when the left is `false` |
| `!` (prefix) | Logical NOT |

### Postfix
| Operator | Meaning |
|----------|---------|
| `!` (postfix) | Unwrap Result (crash on error) |
| `?` (postfix) | Propagate Result error |

### Precedence (lowest to highest)

| Level | Operators | Associativity |
|-------|-----------|---------------|
| 1 | `\|>` | Left |
| 2 | `\|\|` | Left |
| 3 | `&&` | Left |
| 4 | `==`, `!=` | Left |
| 5 | `<`, `>`, `<=`, `>=` | Left |
| 6 | `+`, `-` | Left |
| 7 | `*`, `/` | Left |
| 8 | `!`, `-` (prefix) | Prefix |
| 9 | `!`, `?` (postfix) | Postfix |
| 10 | `.` (field access) | Left |
| 11 | Function call `f(x)` | -- |

The one exception is a postfix `!` or `?` after a piped call: it applies to the pipe and not only to the call. `x |> f()!` is `(x |> f())!`.

## Function Calls and Field Access

```skein
-- Function call
let result = compute(x, y)

-- Field access
let name = user.name

-- Chained
let city = user.address.city

-- Function reference (for higher-order use)
let ref = &my_function
```

Skein has no `value[key]`. A key of a map is read with a function, and so is an element of a list. Both give an `Option`:

```skein
let content_type = Map.get(req.headers, "content-type")
let first = List.first(items)
let third = List.first(List.drop(items, 2))
```

A `[` directly behind a value is a syntax error (E0001). A list that starts there has a space or a line break in front of it.

## Blocks

Blocks use braces. Always. No significant whitespace, no optional braces.

```skein
{
  let x = compute(y)
  x + 1
}
```

The last expression in a block is its return value.

## Agents

Agents are state machines with phases, transitions, and event-driven handlers:

```skein
agent RefundBot {
  capability model("anthropic", "claude-opus-4-8")

  state {
    request_id: String
    amount: Int
  }

  enum Phase {
    Review -> [Approved, Denied]
    Approved -> [Done]
    Denied -> [Done]
    Done -> []
  }

  on start(request_id: String, amount: Int) -> {
    transition(Phase.Review)
  }

  on phase(Phase.Review) -> {
    let decision = llm.chat("claude-opus-4-8", "Evaluate this refund", state.request_id)!
    match decision {
      "approve" -> transition(Phase.Approved)
      _ -> transition(Phase.Denied)
    }
  }

  on phase(Phase.Approved) -> {
    emit RefundApproved { amount: state.amount }
    transition(Phase.Done)
  }

  on phase(Phase.Denied) -> {
    transition(Phase.Done)
  }

  on phase(Phase.Done) -> {
    stop()
  }
}
```

Key features:
- `Phase` enum with `-> [Target, ...]` transition declarations -- validated at compile time; every phase needs a handler
- `on start(name: Type, ...) -> { ... }` handler with typed parameters runs when the agent starts
- `on phase(Phase.X) -> { ... }` handlers run when entering each phase
- `transition(Phase.X)` moves to a new phase (invalid transitions are compiler errors)
- `state.field` reads a start parameter: a field of `state` gets the value of the `on start` parameter with the same name, and keeps it. What an agent finds out later goes into `memory.put(...)`, which needs `capability memory.kv(...)`
- `emit EventName { field: value }` for domain events
- `stop()` to terminate the agent
