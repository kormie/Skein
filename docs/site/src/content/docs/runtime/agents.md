---
title: Agents
description: How Skein agents compile to gen_statem state machines and run on the BEAM.
---

## Overview

Agents are the core construct in Skein for building stateful, phase-driven services. Each agent is a state machine with:

- A **Phase** enum defining valid states and transitions
- **State** fields: the start parameters that every phase can read
- An **`on start`** handler that initializes the agent
- **`on phase`** handlers that execute when entering each phase
- **Capabilities** for memory, LLM, HTTP, and other effects

At runtime, agents compile to `:gen_statem` processes managed by `Skein.Runtime.Agent`.

## Skein Source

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
    let decision = llm.chat("claude-opus-4-8", "Evaluate refund. Reply approve or deny.", state.amount)
    match decision {
      Ok("approve") -> transition(Phase.Approved)
      _ -> transition(Phase.Denied)
    }
  }

  on phase(Phase.Approved) -> {
    emit RefundApproved { amount: state.amount }
    transition(Phase.Done)
  }

  on phase(Phase.Denied) -> {
    emit RefundDenied { amount: state.amount }
    transition(Phase.Done)
  }

  on phase(Phase.Done) -> {
    stop()
  }
}
```

## Compilation

The compiler processes agents through all four analyzer passes:

1. **Name resolution** -- registers the agent, its Phase enum variants, state fields, and handlers
2. **Type checking** -- checks handler expressions, and that each `state` field has the type of the `on start` parameter that fills it
3. **Capability checking** -- verifies `memory.kv`, `model`, `http.out`, `store.table` capabilities against effect calls in handlers
4. **Transition checking** -- validates that every `transition(Phase.X)` call, wherever it is in a handler, targets a phase that the handler's phase has an arrow to

### Generated Module

An agent named `RefundBot` compiles to `Elixir.Skein.Agent.RefundBot` with these functions:

| Function | Purpose |
|----------|---------|
| `start_link/1` | Start the agent with initial params |
| `__phases__/0` | Return phase metadata (variants and valid transitions) |
| `__state_fields__/0` | Return the names of the `state` fields that `on start` fills |
| `__enums__/0` | Return the JSON Schema of the `Phase` enum |
| `__start_handler__/2` | Execute the `on start(...)` handler |
| `__phase_handler__/3` | Execute phase-specific handlers, dispatched by phase atom |

The capabilities of an agent are built into each effect call that it makes. Unlike a module, an agent has no `__capabilities__/0`.

### Nesting Inside Modules

Agents can be declared inside a module:

```skein
module RefundService {
  capability model("anthropic", "claude-opus-4-8")

  type RefundDecision { action: String }

  agent RefundAgent {
    capability memory.kv("refund_sessions")
    -- ...
  }
}
```

A nested agent compiles to its own BEAM module namespaced under the parent
(`Skein.Agent.RefundService.RefundAgent`) alongside the module's
(`Skein.User.RefundService`). It sees the module's `type` declarations (so
`llm.json[RefundDecision]` works in handlers) and the module's capabilities
apply to it in addition to its own. An agent can also have a file of its own. Then
only Elixir code can start it.

An agent has no `type` blocks of its own, so an agent that needs a named type, for
`llm.json[T]` say, goes inside the module that declares it.

### Transition Validation (E0030)

The analyzer checks transition validity at compile time. Given the Phase enum:

```skein
enum Phase {
  Review -> [Approved, Denied]
  Approved -> [Done]
  Denied -> [Done]
  Done -> []
}
```

A `transition(Phase.Done)` call inside `on phase(Phase.Review)` would be a compile error -- `Review` can only transition to `Approved` or `Denied`.

The runtime checks each `transition` from a phase again, with `__phases__/0`. This finds a mistake of the compiler, or a module that something else made. The agent then crashes with `{:handler_failed, phase, reason}`, and the event log says why: `cannot go from phase 'Review' to 'Done'. The phase graph lets it go only to: Approved, Denied`.

## Runtime

### Process Lifecycle

`Skein.Runtime.Agent` drives the `:gen_statem`. It runs `on start`, then one phase after another:

```
start
    │
    ▼
