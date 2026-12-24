---
title: Tools
description: How to declare and call tools in Skein for LLM function-calling and external integrations.
---

## Overview

Tools are Skein's mechanism for **LLM function calling** and structured external integrations. A tool declaration defines a contract (input schema, output schema) and an implementation. At compile time, the compiler generates JSON Schema manifests that LLM providers can use for function-calling.

## Declaring Tools

Tools are declared inside modules with the `tool` keyword:

```skein
module PaymentService {
  capability http.out("api.stripe.com")

  tool CreateRefund {
    description: "Issue a refund via the payment provider"

    input {
      customer_id: String @description("Stripe customer ID")
      amount: Int @min(1) @max(100000)
    }

    output {
      id: String
      status: String
    }

    errors { RefundError }

    implement {
      match http.post("https://api.stripe.com/v1/refunds", customer_id) {
        Ok(r) -> Ok({ id: r.body.id, status: r.body.status })
        Err(e) -> Err(RefundError.from(e))
      }
    }
  }
}
```

### Syntax

```
tool <Name> {
  description: "<text>"      -- optional

  input {                    -- required: input fields
    <field>: <Type> [annotations]
  }

  output {                   -- required: output fields
    <field>: <Type>
  }

  errors { <Error>, ... }   -- optional: error types

  implement {               -- required: implementation body
    <expressions>
  }
}
```

