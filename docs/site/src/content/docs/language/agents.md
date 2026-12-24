---
title: Agents
description: Declaring and building stateful AI agents in Skein with phases, transitions, LLM integration, memory, tools, and events.
---

## Overview

Agents are Skein's core construct for building **stateful, phase-driven AI services**. An agent is a state machine where each phase can call LLMs, invoke tools, read/write memory, emit events, and transition to the next phase. At runtime, an agent is an Erlang process, a `gen_statem` of OTP.

Agents are designed for workflows like:
- Evaluating a refund request by analyzing a ticket, deciding eligibility, and issuing the refund
- Triaging an incident by classifying severity, routing to the right team, and escalating if needed
- Processing an order through validation, payment, fulfillment, and notification stages

## Agent Syntax

```skein
agent <Name> {
  capability <effect>

  state {
    <field>: <Type>
  }

  enum Phase {
    <Variant> -> [<Target>, ...]
    ...
  }

  on start(<params>) -> {
    -- initialization logic
    transition(Phase.<Variant>)
  }

  on phase(Phase.<Variant>) -> {
    -- phase logic
    transition(Phase.<NextVariant>)
  }

  fn <name>(<params>) -> <ReturnType> {
    -- helper functions
  }
}
```

### Main Elements

An agent that does something has:

| Element | Purpose |
|---------|---------|
| `enum Phase { ... }` | Defines valid states and transitions between them |
| `on start(...)` | Initialization handler — runs when the agent is created |
| `on phase(Phase.X)` | Phase handler — runs when the agent enters phase X |

The compiler accepts an agent without them. One without `on start` cannot be started (E0046).

### Optional Elements

