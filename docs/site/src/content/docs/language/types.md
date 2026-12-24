---
title: Type System
description: Skein's type system -- built-in types, type checking, schema derivation, and constraint annotations.
---

## Built-in Types

Skein has a set of built-in primitive and parameterized types. Type annotations are required on all function parameters and return types.

### Primitive Types

| Type | Skein | Core Erlang / BEAM Representation |
|------|-------|----------------------------------|
| `Int` | Integer values | Erlang integer |
| `Float` | Floating-point values | Erlang float |
| `String` | UTF-8 text | Erlang binary |
| `Bool` | `true` / `false` | Erlang atoms `true` / `false` |
| `Uuid` | UUID strings | Erlang binary |
| `Instant` | Timestamps | Erlang binary |
| `Duration` | Time durations | Erlang integer, in seconds |
| `Email` | Email addresses | Erlang binary |
| `Url` | URL strings | Erlang binary |

### Parameterized Types

| Type | Description |
|------|-------------|
| `Option[T]` | A value that may be absent |
| `Result[T, E]` | A value or an error |
| `List[T]` | Ordered collection |
| `Map[K, V]` | Key-value mapping |
| `Set[T]` | Unique collection |

Parameterized types use bracket syntax:

```skein
Option[String]
Result[User, DbError]
List[Int]
Map[String, User]
```

A type takes the number of parameters that the table shows, and every other type takes none. `List`, `Map[Int]` and `Int[String]` are errors (E0056). So is a type parameter on a call: only `req.json[T]()`, `msg.json[T]()` and `llm.json[T](...)` have one, and they always do. Where any JSON will do, it is `Json`.

These parse into `%AST.TypeRef{}` nodes with populated `params` lists.

## Type Annotations

Functions require explicit type annotations on all parameters and the return type:

```skein
fn add(a: Int, b: Int) -> Int {
  a + b
}

fn greet(name: String) -> String {
  "Hello, ${name}!"
}

fn is_positive(n: Int) -> Bool {
  n > 0
}
```

These annotations are stored in the AST as `%AST.TypeRef{}` nodes:

```elixir
%AST.TypeRef{name: "Int", params: [], meta: %{line: 1, col: 15, file: "example.skein"}}
```

## Type Checking

The type checking pass of the analyzer validates types across function boundaries and expressions.

### What Gets Checked

- **Function return types:** The type of the body expression must match the declared return type
- **Operator types:** Arithmetic operators require numeric operands, comparison operators produce Bool
- **Match arm consistency:** All arms of a match expression must produce the same type
- **Function call arity:** The number of arguments must match the function's parameter count
- **Let binding inference:** Types of local bindings are inferred from their initializer expressions

### Type Errors

When a type mismatch is detected, the analyzer produces a structured error:

```json
{
  "code": "E0020",
  "severity": "error",
  "message": "Function return type mismatch: expected String, got Int",
  "location": {"file": "example.skein", "line": 5, "col": 3},
  "fix_hint": "Change the return type or fix the function body. Int.to_string(value) gives its text",
  "fix_code": "-> Int",
  "fix_changes": "code"
}
```

### Error Codes

| Code | Description |
|------|-------------|
| E0010 | Undefined identifier |
| E0011 | Duplicate definition |
| E0012 | Missing capability declaration |
| E0020 | Type mismatch — including operator type errors and wrong argument counts for fn, stdlib, and effect calls, and patterns of another type or shape than the value |
| E0021 | Non-exhaustive match on a `Bool` |
| E0024 | Unknown type name; non-exhaustive match on a value of any other type |
| E0025 | Invalid constraint annotation |
| E0056 | Wrong number of type parameters |

### Match Exhaustiveness

A `match` takes every value of its type. A match that leaves out a value does not compile, and the error names what is missing:

```skein
fn check(x: Bool) -> String {
  match x {
    true -> "yes"
    -- error E0021: Non-exhaustive match on Bool: missing pattern(s) false
  }
}
```

Add a `false -> ...` arm or a wildcard `_` pattern to make it compile.

- **Every depth counts.** `Ok(Some(_))` and `Err(_)` leave out `Ok(None)`. `Err(NotFound)` leaves out the other errors of a store, so add an `Err(_)` arm.
- **Some types have too many values to list.** `Int`, `Float`, `String`, `Uuid`, `Json`, records, lists and maps need an arm with `_` or a name. So does a value whose type the compiler does not know, such as what `memory.get` returns. A field with `@one_of` is still a `String`. Give it an enum type if you want a match without `_`.
- **An arm with a guard does not count,** because the guard can be false.

