---
title: Supervisors
description: Agents that start with the service, and what happens when one of them crashes.
---

## Overview

A `supervisor` starts agents together with the service, and starts them again when they crash. It is an OTP supervisor, and `skein run` runs it for as long as the service lives.

You need one only for agents that belong to the service itself:

- The HTTP server and the handlers of a module start without a supervisor.
- An agent for each request or message is started by the handler, with [`RefundAgent.start(...)`](/Skein/language/agents/). It can run as many times as there are requests.

## Example

```skein
module HelpPages {
  capability http.in
  capability store.table("pages", Page)

  type Page {
    topic: String @primary
    text: String
  }

  supervisor Writers {
    child Writer { topic: "refunds" }
    child Writer { topic: "shipping" }
    child Writer { topic: "history", restart: temporary }
    strategy: one_for_one
    max_restarts: 5 per 60s
  }

  agent Writer {
    capability model("anthropic", "claude-opus-4-8")

    state { topic: String }
    enum Phase { Writing -> [] }

    on start(topic: String) -> {
      transition(Phase.Writing)
    }

    on phase(Phase.Writing) -> {
      let text = llm.chat("claude-opus-4-8", "Write a help page.", state.topic)!
      store.pages.put(Page { topic: state.topic, text: text })!
      stop()
    }
  }

  handler http GET "/help/:topic" (req) -> {
    match store.pages.get(req.params.topic) {
      Ok(page) -> respond.text(200, page.text)
      Err(_) -> respond.text(404, "There is no such page yet")
    }
  }
}
```

