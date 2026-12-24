---
title: Handlers
description: HTTP, queue, topic, and schedule handler syntax for building services in Skein.
---

## Overview

Handlers are the primary way Skein programs receive external input. They declare how a module responds to HTTP requests, queue messages, and scheduled events. Each handler type requires a corresponding capability declaration.

## Handler Types

Skein supports four handler types:

| Type | Capability | Trigger | Example |
|------|-----------|---------|---------|
| HTTP | `http.in` | Incoming HTTP request | `handler http GET "/users" (req) -> { ... }` |
| Queue | `queue.consume` | Message from a named queue | `handler queue "events" (msg) -> { ... }` |
| Topic | `topic.consume` | Broadcast message from a named topic | `handler topic "order.events" (msg) -> { ... }` |
| Schedule | `schedule.trigger` | Cron-triggered timer | `handler schedule "*/5 * * * *" () -> { ... }` |

## HTTP Handlers

HTTP handlers respond to incoming HTTP requests. They specify an HTTP method, a route pattern, and receive a request map.

### Syntax

```skein
handler http METHOD "route" (param) -> {
  -- body
}
```

- **METHOD**: One of `GET`, `POST`, `PUT`, `PATCH`, `DELETE`
- **route**: A string path, optionally with `:param` segments for path parameters
- **param**: The name bound to the request map

The route is a fixed text. It cannot hold a value with `${...}`: a part of the path that changes is a `:param`. It is a path and nothing else, so white space, control characters, `?` and `#` in it are a compile error (E0057). `/search` answers a request whatever its query is.

Only one handler answers a request: the first one in the source with its method and its path. A handler that is left with nothing to answer is a compile error (E0011):

```skein
module Users {
  capability http.in

  handler http GET "/users/:id" (req) -> {
    respond.text(200, req.params.id)
  }

  -- error E0011: 'GET /users/me' never runs, because 'GET /users/:id' answers its requests
  handler http GET "/users/me" (req) -> {
    respond.text(200, "you")
  }
}
```

Write the route with the fixed text above the one with the parameter. Two routes that differ only in the name of a parameter, such as `/users/:id` and `/users/:name`, are the same route.

`skein run` serves all files of `src/` together, in the order of their paths. So a handler is also refused if one in an earlier file answers all its requests.

A path parameter arrives percent-decoded: a request for `/hello/Ada%20Lovelace` on the route `/hello/:name` gives `req.params.name` the value `"Ada Lovelace"`.

### Request Map

The handler parameter receives the request. The compiler knows what is in it, so a field that is not there is an error (E0020):

