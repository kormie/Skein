---
title: Structured Errors
description: How the Skein compiler reports errors in a machine-readable format.
---

## Error Design

A compiler error in Skein is data with fields, not only a text. It can be written as JSON, so that a coding agent whose program does not compile can read what is wrong and often how to fix it.

## Error Structure

```elixir
%Skein.Error{
  code: "E0001",                   # The error code
  severity: :error,                # :error or :warning
  message: "Unexpected token '}'", # Human-readable description
  location: %{                     # Where in the source
    file: "hello.skein",
    line: 5,
    col: 12
  },
  context: nil,                    # Optional surrounding code context
  fix_hint: "Expected expression after 'let x ='",  # What to do about it
  fix_code: nil,                   # Optional suggested code fix
  span: nil,                       # Exact extent of the problem (1-based, end-exclusive)
  edit_kind: nil,                  # How to apply fix_code mechanically (nil = template)
  fix_changes: nil                 # What the fix changes: :code or :rules (nil = only a hint, about the code)
}
```

## Fields

| Field | Type | Purpose |
|-------|------|---------|
| `code` | String | Identifies the kind of error (e.g., `"E0001"`) |
| `severity` | Atom | `:error` (compilation fails) or `:warning` (compilation proceeds) |
| `message` | String | Human-readable description of the problem |
| `location` | Map | Source file, line number, column number |
| `context` | String or nil | The code around the error for display |
| `fix_hint` | String or nil | Suggestion for how to fix the issue |
| `fix_code` | String or nil | Code that would fix the issue: an exact edit, or a template to complete |
| `span` | Map or nil | `%{start: %{line, col}, end: %{line, col}}` — the exact source extent (1-based; `end.col` exclusive) |
| `edit_kind` | Atom or nil | How to apply `fix_code` as a mechanical edit (see below) |
| `fix_changes` | Atom or nil | What the fix changes: `:code`, or `:rules` when it changes what the program is allowed to do (see below) |

## Machine-Applicable Fixes

