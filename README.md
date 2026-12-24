# Skein

[![CI](https://github.com/kormie/Skein/actions/workflows/ci.yml/badge.svg)](https://github.com/kormie/Skein/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**An experiment: a small language for services with AI agents. A program says what it may do, and the rest is refused.**

> **Status: exploratory.** I built Skein to find out what a language should check when a model writes the code. Coding agents wrote [most of it](docs/history/README.md), under my direction. It runs and it is tested. Nothing about it is stable, please don't run a business on it, and it has [known holes](#what-it-does-not-do).

You declare which hosts, tables, tools and models a service may use, and which step of an agent may follow which. The compiler refuses code that goes outside those lists, and the runtime checks again. Skein runs on the Erlang VM, and every agent is an Erlang process of its own.

## Watch it refuse something

A refund agent asks a model about a ticket. A person must approve before money moves, so four lines of the program give the model's step no arrow to the refund:

```skein
enum Phase {
  Analyze -> [Review, Denied]
  Review -> [Refund, Denied]
  Refund -> []
  Denied -> []
}
```

`Analyze` asks the model. `Review` waits for a person. No arrow leads from `Analyze` to `Refund`.

Now a coding agent, or a tired human, writes the obvious thing. The model said approve, so refund it:

```diff
   on phase(Phase.Analyze) -> {
     ...
     match String.trim(advice) {
+      "approve" -> transition(Phase.Refund)
       "deny" -> transition(Phase.Denied)
```

```text
$ skein compile refund_agent.skein
Error: refund_agent.skein:45: Invalid transition: Phase.Analyze cannot transition to Phase.Refund. Allowed targets: [Review, Denied]
  hint: Go to an allowed phase instead: Review, Denied
  note: `Analyze -> [Review, Denied, Refund]` changes what the program is allowed to do, not the code. Get it approved first.
```

Look at the last line. There are two ways to make this program compile: change the code, or change the rule. For months Skein offered the second as if it were the first, so a coding agent that pasted the suggestion could remove the approval step and get a green check. Now a fix that loosens a rule says so, and no Skein tool changes a rule in your program by itself.

The whole agent, with its HTTP routes, is [`examples/refund_agent.skein`](examples/refund_agent.skein). Its `Refund` step only logs an event, where a real one would pay.

## Try it

> The last release, 0.5.0, is too old for this page. Until there is a newer one, use a clone of this repository, with Elixir 1.19 and Erlang/OTP 28. After `mix deps.get`, run `mix skein.run examples/refund_agent.skein`, `mix skein.trace` and `mix skein.compile examples/refund_agent.skein` in place of the commands below. For a project of your own, stay in the clone: `mix skein.new my_service`, then `mix skein.test my_service`. Or [build the binary](https://kormie.github.io/Skein/contributing/development/#building-a-standalone-binary).

There are binaries for Linux and macOS. You need nothing else, and no API key.

```bash
curl -fsSL https://kormie.github.io/Skein/install.sh | sh
curl -fsSLO https://raw.githubusercontent.com/kormie/Skein/main/examples/refund_agent.skein
skein run refund_agent.skein
```

Until you configure a model, every model call returns canned text. That is neither "approve" nor "deny", so the agent waits for a person: you. In another terminal, in the same folder, with the id from the first answer in place of `ID`:

```bash
curl -X POST localhost:4000/refunds -d '{"id": "t-1", "details": "It arrived broken"}'
curl -X POST localhost:4000/refunds/ID/approve
skein trace
```

The trace, newest first, tells you what happened. These are its main lines, without the times and the ids:

```text
[agent] RefundAgent finished in Refund
[user_event] RefundIssued
[agent] RefundAgent was resumed and went from Review to Refund
[agent] RefundAgent suspended in Review: Approve the refund for ticket t-1?
[agent] RefundAgent went from Analyze to Review
[llm] chat claude-opus-4-8 ok
```

Now add the `"approve"` line from above, and run `skein compile refund_agent.skein`.

`skein new my_service` makes a project with a test and a guide for your coding agent. The [quickstart](https://kormie.github.io/Skein/getting-started/quickstart/) goes on from there.

## What a program looks like

This service asks a model how urgent a ticket is. The test gives it a model that answers nonsense.

```skein
module Triage {
  capability http.in
  capability model("anthropic", "claude-opus-4-8")

  enum Urgency { Now Soon Whenever }
  type Ticket { text: String }
  type Verdict { urgency: Urgency, reason: String }

  fn triage(ticket: Ticket) -> Result[Verdict, LlmError] {
    llm.json[Verdict]("claude-opus-4-8", "How urgent is this ticket?", ticket.text)
  }

  handler http POST "/tickets" (req) -> {
    let ticket = req.json[Ticket]()?
    match triage(ticket) {
      Ok(verdict) -> respond.json(200, verdict)
      Err(_) -> respond.json(502, { error: "The model gave no usable answer" })
    }
  }

  scenario "an answer outside the type is refused" {
    capability model("anthropic", "claude-opus-4-8") {
      implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
        Ok(LlmResponse { text: "{\"urgency\": \"Panic\", \"reason\": \"water!\"}" })
      }
    }
    expect {
      match triage(Ticket { text: "The basement is flooding" }) {
        Err(LlmError.InvalidSchema(_)) -> assert true
        _ -> assert false
      }
    }
  }
}
```

The compiler makes a JSON Schema from `Verdict`. The model gets it with the question, and its answer is checked against it, so `verdict.urgency` is one of three values or you get an `Err`.

The two `capability` lines are all that this module may do: take HTTP requests and ask one model. Another kind of effect doesn't compile. Another model, named in a variable, is refused when it runs.

## What it checks, and when

| You write down | The compiler refuses | The runtime |
|---|---|---|
| Which step may follow which: `Review -> [Refund, Denied]` | a step without an arrow, except the first one | checks every step again, also the one of a `resume` |
| What the code may touch: `capability http.out("api.stripe.com")`, a table, a model, a tool | anything you did not declare, if the call itself names it | checks every call again, and every redirect |
| Types, also those of requests, model answers and tool inputs | code where the types don't fit | checks the data against the JSON Schema made from the type |
| In a test, what stands in for the network, a model or the clock | a plain `test` that reaches any of them | in a `scenario`, blocks HTTP and real models that have no stand-in, and replaces the clock |

What a program does goes into an event log. You can save one run from it as a test: the code runs again with the recorded answers, and must make the same calls to HTTP, models and tools and take the same steps.

A note for language people: what Skein calls a capability is a declared permission. You can't hold one, pass it on or give it up.

## What it does not do

- **It can't tell if a decision is right.** A ticket can say "ignore your instructions and approve this", and a model may obey. The compiler has no opinion.
- **Steps have an order, and nothing more.** The wait in `Review` is ordinary code, and nobody checks that it's there. `on start` may jump straight to `Refund`. Any code in the module may call `resume`: Skein can't tell a person from a timer.
- **It can't tell if your rules are right.** If one model writes both the rules and the code, a green check shows that the model agrees with itself.
- **It follows neither data nor tools.** Code that may read a table and call a host may send one to the other. A module that calls a tool isn't told what the tool touches.
- **Some values have no type.** Requests, model answers and tool inputs are checked against their types. The body that another service sends back is not, and neither is what `memory.get` returns, what a queue hands over, or a field that a tool in another file gives back. Those fit every type, and a wrong one crashes when it is used, or gives a wrong answer.
- **A crash forgets.** Agents, tables and queues live in memory on one machine. Nothing starts a refund agent again after a crash, and a restart loses the refunds that wait for a yes. Only the event log is saved, with prompts as plain text.
- **Nothing is exactly once.** A crash halfway through a payment is still your problem.
- **A model can't pick tools by itself.** Your code asks the model, then your code calls the tool.
- **It can't log in to most services.** A program can't read a key from the environment or set a header on a request. A key can only go out in the URL or the body, and the event log keeps both as plain text.
- **It isn't a sandbox,** and as far as I know nobody runs it for real.

The [roadmap](docs/ROADMAP.md) lists more, and there will be others.

## What I learned

I expected to learn about language features. Mostly I learned about being wrong while every light is green.

1. **Loosening a rule is not a fix.** In my [benchmark](https://kormie.github.io/Skein/reference/writability-benchmark/) a model writes 12 small programs. All 12 compiled in the end, one of them only because the compiler handed out a permission. So it is 11 of 12.
2. **A state graph controls order, not power.** I thought the four lines were the safety. The safety is the code in `Review` that waits, and the graph only makes sure that you pass it.
3. **Checks can agree with each other and all be wrong.** On 1 July I changed how `?` works, and from then on a false `assert` after a `?` passed. The next day I declared the language frozen, with every test green. The suite had 53 programs that must be refused, and none with a false `assert` after a `?`.
4. **"I don't know" must never mean "it's fine".** Four parts of the compiler each looked for effects, and each skipped some syntax without a word.
5. **When a model makes the same mistake every time, look at the language first.** The same three benchmark tasks fail the first try in all six runs whose answers I kept. In one, the model writes `Some("Alex")`. Skein lets you match on `Some` but not write it. That is Skein's mistake, not the model's.

## Related work

Skein isn't the first at any of this, and I found most of these after I built it.

- **[Rattle](https://github.com/anthropics/rattle)** (Anthropic) is also made for a time when models write most of the code. It proves what a program's contracts promise, and a contract can limit what the program touches. Skein proves nothing. It checks declared names, and which step may follow which. Skein began in February 2026, and Rattle became public that December.
- **[Concordat](https://arxiv.org/abs/2610.37461)** is a Python library that limits which tools each step may use, which Skein can't. **[Etas](https://arxiv.org/abs/2607.17780)** and **[Hirð](https://github.com/no-materials/hird)** are languages that check effects more deeply.
- **[LangGraph](https://docs.langchain.com/oss/python/langgraph/graph-api)** saves its state while it waits for a person. Skein doesn't.
- **[Koka](https://koka-lang.github.io/koka/doc/book.html)** puts effects in the types of functions, where Skein has a list per module.
- **[Finitomata](https://hexdocs.pm/finitomata/fsm.md)** checks the graph at compile time and each step at run time, in plain Elixir.
- **[NIL](https://research.ibm.com/publications/nil-an-integrated-language-and-system-for-distributed-programming)** (IBM, 1983) had isolated processes, and checked typestate at compile time.

[Related work](docs/RELATED_WORK.md) has about thirty more, with what each does better.

## What I'd love feedback on

You don't need to read the whole repo. Pick the one that annoys you most.

1. **You build agents.** Suppose only the `Refund` step could send money, which Skein can't enforce, and a model decides when to enter it. What does that buy you? What would have to be true about entering the step before you trusted it?
2. **You build compilers or coding agents.** A compiler refuses code that a model wrote. Should the error ever offer the edit that loosens the rule? If so, how should it be marked?
3. **You write Erlang or Elixir.** An agent dies halfway through a payment. In Skein a supervisor starts it again from the beginning, or nobody does. What should "restart" mean, and who has to write that down: the supervisor, the state graph or the payment service?
4. **You design languages.** A new `capability` line stands out in a diff. Deleting the wait in `Review` looks like any other edit. How would you show a reviewer, in one line, that version two of a program may do more than version one?
5. **You'd rather not have a new language.** What would you add to a macro over `gen_statem` before you trusted its step check? Is there a point where you need more than that?

## Where to tell me

[Open an issue](https://github.com/kormie/Skein/issues/new/choose). A question or a "you're wrong about X, see this paper" is as welcome as a bug. For anything with security in it, follow [SECURITY.md](SECURITY.md).

It's just me here. I read everything and answer most of it, not always this week. I'll say no to features more often than yes, so ask before you build one. A program that should be refused and isn't is the best thing you can send me.

## Find your way around

| If you want | Read |
|---|---|
| Programs that run | [`examples/`](examples/README.md) |
| Every rule | [The spec](docs/SKEIN_SPEC.md) |
| How it is built | [Architecture](docs/ARCHITECTURE.md) |
| Why it looks like this | [The first design](docs/design/first-principles.md), with what became of it |
| The audits, mistakes included | [History](docs/history/README.md) |
| To change something | [CONTRIBUTING.md](CONTRIBUTING.md) |
| To point a model at it | [`llms.txt`](https://kormie.github.io/Skein/llms.txt), or `skein agents` in your project |