Three agents start with this service, and each writes one page. If a model call fails, the `!` crashes the agent. The supervisor then starts a new one, except for the page about history. [`examples/supervisor.skein`](https://github.com/kormie/Skein/blob/main/examples/supervisor.skein) is a longer version that you can run.

## Children

A child is an agent of the same module. Any other name is a compile error ([E0047](/Skein/compiler/errors/)) that lists the agents the module has. To start an agent of another module, put the supervisor into that module. The same agent can be a child more than once.

### Options

The options of a child are the parameters of the agent's `on start`, and `restart`. They are checked like a call to `Writer.start(...)`: a name that `on start` does not have, a parameter that is missing, and a value of the wrong type are errors.

```skein
supervisor Main {
  child Importer { region: "eu", batch: 500, dry_run: false, restart: permanent }
}

agent Importer {
  on start(region: String, batch: Int, dry_run: Bool) -> { ... }
}
```

A value is written out: a literal, a list, a map, a record or an enum variant, or a call of the standard library such as `Duration.minutes(5)`. A variable, a function of the module or an effect is an error, because the agents start before anything else of the program runs. Compute such a value in `on start`.

A child needs no `capability process.spawn`. The declaration itself is the permission to start the agent.

### Restart policy

An agent crashes when a `!` meets an `Err`, when a handler ends with an `Err`, or on any other failure at runtime. `restart` says what its supervisor does then:

| `restart` | After a crash | After `stop()` | Use it for |
|--------|----------|----------|----------|
| `transient` | Started again | Not started again | Work that comes to an end. This is the default |
| `permanent` | Started again | Started again | An agent that should never end |
| `temporary` | Not started again | Not started again | Work that the service can do without |

An agent that waits after a `suspend` has not ended, so its supervisor leaves it alone.

Restarts come at once, without a pause. That helps against a failure that is gone a moment later. For a failure that lasts, such as an outage of another service, use a `match` on the result in the agent. With a crash, such an agent either uses up [`max_restarts`](#when-a-supervisor-gives-up), or it is started again without end.

## Strategy

`strategy:` says what happens to the other children when one is started again:

| Strategy | What is started again |
|----------|----------|
| `one_for_one` | Only the agent that crashed. This is the default |
| `one_for_all` | All agents of the supervisor |
| `rest_for_one` | The agent that crashed, and those declared after it |

With `one_for_all` and `rest_for_one` that includes agents that had already finished: they do their work once more. An agent with `restart: temporary` is stopped with the others and does not come back.

## A restarted agent begins from the beginning

A supervisor does not repair an agent. It starts a new one in its place:

- `on start` runs again, with the same arguments.
- The new agent has a new instance id. The keys of its [memory](/Skein/language/agents/#memory) contain that id, so the new agent cannot see what the old one put there. The old values stay in the table, but no agent reads them.
- The phase is not saved. The new agent goes through all phases from the first one.

**So a crash after a side effect repeats the side effect.** An agent that asks a payment service for a refund, and crashes before it has written that down, asks for the refund again. Three things help:

- Make the step one that can be repeated. The agent above replaces a page, so it does not matter how often it does so.
- Put an idempotency key into the request, if the other service checks one. The key must be the same at the next attempt, so make it from the arguments of `on start` and not with `uuid.new()`.
- Write what is already done into `store`, which the agents of a module share, and look there first. This makes a repetition rare but not impossible, because a crash can come between the request and the write.

The last one helps only while the service runs. `store` is in memory, so after a deploy, or after a supervisor has given up, it is empty, and every child does its work again. Only the first two help then.

## When a supervisor gives up

`max_restarts: 5 per 60s` allows 5 restarts in any 60 seconds, of all agents of the supervisor together. When it is left out, the limit is 3 in 5 seconds, as in OTP. After more than that the supervisor stops its agents and gives up.

The service then ends too. That is the rule of OTP: a supervisor that gives up is a failure for the level above, and above it is the service. A service that has lost its agents and still answers requests would look healthy and not be. `skein run` prints one line and exits with status 1:

```
Error: the service has stopped. Supervisor 'Writers' gave up: it had to restart its agents more than 5 times in 60 seconds. The last error was in 'Writer': {"retry_after_ms":60000,"type":"RateLimit"}
```

Whatever started the service, such as systemd or Kubernetes, can now start it afresh, with an empty `store`. A crash of an agent with `restart: temporary` does not count, so an agent that the service can do without never takes it down.

**The limit catches only agents that fail fast.** With `5 per 60s`, an agent that alone takes more than 12 seconds to fail never reaches it, and is started again without end. With `3 per 5s`, 2 seconds are enough. Each attempt repeats its model calls, and you pay for them. A model that does not answer is such a case: the call fails after 2 minutes. If that can happen, use a `match` or `restart: temporary`.

## Start of the service

The supervisors start in the order of the source, and so do the children of each. A child starts when `on start` of the one before it has ended. Phases run after that, side by side. The HTTP server starts last.

If an `on start` fails, the service does not start:

```
Error: Supervisor 'Main' could not start 'Importer': no such region: mars
```

Only an agent with `restart: temporary` is left out instead. The service starts without it, and prints a warning that says why.

`skein test` starts no supervisors.

## In the trace

The event log says how each agent ended, and what started it again. The second start has a new id, because it is a new agent:

```
$ skein trace --kind agent
Traces (5):
  2026-01-05T09:30:02.204Z [agent] Writer went to Writing (id 77c1...)
  2026-01-05T09:30:02.204Z [agent] Writer started by supervisor 'Writers' (id 77c1...)
  2026-01-05T09:30:02.203Z [agent] Writer crashed in Writing: {"retry_after_ms":60000,"type":"RateLimit"} (id 0a1b...)
  2026-01-05T09:30:02.020Z [agent] Writer went to Writing (id 0a1b...)
  2026-01-05T09:30:02.020Z [agent] Writer started by supervisor 'Writers' (id 0a1b...)
```

An agent that was stopped from outside, because the service ends or because of a sibling, leaves no last line. When a supervisor gives up, the log has the same sentence that `skein run` prints.

## Runtime Metadata

A compiled module lists its supervisors in `__supervisors__/0`, which `Skein.Runtime.SupervisorHost` reads:

```elixir
mod.__supervisors__()
# => [
#   %{
#     name: "Writers",
#     strategy: :one_for_one,
#     max_restarts: {5, 60},
#     children: [
#       %{
#         target: "Writer",
#         agent: Skein.Agent.HelpPages.Writer,
#         args: %{topic: "refunds"},
#         restart: :transient
#       },
#       ...
#     ]
#   }
# ]
```

`max_restarts` is `nil` when the source leaves it out.

## Errors

| Code | Severity | Description |
|------|----------|-------------|
| E0047 | error | A child is not an agent of this module |
| E0046 | error | A child is an agent without an `on start` handler |
| E0026 | error | An option that `on start` does not have, one that is missing, or one that is given twice |
| E0020 | error | An option with a value of the wrong type, or one that is not written out |
| E0040 | error | A strategy other than the three above |
| E0041 | error | A number in `max_restarts` is not greater than 0 |
| E0011 | error | Two supervisors of the module have the same name |
| E0001 | error | `strategy`, `max_restarts` or `restart` is written twice |
| E0042 | warning | The supervisor has no children |