When `fix_code` is an exact edit (not an illustrative template), the error
also carries `span` and `edit_kind`, which say where and how to apply it, so no
consumer needs logic for each error code. Whether it may apply the fix is a
different question, see [Code or Rules](#code-or-rules).

| `edit_kind` | Application |
|-------------|-------------|
| `:replace` | Replace the spanned text with `fix_code` (empty `fix_code` deletes it) |
| `:insert_before` | Insert `fix_code` immediately before `span.start` |
| `:insert_after` | Insert `fix_code` immediately after `span.end` |
| `:insert_line` | Insert `fix_code` as a new line at `span.start.line`, indented to `span.start.col` |
| `:delete_line` | Delete the line(s) from `span.start.line` through `span.end.line` |

`Skein.Error.Edit.apply_fix/3` does exactly this. A `nil` `edit_kind` means the `fix_code` (if any) is a template
like `"fn name() -> Type { ... }"` — useful as a hint, not a verbatim edit.

## Code or Rules

Every error with a `fix_code` also says what the fix would change. An error that has
only a `fix_hint` says so when the hint tells you to change a rule:

| `fix_changes` | The fix edits | A tool |
|---------------|---------------|--------|
| `:code` | The code | applies it freely, if it has an `edit_kind` |
| `:rules` | A declaration that limits what the program may do: a capability of a module, an agent or a scenario, or the phase graph of an agent | never applies it without a person's approval |

The compiler sees that the code and a rule disagree. It cannot know which of the
two is wrong. If a tool always changes the rule, every error goes away, and so does
the protection that the rule gave.

- `skein compile` adds a `note:` line to an error whose fix or hint changes the rules. A
  syntax error (E0001, E0002) has no note, because a declaration that is not finished
  is not a rule yet.
- `Skein.Error.Edit.apply_fix(source, error)` applies only `:code` fixes. For the
  others it returns `{:refused, :rules}`, and the caller passes `allow: :rules`
  once a person has agreed. An edit with no label is always refused.
- The language server offers a fix to the rules under a title that says so, and
  does not mark it as preferred.
- The [agent primer](/Skein/reference/agent-primer/) tells coding agents not to
  apply these fixes to an existing program on their own.

The compiler never proposes a wider permission than the code needs. For a missing
capability it proposes the exact target when the source gives it. When the target is
computed, `fix_code` is a template that names what to fill in, and it has no
`edit_kind`. For a forbidden phase transition, `fix_hint` names the phases that are
allowed, and only `fix_code` has the wider arrow.

A character that Skein does not use, such as `#`, has no `fix_code`. It may be all
that keeps a rule out of the program: without the `#`, `# capability http.out` is a
real capability. Only a `;` at the end of a line has a fix that deletes it.

A string that lacks its closing quote (E0002) is reported where it starts: at the first
string that is still open at the end of its line. If one more quote does not make the rest
of the file readable, something else is wrong too, and that may be reported first.

The fix puts the quote at the end of that line. There is no fix when that is likely to be
wrong: when the program does not parse with the quote there, when nothing follows the
quote on its line, when another string is on the line, or when what follows looks like
code: an operator, a closing bracket, a comma at the end, or a comment. There is also none
when more than one string is open at the end of its line, because a string may go on over
more lines.

## JSON Serialization

Errors serialize to JSON for tool integration:

```json
{
  "code": "W0001",
  "severity": "warning",
  "message": "Unused binding 'order'",
  "location": {
    "file": "hello.skein",
    "line": 5,
    "col": 3
  },
  "fix_hint": "Remove this binding or prefix with _ to indicate it is intentionally unused",
  "fix_code": "_order",
  "span": { "start": { "line": 5, "col": 7 }, "end": { "line": 5, "col": 12 } },
  "edit_kind": "replace",
  "fix_changes": "code"
}
```

## Error Flow

Errors are returned as lists throughout the pipeline:

```elixir
# Lexer error
{:error, [%Skein.Error{code: "E0001", message: "Unexpected character: #"}]}

# Parser error
{:error, [%Skein.Error{code: "E0001", message: "Expected 'module', got 'x'"}]}

# Code generator error: a bug in the compiler
{:error, [%Skein.Error{code: "E0055", message: "This is a bug in the Skein compiler, not in your program. ..."}]}
```

The compiler's `with` chain short-circuits on the first error list.

## Error Code Reference

The language specification has the same codes. A [snapshot test](/Skein/reference/stability/#snapshots-of-the-public-surface) makes sure that none of them changes by accident.

### Syntax Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0001 | error | Unexpected token. Also text after the end of the module or agent, a part that a declaration has once and that is there twice, `${...}` in a text that has to be fixed, such as a route, `json[T]` without the `()` of a call, a step of a pipe that is not a call, a `[` directly behind a value, as in `xs[0]`, and an arrow in an enum that is not the `enum Phase` of an agent |
| E0002 | error | Invalid string: unterminated literal, expression inside `${...}` interpolation, empty interpolation (`${}`), or unterminated interpolation |
| E0003 | error | Invalid number literal (e.g. underscore grouping in a float: `1_000.5`) |

### Name Resolution Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0010 | error | Undefined identifier, unknown `&fn` reference, call to an undeclared fn, unknown name before a dot (`repond.json(...)`, `Staus.Open`), unknown function of an effect, a store table, a standard library module or `respond`, or a variant that its enum does not have |
| E0011 | error | Duplicate definition: one name for two things where there is room for one. Such things are the functions, types, agents, tools and supervisors of a module, the variants of an enum, the fields of a type, a record or a map, the parameters of a function or a route, the annotations of a field, the values in a pattern or in `given`, and the handlers of an agent. Also an HTTP handler that never runs, because one above it answers its requests, and a type or an enum with the name of a type of the language. In two files of a project it is one name for two modules, for two tools, or for two agents that each have a file of their own |
| E0016 | error | Cross-module function call (functions are module-private; expose a tool instead), or `start` or `resume` of an agent that this module does not declare |
| E0054 | error | Reserved name: a function called `module_info`, or with a name that starts with `__`, or `start_link` in an agent or in a module that has one |

### Capability Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0012 | error | Missing capability for effect call |
| E0013 | error | Target not declared: an effect call names a host, model, topic, or queue that no declared capability covers, or a URL has no host that can be requested |
| E0014 | error | Tool name not declared |
| E0015 | error | Duplicate tool short name |
| E0017 | error | Duplicate scoped capability declaration (`memory.kv`, `event.log`, `process.spawn`, `timer` allow one per module or agent) |
| E0028 | error | A tool or an effect in a scenario is not declared: a tool that the scenario calls, itself or through a function, has no `capability tool.use(T)` envelope, the envelope lacks a host, model, tool, `uuid`, or `instant` that the tool uses, or the scenario has a stand-in for one host or model and calls another one |
| E0029 | error | Effect in a pure context: a `test` body or a scenario `implement` provider block reaches a capability-gated effect, directly or transitively through local fn calls/`&fn` references — effects belong in `scenario`, and providers must be pure |
| E0044 | error | Unknown capability kind |
| E0048 | error | Capability limited to a target that no call can name: a host written as a URL, with a port or a path, or as a pattern. Also a parameter that is not a fixed text, or not the name of a tool in `tool.use`, and one parameter more than the capability can use |
| E0052 | error | Part of a scenario that has no effect: a stand-in, a capability, or a tool envelope that no call in its place uses, a second one for the same calls, an envelope without the name of its tool, or a capability inside one that is not `tool.use` |

Example:

```json
{
  "code": "E0012",
  "severity": "error",
  "message": "Capability 'http.out' required but not declared. Effect calls to 'http' require this capability.",
  "location": {"file": "service.skein", "line": 5, "col": 5},
  "fix_hint": "Add a capability declaration to the module: capability http.out(\"api.stripe.com\")",
  "fix_code": "capability http.out(\"api.stripe.com\")",
  "span": {"start": {"line": 3, "col": 3}, "end": {"line": 3, "col": 3}},
  "edit_kind": "insert_line",
  "fix_changes": "rules"
}
```

The call names the host, so `fix_code` has it. Here `fix_changes` is `"rules"`: the fix gives the program a permission that it did not have.

### Type Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0020 | error | Type mismatch (including wrong argument counts or types for fn, stdlib, effect, `respond` and fn-typed-variable calls, a pattern of another type or shape than the value, an `emit` where a value is needed, wrong-shape callbacks in higher-order slots, interpolation in string patterns, non-scalar interpolation segments, tool `implement` bodies vs the `Result[output, error]` contract, provider bodies vs their declared return, a bare fn name, an enum name, the name of a tool, a variant without its data, or an effect or a stdlib function without its call used as a value, calling a value that is no function of the module, a function used as data, `x.name(...)` where `x` has no functions of its own, a field that a record, the output of a tool, a [request](/Skein/language/handlers/#request-map) or its `params` does not have, a [tool input](/Skein/language/tools/#what-the-input-has-to-be) without the fields of the tool, a wrong field or value in the [filter of a query](/Skein/language/capabilities-and-effects/#store-effects), an `assert` of a value that is no Bool, a [status](/Skein/language/handlers/#response-helpers) that HTTP does not have, a `T` in `json[T]` with a `Map` whose [keys](/Skein/language/types/#values-as-json) JSON cannot have, and an option of a supervisor's child that is not written out) |
| E0021 | error | Non-exhaustive match on a `Bool`: no arm takes `true`, or none takes `false` |
| E0022 | error | Invalid `!` on non-Result |
| E0023 | error | Invalid `?` on non-Result, enclosing fn doesn't return Result, or the propagated error type is incompatible with the enclosing Result's error type |
| E0024 | error | Unknown type name; or non-exhaustive match on a value of any type but `Bool`: no arm takes some of its values |
| E0025 | error | Constraint annotation on wrong type, one with a value that it cannot use, two that do not agree, an annotation that does not exist, or one in the wrong place: any on a field of `state`, `@primary` and `@unique` on a field of a tool or the data of a variant |
| E0026 | error | Invalid named argument (unknown/duplicate name, positional after named, callee without named-argument support), or an option of a supervisor's child that is unknown, missing or given twice |
| E0027 | error | Invalid guard expression (guards allow literals, bindings, field access, comparisons, boolean operators, and `+`/`-`/`*` arithmetic) |
| E0037 | error | Unverified type at a declared boundary: a value whose type is unknown, or whose branches produced incompatible types, cannot cross a declared fn return |
| E0038 | error | Provider contract violation: a scenario `implement` block whose signature does not match its capability's provider contract, or an `implement` under a capability with no provider contract |
| E0056 | error | Wrong number of type parameters: a type that has more or fewer than it takes, a call that takes none and has one, or a call of `json` without one |

### Agent Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0030 | error | Invalid phase transition, or a phase that the agent does not have, in `on phase(...)` or in a call to `resume` |
| E0031 | warning | Phase that is never reached: `on start` does not go to it, and no arrows lead to it from where `on start` goes |
| E0032 | error | Phase handler missing |
| E0033 | error | `transition()` outside an agent, or in an agent that declares no `Phase` enum |
| E0034 | error | `suspend()` outside agent handlers |
| E0035 | error | `idempotent()` outside an `http`, `queue`, `topic` or `schedule` handler |
| E0036 | error | `stop()` outside agent handlers |
| E0039 | error | `emit` outside agent handlers (module code records events with `event.log`) |
| E0045 | error | Reading a field of `state` that never has a value: `on start` has no parameter of that name |
| E0046 | error | Starting an agent that has no `on start` handler, also as the child of a supervisor |

### Handler Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0057 | error | Handler that can never run: the cron expression of a `schedule` is wrong or names a day that never comes, or the route of an `http` handler has white space, a control character, `?` or `#` |

### Supervisor Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0040 | error | Invalid supervisor strategy: a word other than `one_for_one`, `one_for_all` or `rest_for_one` |
| E0041 | error | The count or the period of `max_restarts` is not a positive number |
| E0042 | warning | Supervisor has no children |
| E0043 | error | Invalid `store.table` declaration (typed tables: the capability names a declared record type with exactly one `@primary` field, and a table has one record type, with the same fields in every file of a project) |
| E0047 | error | A child of a supervisor is not an agent of this module |

### Test Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0053 | error | A Bool or a `Result` in a `test`, `scenario`, or `golden` that nothing checks: a comparison or another condition without `assert`, or a call without `!` |

### Compiler Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0055 | error | A bug in the Skein compiler: the Erlang compiler refused the code that it made. Nothing in the program explains this error. Please [report it](https://github.com/kormie/Skein/issues/new/choose), with the message and the source |

### Warnings

| Code | Severity | Description |
|------|----------|-------------|
| W0001 | warning | Unused binding, in a function, a handler or a test, a call of `json` in a function or a handler whose result nothing looks at, or a value in `given` that is not used and is a `Result` or has no effect of its own |
| W0002 | warning | Unused capability |
| W0003 | warning | Unreachable code after `stop()`, `transition()` or `suspend()` |
| W0009 | warning | A `match` arm that never runs, because an arm above it takes all its values: it is below `_` or a plain name, the second for one literal, or for a variant below an arm that takes all its data |
