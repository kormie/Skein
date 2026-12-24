# Market Research

A service that does research with an agent, as a project of two modules:

```
src/service.skein   module MarketResearch   HTTP endpoints, the agent, the stored reports
src/tools.skein     module ResearchTools    three tools, and the HTTP API behind them
```

A request starts an agent and gets its id back at once. The agent works on by itself:
it asks a model about the topic, calls the tools one after another, and stores the
report. It waits for a person when the topic is broad, or when a tool fails.

## Run it

```bash
skein run examples/market_research

curl -X POST localhost:4000/research -d '{"topic": "AI chips", "industry": "semiconductors"}'
# {"id":"fdf713b70b839b57bb1daf0f1ec14d27"}
curl -X POST localhost:4000/research/fdf713b70b839b57bb1daf0f1ec14d27/continue
curl localhost:4000/research/reports/AI%20chips
```

The tools post to `https://api.research.example`, which is a placeholder and does not
exist. So as it is, the first tool returns its error, the agent waits in `Failed`, and
there is no report. `skein trace examples/market_research` shows each step. To see a
report, put the address of a real API in the URLs of `tools.skein` and in its
`capability http.out(...)`. The two must name the same host: if only one changes, the
compiler rejects the calls with E0013.

`market_research_example_test.exs` runs the service with stand-ins for the API and the
model: to a finished report, with a topic that is too broad, and with an API that is
down at first.

## HTTP API

| Endpoint | What it does |
|----------|--------------|
| `POST /research` | Starts an agent. Body: `{ "topic", "industry" }`. Answers 202 with the id of the agent |
| `GET /research/reports/:topic` | The report, or 404 while there is none |
| `POST /research/:id/continue` | Sends an agent that waits on to `Gathering`. Answers 409 with the reason if it does not wait |

## Phases

```
Briefing ──▶ Gathering ──▶ Analyzing ──▶ Reporting ──▶ Complete
                 ▲  │           │             │
                 │  ▼           ▼             ▼
                 └─ Failed ◀────┴─────────────┘
```

1. **Briefing**: a model says if the topic is too broad. If so, the agent suspends and
   a person decides.
2. **Gathering**: `Research.SearchMarket` finds competitors, market size and trends.
3. **Analyzing**: `Research.AnalyzeCompetitor` looks at the competitors.
4. **Reporting**: `Research.GenerateSwot` makes the SWOT analysis, which the agent stores
   as a `Report`.
5. **Complete**: the agent stops.
6. **Failed**: a tool returned an error. The agent suspends, and a person can have it try
   again from `Gathering`. The tools only read, so that does no harm.

## Why it is built this way

- **The agent is started per request, so there is no `supervisor`.** A supervisor is for
  agents that start with the service. See [`supervisor.skein`](../supervisor.skein).
- **The agent is inside the module that starts it.** Only the module that declares an
  agent can call its `start` and `resume`.
- **The tools are in a module of their own.** Tools are the one thing that a module can
  use from another module. The agent names them in `capability tool.use(...)`, and does
  not know that there is an HTTP API behind them. `skein run`, `skein build` and
  `skein test` load all files of the project, so the call finds the tool.
- **A failed tool is a phase and not a crash.** An API that is down for an hour is
  something to expect, and a person can say when to try again.
