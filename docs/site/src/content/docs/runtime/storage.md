---
title: Storage
description: How Skein's typed, schema-checked store.table operations run against the in-memory runtime store.
---

## Overview

Skein provides storage through the `store.table` capability. Store tables are typed: every declaration names both the table and the record type it stores — `capability store.table("users", User)` — where the record type is a declared `type` in the same module with exactly one `@primary` field (the get/delete key). The analyzer type-checks every `store.<table>` operation against that record type, and writes are schema-checked at runtime. All modules share the tables. If two files of a project declare one table, both record types need the same fields, with the same types and limits and the same key (E0043). At runtime, every compiled `store.*` call runs against `Skein.Runtime.Store`, a key-value store with capability enforcement and tracing.

The store is **in memory only**. Its contents are lost when the program stops, and there is no database behind `store.*`. If records have to outlive the process, keep them in an outside service and reach it with `http.out` or a tool.

The one thing Skein saves to disk is the event log, a separate part of the runtime that records what a program did. See [Unified event store](/Skein/runtime/overview/#skeinruntimeeventstore).

## Skein Source Example

```skein
module UserService {
  capability store.table("users", User)
  capability http.in

  type User {
    id: Uuid @primary
    email: String @unique
    name: String
    created_at: Instant
  }

  handler http GET "/users/:id" (req) -> {
    match Uuid.parse(req.params.id) {
      Ok(id) -> match store.users.get(id) {
        Ok(u)         -> respond.json(200, u)
        Err(NotFound) -> respond.json(404, { error: "not found" })
        Err(_)        -> respond.json(500, { error: "the store failed" })
      }
      Err(_) -> respond.json(400, { error: "not a user id" })
    }
  }

  handler http POST "/users" (req) -> {
    let data = req.json[User]()?
    let user = store.users.put(data)!
    respond.json(201, user)
  }
}
```

## Compiled Code

The code generator transforms `store.*` calls into runtime calls:

```skein
-- Skein source:
store.users.get(id)

-- Compiles to (Core Erlang):
call 'Elixir.Skein.Runtime.Store':'get'("users", Id, Capabilities)
```

Where `Capabilities` is a literal list built from the module's `capability` declarations at compile time.

## The runtime module

`Skein.Runtime.Store` holds every logical table in one ETS table, `:skein_store`, keyed by `{table name, primary key}`. For each call it:

1. Checks that the module declares `store.table` for that table.
2. On `put`, checks the record against the JSON Schema of its type.
3. Runs the operation and records a trace span with its timing and outcome.
4. Returns `{:ok, result}` or `{:error, reason}`.