So at run time one arm fits every value that is of its type. The compiler does not know the type of a message, of a response body or of what `memory.get` returns. If such a value is passed on as a `Bool`, an `Option` or an enum and is not one, no arm fits, and the program crashes.

## Type Declarations

Record types define structured data:

```skein
type User {
  id: Uuid
  email: String
  name: String
}
```

There is no short form for a copy with one field changed. Write the record out again, with the new value.

No two fields of a type have the same name (E0011). A type or an enum cannot have the name of a type of the language either: a built-in type such as `Duration` or `List`, a type or an error of the effects such as `HttpResponse` or `HttpError`, or `JsonError`, the error of `req.json[T]()`.

Enum types define variants with optional associated data:

```skein
enum Status {
  Active
  Suspended(reason: String)
  Deleted
}
```

The variants of one enum need different names. They must also stay different in `snake_case`, because that is what they become in the compiled program: `InReview` and `In_review` in one enum is error E0011. So are two data fields with the same name in one variant, as in `Move(x: Int, x: Int)`. In JSON a variant keeps the name it has in the source. See [Values as JSON](#values-as-json).

## Constraint Annotations

The fields of a type, the input and output of a tool, and the data of a variant support constraint annotations that flow through to generated JSON schemas:

```skein
type Money {
  amount: Int @min(0)
  currency: String @one_of(["USD", "CAD", "EUR"])
}

type Config {
  max_retries: Int @min(1) @max(10) @default(3)
}

enum Action {
  Refund(cents: Int @min(1) @max(5000))
  Deny(reason: String)
}
```

### Available Annotations

| Annotation | Applies to | JSON Schema |
|------------|-----------|-------------|
| `@min(n)` | Int, Float | `"minimum": n` |
| `@max(n)` | Int, Float | `"maximum": n` |
| `@one_of([...])` | String | `"enum": [...]` |
| `@default(v)` | Any but a record, a `Result`, or an enum with data | `"default": v` (a note for readers: Skein does not fill in a missing field) |
| `@primary` | Field of a type | — (storage: primary key) |
| `@unique` | Field of a type | — (a note for readers: the store does not reject duplicates) |
| `@description(s)` | Any | `"description": s` |

### Values of Annotations

A value is written out, in its [JSON form](#values-as-json). It is not a name, a calculation or a text with `${...}`:

```skein
module Weather {
  enum Unit {
    Celsius
    Fahrenheit
  }

  type Reading {
    latitude: Float @min(-90) @max(90.0)
    unit: Unit @default("Celsius")
    max_age: Duration @default("PT30S")
    tags: List[String] @default([])
  }
}
```

A value that the annotation cannot use is an error (E0025), so the value of an annotation is always in the JSON Schema. This does not compile:

```skein
module Weather {
  type Reading {
    degrees: Int @min(0.5)             -- error E0025: an Int is a whole number
    hours: Int @max(24) @default(48)   -- error E0025: '@default' is above '@max'
    unit: String @one_of("C")          -- error E0025: '@one_of' needs a list
  }
}
```

A `Float` takes a whole number too, because JSON does not tell `1` from `1.0`.

## JSON Schema Derivation

Type declarations automatically generate JSON schemas via `Skein.CodeGen.SchemaGen`:

```elixir
Skein.CodeGen.SchemaGen.to_json_schema(%AST.TypeDecl{
  name: "User",
  fields: [
    %AST.Field{name: "id", type: %AST.TypeRef{name: "Uuid", params: []}, annotations: []},
    %AST.Field{name: "email", type: %AST.TypeRef{name: "String", params: []}, annotations: []},
    %AST.Field{name: "name", type: %AST.TypeRef{name: "String", params: []}, annotations: []}
  ]
})
```

Produces:

```json
{
  "type": "object",
  "properties": {
    "id": {"type": "string", "format": "uuid"},
    "email": {"type": "string"},
    "name": {"type": "string"}
  },
  "required": ["email", "id", "name"]
}
```

### Type to JSON Schema Mapping

| Skein Type | JSON Schema |
|------------|-------------|
| `String` | `{"type": "string"}` |
| `Int` | `{"type": "integer"}` |
| `Float` | `{"type": "number"}` |
| `Bool` | `{"type": "boolean"}` |
| `Uuid` | `{"type": "string", "format": "uuid"}` |
| `Email` | `{"type": "string", "format": "email"}` |
| `Url` | `{"type": "string", "format": "uri"}` |
| `Instant` | `{"type": "string", "format": "date-time"}` |
| `Duration` | `{"type": "string", "format": "duration"}` |
| `Option[T]` | Schema for T (not required) |
| `List[T]` | `{"type": "array", "items": <T>}` |
| `Set[T]` | `{"type": "array", "uniqueItems": true, "items": <T>}` |
| `Map[K, V]` | `{"type": "object", "additionalProperties": <V>}`. If `K` is an `Int` or another type that can be a [key in JSON](#values-as-json), `propertyNames` says which texts are a `K` |
| Enum without data | `{"type": "string", "enum": [<names>]}` |
| Enum with data | `{"oneOf": [...]}`, one object per variant, with the name in `"type"` |
| `Result[T, E]` | Like an enum with data: `Ok` with `value`, `Err` with `error` |

A list element or a map value that is an `Option` may also be `null`. A type that contains itself, directly or through other types, is defined once under `$defs` and referred to with `$ref`. The schema also carries a few keywords that start with `x-skein-`, which the runtime needs and other tools can ignore.

## Values as JSON

A value has one JSON form, and it is the one its schema describes. Skein reads and writes that form everywhere: `req.json[T]`, `msg.json[T]`, `llm.json[T]`, `respond.json`, `http.*` request bodies, what is sent to a model, tool input and output, and the event log.

```skein
module Shipping {
  capability http.in

  enum Stage {
    Packed
    InTransit
  }

  enum Event {
    Placed
    Shipped(code: String, stage: Stage)
  }

  type Order {
    id: String
    stage: Stage
    last: Event
    note: Option[String]
  }

  handler http POST "/orders" (req) -> {
    let order = req.json[Order]()?
    match order.last {
      Placed -> respond.json(202, order)
      Shipped(code, stage) -> respond.json(200, order)
    }
  }
}
```

This handler accepts the body below, matches the `Shipped` arm, and answers with the same JSON:

```json
{
  "id": "o1",
  "stage": "InTransit",
  "last": {"type": "Shipped", "code": "1Z", "stage": "InTransit"}
}
```

- **An enum in which no variant has data** is a string: the name of the variant.
- **An enum in which any variant has data** is an object for every variant. `"type"` holds the name, and the data fields are next to it. `Placed` is `{"type": "Placed"}`.
- **An `Option`** is the plain value, or is absent. `note` is absent above, so it is `None`. In a list it is `null`, because an element cannot be absent, and so it is in a map that is declared with `Option` values, such as `Map[String, Option[Int]]`. In any other map, such as the one in `respond.json(200, { note: order.note })`, the key is left out.
- **A `Result`** is `{"type": "Ok", "value": ...}` or `{"type": "Err", "error": ...}`.
- **A `Duration`** is ISO 8601 text in whole seconds, such as `"PT30S"`.
- **A `Float`** is a number. A whole number is read as a `Float` too, so `5` is 5.0 in the program.
- **A `Uuid`** and **an `Instant`** are texts, and Skein reads them as `Uuid.parse` and `Instant.parse` give them: a `Uuid` in lower case, and an `Instant` in UTC. So an id in capitals, or a time with another offset, is equal to the one that the program has. The digits of a fraction stay as they are: `12:00:00Z` and `12:00:00.000Z` are not equal with `==`.
- **The key of a `Map`** is always a text in JSON, and Skein reads it as the type of the key. After `req.json[Map[Int, String]]()!`, the key `"12"` is `12`. A text that is not an `Int`, such as `"abc"`, does not get in. A record, a list, an `Option`, a variant with data and a `Float` cannot be a key in JSON, so `req.json[Map[Float, String]]()` is an error (E0020). Read a list of records instead.

A name that is not a variant does not get in. With `"stage": "in_transit"` the answer is status 400 with this violation:

```
stage: must be one of "InTransit", "Packed", got "in_transit"
```

**A field that the type does not have is left out** when JSON is read, and is no error. If a client adds `"is_admin": true` to the body above, `order` does not have it, so the program cannot store it or send it on by mistake. A `Map`, a `Json` and the body of an HTTP response have no declared fields, so they keep everything.

No type says that a number in a `Json` or in the body of an HTTP response is a `Float`, so a `5` there is an `Int`. Write `response.body.price * 1.0` where you need a `Float`.

### When the type is not known

Sometimes the compiler does not know the type of a value:

- It came from `memory.get` or from a message.
- It is declared as `Json`.
- It comes out of a list or a map that holds values of different types.
- It was taken out of a `List`, `Map` or `Option` in the output of a tool in another module. The rest of such an output is known, but only for writing it as JSON.

Skein then writes the value by looking at the value itself, and finds the name of a variant in the enums of the modules that are loaded.

That fails if two enums have a variant of the same name and write it differently, for example `Pending` in an enum with data and in one without. Skein does not guess. `respond.json` and `llm.*` crash with a message that names the enums, `http.*` returns `Err(HttpError.InvalidRequest(reason))`, and the event log records a description in place of the value. A variant called `None` or `Some` is refused in the same way, because it looks like an `Option`. The error enums of Skein's own effects do not count: if your enum has a `Timeout`, that is the one that is written.

A `Duration` of unknown type is written as a number of seconds, because nothing tells it apart from an `Int`.

Give such a value a type before it leaves. Put it in a record field, or return it from a function, that declares the type:

```skein
module Status {
  capability http.in
  capability memory.kv("orders")

  enum Stage {
    Packed
    InTransit
  }

  type Report {
    stage: Stage
  }

  handler http GET "/stage" (req) -> {
    respond.json(200, Report { stage: memory.get("stage")! })
  }
}
```

The keys of a `Map` whose type is not known are written the way the program holds them (`in_transit`).

A function has no JSON form, so it is no `Json`. To store, publish, log or send one is error E0020. Call the function, and pass on what it gives. The compiler misses a function that is mixed with a value of unknown type, as in the arms of a `match`, and one in the pairs of `List.zip` or `Map.entries`. Whoever gets such a value cannot call it.

The compiler cannot check such a value against a record type either. If a function that takes a `Game` gets a map literal through `memory.get` or a message, the program compiles, and crashes when the function reads a field. Store or publish `Game { ... }` there, not `{ ... }`.

## How Types Are Represented in the AST

```elixir
# Simple type
%AST.TypeRef{name: "String", params: []}

# Parameterized type
%AST.TypeRef{
  name: "Result",
  params: [
    %AST.TypeRef{name: "User", params: []},
    %AST.TypeRef{name: "DbError", params: []}
  ]
}

# Type declaration
%AST.TypeDecl{
  name: "User",
  fields: [
    %AST.Field{name: "id", type: %AST.TypeRef{name: "Uuid"}, annotations: []},
    %AST.Field{name: "email", type: %AST.TypeRef{name: "String"}, annotations: []}
  ]
}
```

## Enum Variant Matching

Enum variants with fields compile to tagged tuples at runtime. You can pattern match on them in `match` expressions:

```skein
enum Shape {
  Circle(radius: Int)
  Rect(width: Int, height: Int)
}

fn area(s: Shape) -> Int {
  match s {
    Shape.Circle(r) -> r * r
    Shape.Rect(w, h) -> w * h
  }
}
```

At runtime, `Shape.Circle(5)` is represented as the tuple `{:circle, 5}` and `Shape.Rect(3, 4)` as `{:rect, 3, 4}`. Simple variants without fields (like `Active`) compile to atoms (`:active`). These forms never reach JSON: see [Values as JSON](#values-as-json).

A pattern has the shape of its variant. `Circle` has data, so its pattern is `Shape.Circle(_)` or `Shape.Circle(r)`, and `Shape.Circle` alone is an error (E0020). `Active` has none, so its pattern is `Active`, and `Active()` is an error. The error says how to write it.

### Data Counts Too

A match is complete only if it also takes all the data of each variant. This one does not compile:

```skein
enum Action {
  GetUser(id: Int)
  DeleteUser(id: Int)
}

fn handle(a: Action) -> String {
  match a {
    Action.GetUser(5) -> "found user 5"   -- only for id 5
    Action.DeleteUser(id) -> "deleted"
    -- error E0024: Non-exhaustive match on Action: missing pattern(s) GetUser(_)
  }
}
```

Give the data a name, or add a wildcard arm:

```skein
fn handle(a: Action) -> String {
  match a {
    Action.GetUser(5) -> "found user 5"
    Action.GetUser(id) -> "found user"     -- all other users
    Action.DeleteUser(id) -> "deleted"
  }
}
```