__start_handler__(args, state)
    │
    ├── transition(Phase.X)  → __phase_handler__(:x, state, events)
    │                              │
    │                              ├── transition(Phase.Y) → the handler of :y
    │                              ├── suspend(reason)     → waits for a resume
    │                              └── stop()              → ends, reason :normal
    ├── suspend(reason)      → waits for a resume
    └── stop()               → ends, reason :normal
```

A phase runs as an internal event of the state machine. Internal events go before messages, so a call such as `get_phase/1` is answered when the agent has nothing left to do by itself.

### Starting an Agent

There are three ways to start one:

| Started by | Supervised by | After a crash |
|------------|---------------|---------------|
| `RefundBot.start(...)` in a Skein module | `Skein.Runtime.AgentSupervisor` | Not started again |
| A `supervisor` declaration | An OTP supervisor of its own | What the declaration says |
| `Skein.Agent.RefundBot.start_link(%{...})` in Elixir | The calling process, by a link | What the caller does |

`RefundBot.start(...)` compiles to `Skein.Runtime.Agent.start_instance/4`. It checks `capability process.spawn`, starts the process with the test rules and scenario providers of the caller, waits until `on start` has ended, and returns the instance id. In a test it waits until the agent has nothing left to do. If `on start` fails, the caller gets an `Err` with the reason.

`start_link/1` takes a map keyed by the `on start(...)` parameter names.

### Querying Agent State

The query API works on agents that are alive. An agent that waits for a person is. This is the `Review` agent from [Testing Agents](/Skein/language/agents/#testing-agents), which suspends in its first phase:

```elixir
{:ok, pid} = Skein.Agent.Reviews.Review.start_link(%{ticket_id: "t-1"})

Skein.Runtime.Agent.get_phase(pid)
#=> :suspended

Skein.Runtime.Agent.get_state(pid)
#=> %{ticket_id: "t-1"}

Skein.Runtime.Agent.is_suspended?(pid)
#=> true

# What it has emitted so far
Skein.Runtime.Agent.get_events(pid)
#=> []

# The id that the event log and `Review.resume(id, ...)` use
Skein.Runtime.Agent.instance_id(pid)
#=> "0a1b..."
```

RefundBot above is different: it runs straight through to `Phase.Done`, whose
handler calls `stop()`, so the process ends on its own, and
`get_phase/1` on it exits with `:noproc`. What it did is in the EventStore: every
`emit` is a `:user_event` with the agent name, instance id, and phase (`:"on start"`
for one in `on start`):

```elixir
{:ok, _pid} = Skein.Agent.RefundBot.start_link(%{request_id: "abc", amount: 100})

Skein.Runtime.EventStore.query(kind: :user_event)
#=> [%{kind: :user_event, event: "RefundDenied", data: %{amount: 100},
#      agent: "RefundBot", instance_id: "...", phase: :denied, ...}]
```

### Handler Results

A compiled handler returns `{outcome, events}`. The events are the ones that it emitted, for `get_events/1`. The outcome is one of these:

| Outcome | From | Meaning |
|---------|------|---------|
| `{:transition, phase}` | `transition(Phase.X)` | Go to `phase` and run its handler. From another phase, only if the phase graph has an arrow to it |
| `{:suspend, reason}` | `suspend(reason)` | Wait for a resume |
| `:stop` | `stop()` | End the process normally |
| `{:value, {:error, error}}` | A handler that ends with an `Err` | Crash with `{:handler_failed, phase, error}`, with `:"on start"` in place of the phase if it was `on start` |
| `{:value, value}` | A handler that ends with any other value | Do nothing more, and log one warning |

`transition`, `stop` and `suspend` leave the handler by a throw that only the runtime catches, so they work in any expression. What a handler returns as its last value is always inside `{:value, ...}`, so no value of the program can be taken for a transition.

`emit` appends the event to the EventStore at once. Events from before a crash are there.

### Suspending and Resuming

After `suspend(reason)` the process is alive and runs no handler. See [Language > Agents: Suspending and Resuming](/Skein/language/agents/#suspending-and-resuming) for `RefundAgent.resume(id, Phase.Refund)`, the way to resume an agent from Skein.

From Elixir, with the `Review` agent from above:

```elixir
Skein.Runtime.Agent.get_suspend_reason(pid)
#=> "Close t-1?"

