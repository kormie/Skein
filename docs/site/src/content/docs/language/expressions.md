---
title: Expressions
description: All expression types in Skein and how they compile to BEAM code.
---

## Expression-Oriented Language

Skein is expression-oriented -- everything produces a value. The last expression in a block is its return value. There is no `return` keyword.

```skein
fn abs_value(n: Int) -> Int {
  match n > 0 {
    true  -> n
    false -> 0 - n
  }
}
```

## Literals

### Integers

```skein
42
0
-7
1000
```

Compile to Erlang integers via `:cerl.abstract/1`.

### Booleans

```skein
true
false
```

Compile to Erlang atoms `true` and `false`.

### Strings

Plain strings:

```skein
"hello world"
```

Strings with interpolation:

```skein
"Hello, ${name}!"
"id: ${user.id}"
```

Interpolation accepts an identifier with optional dot access (`${name}`,
`${user.id}`) — not arbitrary expressions. To interpolate a computed value,
bind it first:

```skein
let result = a + b
"Result: ${result}"
```

String interpolation compiles to `erlang:iolist_to_binary/1` over an iolist. For example, `"Hello, ${name}!"` compiles to:

```erlang
call 'erlang':'iolist_to_binary'([<<"Hello, ">>, V_name, <<"!">>])
```

