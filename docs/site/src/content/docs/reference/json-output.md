---
title: JSON Output (--json)
description: The JSON that skein compile, build, test and trace print with --json, for coding agents and scripts.
---

`skein compile`, `skein build`, `skein test`, and `skein trace` accept a
`--json` flag that replaces their human-readable output with a single
machine-readable JSON document on stdout. Coding agents and CI scripts should
read this and not the plain text, which is for people. Like the rest of Skein it
[can change](/Skein/reference/stability/), so check the `schema` field.

The flag is presentation-only: it never changes what a command *does*, only how
the result is reported. It may appear anywhere in the argument list
(`skein test --json`, `skein test --json ./project`, `skein test ./project --json`
are equivalent).

## The envelope

Every `--json` command prints exactly one JSON object, terminated by a single
newline, with the same three top-level keys:

```json
{
  "schema": "skein.<command>/v1",
  "ok": true,
  "data": { }
}
```

| Key | Type | Meaning |
|-----|------|---------|
| `schema` | string | Identifies the payload shape and its version: `skein.compile/v1`, `skein.build/v1`, `skein.test/v1`, `skein.trace/v1`. The number goes up when `data` changes in a way that breaks a reader. New fields do not raise it. |
| `ok` | boolean | The machine success signal. `true` means the command succeeded with nothing to fix. The process **exit code mirrors this**: `0` when `ok` is `true`, `1` otherwise — so a script can branch on either. |
| `data` | object | Command-specific payload, documented below. |

> Key **order** is not significant (this is JSON) — parse by key, never by
> position. New fields may be added to any `data` object within the same
> schema version, so ignore unknown keys.

### Top-level errors

A failure that prevents the command from producing its normal result — a bad
flag, a missing file, or an empty project — is reported as `ok: false` with a
single human-readable string:

```json
{ "schema": "skein.test/v1", "ok": false, "data": { "message": "No .skein files found in /home/you/shop/src/ or /home/you/shop/test/" } }
```

This is distinct from per-file or per-test failures (which appear inside the
normal `data` shape, described below). Detect a top-level error by the presence
of `data.message`. `skein compile` is the exception: there, a missing file or
argument is an entry in `data.errors` that has a `message` and no `code`.

## skein compile (the "check" command)

Compiles and checks a single `.skein` file. `ok` is `true` when there are no
errors (warnings do not affect `ok`).

```json
{
  "schema": "skein.compile/v1",
  "ok": true,
  "data": {
    "module": "Skein.User.Demo",
    "errors": [],
    "warnings": []
  }
}
```