# The phase graph has no arrow from Waiting to Waiting
Skein.Runtime.Agent.resume(pid, :waiting)
#=> {:error, {:invalid_transition, :waiting, :waiting, [:closed]}}

Skein.Runtime.Agent.resume(pid, :closed)
#=> :ok
```

A resume goes along an arrow of the phase that suspended, like any transition. An agent that `on start` suspended can go to any phase. If the agent is not suspended, `resume/2` returns `{:error, :not_suspended}`.

### The Life of an Agent in the Event Log

An agent writes each step to the event log, as an event of kind `:agent` with its name (`agent`) and its id (`instance_id`):

| `method` | When | With |
|---|---|---|
| `:start` | `on start` has ended, or the agent did not start | `outcome`, `error` |
| `:transition` | It goes to another phase | `phase`, `to` |
| `:suspend` | It waits for a person | `phase`, `reason` |
| `:resume` | Somebody sent it on, or tried to | `phase`, `to`, `outcome`, `error` |
| `:idle` | A handler ended without `transition`, `stop` or `suspend` | `phase` |
| `:stop` | It is done | `phase`, `outcome` |
| `:crash` | It failed | `phase`, `outcome`, `error` |

`skein trace` shows each of them as a sentence that ends with the id:

```
[agent] RefundAgent suspended in Review: Approve the refund for ticket t-1? (id 0a1b...)
```

`skein run` also prints that line when it happens, because somebody has to act on it.

An agent that is killed, or that still runs when the service stops, has no time to write a last event. After a restart, an agent whose newest event is a `:suspend` is gone, and has to be started again.

## Memory Integration

What one phase leaves for a later one goes into `memory.kv`. It is lost when the VM stops:

```skein
agent SessionTracker {
  capability memory.kv("sessions")

  enum Phase {
    Active -> []
  }

  on start(session_id: String, data: String) -> {
    memory.put(session_id, data)
    memory.put("current", session_id)
    transition(Phase.Active)
  }

  on phase(Phase.Active) -> {
    let session_id = memory.get("current")!
    let data = memory.get(session_id)!
    trace.annotate("session_data", data)
    stop()
  }
}
```

The namespace comes from `capability memory.kv(namespace)`, of which an agent has at most one, so a call has only the key. All memory is in one ETS table, `:skein_memory`, with `{namespace, agent, key}` as the key. `agent` is the name and the id of the agent that the code works for, or `{nil, nil}` outside agents. So an agent sees only its own keys, and nobody else sees them. In the event log the name and the id are in front of the key.

Which agent that is, is in the process dictionary. `process.spawn` and `timer.*` hand it on to the work that an agent gives them (`Skein.Runtime.Memory.bind/1`), so that work finds the memory of the agent. `tool.call` takes it away while the `implement` block runs (`Skein.Runtime.Memory.outside_agents/1`), so a tool finds the same memory whoever calls it. An agent that a task or a tool starts is a new one, with a memory of its own.

## LLM Integration

`llm.json[T]` needs a named type, so this agent is [inside a module](#nesting-inside-modules):

```skein
module ClassifyService {
  capability model("anthropic", "claude-opus-4-8")

  type Decision {
    action: String
  }

  agent Classifier {
    capability memory.kv("classifier")

    enum Phase {
      Classify -> []
    }

    on start(text: String) -> {
      memory.put("text", text)
      transition(Phase.Classify)
    }

    on phase(Phase.Classify) -> {
      let text = memory.get("text")!

      -- Unstructured text response
      let analysis = llm.chat("claude-opus-4-8", "Classify this input", text)
      trace.annotate("analysis", analysis)

      -- Schema-constrained JSON response (uses the module's Decision type)
      let decision = llm.json[Decision](
        model: "claude-opus-4-8",
        system: "Decide the action. Return JSON.",
        input: text
      )
      memory.put("decision", decision)

      stop()
    }
  }
}
```

The `[llm]` section of `skein.toml` says which backend answers. Without one, `Skein.Runtime.Llm.TestBackend` gives a fixed answer. See [`Skein.Runtime.Llm`](/Skein/runtime/overview/#skeinruntimellm).