The `implement` body must evaluate to `Result[output, error]` — the runtime
invokes it and matches on `Ok`/`Err`, so a bare value is a compile error
(`E0020`). `Ok({ ... })` payloads are checked field-by-field against the
declared `output { ... }` shape. If a variable or a function makes the value in
the `Ok`, its type is compared with the `output` block, by the
[rules for the input](#what-the-input-has-to-be).

When the tool is called, the runtime checks the input against the `input`
block, and the result against the `output` block. What does not fit is an
`Err(ToolError.ValidationError(tool, violations))` for the caller. This catches
what the compiler [cannot see](#what-the-input-has-to-be), such as a number below its
`@min`. A field that the tool does not declare is no error then, and it is left out.

### Dotted Names

Tool names can use dots for namespacing:

```skein
tool Stripe.CreateRefund { ... }
tool Stripe.GetBalance { ... }
```

## JSON Schema Generation

The compiler automatically generates JSON Schema from tool input and output fields. This is available at runtime via the `__tools__/0` metadata function.

Given:

```skein
tool CreateRefund {
  input {
    customer_id: String @description("Stripe customer ID")
    amount: Int @min(1) @max(100000)
  }
  output { id: String, status: String }
  implement { Ok({ id: "r1", status: "ok" }) }
}
```

The generated `input_schema` is:

```json
{
  "type": "object",
  "properties": {
    "customer_id": { "type": "string", "description": "Stripe customer ID" },
    "amount": { "type": "integer", "minimum": 1, "maximum": 100000 }
  },
  "required": ["amount", "customer_id"]
}
```

Constraint annotations (`@min`, `@max`, `@description`, `@one_of`, `@default`) are included in the schema. `Option[T]` fields are excluded from `required`.

A caller outside Skein sends input in the JSON form that this schema describes, and inside `implement` the fields are Skein values: an enum field matches its variants. Each is a variable with the name of the field, `amount` and not `input.amount`. Only a field whose name is a reserved word, such as `type`, is read as `input.type`. See [Values as JSON](/Skein/language/types/#values-as-json).

## Tool Metadata

Every compiled module with tools exports `__tools__/0`:

```elixir
mod.__tools__()
#=> [%{
#     name: "CreateRefund",
#     description: "Issue a refund via the payment provider",
#     input: [%{name: "customer_id", type: "String"}, %{name: "amount", type: "Int"}],
#     input_schema: %{"type" => "object", "properties" => %{...}, "required" => [...]},
#     output: [%{name: "id", type: "String"}, %{name: "status", type: "String"}],
#     output_schema: %{"type" => "object", "properties" => %{...}, "required" => [...]},
#     impl: :__tool_impl_0__
#   }]
```

The `input_schema` and `output_schema` fields are proper JSON Schema objects suitable for passing directly to LLM function-calling APIs. `impl` names the compiled entry point for the tool's `implement` block.

## How Tools Are Registered

A tool is the only way to call another module. A `tool.call` finds the tool
by its name in a table that the runtime keeps. When `skein build`, `skein test`, or `skein run` loads a compiled
module, every tool it declares is registered automatically: its schemas, against which
the input and the output of each call are checked, and its `implement` block. Registration is idempotent: reloading a module
overwrites its previous entries.

The name is all that a call has, so two modules of a project cannot both have a tool `Refund` (E0011). A name that starts with the module, such as `Billing.Refund`, avoids that.

From Elixir, you can register the tools of a module yourself:

```elixir
Skein.Runtime.Tool.register_module(mod)
```

## Calling Tools

### From Skein Code

Use the `tool.*` effect calls to interact with tools at runtime. All three return a `Result`, so handle it with `match` or unwrap with `!`, and `tool.call` takes its arguments as a map literal:

```skein
module AgentService {
  capability tool.use(CreateRefund)

  fn process_refund(customer: String) -> String {
    match tool.call(CreateRefund, { customer_id: customer, amount: 500 }) {
      Ok(_) -> "refund created"
      Err(_) -> "refund failed"
    }
  }

  fn list_available() -> String {
    match tool.list() {
      Ok(_) -> "tools listed"
      Err(_) -> "listing failed"
    }
  }

  fn get_schema() -> Json {
    tool.schema(CreateRefund)!
  }
}
```

| Effect | Description | Returns |
|--------|-------------|---------|
| `tool.call(ToolName, args)` | Execute a registered tool | `Result[<output>, ToolError]` |
| `tool.list()` | List all tools of the program, also those that this module may not call | `Result[List[ToolInfo], ToolError]` |
| `tool.schema(ToolName)` | Get a tool's schema | `Result[<schema>, ToolError]` |

`<output>` is an object with the fields of the `output` block. `tool.schema` gives an object too, with the fields `name`, `description`, `input_schema` and `output_schema`. Read them with a dot, as in `tool.schema(CreateRefund)!.name`: `Map.get` finds nothing in it.

The name of a tool is not a value, so no variable can hold it. A name that is known only when the program runs is a text: after `let name = "CreateRefund"`, write `tool.call(name, input)`. The capability is then checked when the program runs.

A tool finds the same `memory` whoever calls it. It does not see the [memory of an agent](/Skein/language/agents/#memory) that calls it, so pass it what it needs.

### What the Input Has to Be

The compiler compares the input with the `input` block of the tool, like the fields of a record. For the `CreateRefund` above these are errors (E0020):

```skein
tool.call(CreateRefund, { customer_id: "c1" })                          -- 'amount' is missing
tool.call(CreateRefund, { customer_id: "c1", amount: 5, amout: 5 })     -- no field 'amout'
tool.call(CreateRefund, { customer_id: "c1", amount: req.body })        -- 'amount' is an Int
tool.call(CreateRefund, req)                                            -- a request is not the input
```

- A field with the type `Option[T]` can be left out. It takes a `T` or an `Option[T]`.
- A record can be the input too, if it has the fields. It may have more of them.
- For a field with a record type, a map literal with the right fields will do.
- A `String`, an `Email` and a `Url` do for each other.
- Text is not a number or an id: use `Int.parse(text)` or `Uuid.parse(text)` first.
- If the input can be one of several maps, as in the arms of a `match`, each of them has to fit.
- If the tool is in another file, its types are compared by what is in them.

An enum of another file cannot be named. Declare one with the same variants in your own file, and give a value of it. Yours may have fewer variants than the one of the tool, but no other ones. If the enum of the tool has no variant with data, the name of a variant as a string will do too: `{ size: "Small" }`.

`skein build`, `skein test` and `skein run` know the tools of all files of the project. `skein compile` and the editor look at one file, and know only the tools in it.

The compiler does not check a `Json`, what `memory.get` gives, or another value whose type it does not know. It does not know the names in a `Map[String, Json]` that comes from a function either, or the text in a variable. The runtime checks every input again, so such a value that does not fit is an `Err(ToolError.ValidationError(tool, violations))`. That is also how you find out about a number below its `@min`.

What comes back is an object with the fields of the `output` block. Read the one that you need: `add(result, 1)`, `result + 1` and `"${result}"` are errors (E0020), and `add(result.total, 1)` is not. Like a record it is no `Map`, so `Map.get(result, "total")` is an error too. If the tool is in the same file, so is a field that the `output` block does not have, or one of the wrong type. If it is in another file, the compiler sees neither, and the program crashes when it uses such a value.

If the call fails, a map literal with the fields that you read can take its place: `Result.unwrap(tool.call(CreateRefund, input), { status: "failed" }).status`.

### Capability Required

Tool calls require a `capability tool.use(ToolName)` declaration. Without it, the analyzer produces error E0012. If the module declares other tools but not this one, the error is E0014.

The caller needs nothing else. The effects in the tool's `implement` block need capabilities in the module that declares the tool, like the `http.out` in the first example on this page, and the compiler does not report them to the caller.

### Tracing

Every `tool.call` is automatically traced with:
- `kind: :tool`
- `method: :call`
- `name: "ToolName"`
- `input`, and `response` or `error`
- `duration_us` and `outcome`