| `data` field | Type | Notes |
|--------------|------|-------|
| `module` | string \| null | The compiled module's name, or `null` when compilation failed. |
| `errors` | array of [diagnostic](#diagnostic-objects) | Empty when `ok` is `true`. |
| `warnings` | array of [diagnostic](#diagnostic-objects) | Present whether or not compilation succeeded. |

## skein build

Compiles every `.skein` file under a project's `src/` tree. `ok` is `true` when
no file failed (`errors == 0`).

```json
{
  "schema": "skein.build/v1",
  "ok": true,
  "data": {
    "compiled": 2,
    "errors": 0,
    "modules": ["Skein.User.A", "Skein.User.B"],
    "failed": []
  }
}
```

| `data` field | Type | Notes |
|--------------|------|-------|
| `compiled` | integer | Count of modules that compiled. |
| `errors` | integer | Count of files that failed to compile. |
| `modules` | array of string | Names of compiled modules. |
| `failed` | array of `{ file, errors }` | Each entry has the source `file` and an array of [diagnostics](#diagnostic-objects). |

## skein test

Runs every test/scenario/golden across a project (compiling `src/` then `test/`
first). `ok` is `true` only when **no test failed and every file compiled**
(`failed == 0 and compile_errors == 0`).

```json
{
  "schema": "skein.test/v1",
  "ok": false,
  "data": {
    "total": 2,
    "passed": 1,
    "failed": 1,
    "files": 1,
    "compile_errors": 0,
    "compile_failed": [],
    "results": [
      { "description": "greets through the tool", "status": "passed", "kind": "scenario", "file": "/home/you/shop/test/main_test.skein" },
      {
        "description": "refund sends id header",
        "status": "failed",
        "kind": "scenario",
        "file": "/home/you/shop/test/refund_test.skein",
        "error": "Assertion failed: status == \"ok\"\n        left:  \"error\"\n        right: \"ok\"",
        "location": "/home/you/shop/test/refund_test.skein:14"
      }
    ]
  }
}
```

| `data` field | Type | Notes |
|--------------|------|-------|
| `total` / `passed` / `failed` | integer | Counts over the tests that ran. |
| `files` | integer | Number of files that contributed tests. |
| `compile_errors` | integer | Files that failed to compile and were therefore not tested. |
| `compile_failed` | array of `{ file, errors }` | Same shape as `build`'s `failed`. |
| `results` | array of [test result](#test-result-objects) | One per test/scenario/golden that ran. |

### Test result objects

| Field | Type | Notes |
|-------|------|-------|
| `description` | string | The test's declared description. |
| `status` | string | `"passed"` or `"failed"`. |
| `kind` | string | `"test"`, `"scenario"`, or `"golden"`. |
| `file` | string | Source file the test came from. |
| `error` | string | **Failures only.** The failure message — including the structured detail Skein's runner produces for a blocked live effect, a difference from the recording of a golden test, or an assertion mismatch. It can have more than one line. |
| `location` | string | **Failures with a known site only.** `file:line` of the failing assertion. |

## skein trace

Reports the newest events, newest first, that `skein run` stored in the
project's `.skein/events.db`. `--kind` and `--run` pick events first and `--last` counts
what is left. `ok` is `true` on a successful read (no matching events is success
with `count: 0`). When the project has no `.skein/events.db`, the result is a
[top-level error](#top-level-errors).

```json
{
  "schema": "skein.trace/v1",
  "ok": true,
  "data": {
    "count": 2,
    "spans": [
      { "time": "2026-01-15T09:30:14.902Z", "kind": "agent", "method": "suspend", "target": "RefundAgent", "run": "5b1f0c3a9d27e846", "instance_id": "8e4c51b0a7d94f3e8a1b6c2d9f0e7a35", "phase": "Review", "reason": "Approve the refund for ticket t-1?" },
      { "time": "2026-01-15T09:30:14.871Z", "kind": "llm", "method": "chat", "target": "claude-opus-4-8", "outcome": "ok", "duration_us": 3200, "run": "5b1f0c3a9d27e846" }
    ]
  }
}
```

Each span is projected down to a **fixed field set**, the one in the table below. The
fields that hold the prompts, the answers and the bodies of calls are not in it. But
`reason` and `error` are text that the program or the runtime wrote, and `url` and `target`
are what was called, so these can hold data too: the error of an agent that crashed on an
answer it could not read has that answer in it. This
output is for reading. A golden test needs all the data, and `skein trace --golden <file>`
writes a file for it. Fields a given span does not
carry are omitted, so every span kind renders without a fixed key set; only
`kind` is effectively always present.

| Field | Type | Notes |
|-------|------|-------|
| `time` | string | When the event happened, in UTC (ISO 8601, milliseconds). Omitted for events that an older version stored without it. |
| `kind` | string | Span kind: `handler`, `http`, `llm`, `tool`, `agent`, `memory`, `store`, `uuid`, `instant`, ... |
| `method` | string | e.g. `get`/`post` for http, `chat`/`json` for llm. For an agent: `start`, `transition`, `suspend`, `resume`, `idle`, `stop` or `crash`. Omitted when absent. |
| `target` | string | What the event was about: a URL, a request path, a model, a table, a tool, an agent, a supervisor or a queue name. Omitted when absent. |
| `url` | string | Request URL. Omitted when absent. |
| `status` | integer | HTTP status code. Omitted when absent. |
| `outcome` | string | `ok` / `error`. Omitted when absent. |
| `duration_us` | integer | Span duration in **microseconds**. Omitted when absent. |
| `run` | string | The id of the run that the event is part of: everything that one request, message, tick of a schedule or timer caused. |
| `instance_id` | string | The id of the agent or task that the event is about. |
| `supervisor` | string | The supervisor that started the agent. |
| `phase` / `to` | string | **Agents.** The phase that the agent was in, and the one it went to. |
| `reason` | string | What a suspended agent waits for, or why a supervisor gave up. |
| `error` | string | Why it failed, as text. For a model or a tool that answered with an error, only the name of the error, such as `InvalidSchema`, because the rest can hold data. |

With `--golden <file>`, `spans` has the whole run, newest first, and `data.golden` is the
path of the file that was written.

## Diagnostic objects

Compiler errors and warnings (in `compile`/`build`) serialize as Skein's
structured [`Skein.Error`](/Skein/compiler/errors/) — the same JSON the
[MCP server](/Skein/editor/mcp-server/) returns. Every diagnostic carries:

| Field | Type | Notes |
|-------|------|-------|
| `code` | string | The diagnostic code, e.g. `E0020`, `W0002`. |
| `severity` | string | `"error"` or `"warning"`. |
| `message` | string | Human-readable description. |
| `location` | `{ file, line, col }` | Where the diagnostic applies. |
| `span` | `{ start, end }` \| null | End-exclusive source span when known. |
| `context` | string \| null | The offending source line, when available. |
| `fix_hint` | string \| null | A human-readable suggestion. |
| `fix_code` | string \| null | Suggested replacement text. |
| `edit_kind` | string \| null | Machine-applicability discriminator (`replace`, `insert_before`, ...); `null` means `fix_code` is a template, not a literal edit. |
| `fix_changes` | string \| null | What the fix changes: `"code"`, or `"rules"` for what the program is allowed to do. Apply `code` fixes freely; never apply a `rules` fix without a person's approval. Without a `fix_code` it is `"rules"` when the `fix_hint` tells you to change a rule, and `null` otherwise. |

A reason of `skein compile` that is not a structured diagnostic (a usage or
filesystem message) is a minimal `{ "message": "..." }` object in
the same `errors` array, so `data.errors` is uniformly a list of objects.

## TUI / interactivity

`--json` has nothing to do with the interactive view. `trace` also accepts
`--interactive` (opt into a TTY front-end where one exists) and `--no-tui` /
`SKEIN_NO_TUI` (force plain). None of these change `--json` output: a JSON
request always produces the byte-for-byte envelope above, never a TUI. MCP, LSP,
and any non-TTY stdout likewise never route through a TUI.
