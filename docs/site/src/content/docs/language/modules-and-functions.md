---
title: Modules and Functions
description: How Skein modules and functions work, and how they compile to BEAM modules.
---

## Module Declaration

A Skein file holds one module or one [agent](/Skein/language/agents/). Anything after it, except for a comment, is an error, so a second module needs a file of its own.

The files of a project cannot disagree. If two of them have a module of one name, `skein build`, `skein test` and `skein run` refuse the later one (E0011). The same goes for two [tools](/Skein/language/tools/) of one name, two [HTTP handlers](/Skein/language/handlers/) for the same requests, and one [store table](/Skein/runtime/storage/) with different records. A `tool.call` whose [input](/Skein/language/tools/#what-the-input-has-to-be) does not fit a tool in another file is an error in the file with the call (E0020). The editor and `skein compile` look at one file at a time, so they do not find this.

```skein
module Hello {
  fn greet(name: String) -> String {
    "Hello, ${name}!"
  }
}
```

## Module Naming and Elixir Interop

Skein modules compile to BEAM modules with Elixir-compatible names:

| Skein Name | BEAM Module Name |
|------------|-----------------|
| `Hello` | `Elixir.Skein.User.Hello` |
| `UserService` | `Elixir.Skein.User.UserService` |
| `Math` | `Elixir.Skein.User.Math` |

The `Elixir.Skein.User.` prefix:
- Prevents naming collisions with Elixir/Erlang standard modules
- Enables natural Elixir interop: `Skein.User.Hello.greet("World")`
- Follows Elixir's `Elixir.` prefix convention for BEAM module atoms

## `__info__/1` for Elixir Compatibility

Every compiled module includes an `__info__/1` function that makes it behave like an Elixir module:

```elixir
mod.__info__(:module)     #=> Elixir.Skein.User.Hello
mod.__info__(:functions)  #=> [greet: 1, add: 2, classify: 1]
```

This is generated automatically by the code generator. It supports the `:module` and `:functions` queries that Elixir tooling expects.

## Function Declarations

Functions require:
- A name (lowercase identifier)
- Typed parameters (may be empty)
- A return type
- A body block

```skein
fn add(a: Int, b: Int) -> Int {
  a + b
}

fn get_version() -> String {
  "0.1.0"
}
```

### Parameters

Parameters use `name: Type` syntax, separated by commas:

```skein
fn create_user(name: String, email: String, age: Int) -> String {
  "Created ${name}"
}
```

Each parameter compiles to a Core Erlang function variable. It keeps its name, with `V_` in front (`first_name` becomes `V_first_name`).

### Return Type

The return type follows the `->` arrow. It is required on all functions:

```skein
fn compute(x: Int) -> Int { ... }
fn greet(name: String) -> String { ... }
fn is_valid(n: Int) -> Bool { ... }
```

### Body

The function body is always a block (`{ ... }`). The last expression is the return value:

```skein
fn process(x: Int) -> Int {
  let doubled = x * 2      -- intermediate binding
  let adjusted = doubled + 1
  adjusted                   -- this is the return value
}
```

## Multi-Function Modules

Modules typically contain multiple functions:

```skein
module Calculator {
  fn add(a: Int, b: Int) -> Int {
    a + b
  }

  fn subtract(a: Int, b: Int) -> Int {
    a - b
  }

  fn multiply(a: Int, b: Int) -> Int {
    a * b
  }

  fn is_positive(n: Int) -> Bool {
    n > 0
  }
}
```

All functions are exported from the compiled BEAM module for Elixir interop and runtime dispatch. There is no visibility modifier — but note that from *Skein* code, functions are module-private: another Skein module cannot call them (see Module Boundaries below).

## Module Boundaries

**Tools are the only way to call another module.** A module's functions, types, and enums are private to that module. There is no `import`, no `use`, and no qualified cross-module function call — `OtherModule.fn_name(args)` is not Skein. To invoke code in another module, that module must expose a tool, and the caller must declare the grant:

```skein
-- Module A: declare the grant, then call
capability tool.use(Billing.CreateRefund)
let result = tool.call(Billing.CreateRefund, { ticket_id: id })
```

Dotted calls with an uppercase head (`String.upcase(s)`) are reserved for the standard library, which needs no declaration.

A call through a tool needs a capability that names it, is checked against a schema, and leaves a trace span. A plain function call would do none of that. The reasons are in the specification, under [Module Boundaries](https://github.com/kormie/Skein/blob/main/docs/SKEIN_SPEC.md#module-boundaries-tools-are-the-only-cross-module-seam).

Unit tests are co-located in the module body (`test`, `scenario`, `golden` declarations), where the functions under test are in scope. Cross-module integration tests go through `tool.call`, exactly as production callers do.

## How Functions Compile

A Skein function:

```skein
fn add(a: Int, b: Int) -> Int {
  a + b
}
```

Compiles to a Core Erlang function definition:

```erlang
'add'/2 = fun (V_a, V_b) ->
  call 'erlang':'+'(V_a, V_b)
```

The code generator:
1. Creates a Core Erlang function name via `:cerl.c_fname(name_atom, arity)`
2. Creates a variable for each parameter, with `V_` in front of its name, via `:cerl.c_var/1`
3. Generates the body expression recursively
4. Wraps it all in `:cerl.c_fun/2`
5. Adds the function to the module's export list and definition list

## Compilation Pipeline for a Module

```
Source text
    |
    v
Lexer: tokens = [{:module, {1,1}}, {:upper_ident, {1,8}, "Hello"}, {:lbrace, {1,14}}, ...]
    |
    v
Parser: %AST.Module{name: "Hello", declarations: [%AST.Fn{...}], meta: %{...}}
    |
    v
Analyzer: type, capability, transition, and guard checking; rewrites named arguments to positional
    |
    v
CodeGen: :cerl.c_module(...) -> :compile.forms(mod, [:from_core, :binary]) -> beam_binary
    |
    v
Load: :code.load_binary(module_atom, ~c"nofile", beam_binary) -> {:module, module}
```
