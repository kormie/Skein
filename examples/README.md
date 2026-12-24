# Skein Examples

Every example in this directory compiles and runs against the current compiler.
All of them are covered by the test suite, so they can't silently rot.
Coverage goes beyond compiling: handlers are invoked, agent phase handlers are
driven, every declared supervisor is started, and `market_research` runs from the
first request to the stored report, with stand-ins for the HTTP API and the LLM.
Paths that need live backends (LLM chat phases, real outbound HTTP, embeddings) are
otherwise exercised up to that boundary and documented in each example's notes.

## Running the examples

**With the `skein` binary** (see [Getting Started](../README.md#try-it)):

```bash
skein compile examples/hello.skein     # check one file
skein run examples/hello_http.skein    # serve one file (HTTP/queue/schedule handlers)
```

`hello`, `stdlib_demo`, `hello_llm` and `incident_triage` have no handler, so `skein run` has
nothing to serve. Elixir code calls their functions and starts their agents, as the tests do. The
first agent that you can run and talk to is `refund_agent`.

**From a source checkout:**

```bash
# Verify every example compiles and behaves correctly
mise exec -- mix test apps/skein_compiler/test/skein/examples_test.exs
mise exec -- mix test apps/skein_runtime/test/skein/runtime/declared_supervisors_test.exs
mise exec -- mix test apps/skein_runtime/test/skein/runtime/market_research_example_test.exs

# Make real LLM calls through compiled Skein code (requires an API key)
ANTHROPIC_API_KEY=sk-ant-... mise exec -- mix run examples/demo.exs
```

## Start here

| Example | What it shows |
|---|---|
| [`hello.skein`](hello.skein) | The smallest Skein program: a module with pure functions, string interpolation, and `match`. |
| [`hello_http.skein`](hello_http.skein) | An HTTP service with multiple endpoints and all three response helpers (`respond.json`, `respond.text`, `respond.html`). |
| [`hello_llm.skein`](hello_llm.skein) | An agent that makes a capability-gated LLM call (`llm.chat`) and transitions through phases. |

## Services and effects

| Example | What it shows |
|---|---|
| [`queue_worker.skein`](queue_worker.skein) | Queue and schedule handlers (`queue.consume`, `schedule.trigger`), plus `idempotent(key)` to skip a message that was already processed. |
| [`pubsub_notifications.skein`](pubsub_notifications.skein) | Topic pub/sub with fan-out: one publisher, two independent consumers. |
| [`background_tasks.skein`](background_tasks.skein) | `process.spawn` for supervised background tasks and `timer.after` / `timer.interval` / `timer.cancel`. |
| [`audit_log.skein`](audit_log.skein) | Structured event logging with the `event.log` capability. |
| [`supervisor.skein`](supervisor.skein) | Agents that start with the service, and a `supervisor` that starts them again when they crash. |
| [`stdlib_demo.skein`](stdlib_demo.skein) | A tour of the standard library (String, Int, Float, List, Map, Option, Result). |

## Agents

| Example | What it shows |
|---|---|
| [`refund_agent.skein`](refund_agent.skein) | A complete agent: a request starts it, a model suggests, a person approves over HTTP, and a phase graph that is checked at compile time enforces the order. Its `scenario` starts the agent and approves. |
| [`incident_triage.skein`](incident_triage.skein) | A multi-phase triage workflow: classify, investigate, escalate-or-resolve, with `emit` events at each outcome. |
| [`skein_assistant.skein`](skein_assistant.skein) | A stateful conversational service behind an HTTP endpoint (`POST /ask/:session_id`); per-session history is stored in memory and fed back into each prompt. |
| [`semantic_search.skein`](semantic_search.skein) | RAG-style search with `llm.embed` + `llm.chat`. Note: embeddings need a backend that implements `embed/2` (Anthropic has no embeddings API — see the file header). |

## Multi-file project

[`market_research/`](market_research/) is the architectural reference: a service
that starts an agent for each request, and a second module with the tools that the
agent calls. `skein run examples/market_research` serves it. It has
[its own README](market_research/README.md) with the full design walkthrough.
If you read only one example deeply, read this one.

## Live LLM demo

[`demo.exs`](demo.exs) is an Elixir script (not a `.skein` file) that compiles a
Skein module on the fly, wires up the production Anthropic backend, and makes
real `llm.chat` calls — showing capability gating, typed results, and automatic
trace spans with token usage. It's the fastest way to see the whole pipeline do
something real:

```bash
ANTHROPIC_API_KEY=sk-ant-... mise exec -- mix run examples/demo.exs
```
