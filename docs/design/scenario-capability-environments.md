# Why a scenario lists the permissions of a tool

A `scenario` tests code that has effects, and replaces the outside world for the length of the
test. This note says why it does that with nested `capability` blocks. The rules themselves are in
section 3.10 of [the specification](../SKEIN_SPEC.md).

## The shape

```skein
scenario "a refund that Stripe refuses" {
  capability tool.use(Billing.Refund) {
    capability http.out("api.stripe.com") {
      implement(req: HttpRequest) -> Result[HttpResponse, HttpError] {
        Ok(HttpResponse { status: 402, headers: {}, body: {} })
      }
    }

    capability uuid {
      implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-000000000001")! }
    }
  }

  expect {
    let result = tool.call(Billing.Refund, { ticket_id: "t_123" })!
    assert result.status == "refused"
  }
}
```

A capability already says which effect a program may have. A test needs to say one thing more: who
answers. So the stand-in goes into the capability, and there is no second mechanism for test
doubles.

## The other design: a flat list with `via`

The first idea was a list of named functions:

```
scenario "a refund that Stripe refuses" {
  capability http.out("api.stripe.com") via &Stubs.payment_required
  capability uuid                       via &Stubs.fixed_id
  expect { ... }
}
```

It was not built, for three reasons:

1. **A flat list does not say whose call is replaced.** It is the tool that calls Stripe here, not
   the scenario. With nested blocks, a stand-in inside `tool.use(Billing.Refund)` answers the calls
   that this tool makes, and one next to it answers the calls of the scenario itself.
2. **A stand-in should be read where it is used.** A reference to a function in another module hides
   what the test depends on. An `implement` block is in the test, has a signature that the compiler
   checks, and may not have effects of its own.
3. **It would open a second way between modules.** Tools are the only way to call another module.
   `via Module` would be another one, for tests only.

[The old design](../history/capability-bound-implementations.md) has the details.

## What follows from the shape

- **A test is stricter than the code that it tests.** A module that calls a tool declares only
  `capability tool.use(T)` and is not told what the tool touches. For each tool that it calls, a
  scenario lists every host, model and tool that the tool uses, and the clock and ids. If the tool is
  in the same module, the compiler adds these up through all the functions that the tool calls, and
  refuses a scenario that lacks one (`E0028`). It does not see into a tool of another module, or which
  host a variable names. What is missing there gets the answer below when the test runs.
- **What is not replaced has a safe answer or fails.** `uuid` and `instant` count up from a fixed
  start, and the test model answers for `model`. An HTTP call that nothing answers fails the test. So do
  a call to a tool that is not listed, and a call to a model if the project has a real one set up. A
  test reaches the network only when somebody starts it with `--allow-live`.
- **The failure cannot be caught.** A blocked call raises and does not return an `Err`. A program that
  handles errors well would otherwise turn "this test tried to reach the network" into a pass.
- **Spawned work has the same stand-ins.** `process.spawn` and `timer` copy them from the process that
  starts the work. Without that, the network would be reachable from a background task in a test.
- **In a `golden` test, each agent and task gets its own recorded answers.** They are kept apart by who
  made the call, so two processes cannot take the same one.

## What a scenario cannot do

It cannot replace a store, memory, queues, topics or timers, so there is no way to say "the third read
fails". A store and memory are empty before each test, and `given` can fill them. `llm.embed` does
not ask a stand-in, because the answer of a stand-in for a model is text. It uses the test model.