| Element | Purpose |
|---------|---------|
| `capability` | Declares effects the agent may use (LLM, memory, HTTP, etc.) |
| `state { ... }` | Names the start parameters that every phase can read (see [State](#state)) |
| `fn` | Helper functions for the handlers of the agent. Nothing else in Skein can call them |

## Phase Enum and Transitions

The `Phase` enum declares which states the agent can be in and which transitions are valid. The `->` syntax specifies allowed target phases. Only `enum Phase` of an agent has arrows: in any other enum they are a syntax error (E0001).

```skein
enum Phase {
  Analyze  -> [Refund, Done]    -- Analyze can go to Refund or Done
  Refund   -> [Done, Failed]    -- Refund can go to Done or Failed
  Failed   -> [Analyze]         -- Failed can retry by going back to Analyze
  Done     -> []                -- Done is terminal (no transitions out)
}
```

### Compile-Time Validation

The Skein analyzer validates transitions at compile time:

- **Invalid transition (E0030):** Transitioning to a phase that is not in the current phase's declared target list is a compile error. With the enum above, `transition(Phase.Failed)` inside `on phase(Phase.Analyze)` is an E0030 error because `Failed` is not in `Analyze`'s target list (`Analyze -> [Refund, Done]`). The hint names the phases that are allowed. Adding the arrow to the enum would also make the error go away, but that changes the rules of the agent, so the compiler labels that fix `rules`.
- **Phase that is never reached (E0031):** Follow the arrows from the phases that `on start` goes to. A phase that you do not come to gets a warning. If `on start` calls `suspend`, a resume can go to any phase, so none gets one.
- **Missing phase handler (E0032):** Every phase variant must have a corresponding `on phase(Phase.X)` handler.
- **Handler without a phase (E0030):** An `on phase(Phase.X)` for a phase that is not in the enum would never run.
- **Second handler (E0011):** A phase has one handler, and an agent has one `on start`.

## Lifecycle

### Starting an Agent

Call `start` on the name of the agent, with the parameters of its `on start` handler:

```skein
handler http POST "/orders/:id" (req) -> {
  let id = OrderProcessor.start(order_id: req.params.id, amount: 100)!
  respond.json(202, { id: id })
}
```

This works in the functions, handlers and tools of the module that declares the agent, and in its agents. It needs `capability process.spawn`, and the arguments are checked like those of any call.

Another module can call a [tool](/Skein/language/tools/) of that module which starts the agent. An agent in a file of its own has no module that could do it. Only [Elixir code](/Skein/runtime/agents/#starting-an-agent) can start it, or the agent itself. If your program has to start it, put the agent inside a module.

`start` returns `Result[String, String]`. `Ok` holds the id of the agent. Every event of the agent has the same id, so give it to whoever asked, and they can find the agent again.

The call returns when `on start` has run. The phases run after that, and nobody waits for them: the handler above answers at once, even if the first phase calls a model that takes half a minute. (Only a test waits, see [Testing Agents](#testing-agents).) When the agent crashes later, its caller does not notice, and the agent is not started again. An agent that must always be there belongs in a [supervisor](#supervision).

The `on start` handler runs once. It receives the parameters and goes to a first phase, or stops:

```skein
agent OrderProcessor {
  state { amount: Int }

  enum Phase {
    Validate -> [Process, Reject]
    Process -> [Done]
    Reject -> [Done]
    Done -> []
  }

  on start(order_id: String, amount: Int) -> {
    emit OrderReceived { order_id: order_id }
    transition(Phase.Validate)
  }

  on phase(Phase.Validate) -> {
    match state.amount > 0 {
      true -> transition(Phase.Process)
      false -> transition(Phase.Reject)
    }
  }

  on phase(Phase.Process) -> {
    transition(Phase.Done)
  }

  on phase(Phase.Reject) -> {
    transition(Phase.Done)
  }

  on phase(Phase.Done) -> {
    stop()
  }
}
```

### Phase Execution

When a phase handler runs via `transition(Phase.X)`, the gen_statem moves to state `:x` and queues an internal `:execute_phase` event. The handler for that phase then executes. This means phase handlers run **sequentially** — one phase completes before the next begins.

### Stopping

Call `stop()` to terminate the agent normally. This is typically done in terminal phases:

```skein
on phase(Phase.Done) -> {
  stop()
}
```

### Suspending and Resuming

Call `suspend(reason)` when a person has to decide. The agent then does nothing until somebody resumes it:

```skein
on phase(Phase.Review) -> {
  suspend("Approve the refund for ticket ${state.ticket_id}?")
}
```

`skein run` prints the question with the id of the agent, and `skein trace` shows it later:

```
[agent] RefundAgent suspended in Review: Approve the refund for ticket t-1? (id 0a1b...)
```

`resume` on the name of the agent sends it on. It takes the id that `start` returned, and the phase to go to:

```skein
handler http POST "/refunds/:id/approve" (req) -> {
  match RefundAgent.resume(req.params.id, Phase.Refund) {
    Ok(id) -> respond.json(202, { id: id })
    Err(why) -> respond.json(409, { error: why })
  }
}
```

A resume follows the phase graph like every other transition: `Review` must have an arrow to `Refund`. So the graph also says what a person may decide. A phase that the agent does not have is a compile error. The call returns an `Err` with a reason if the arrow is missing, if the agent is not suspended, or if no agent with this id is running. A suspended agent lives in the memory of the service, so it is gone after a restart.

Like `start`, `resume` needs `capability process.spawn`.

Elixir code resumes an agent by its process id, under the same rule. See [Runtime > Agents: Suspending and Resuming](/Skein/runtime/agents/#suspending-and-resuming).

### Leaving a Handler

`transition`, `stop` and `suspend` leave the handler at once, from any place in an expression. They have no value, so an arm of a `match` that ends in one does not have to agree with the other arms:

```skein
on phase(Phase.Analyze) -> {
  let summary = match llm.chat("claude-opus-4-8", "Summarize.", state.ticket) {
    Ok(text) -> text
    Err(_) -> transition(Phase.Failed)
  }
  emit Summarized { summary: summary }
  transition(Phase.Done)
}
```

When the call fails, the agent goes to `Failed` and emits nothing. Code that can never run because of this gets a warning (W0003).

Every handler should end in one of the three:

- If it ends with an `Err`, also one that `?` passed up, the agent crashes and the log says why.
- If it ends with any other value, the agent stays where it is and does nothing more. The log gets a warning that names the agent and the phase.

### Control Flow Summary

| Construct | Meaning |
|-----------|---------|
| `transition(Phase.X)` | Move to phase X and execute its handler |
| `stop()` | Terminate the agent process normally |
| `suspend(reason)` | Wait until somebody resumes the agent |
| `emit EventName { field: value }` | Record a domain event |

## State

`state` names the start parameters that every phase can read. A field gets the value of the `on start` parameter with the same name, and phases read it as `state.<field>`:

```skein
agent RefundBot {
  state {
    ticket_id: String
  }

  enum Phase {
    Analyze -> [Done]
    Done -> []
  }

  on start(ticket_id: String, channel: String) -> {
    emit Asked { channel: channel }
    transition(Phase.Analyze)
  }

  on phase(Phase.Analyze) -> {
    emit Analyzing { ticket_id: state.ticket_id }
    transition(Phase.Done)
  }

  on phase(Phase.Done) -> {
    stop()
  }
}
```

The compiler checks it:

- A field and its parameter have the same type. Anything else is an error (E0020).
- A field without a parameter can never have a value. Reading it is an error (E0045), and the hint says to add it to `on start(...)`.
- A parameter without a field, like `channel` above, is only there in `on start`.
- A field has no annotations such as `@min(1)`, because they would have no effect here (E0025). Check the value in `on start`.

`state` does not change while the agent runs. What one phase works out for a later one goes into [memory](#memory). The `fn`s of an agent do not see `state`: pass them what they need.

## Capabilities

Agents declare capabilities just like modules. Common agent capabilities:

| Capability | Purpose |
|-----------|---------|
| `capability model("claude-opus-4-8")` | Use an LLM model |
| `capability memory.kv("sessions")` | Scoped key-value storage |
| `capability http.out("api.example.com")` | Make outbound HTTP calls |
| `capability store.table("tickets", Ticket)` | Records kept in memory, typed by the `Ticket` record |
| `capability tool.use(Stripe.CreateRefund)` | Call a declared tool |

```skein
agent Classifier {
  capability model("anthropic", "claude-opus-4-8")
  capability memory.kv("classifications")

  enum Phase {
    Classify -> []
  }

  on start(text: String) -> {
    memory.put("text", text)
    transition(Phase.Classify)
  }

  on phase(Phase.Classify) -> {
    let text = memory.get("text")!
    let label = llm.chat("claude-opus-4-8", "Classify this text.", text)!
    memory.put("latest_label", label)
    stop()
  }
}
```

## LLM Integration

Agents can call LLM models for decision-making via the `llm.*` effects:

### `llm.chat` — Unstructured Text

```skein
on phase(Phase.Analyze) -> {
  let text = memory.get("text")!
  let analysis = llm.chat("claude-opus-4-8", "Analyze this input", text)!
  -- analysis is a String
}
```

### `llm.json` — Schema-Constrained JSON

```skein
type Decision {
  action: String @one_of(["approve", "deny"])
  amount: Int @min(0)
  reason: String
}

on phase(Phase.Decide) -> {
  let description = memory.get("ticket_description")!
  let decision = llm.json[Decision](
    "claude-opus-4-8",
    "Decide if this warrants a refund",
    description
  )!
  -- decision is validated against the Decision type's JSON Schema
}
```

### `llm.stream` — Streaming Responses

```skein
on phase(Phase.Generate) -> {
  let data = memory.get("data")!
  let result = llm.stream("claude-opus-4-8", "Generate a report", data)
  -- the whole text. With `&some_fn` as a last argument, that function gets each piece,
  -- but only when the answer is complete
}
```

All LLM calls require a `capability model("model-name")` declaration and are automatically traced.

## Memory

Agents use `memory.kv` for scoped key-value storage that persists across phase transitions:

```skein
agent SessionTracker {
  capability memory.kv("sessions")

  enum Phase {
    Active -> []
  }

  on start(user_id: String) -> {
    memory.put("current_user", user_id)
    transition(Phase.Active)
  }

  on phase(Phase.Active) -> {
    trace.annotate("user", memory.get("current_user")!)
    trace.annotate("keys", memory.list("user:"))
    memory.delete("old_key")
    stop()
  }
}
```

Every agent has a memory of its own, also when two agents of the same kind run at the same time. No other code can read or list its keys. The work that an agent gives to `process.spawn` or `timer.*` uses the memory of that agent. A tool does not, whoever calls it: handlers, the functions that they call, and tools share one memory. So give a tool what it needs in its input.

Each namespace requires a `memory.kv` capability declaration. Memory is backed by a single ETS table (`:skein_memory`) keyed by `{namespace, agent, key}`.

## Events

Use `emit` to record domain events. Events are append-only and queryable via `get_events/1` on the agent process:

```skein
on phase(Phase.Approved) -> {
  let ticket_id = memory.get("ticket_id")!
  let amount = memory.get("amount")!
  emit RefundIssued {
    ticket_id: ticket_id,
    amount: amount,
    refund_id: "ref_123"
  }
  transition(Phase.Done)
}
```

An `emit` has no value. It goes on a line of its own, or at the end of a `match` arm whose value is not used. Anywhere else it is an error (E0020).

## Tool Calling

Agents can invoke declared tools for external integrations:

```skein
agent PaymentAgent {
  capability tool.use(Stripe.CreateRefund)
  capability memory.kv("payments")

  enum Phase {
    Refund -> [Done, Failed]
    Done -> []
    Failed -> []
  }

  on start(customer_id: String, amount: Int) -> {
    memory.put("customer_id", customer_id)
    memory.put("amount", amount)
    transition(Phase.Refund)
  }

  on phase(Phase.Refund) -> {
    let customer_id = memory.get("customer_id")!
    let amount = memory.get("amount")!
    let result = tool.call(Stripe.CreateRefund, {
      customer_id: customer_id,
      amount: amount
    })
    match result {
      Ok(refund) -> transition(Phase.Done)
      Err(e) -> transition(Phase.Failed)
    }
  }

  on phase(Phase.Done) -> {
    stop()
  }

  on phase(Phase.Failed) -> {
    stop()
  }
}
```

Tool calls require `capability tool.use(ToolName)` and are traced with timing and outcome.

## Helper Functions

Agents can declare `fn` functions, callable from the agent's own handlers and other helper functions (and, for a nested agent, the enclosing module's `fn`s are callable too):

```skein
agent UtilAgent {
  enum Phase {
    Init -> []
  }

  fn add(a: Int, b: Int) -> Int {
    a + b
  }

  fn greet(name: String) -> String {
    "Hello, ${name}!"
  }

  on start() -> {
    transition(Phase.Init)
  }

  on phase(Phase.Init) -> {
    stop()
  }
}
```

```elixir
# Called from Elixir
Skein.Agent.UtilAgent.add(3, 4)
#=> 7
```

## Complete Example: Refund Agent

This is `examples/refund_agent.skein` without its scenario. A model suggests, a person approves, and the phase graph enforces the order: no arrow leads from `Analyze` to `Refund`.

```skein
-- refund_agent.skein
-- A model suggests, a person approves, and the phase graph enforces the order.
--
--   POST /refunds { "id": "t-1", "details": "It arrived broken" }
--     starts an agent for the ticket and answers with the id of the agent at once
--   POST /refunds/:id/approve
--     a person says yes to the agent with that id

module Refunds {
  capability http.in
  capability process.spawn
  capability store.table("tickets", Ticket)

  type Ticket {
    id: String @primary
    details: String
  }

  agent RefundAgent {
    capability model("anthropic", "claude-opus-4-8")

    state {
      ticket_id: String
    }

    enum Phase {
      Analyze -> [Review, Denied]
      Review -> [Refund, Denied]
      Refund -> []
      Denied -> []
    }

    on start(ticket_id: String) -> {
      transition(Phase.Analyze)
    }

    on phase(Phase.Analyze) -> {
      let ticket = store.tickets.get(state.ticket_id)!
      let advice = llm.chat(
        "claude-opus-4-8",
        "Is this refund warranted? Answer with one word: approve or deny.",
        ticket.details
      )!
      match String.trim(advice) {
        "deny" -> transition(Phase.Denied)
        -- "approve", or an answer that is neither, goes to a person.
        _ -> transition(Phase.Review)
      }
    }

    -- The model cannot get past this phase. Only a person can.
    on phase(Phase.Review) -> {
      suspend("Approve the refund for ticket ${state.ticket_id}?")
    }

    -- A real service pays the money back here, before it says so.
    on phase(Phase.Refund) -> {
      emit RefundIssued { ticket_id: state.ticket_id }
      stop()
    }

    on phase(Phase.Denied) -> {
      emit RefundDenied { ticket_id: state.ticket_id }
      stop()
    }
  }

  handler http POST "/refunds" (req) -> {
    let ticket = req.json[Ticket]()?
    store.tickets.put(ticket)!
    let id = RefundAgent.start(ticket_id: ticket.id)!
    respond.json(202, { id: id })
  }

  -- Skein has no login, so put one in front of this route. To say no, resume the
  -- agent in Phase.Denied.
  handler http POST "/refunds/:id/approve" (req) -> {
    match RefundAgent.resume(req.params.id, Phase.Refund) {
      Ok(id) -> respond.json(202, { id: id })
      Err(why) -> respond.json(409, { error: why })
    }
  }
}
```

Start it with `skein run examples/refund_agent.skein`, then ask for a refund and approve it:

```bash
curl -X POST localhost:4000/refunds \
  -H "content-type: application/json" \
  -d '{"id": "t-1", "details": "It arrived broken"}'
# {"id":"0a1b..."}
curl -X POST localhost:4000/refunds/0a1b.../approve
skein trace --kind agent
```

```
Traces (6):
  2026-01-15T09:31:40.217Z [agent] RefundAgent finished in Refund (id 0a1b...)
  2026-01-15T09:31:40.216Z [agent] RefundAgent was resumed and went from Review to Refund (id 0a1b...)
  2026-01-15T09:30:14.902Z [agent] RefundAgent suspended in Review: Approve the refund for ticket t-1? (id 0a1b...)
  2026-01-15T09:30:14.901Z [agent] RefundAgent went from Analyze to Review (id 0a1b...)
  2026-01-15T09:30:13.115Z [agent] RefundAgent went to Analyze (id 0a1b...)
  2026-01-15T09:30:13.114Z [agent] RefundAgent started (id 0a1b...)
```

## Compilation

A top-level agent named `RefundAgent` compiles to `Elixir.Skein.Agent.RefundAgent`; nested inside `module Refunds` (as above) it compiles to `Elixir.Skein.Agent.Refunds.RefundAgent`. Either way the module carries these generated functions:

| Function | Purpose |
|----------|---------|
| `start_link/1` | Start the agent with initial params |
| `__phases__/0` | Return phase metadata (variants and valid transitions) |
| `__state_fields__/0` | Return the names of the `state` fields that `on start` fills |
| `__enums__/0` | Return the JSON Schema of the `Phase` enum |
| `__start_handler__/2` | Execute the `on start(...)` handler |
| `__phase_handler__/3` | Execute phase-specific handlers, dispatched by phase atom |

The capabilities of an agent are built into each effect call that it makes. Unlike a module, an agent has no `__capabilities__/0`.

### Using from Elixir

`start_link/1` takes a map with the parameters of `on start`, and links the agent to the calling process. `Skein.Runtime.Agent` can then ask the agent for its phase, state, events and id. See [Runtime > Agents: Querying Agent State](/Skein/runtime/agents/#querying-agent-state).

## Supervision

An agent that `RefundAgent.start(...)` starts is not started again when it crashes. An agent that belongs to the service itself, and not to one request, can be the child of a `supervisor`. `skein run` starts it with the service and starts it again after a crash:

```skein
supervisor Main {
  child StockImporter { region: "eu" }
}
```

The new agent begins from the beginning: `on start` runs again with the same arguments. It cannot see the memory of the old one, and the phase that the old one was in is not saved. [Supervisors](/Skein/language/supervisors/#a-restarted-agent-begins-from-the-beginning) says what that means for work that has a side effect.

## Testing Agents

A Skein test can check three things about an agent.

**What it decides.** Put the decision in a `fn`. A `test` can call it, because it has no effects:

```skein
module Refunds {
  enum Next { Ask  Deny }

  fn next(advice: String) -> Next {
    match String.trim(advice) {
      "deny" -> Next.Deny
      _ -> Next.Ask
    }
  }

  test "an unclear answer goes to a person" {
    assert next("approve, I think") == Next.Ask
    assert next("deny") == Next.Deny
  }
}
```

**What it does.** Starting an agent is an effect, so it goes in a `scenario`. The agent gets the test model and the providers of the scenario. In a test, `start` and `resume` return when the agent has nothing left to do: it waits for a person, or it has ended or crashed. The test runner stops it when the scenario ends:

```skein
module Reviews {
  capability process.spawn

  agent Review {
    state { ticket_id: String }
    enum Phase { Waiting -> [Closed]  Closed -> [] }

    on start(ticket_id: String) -> { transition(Phase.Waiting) }
    on phase(Phase.Waiting) -> { suspend("Close ${state.ticket_id}?") }
    on phase(Phase.Closed) -> { stop() }
  }

  scenario "a person closes the review, once" {
    expect {
      let id = Review.start(ticket_id: "t-1")!
      assert Review.resume(id, Phase.Closed) == Ok(id)
      assert Result.is_err(Review.resume(id, Phase.Closed))
    }
  }
}
```

Only an agent that waits can be resumed, so the first `assert` also shows that the review did wait. [`refund_agent.skein`](https://github.com/kormie/Skein/blob/main/examples/refund_agent.skein) has a scenario with a model that says yes. [Agents, tasks and timers](/Skein/language/testing/#agents-tasks-and-timers) says what happens if an agent never comes to an end, or crashes.

**What it did with a real model.** A `golden` test runs the agent against the recording of an earlier run. It gets the answers that the model gave then, and must go through the same phases and stop for a person where it did. See [Agents in a golden test](/Skein/language/testing/#agents-in-a-golden-test).

Elixir code can ask an agent more than a scenario can, such as its phase and why it waits. The agent answers when it has nothing left to do by itself, so this test needs no waiting either:

```elixir
test "a review waits for a person" do
  {:module, _reviews} = Skein.Compiler.compile_file("src/reviews.skein")
  {:ok, pid} = Skein.Agent.Reviews.Review.start_link(%{ticket_id: "t-1"})

  assert Skein.Runtime.Agent.get_suspend_reason(pid) == "Close t-1?"
  assert Skein.Runtime.Agent.resume(pid, :closed) == :ok
end
```

From Elixir, too, a model call gets a fixed answer unless you choose a backend: `Skein.Runtime.Llm.TestBackend` answers.

See [Testing](/Skein/language/testing/) for the full testing guide.
