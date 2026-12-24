defmodule Skein.SpecExamplesTest do
  @moduledoc """
  Verifies that all code examples in SKEIN_SPEC.md sections 8.1-8.5
  parse successfully. This ensures the spec stays aligned with the
  actual implementation.
  """
  use ExUnit.Case, async: true

  @section_8_examples [
    {"8.1 Hello World",
     """
     module Hello {
       fn greet(name: String) -> String {
         "Hello, ${name}!"
       }
     }
     """},
    {"8.2 HTTP API with Types",
     """
     module UserService {
       capability http.in
       capability store.table("users", User)
       capability uuid
       capability instant

       type User {
         id: Uuid @primary
         email: Email @unique
         name: String
         created_at: Instant
       }

       type CreateUserInput {
         email: Email
         name: String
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
         let data = req.json[CreateUserInput]()?
         let user = store.users.put(User {
           id: uuid.new(),
           email: data.email,
           name: data.name,
           created_at: instant.now()
         })!
         respond.json(201, user)
       }
     }
     """},
    {"8.3 Queue Worker",
     """
     module BillingWorker {
       capability queue.consume("billing.events")
       capability http.out("api.stripe.com")
       capability store.table("transactions", Transaction)
       capability uuid
       capability instant

       type Transaction {
         id: Uuid @primary
         charge_id: String
         amount: Int
         created_at: Instant
       }

       enum BillingEvent {
         ChargeSucceeded(charge_id: String, amount: Int)
         DisputeCreated(dispute_id: String, charge_id: String)
       }

       handler queue "billing.events" (msg) -> {
         idempotent(msg.id)

         match msg.json[BillingEvent]()? {
           BillingEvent.ChargeSucceeded(charge_id, amount)   -> record_charge(charge_id, amount)
           BillingEvent.DisputeCreated(dispute_id, charge_id) -> handle_dispute(dispute_id, charge_id)
         }
       }

       fn record_charge(charge_id: String, amount: Int) -> Result[Transaction, StoreError] {
         store.transactions.put(Transaction {
           id: uuid.new(),
           charge_id: charge_id,
           amount: amount,
           created_at: instant.now()
         })
       }

       fn handle_dispute(dispute_id: String, charge_id: String) -> Result[String, HttpError] {
         let charge = http.get("https://api.stripe.com/v1/charges/${charge_id}")?
         trace.annotate("dispute_charge", charge.body)
         Ok("resolved")
       }
     }
     """},
    {"8.4 Agent with LLM and Tools (nested agent)",
     """
     module RefundService {
       capability http.in
       capability process.spawn
       capability store.table("tickets", Ticket)
       capability tool.use(Stripe.CreateRefund)
       capability http.out("api.stripe.com")

       type Ticket {
         id: String @primary
         customer_id: String
         subject: String
       }

       type RefundAdvice {
         action: String @one_of(["approve", "deny"])
         amount: Int @min(1)
         reason: String
       }

       tool Stripe.CreateRefund {
         description: "Issue a refund via Stripe"

         input {
           customer_id: String @description("Stripe customer ID")
           amount: Int @description("Amount in cents") @min(1)
         }

         output {
           id: String
           amount: Int
           status: String
         }

         errors { StripeError }

         implement {
           let response = http.post("https://api.stripe.com/v1/refunds", {
             customer: customer_id,
             amount: amount
           })
           match response {
             Ok(r)  -> Ok({ id: r.body.id, amount: r.body.amount, status: r.body.status })
             Err(e) -> Err(StripeError.from(e))
           }
         }
       }

       handler http POST "/tickets/:id/refund" (req) -> {
         let id = RefundAgent.start(ticket_id: req.params.id)!
         respond.json(202, { id: id })
       }

       handler http POST "/refunds/:id/approve" (req) -> {
         match RefundAgent.resume(req.params.id, Phase.Refund) {
           Ok(id)   -> respond.json(202, { id: id })
           Err(why) -> respond.json(409, { error: why })
         }
       }

       agent RefundAgent {
         capability model("anthropic", "claude-opus-4-8")
         capability memory.kv("refund_sessions")

         state {
           ticket_id: String
         }

         enum Phase {
           Analyze -> [Review, Denied]
           Review  -> [Refund, Denied]
           Refund  -> [Review]
           Denied  -> []
         }

         on start(ticket_id: String) -> {
           transition(Phase.Analyze)
         }

         on phase(Phase.Analyze) -> {
           let ticket = store.tickets.get(state.ticket_id)!
           let advice = llm.json[RefundAdvice](
             model: "claude-opus-4-8",
             system: "Decide if this ticket warrants a refund, and of how many cents.",
             input: ticket
           )!
           memory.put("advice", advice)
           match advice.action {
             "deny" -> transition(Phase.Denied)
             _      -> transition(Phase.Review)
           }
         }

         -- Only a person gets the agent past this phase, with a resume.
         on phase(Phase.Review) -> {
           let advice = memory.get("advice")!
           suspend("Refund ${advice.amount} cents for ticket ${state.ticket_id}?")
         }

         on phase(Phase.Refund) -> {
           let ticket = store.tickets.get(state.ticket_id)!
           let advice = memory.get("advice")!
           let result = tool.call(Stripe.CreateRefund, {
             customer_id: ticket.customer_id,
             amount: advice.amount
           })
           match result {
             Ok(refund) -> {
               emit RefundIssued { ticket_id: state.ticket_id, refund_id: refund.id }
               stop()
             }
             Err(_) -> {
               emit RefundFailed { ticket_id: state.ticket_id }
               transition(Phase.Review)
             }
           }
         }

         on phase(Phase.Denied) -> {
           emit RefundDenied { ticket_id: state.ticket_id }
           stop()
         }
       }
     }
     """},
    {"8.5 Tests",
     """
     module RefundService {
       fn eligible(amount: Int) -> Bool {
         amount <= 5000
       }

       fn greeting(name: String) -> String {
         "Hello, ${name}!"
       }

       test "greeting returns hello message" {
         let result = greeting("world")
         assert result == "Hello, world!"
       }

       test "small refunds are eligible" {
         assert eligible(2500) == true
         assert eligible(9900) == false
       }

       scenario "high-value refund requires manual review" {
         given {
           ticket_id: "abc-123"
         }

         expect {
           -- `given` bindings are in scope in the expect block.
           assert ticket_id == "abc-123"
         }
       }
     }
     """}
  ]

  for {name, source} <- @section_8_examples do
    @tag :spec_example
    test "spec example: #{name} compiles with zero diagnostics" do
      source = unquote(source)
      path = Path.join(System.tmp_dir!(), "spec_example_#{:erlang.phash2(unquote(name))}.skein")
      File.write!(path, source)
      on_exit(fn -> File.rm(path) end)

      case Skein.Compiler.check_file(path) do
        {:ok, %{errors: [], warnings: []}} ->
          :ok

        {:ok, %{errors: errors, warnings: warnings}} ->
          flunk(
            "Spec example has diagnostics:\n" <>
              Enum.map_join(errors ++ warnings, "\n", fn e ->
                "  [#{e.code}] L#{e.location.line}: #{e.message}"
              end)
          )

        {:error, message} ->
          flunk(message)
      end
    end
  end
end