| Field | Type | Description |
|-------|------|-------------|
| `params` | One `String` field for each `:name` in the route | Path parameters extracted from the route: `req.params.id` for `/users/:id`. Another name is an error |
| `headers` | `Map[String, String]` | Request headers. Their names are in lower case: `Map.get(req.headers, "content-type")`. If a client sends a header twice, the last one counts |
| `body` | `String` | Raw request body. `req.json[T]()` [reads it as a type](#request-body-validation) |
| `method` | `String` | HTTP method (`"GET"`, `"POST"`, etc.) |
| `path` | `String` | Request path, without the query |

**There are no query parameters.** What comes after `?` in an address does not reach the handler. Put such a value in the route or in the body.

**A path parameter is a `String`.** Where a function needs another type, read it from the text first, for example with `Uuid.parse(req.params.id)` or `Int.parse(req.params.number)`. Both give a `Result`. A `?` or a `!` on it answers a wrong address with status 500, so `match` on it to answer 400:

```skein
handler http GET "/pages/:number" (req) -> {
  match Int.parse(req.params.number) {
    Ok(number) -> respond.json(200, { page: number })
    Err(_)     -> respond.json(400, { error: "not a number" })
  }
}
```

**The type of the request has no name in the language**, so no function can take a request and read its fields. Pass the parts that the function needs, such as `req.body`.

### Example

```skein
module UserService {
  capability http.in

  handler http GET "/users/:id" (req) -> {
    let id = req.params.id
    respond.json(200, id)
  }

  handler http POST "/users" (req) -> {
    respond.json(201, "created")
  }
}
```

### Request Body Validation

Use `req.json[T]()` to parse and validate JSON request bodies against a declared type. It gives a `Result`: the value, or an `Err` if the body is not JSON or does not fit the type. A `?` after the call takes the value out. If there is none, the handler ends there, and the client gets status 400 with the list of what is wrong:

```skein
module OrderService {
  capability http.in

  type CreateOrder {
    product_id: String
    quantity: Int @min(1)
  }

  handler http POST "/orders" (req) -> {
    let order = req.json[CreateOrder]()?
    respond.json(201, { ordered: order.product_id })
  }
}
```

To answer in another way, `match` on the result:

```skein
handler http POST "/orders" (req) -> {
  match req.json[CreateOrder]() {
    Ok(order) -> respond.json(201, { ordered: order.product_id })
    Err(why)  -> respond.json(422, { error: why })
  }
}
```

The error is a `JsonError`, a type of the language with two fields:

| Field | Type | Example |
|-------|------|---------|
| `violations` | `List[String]` | `["product_id: expected string", "quantity: must be >= 1"]` |
| `message` | `String` | `"product_id: expected string; quantity: must be >= 1"` |

As JSON it is `{"message": "...", "violations": [...]}`. A function can take one and make one. If a handler passes on one that the program made, with `?` or `!`, the answer is status 400 too:

```skein
fn in_stock(order: CreateOrder) -> Result[CreateOrder, JsonError] {
  match order.quantity <= 10 {
    true  -> Ok(order)
    false -> Err(JsonError { message: "quantity: too many", violations: ["quantity: too many"] })
  }
}
```

The compiler warns about `let order = req.json[CreateOrder]()` if nothing looks at `order` after that, and about a line that has only the call (W0001). In both, the handler goes on with a body that may be wrong.

### Size of the Request Body

A request body can have up to 8 MB (8,000,000 bytes). For a larger one no handler runs, and the client gets status 413 with this body:

```json
{"error": "Request body too large", "max_bytes": 8000000}
```

The whole body is in memory while its handler runs, so the limit is there to protect the service. It is not a setting. Larger files belong in a file store: let the client upload them there, and send the handler their address.

## Queue Handlers

Queue handlers process messages from named message queues. They are triggered asynchronously when a message is published to the subscribed queue.

### Syntax

```skein
handler queue "queue-name" (param) -> {
  -- body
}
```

- **queue-name**: A string identifying the queue to subscribe to
- **param**: The name bound to the message map

### Example

```skein
module OrderWorker {
  capability queue.consume

  type Order {
    product_id: String
    quantity: Int @min(1)
  }

  handler queue "order-events" (msg) -> {
    let order = msg.json[Order]()?
    respond.json(200, order.quantity)
  }

  handler queue "priority-events" (msg) -> {
    respond.json(200, "priority-processed")
  }
}
```

### What a Message Is

A message is the value that some program published, so the compiler cannot know its type. It lets a handler use `msg`, and every part of it, as any type. If the value is a different one when the program runs, the handler crashes or goes on with a wrong value.

`msg.json[T]()` is the way to be sure. It checks the field `body` of the message against `T`, and gives a `Result` like [`req.json[T]()`](#request-body-validation). So publish a map with the data in `body`:

```skein
queue.publish("order-events", { id: "m-1", body: order })
```

All of this is the same for a topic.

### Runtime Behavior

At startup, queue handlers are registered with `Skein.Runtime.Queue`. Messages published to the queue are dispatched to the handler function asynchronously. If a queue has several handlers, each of them gets every message. Messages are delivered in order within a single queue.

## Schedule Handlers

Schedule handlers run on a cron-based schedule. They take no input parameters and execute periodically.

### Syntax

```skein
handler schedule "cron-expression" () -> {
  -- body
}
```

- **cron-expression**: A standard 5-field cron expression (`minute hour day month weekday`). Each field is a list, with commas, of `*`, `n`, `a-b`, `*/n` or `a-b/n`. A step has `*` or a range before it: `*/15` or `0-59/15`, not `0/15`

An expression that is wrong, such as `99 * * * *`, is a compile error (E0057). So is a day that never comes, such as `0 0 31 2 *`.

### Cron Expression Examples

| Expression | Meaning |
|-----------|---------|
| `*/5 * * * *` | Every 5 minutes |
| `0 * * * *` | Every hour on the hour |
| `0 0 * * *` | Daily at midnight |
| `0 9 * * 1` | Every Monday at 9:00 AM |
| `30 8 1 * *` | 8:30 AM on the 1st of each month |

### Example

```skein
module Maintenance {
  capability schedule.trigger

  handler schedule "*/5 * * * *" () -> {
    respond.json(200, "cleanup")
  }

  handler schedule "0 0 * * *" () -> {
    respond.json(200, "daily-report")
  }
}
```

### Runtime Behavior

At startup, schedule handlers are registered with `Skein.Runtime.Schedule`. The runtime triggers handlers at the appropriate times. For testing, handlers can be triggered manually with `Skein.Runtime.Schedule.trigger/1`.

## Topic Handlers

Topic handlers subscribe to named topics and receive every message published to that topic. This is called **fan-out**: every subscriber receives every message.

### Syntax

```skein
handler topic "topic-name" (param) -> {
  -- body
}
```

- **topic-name**: A string identifier for the topic (e.g., `"order.events"`)
- **param**: The message parameter name, bound to the published data

### Example

```skein
module PubsubNotifications {
  capability http.in
  capability topic.consume("order.events")
  capability topic.publish("order.events")

  -- Publish side: an HTTP endpoint fans an event out to every consumer
  handler http POST "/orders" (req) -> {
    topic.publish("order.events", { order_id: "o-1" })
    respond.json(202, "queued")
  }

  -- Email notification: receives every order event
  handler topic "order.events" (msg) -> {
    trace.annotate("email", msg.order_id)
    respond.json(200, "email-sent")
  }

  -- Analytics: also receives every order event (fan-out)
  handler topic "order.events" (msg) -> {
    trace.annotate("analytics", msg.order_id)
    respond.json(200, "analytics-recorded")
  }
}
```

### Topic vs Queue

| | Queue | Topic |
|---|-------|-------|
| Delivery | All handlers of the queue | All subscribers (fan-out) |
| Capability | `queue.consume` | `topic.consume` |
| Use case | Job processing | Notifications, events |
| Publish | `queue.publish(name, data)` | `topic.publish(name, data)` |

Today both deliver in the same way. A queue does not share its messages out among its handlers, so give it one handler if each message is a job to do once.

### Runtime Behavior

At startup, topic handlers are registered with `Skein.Runtime.Topic`. Messages published via `topic.publish(name, data)` are dispatched asynchronously to ALL subscribers. Messages are delivered in order within each subscriber.

## Mixed Handler Types

A module can declare handlers of multiple types. Each type requires its own capability:

```skein
module QueueWorker {
  capability http.in
  capability queue.consume
  capability schedule.trigger

  handler http GET "/health" (req) -> {
    respond.json(200, "ok")
  }

  handler queue "jobs" (msg) -> {
    respond.json(200, "processed")
  }

  handler schedule "*/5 * * * *" () -> {
    respond.json(200, "cleanup")
  }
}
```

## Compilation

All handler types compile to the same pattern:

1. Each handler becomes a `__handler_N__/1` function in the compiled module
2. Handler metadata is returned by `__handlers__/0` with fields: `source`, `method`, `route`, `handler`
3. The `source` field distinguishes handler types: `:http`, `:queue`, `:topic`, `:schedule`

```elixir
# Example __handlers__/0 output for mixed types
[
  %{source: :http, method: :get, route: "/health", handler: :__handler_0__},
  %{source: :queue, method: nil, route: "jobs", handler: :__handler_1__},
  %{source: :schedule, method: nil, route: "*/5 * * * *", handler: :__handler_2__}
]
```

## Response Helpers

Handlers return responses using one of three built-in helpers. Each sets the appropriate HTTP `Content-Type` header automatically.

| Helper | Content-Type | Use When |
|--------|-------------|----------|
| `respond.json(status, body)` | `application/json` | Returning structured data (maps, lists, values) |
| `respond.text(status, body)` | `text/plain` | Returning plain text (health checks, simple strings) |
| `respond.html(status, body)` | `text/html` | Returning HTML pages or fragments |

### Examples

```skein
module HelloHttp {
  capability http.in

  -- JSON API endpoint
  handler http GET "/api/users" (req) -> {
    respond.json(200, "users")
  }

  -- Plain text health check
  handler http GET "/health" (req) -> {
    respond.text(200, "ok")
  }

  -- HTML page
  handler http GET "/page" (req) -> {
    respond.html(200, "<h1>Hello from Skein</h1>")
  }
}
```

All three helpers take two arguments:
- **status**: An `Int`, such as `200`, `201`, `404` or `500`. One that is written out is from 100 to 599
- **body**: The value to send as the response body. `respond.json` takes any value, the other two take a `String` (an `Email` and a `Url` are fine too). Put a number or an id into a text: `"${order.id}"`

Anything else is an error (E0020). The compiler does not know the type of a message or of what `memory.get` gives, so it cannot check such a value.

Call them in the handler. What they give has no type that you can write down, so an `fn` cannot return it.

`respond.json` writes the value as JSON in the form that [Values as JSON](/Skein/language/types/#values-as-json) describes. For `respond.text` and `respond.html`, the body string is sent as-is.

An HTTP handler that ends in any other value answers with status 200 and that value as JSON, as if it had called `respond.json(200, value)`. An `Err` is different: it means that the handler failed.

## When a Handler Fails

A handler failed if it crashed, or if it ended in an `Err`. It makes no difference if the `Err` was passed up with `?` or is the last value of the body:

```skein
handler http GET "/orders/:id" (req) -> {
  let order = store.orders.get(req.params.id)?   -- no such order: the handler fails
  respond.json(200, order)
}
```

This is what a failure does:

| Kind | What happens |
|------|--------------|
| HTTP | The answer is 500 with the body `{"error": "Internal Server Error"}`. It does not say why. The one exception is a `JsonError`, the error of `req.json[T]()`: a request body that does not fit `T` answers 400 with the list of what is wrong |
| Queue, topic | The other handlers of the queue or topic still get the message, and later messages are handled as usual |
| Schedule | The handler runs again at its next time |
| A function given to `timer.*` or `process.spawn` | The task ends. `timer.interval` still starts the next one |

The log names the handler and the error, so the reason is not lost:

```
Skein handler failed: GET /orders/9 ended in Err(:not_found)
```

A crash is logged with its stack trace. For the first three kinds the trace records an error. A 400 for a body that does not fit is the mistake of the caller: it is not in the log, and the trace says `ok`.

**Nothing is tried again.** A message that a handler failed on is not delivered to it a second time. To answer with something better than a 500, `match` on the result:

```skein
handler http GET "/orders/:id" (req) -> {
  match store.orders.get(req.params.id) {
    Ok(order) -> respond.json(200, order)
    Err(_)    -> respond.json(404, "no such order")
  }
}
```

## Idempotent Handlers

The `idempotent(key)` guard keeps a message or request that arrives twice from being processed twice. Place it at the top of a handler body. If a run with the key already succeeded, the handler is skipped. The key is a `String`. An id goes into a text: `idempotent("order:${order.id}")`.

```skein
module BillingWorker {
  capability queue.consume

  handler queue "billing.events" (msg) -> {
    idempotent(msg.id)

    -- Not reached if a run with this msg.id already succeeded
    let amount = msg.body
    respond.json(200, amount)
  }
}
```

**How it works:**

1. The first run with a key claims it and goes on. The claim is atomic, so of two requests that arrive at the same moment only one gets it
2. If that run succeeds, every later run with the key is skipped
3. If that run fails, the key is free again, and a retry does the work
4. If that run is still going on, the second run fails. It is not skipped, because nobody knows yet whether the work will be done
5. A handler may claim more than one key. If it is skipped at a later one, the ones before it are free again, because their work was not done
6. Keys expire after a configurable TTL (default: 1 hour), allowing reprocessing after expiry

A run fails [in the ways described above](#when-a-handler-fails). An HTTP handler that answers with a status of 400 or more counts as failed too: the caller was told that it did not work, so its retry must not be skipped.

**What it does not do:**

- It is not exactly-once processing. A run that fails halfway does not undo what it did before that, and the retry starts at the beginning. Put the step that must not happen twice last, or send the key on to the service that does it
- The keys are in memory. They are gone when the VM restarts, and each node has its own
- It does not try anything again. A failed message is processed only if somebody publishes it again

**Constraints:**

- `idempotent()` can only be used in the body of a handler. In a function, a tool, an agent or a test it is an error (`E0035`). To start one agent for each key, put it in the handler that starts the agent.
- The key argument must be a `String` expression.
- All handlers share one set of keys. Two handlers of one queue or topic that both call `idempotent(msg.id)` would skip each other, so give each its own prefix: `idempotent("billing:${msg.id}")`.

**What a second run does:**

| Handler Type | The first run succeeded | The first run is still going on |
|-------------|--------------|--------------|
| HTTP | Answers 200 `"already processed"` | Answers 409 `{"error": "Already in progress"}` |
| Queue, topic | Drops the message | Fails, with the key in the log |
| Schedule | Skips the invocation | Fails, with the key in the log |

A run that is skipped leaves an `[idempotent] skip` event with the key, so `skein trace` shows why nothing else happened in it.

## Capability Requirements

The analyzer checks that each handler type has its required capability declared. Missing capabilities produce error `E0012`:

```
Error: src/orders.skein:2: Capability 'queue.consume' required but not declared. Queue handlers require this capability.
  hint: Add a capability declaration to the module: capability queue.consume
  note: `capability queue.consume` changes what the program is allowed to do, not the code. Get it approved first.
```