In Core Erlang, a variable of the program has `V_` in front of its name. See [Variable Naming](/Skein/compiler/codegen/#variable-naming).

## Binary Operations

Binary operations compile to Core Erlang calls to the corresponding Erlang BIF, except `/`, `&&` and `||`:

| Skein | Core Erlang |
|-------|-------------|
| `a + b` | `call 'erlang':'+'(A, B)` |
| `a - b` | `call 'erlang':'-'(A, B)` |
| `a * b` | `call 'erlang':'*'(A, B)` |
| `a / b` | runtime dispatch: `'erlang':'/'` if either operand is a float, else `'erlang':'div'` |
| `a == b` | `call 'erlang':'=='(A, B)` |
| `a != b` | `call 'erlang':'/='(A, B)` |
| `a < b` | `call 'erlang':'<'(A, B)` |
| `a > b` | `call 'erlang':'>'(A, B)` |
| `a <= b` | `call 'erlang':'=<'(A, B)` |
| `a >= b` | `call 'erlang':'>='(A, B)` |
| `a && b` | a `case` on `a` that evaluates `b` only when `a` is `true` |
| `a \|\| b` | a `case` on `a` that evaluates `b` only when `a` is `false` |

Note the Erlang-specific mappings: `!=` becomes `'/='` and `<=` becomes `'=<'`. Division compiles to a runtime dispatch — float operands use Erlang `'/'` (float division), integer operands use `'div'` (integer division).

`&&` and `||` stop as soon as the answer is known. The left side is evaluated
first, and the right side only when the left side does not decide the answer. So
a check on the left protects what is on the right, and an effect or a `?` on the
right happens only when it is reached:

```skein
fn is_large_share(part: Int, total: Int) -> Bool {
  total != 0 && part * 100 / total > 50
}
```

## Let Bindings

Let bindings compile to Core Erlang `let` expressions:

```skein
let doubled = x + x
doubled * 3
```

Becomes:

```erlang
let <V_doubled> = call 'erlang':'+'(V_x, V_x)
in call 'erlang':'*'(V_doubled, 3)
```

## Match Expressions

Match compiles to Core Erlang `case` expressions:

```skein
match n > 0 {
  true  -> "positive"
  false -> "non-positive"
}
```

Becomes:

```erlang
case call 'erlang':'>'(V_n, 0) of
  <'true'> when 'true' -> <<"positive">>
  <'false'> when 'true' -> <<"non-positive">>
end
```

Match arms can have:
- **Boolean patterns:** `true`, `false`
- **Integer patterns:** `0`, `42`
- **String patterns:** `"active"`, `"paused"` (also for an `Email` or a `Url`)
- **Variable patterns:** `x` (binds the matched value)
- **Wildcard pattern:** `_` (matches anything, discards value)
- **Enum variant patterns:** `Active`, `Status.Active` (matches atom variants)
- **Enum variant with fields:** `Event.Charge(amt)` (destructures into bound variables)

A pattern has the shape and the type of the value. A variant with fields has parentheses with one pattern for each field, and a variant without fields has none: `Event.Charge(_)` and `Active`, not `Event.Charge` and `Active()`. The same goes for `Some(_)`, `None`, `Ok(_)` and `Err(_)`. Any other pattern is an error (E0020, or E0010 for a name that is no variant). Convert a `Uuid`, an `Instant` or a `Duration` first: `match Uuid.to_string(id) { ... }`.

The first arm that fits a value takes it. An arm that never runs, because one arm above it takes all its values, gets a warning (W0009): it is below `_` or a plain name, it is the second one for the same literal, or it is for a variant and the arm above takes all its data. Below `Ok(_)` an arm `Ok(1)` never runs, but below `Ok(1)` an arm `Ok(2)` does. An arm above that has a guard does not count.

A plain name in a pattern never compares. In `match a { b -> ... }`, `b` is a new name for the value of `a`. To compare, write a guard: `other if other == b -> ...`.

### Enum Variant Patterns

Enum variants can be pattern matched with optional field destructuring:

```skein
enum Answer {
  Known(value: Int)
  Missing(reason: String)
}

fn value_or(a: Answer, default: Int) -> Int {
  match a {
    Answer.Known(v) -> v
    Answer.Missing(reason) -> default
  }
}
```

Simple variants without fields match as atoms:

```skein
enum Status {
  Active
  Inactive
}

fn is_active(s: Status) -> Bool {
  match s {
    Active -> true
    _ -> false
  }
}
```

Variant patterns compile to Core Erlang tuple patterns. For example, `Answer.Known(v)` becomes a pattern matching the tuple `{:known, V_v}`.

### Guards

A match arm may carry a guard: the arm is selected only when the pattern
matches *and* the guard evaluates to `true`. A failing guard falls through to
the later arms.

```skein
match order.total {
  t if t > 1000 -> "review"
  t if t > 0    -> "approve"
  _             -> "reject"
}
```

Guards see the pattern's bindings and must be `Bool`. They are restricted to a
guard-safe subset — literals, bindings, field access, comparisons, boolean
operators, and `+`/`-`/`*` arithmetic. Calls, effects, division, and string
interpolation in a guard are compile errors (`E0027`); compute those values in
a `let` before the match. A guard can be false, so an arm with one does not count
when the compiler checks that the `match` takes every value.

A guard can read a field of a value whose type is not known, such as a response
body, and a field that is not there crashes the `match`. Check on the left of
`&&`, and read on the right:

```skein
match response.body.kind {
  kind if kind == "sale" && response.body.amount > 5 -> "large sale"
  _ -> "other"
}
```

A `match` takes every value of its type, or it does not compile. See [Types > Match Exhaustiveness](/Skein/language/types/#match-exhaustiveness).

## Function Calls

Local function calls compile to Core Erlang `apply`:

```skein
add(3, 4)
```

Becomes:

```erlang
apply 'add'/2(3, 4)
```

### Named Arguments

Arguments can be passed by name, in any order, after any positional arguments:

```skein
fn describe(name: String, count: Int) -> String { "${name}" }

describe(count: 3, name: "widget")   -- all named, reordered freely
describe("widget", count: 3)         -- positional first, then named
```

Named arguments work for calls to functions in the same module or agent, for
calls from an agent to the functions of its module, and for effect calls with
documented signatures (`llm.chat(model:, system:, input:)`,
`memory.put(key:, value:)`, `http.post(url:, json:)`, and so on). So do
`transition(phase:)`, `suspend(reason:)` and `idempotent(key:)`. Calls of
`store.*`, `tool.call` and `tool.schema` take their arguments by position only. In a pipe the
value on the left is the first argument, and the others can have names:
`"widget" |> describe(count: 3)`. A `!` or `?` after a piped call applies to the
whole pipe: `url |> http.get()!` is `http.get(url)!`.

The analyzer resolves names against the callee's declared parameter names and
rewrites the call into positional order at compile time, so there is no runtime
cost — codegen only ever sees positional arguments. These are compile errors
(`E0026`, with a `fix_hint` that says what to change):

- An unknown or duplicate argument name
- A positional argument after a named one
- Naming a parameter that was already filled positionally
- Named arguments on a callee without a known signature (e.g. stdlib calls)

Patterns never use named arguments — `Event.Charge(amount: 5)` in a `match`
arm is a parse error.
