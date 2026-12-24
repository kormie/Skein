defmodule Skein.Integration.JsonBoundariesTest do
  @moduledoc """
  Enums through every place where a program meets JSON.

  The JSON form of a value is what the schema derived from its type describes.
  A variant goes out, and comes in, under the name it has in the source. Each
  test compiles a program and looks at what it reads and writes.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.{CapabilityStack, EventStore, Handler, JsonSchema, Tool}

  @declarations """
      enum Status { Active InReview Closed(reason: String, at: Plain) }
      enum Plain { Pending InProgress Done }

      type Order {
        id: String @primary
        state: Plain
        status: Status
        history: List[Status]
        next: Option[Plain]
        by_state: Map[Plain, List[Status]]
      }
  """

  @order %{
    "id" => "o1",
    "state" => "InProgress",
    "status" => %{
      "type" => "Closed",
      "reason" => "sold out",
      "at" => "Done"
    },
    "history" => [%{"type" => "Active"}, %{"type" => "InReview"}],
    "next" => "Done",
    "by_state" => %{"Pending" => [%{"type" => "InReview"}]}
  }

  setup do
    Skein.TestPrograms.unload()
    Tool.clear_registry()
    EventStore.clear()
    CapabilityStack.clear()

    on_exit(fn ->
      Tool.clear_registry()
      Skein.TestPrograms.unload()
    end)
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  defp post(mod, path, body) do
    {:ok, status, text, :json} =
      Handler.dispatch(mod, :post, path, [], Jason.encode!(body))

    {status, Jason.decode!(text)}
  end

  describe "req.json and respond.json" do
    setup do
      mod =
        compile!("""
        module Orders {
          capability http.in
          #{@declarations}
          handler http POST "/echo" (req) -> {
            respond.json(200, req.json[Order]()!)
          }

          handler http POST "/state" (req) -> {
            let order = req.json[Order]()!
            match order.state {
              Pending -> respond.json(200, { was: "pending" })
              InProgress -> respond.json(200, { was: "in progress", now: Plain.Done })
              Done -> respond.json(200, { was: "done" })
            }
          }

          handler http POST "/status" (req) -> {
            match req.json[Status]()! {
              Active -> respond.json(200, "active")
              InReview -> respond.json(200, "in review")
              Closed(reason, at) -> respond.json(200, { reason: reason, at: at })
            }
          }

          handler http POST "/list" (req) -> {
            let states = req.json[List[Plain]]()!
            respond.json(200, { first: List.first(states), rest: List.tail(states) })
          }
        }
        """)

      {:ok, mod: mod}
    end

    test "a request can be sent straight back", %{mod: mod} do
      assert post(mod, "/echo", @order) == {200, @order}
    end

    test "an absent Option stays absent", %{mod: mod} do
      order = Map.delete(@order, "next")
      assert post(mod, "/echo", order) == {200, order}
    end

    test "a variant that came in as JSON matches its arm", %{mod: mod} do
      assert post(mod, "/state", @order) == {200, %{"was" => "in progress", "now" => "Done"}}
    end

    test "the body may be an enum itself", %{mod: mod} do
      assert post(mod, "/status", %{"type" => "InReview"}) == {200, "in review"}

      assert post(mod, "/status", @order["status"]) ==
               {200, %{"reason" => "sold out", "at" => "Done"}}
    end

    test "the body may be a list", %{mod: mod} do
      assert post(mod, "/list", ["InProgress", "Done", "Done"]) ==
               {200, %{"first" => "InProgress", "rest" => ["Done", "Done"]}}

      assert {400, %{"violations" => ["value[1]: must be one of " <> _]}} =
               post(mod, "/list", ["Done", "Finished"])
    end

    test "a name that is not a variant is refused, with the names that are", %{mod: mod} do
      # The atom of the variant is not its name.
      assert post(mod, "/echo", %{@order | "state" => "in_progress"}) ==
               {400,
                %{
                  "error" => "validation_failed",
                  "violations" => [
                    ~s(state: must be one of "Done", "InProgress", "Pending", got "in_progress")
                  ]
                }}

      assert {400, %{"violations" => [violation]}} =
               post(mod, "/echo", put_in(@order["status"]["type"], "Lost"))

      assert violation ==
               ~s(status: "type" must be one of "Active", "Closed", "InReview", got "Lost")
    end

    test "a violation inside the data of a variant has its full path", %{mod: mod} do
      assert {400, %{"violations" => [~s(status.at: must be one of ) <> _]}} =
               post(mod, "/echo", put_in(@order["status"]["at"], "Lost"))
    end

    test "Result is written like an enum" do
      mod =
        compile!("""
        module Results {
          capability http.in
          handler http POST "/ok" (req) -> {
            respond.json(200, { ok: Int.parse("7"), err: Int.parse("x") })
          }
        }
        """)

      assert {200, %{"ok" => %{"type" => "Ok", "value" => 7}, "err" => %{"type" => "Err"}}} =
               post(mod, "/ok", %{})
    end
  end

  describe "messages" do
    test "msg.json reads text, and a value that a Skein program published" do
      # A message can have the name of an effect.
      for name <- ["msg", "event", "queue"] do
        mod =
          compile!("""
          module Billing {
            capability queue.consume("billing")
            #{@declarations}
            handler queue "billing" (#{name}) -> {
              let order = #{name}.json[Order]()!
              match order.state {
                InProgress -> order.status
                _ -> Status.Active
              }
            }
          }
          """)

        {:ok, order} = decode_order()
        status = {:closed, "sold out", :done}

        assert mod.__handler_0__(%{body: Jason.encode!(@order)}) == status
        assert mod.__handler_0__(%{body: order}) == status
      end
    end
  end

  describe "tools" do
    setup do
      mod =
        compile!("""
        module Desk {
          capability tool.use(Desk.Advance)
          capability http.in
          #{@declarations}
          tool Desk.Advance {
            description: "Move an order on"
            input { order: Order, to: Plain }
            output { order: Order, state: Plain, note: Option[String] }
            implement {
              match order.state {
                InProgress -> Ok({ order: order, state: to })
                _ -> Ok({ order: order, state: order.state, note: "not in progress" })
              }
            }
          }

          fn advance(order: Order) -> Result[Plain, ToolError] {
            let result = tool.call(Desk.Advance, { order: order, to: Plain.Done })?
            Ok(result.state)
          }

          handler http POST "/advance" (req) -> {
            respond.json(200, tool.call(Desk.Advance, { order: req.json[Order]()!, to: Plain.Done })!)
          }
        }
        """)

      Tool.register_module(mod)
      {:ok, mod: mod}
    end

    @caps [%{kind: "tool.use", params: ["Desk.Advance"]}]

    test "input from outside is read as JSON", _ do
      input = %{"order" => @order, "to" => "Done"}

      assert {:ok, %{state: :done, note: :none, order: %{state: :in_progress}}} =
               Tool.call("Desk.Advance", input, @caps)

      assert {:error, {:validation_error, "Desk.Advance", [violation]}} =
               Tool.call("Desk.Advance", %{input | "to" => "done"}, @caps)

      assert violation =~ ~s(must be one of "Done", "InProgress", "Pending", got "done")
    end

    test "input from inside the program is taken as it is", %{mod: mod} do
      assert {:ok, %{order: order}} =
               Tool.call("Desk.Advance", %{"order" => @order, "to" => "Done"}, @caps)

      assert mod.advance(order) == {:ok, :done}
    end

    test "output is written as JSON when it leaves", %{mod: mod} do
      assert post(mod, "/advance", @order) == {200, %{"order" => @order, "state" => "Done"}}
    end

    test "the trace holds the output as JSON", _ do
      Tool.call("Desk.Advance", %{"order" => @order, "to" => "Done"}, @caps)

      assert [%{response: response}] = EventStore.query(kind: :tool, name: "Desk.Advance")
      assert json(response) == %{"order" => @order, "state" => "Done"}
    end
  end

  describe "llm.json" do
    # The model answers "Approve", and the arm for that variant must match.
    test "a variant in a model's answer matches its arm, in a scenario" do
      mod =
        compile!("""
        module Judge {
          capability model("example", "judge-1")
          capability tool.use(Judge.Decide)

          enum Action { Approve AskFirst(question: String) }
          type Decision { action: Action, reason: String }

          tool Judge.Decide {
            description: "Decide"
            input { text: String }
            output { verdict: String }
            implement {
              let decision = llm.json[Decision]("judge-1", "Approve or ask.", text)!
              match decision.action {
                Approve -> Ok({ verdict: "yes" })
                AskFirst(question) -> Ok({ verdict: question })
              }
            }
          }

          scenario "the model approves" {
            capability tool.use(Judge.Decide) {
              capability model("example", "judge-1") {
                implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
                  Ok(LlmResponse { text: "{\\"action\\":{\\"type\\":\\"Approve\\"},\\"reason\\":\\"ok\\"}" })
                }
              }
            }
            expect {
              assert tool.call(Judge.Decide, { text: "please" })!.verdict == "yes"
            }
          }

          scenario "the model asks" {
            capability tool.use(Judge.Decide) {
              capability model("example", "judge-1") {
                implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
                  Ok(LlmResponse { text: "{\\"action\\":{\\"type\\":\\"AskFirst\\",\\"question\\":\\"why?\\"},\\"reason\\":\\"ok\\"}" })
                }
              }
            }
            expect {
              assert tool.call(Judge.Decide, { text: "please" })!.verdict == "why?"
            }
          }
        }
        """)

      Tool.register_module(mod)
      assert mod.__test_0__() == :ok
      assert mod.__test_1__() == :ok
    end

    test "an answer that is not a variant is InvalidSchema, with the names that are" do
      mod =
        compile!("""
        module Colour {
          capability model("example", "judge-1")
          enum Shade { Light Dark }
          type Pick { shade: Shade }
          fn pick() -> Result[Pick, LlmError] {
            llm.json[Pick]("judge-1", "Pick one.", Shade.Dark)
          }
        }
        """)

      test_pid = self()

      answer = fn text ->
        provider = fn request ->
          send(test_pid, {:prompt, request.prompt})
          {:ok, %{text: text}}
        end

        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"model" => provider}, nested: %{}},
          fn -> mod.pick() end
        )
      end

      assert answer.(~s({"shade":"Dark"})) == {:ok, %{shade: :dark}}
      # The model is asked about "Dark", not about an atom.
      assert_received {:prompt, "Dark"}

      assert {:error, {:invalid_schema, [~s(shade: must be one of "Dark", "Light", got "dim")]}} =
               answer.(~s({"shade":"dim"}))
    end

    test "the schema a model is given has no markers of ours" do
      schema = %{"x-skein-optional" => true, "type" => "string"}

      assert JsonSchema.standard(%{"properties" => %{"a" => schema}}) ==
               %{"properties" => %{"a" => %{"type" => "string"}}}
    end
  end

  describe "http request bodies" do
    test "a record, a map literal and a list are written as JSON" do
      mod =
        compile!("""
        module Client {
          capability http.out("api.example.com")
          #{@declarations}
          fn send(order: Order) -> Result[Int, HttpError] {
            Ok(http.post("https://api.example.com/", order)?.status)
          }
          fn put(order: Order) -> Result[Int, HttpError] {
            Ok(http.put("https://api.example.com/", { state: order.state, all: [order.status] })?.status)
          }
          fn patch(order: Order) -> Result[Int, HttpError] {
            Ok(http.patch("https://api.example.com/", order.history)?.status)
          }
        }
        """)

      {:ok, order} = decode_order()

      assert "{" <> _ = json = sent_text(fn -> mod.send(order) end)
      assert Jason.decode!(json) == @order

      assert sent_body(fn -> mod.put(order) end) ==
               %{"state" => "InProgress", "all" => [@order["status"]]}

      assert sent_body(fn -> mod.patch(order) end) == @order["history"]
    end
  end

  describe "an http request body that is not an object or a list" do
    test "is text as it is, and JSON when it is anything else" do
      mod =
        compile!("""
        module Client {
          capability http.out("api.example.com")
          capability memory.kv("bodies")
          enum Stage { InTransit }
          type Order { note: Option[String] }
          fn text() -> Result[Int, HttpError] { send("plain text") }
          fn known() -> Result[Int, HttpError] {
            Ok(http.post("https://api.example.com/", Stage.InTransit)?.status)
          }
          fn unknown() -> Result[Int, HttpError] {
            send(memory.put("it", Stage.InTransit)!)
          }
          fn number() -> Result[Int, HttpError] { send(5) }
          fn wait() -> Result[Int, HttpError] {
            Ok(http.put("https://api.example.com/", Duration.seconds(5))?.status)
          }
          fn none() -> Result[Int, HttpError] {
            Ok(http.patch("https://api.example.com/", Order {}.note)?.status)
          }
          fn send(body: Json) -> Result[Int, HttpError] {
            Ok(http.post("https://api.example.com/", body)?.status)
          }
        }
        """)

      assert sent_text(fn -> mod.text() end) == "plain text"
      assert sent_text(fn -> mod.known() end) == ~s("InTransit")
      assert sent_text(fn -> mod.unknown() end) == ~s("InTransit")
      assert sent_text(fn -> mod.number() end) == "5"
      assert sent_text(fn -> mod.wait() end) == ~s("PT5S")
      assert sent_text(fn -> mod.none() end) == "null"
    end
  end

  describe "the event log" do
    test "event.log, trace.annotate and memory.put record JSON" do
      mod =
        compile!("""
        module Audit {
          capability event.log
          capability memory.kv("orders")
          #{@declarations}
          fn record(order: Order) -> Result[Plain, MemoryError] {
            event.log("seen", { order: order, state: order.state })
            trace.annotate("status", order.status)
            memory.put("last", order)?
            Ok(memory.get("last")?.state)
          }
        }
        """)

      {:ok, order} = decode_order()
      # Memory gives back the value itself, not its JSON.
      assert mod.record(order) == {:ok, :in_progress}

      assert [%{data: data}] = EventStore.query(kind: :user_event, event: "seen")
      assert json(data) == %{"order" => @order, "state" => "InProgress"}

      assert [%{value: status}] = EventStore.query(kind: :annotation, key: "status")
      assert json(status) == @order["status"]

      assert [%{value: put}] = EventStore.query(kind: :state_change, operation: :put)
      assert json(put) == @order
    end

    test "an agent emits JSON" do
      compile!("""
      module Depot {
        enum Status { InReview Closed(reason: String) }
        agent Clerk {
          state { reason: String }
          enum Phase { Look -> [Done] Done -> [] }
          on start(reason: String) -> {
            emit Opened { status: Status.InReview, reason: reason }
            transition(Phase.Look)
          }
          on phase(Phase.Look) -> {
            match 1 == 1 {
              true -> {
                emit Shut { status: Status.Closed("late") }
                transition(Phase.Done)
              }
              false -> transition(Phase.Done)
            }
          }
          on phase(Phase.Done) -> { stop() }
        }
      }
      """)

      run_agent(["Depot", "Clerk"], %{reason: "late"})

      assert [%{data: opened}] = EventStore.query(kind: :user_event, event: "Opened")
      assert json(opened) == %{"status" => %{"type" => "InReview"}, "reason" => "late"}

      assert [%{data: shut}] = EventStore.query(kind: :user_event, event: "Shut")
      assert json(shut) == %{"status" => %{"type" => "Closed", "reason" => "late"}}
    end
  end

  describe "the phase of an agent" do
    test "is written like any other enum" do
      compile!("""
      module Line {
        enum Stage { AllDone(why: String) }
        agent Checker {
          capability memory.kv("line")
          capability event.log
          state { at: Phase }
          enum Phase { InReview -> [AllDone] AllDone -> [] }
          on start(id: String) -> {
            emit Began { at: Phase.InReview, id: id }
            memory.put("at", Phase.AllDone)!
            event.log("unknown", { at: memory.get("at")! })
            transition(Phase.InReview)
          }
          on phase(Phase.InReview) -> {
            trace.annotate("next", [Phase.AllDone])
            transition(Phase.AllDone)
          }
          on phase(Phase.AllDone) -> { stop() }
        }
      }
      """)

      run_agent(["Line", "Checker"], %{id: "a"})

      assert [%{data: began}] = EventStore.query(kind: :user_event, event: "Began")
      assert json(began) == %{"at" => "InReview", "id" => "a"}

      assert [%{value: next}] = EventStore.query(kind: :annotation, key: "next")
      assert json(next) == ["AllDone"]

      assert [%{data: unknown}] = EventStore.query(kind: :user_event, event: "unknown")
      assert json(unknown) == %{"at" => "AllDone"}
    end
  end

  describe "stores" do
    test "a record comes back from a store the way it went in, and still matches" do
      mod =
        compile!("""
        module Shelf {
          capability http.in
          capability store.table("orders", Order)
          #{@declarations}
          handler http POST "/store" (req) -> {
            let order = req.json[Order]()!
            store.orders.put(order)!
            let stored = store.orders.get(order.id)!
            match stored.status {
              Closed(reason, at) -> respond.json(200, { same: stored == order, reason: reason, at: at })
              _ -> respond.json(500, stored)
            }
          }
          handler http POST "/find" (req) -> {
            respond.json(200, store.orders.query({ state: Plain.InProgress })!)
          }
        }
        """)

      assert post(mod, "/store", @order) ==
               {200, %{"same" => true, "reason" => "sold out", "at" => "Done"}}

      assert post(mod, "/find", %{}) == {200, [@order]}
    end
  end

  # As the same tuple, the runtime could not tell them apart: a handler that ends
  # in an `Err` failed, and one that ends in an `Error` did not.
  test "a variant called Error is not an Err" do
    mod =
      compile!("""
      module Outcomes {
        enum Outcome { Err(code: Int) Error(code: Int) }
        fn error() -> Outcome { Outcome.Error(1) }
        fn name(outcome: Outcome) -> String {
          match outcome {
            Outcome.Err(_) -> "Err"
            Outcome.Error(_) -> "Error"
          }
        }
        fn both() -> List[String] { [name(Outcome.Err(1)), name(Outcome.Error(1))] }
      }
      """)

    assert mod.both() == ["Err", "Error"]
    refute match?({:error, _}, mod.error())
  end

  # Both enums have `Pending`, and they write it differently. The JSON is only
  # right if the type of the value was not lost on the way.
  describe "a value keeps its type" do
    @step ~s({ "id": "s1", "stage": "Pending", "last": { "type": "Pending" }, "every": "PT30S" })

    @expressions %{
      "Stage.Pending" => ~s("Pending"),
      "step()" => @step,
      "Ok(step())" => ~s({ "type": "Ok", "value": #{@step} }),
      "[{ s: Stage.Pending, n: 1 }, { s: Stage.Done }]" =>
        ~s([{ "s": "Pending", "n": 1 }, { "s": "Done" }]),
      "match step().note { Some(s) -> { s: s, n: 1 }  None -> { s: Stage.Pending } }" =>
        ~s({ "s": "Pending" }),
      "List.map([step()], &stage)" => ~s(["Pending"]),
      "List.concat([Stage.Pending], [Stage.Done])" => ~s(["Pending", "Done"]),
      "List.zip([Stage.Done], [Stage.Pending])" => ~s([["Done", "Pending"]]),
      "List.flatten([[Stage.Pending]])" => ~s(["Pending"]),
      "List.group_by([step()], &stage)" => ~s({ "Pending": [#{@step}] }),
      "List.first([{ s: Stage.Pending }])" => ~s({ "s": "Pending" }),
      "Map.put({ a: Stage.Done }, \"b\", Event.Pending)" =>
        ~s({ "a": "Done", "b": { "type": "Pending" } }),
      "Map.put({ a: 1 }, \"every\", step().every)" => ~s({ "a": 1, "every": "PT30S" }),
      "Map.put(by(), step().id, Stage.Pending)" => ~s({ "a": "Pending", "s1": "Pending" }),
      "Map.merge({ a: Event.Pending, b: 1 }, { a: Stage.Pending })" =>
        ~s({ "a": "Pending", "b": 1 }),
      "Map.merge(by(), by())" => ~s({ "a": "Pending" }),
      "Map.delete(by(), \"b\")" => ~s({ "a": "Pending" }),
      "Map.filter(by(), &pending)" => ~s({ "a": "Pending" }),
      "Map.map_values(by(), &same)" => ~s({ "a": "Pending" }),
      "Map.values(by())" => ~s(["Pending"]),
      "Map.keys(List.group_by([step()], &stage))" => ~s(["Pending"]),
      "Set.add(Set.from([Stage.Pending]), Stage.Pending)" => ~s(["Pending"]),
      "Set.to_list(Set.union(Set.from([Stage.Pending]), Set.from([])))" => ~s(["Pending"]),
      "Option.map(List.first([step()]), &stage)" => ~s("Pending"),
      "Option.unwrap(step().note, Stage.Pending)" => ~s("Pending"),
      "Result.map(Ok(step()), &stage)" => ~s({ "type": "Ok", "value": "Pending" }),
      "Result.ok(Stage.Pending)" => ~s({ "type": "Ok", "value": "Pending" }),
      "Result.err(Stage.Pending)" => ~s({ "type": "Err", "error": "Pending" }),
      "Result.unwrap(Ok(Stage.Pending), Stage.Done)" => ~s("Pending"),
      "List.concat([step().every], [Duration.seconds(5)])" => ~s(["PT30S", "PT5S"]),
      "HttpResponse { status: 200, body: { s: Stage.Pending, e: step().every }, headers: {} }.body" =>
        ~s({ "s": "Pending", "e": "PT30S" })
    }

    test "through the standard library, and at the end of a handler" do
      expressions = Enum.with_index(@expressions)

      handlers =
        Enum.map_join(expressions, "\n", fn {{expression, _json}, index} ->
          """
          handler http POST "/respond/#{index}" (req) -> { respond.json(200, #{expression}) }
          handler http POST "/end/#{index}" (req) -> { #{expression} }
          """
        end)

      mod =
        compile!("""
        module Steps {
          capability http.in
          enum Stage { Pending Done }
          enum Event { Pending Shipped(code: String) }
          type Step { id: String, stage: Stage, last: Event, every: Duration, note: Option[Stage] }
          fn step() -> Step {
            Step { id: "s1", stage: Stage.Pending, last: Event.Pending, every: Duration.seconds(30) }
          }
          fn stage(step: Step) -> Stage { step.stage }
          fn same(stage: Stage) -> Stage { stage }
          fn pending(name: String, stage: Stage) -> Bool { stage == Stage.Pending }
          fn by() -> Map[String, Stage] { List.reduce([step()], {}, &add) }
          fn add(all: Map[String, Stage], step: Step) -> Map[String, Stage] {
            Map.put(all, "a", step.stage)
          }
          #{handlers}
        }
        """)

      # A handler that ends in an `Err` failed, so that one is no answer.
      for {{expression, json}, index} <- expressions,
          path <- ["respond", "end"],
          {path, expression} != {"end", "Result.err(Stage.Pending)"} do
        assert {expression, post(mod, "/#{path}/#{index}", %{})} ==
                 {expression, {200, Jason.decode!(json)}}
      end
    end
  end

  describe "the output of a tool in another module" do
    setup do
      depot =
        compile!("""
        module Depot {
          enum Stage { Pending InTransit }
          type Parcel { id: String, stage: Stage, every: Duration }
          tool Depot.Find {
            description: "Find a parcel"
            input { id: String }
            output { parcel: Parcel, stage: Stage, all: List[Parcel] }
            implement {
              let parcel = Parcel { id: id, stage: Stage.Pending, every: Duration.seconds(30) }
              Ok({ parcel: parcel, stage: Stage.InTransit, all: [parcel] })
            }
          }
        }
        """)

      Tool.register_module(depot)

      # Its own enum has the same variants, written differently.
      front =
        compile!("""
        module Front {
          capability http.in
          capability event.log
          capability memory.kv("front")
          capability tool.use(Depot.Find)
          enum Mood { Pending InTransit(to: String) }
          handler http POST "/whole" (req) -> {
            respond.json(200, tool.call(Depot.Find, { id: "p1" })!)
          }
          handler http POST "/fields" (req) -> {
            let found = tool.call(Depot.Find, { id: "p1" })!
            event.log("found", { stage: found.parcel.stage })
            respond.json(200, { is: found.parcel.stage, every: found.parcel.every, list: [found.all] })
          }
          handler http POST "/other" (req) -> {
            memory.put("it", tool.call(Depot.Find, { id: "p1" })!.stage)!
            memory.get("it")!
          }
          handler http POST "/lost" (req) -> {
            memory.put("it", tool.call(Depot.Find, { id: "p1" })!.parcel.stage)!
            memory.get("it")!
          }
        }
        """)

      {:ok, mod: front}
    end

    @parcel %{"id" => "p1", "stage" => "Pending", "every" => "PT30S"}

    test "is written by the types of that tool", %{mod: mod} do
      assert post(mod, "/whole", %{}) ==
               {200, %{"parcel" => @parcel, "stage" => "InTransit", "all" => [@parcel]}}

      assert post(mod, "/fields", %{}) ==
               {200, %{"is" => "Pending", "every" => "PT30S", "list" => [[@parcel]]}}

      assert [%{data: data}] = EventStore.query(kind: :user_event, event: "found")
      assert json(data) == %{"stage" => "Pending"}
    end

    test "is looked up in every loaded program once its type is lost", %{mod: mod} do
      assert post(mod, "/other", %{}) == {200, "InTransit"}

      error = assert_raise JsonSchema.EncodeError, fn -> post(mod, "/lost", %{}) end
      assert error.message =~ "it could be Depot.Stage.Pending or Front.Mood.Pending, which"
    end
  end

  describe "a value whose type the compiler does not know" do
    # Memory can hold anything, so nothing is known about what comes out.
    defp from_memory(enums, value) do
      compile!("""
      module Loose {
        capability http.in
        capability memory.kv("loose")
        #{enums}
        handler http POST "/" (req) -> {
          memory.put("it", #{value})!
          respond.json(200, { it: memory.get("it")! })
        }
      }
      """)
    end

    test "is written by the names of the enums in the module" do
      mod =
        from_memory(
          "enum Status { InReview } enum Move { To(x: Int, y: Int) }",
          "Status.InReview"
        )

      assert post(mod, "/", %{}) == {200, %{"it" => "InReview"}}

      mod =
        from_memory("enum Status { InReview } enum Move { To(x: Int, y: Int) }", "Move.To(1, 2)")

      assert post(mod, "/", %{}) == {200, %{"it" => %{"type" => "To", "x" => 1, "y" => 2}}}
    end

    test "is written when two enums have the variant and write it alike" do
      mod = from_memory("enum A { Open Shut } enum B { Open Gone }", "A.Open")
      assert post(mod, "/", %{}) == {200, %{"it" => "Open"}}
    end

    test "raises when two enums write the variant differently, rather than guess" do
      mod = from_memory("enum A { Open Shut } enum B { Open Gone(why: String) }", "A.Open")

      error = assert_raise JsonSchema.EncodeError, fn -> post(mod, "/", %{}) end

      assert error.message =~
               "it could be Loose.A.Open or Loose.B.Open, which are written differently"

      assert error.message =~ "declares the type"
    end

    test "is an enum of the program before it is an error of Skein's own" do
      # HttpError and LlmError have a Timeout too, and write it as an object.
      mod = from_memory("enum Stage { Timeout Done }", "Stage.Timeout")
      assert post(mod, "/", %{}) == {200, %{"it" => "Timeout"}}
    end

    test "is a number when it is a Duration, since nothing says that it is one" do
      mod = from_memory("", "Duration.seconds(30)")
      assert post(mod, "/", %{}) == {200, %{"it" => 30}}
    end

    test "is certain again where a record field or a function declares the type" do
      mod =
        compile!("""
        module Settled {
          capability http.in
          capability memory.kv("loose")
          enum A { Open Shut }
          enum B { Open Gone(why: String) }
          type Report { door: A }
          handler http POST "/" (req) -> {
            memory.put("it", A.Open)!
            respond.json(200, Report { door: memory.get("it")! })
          }
          fn door() -> A { memory.get("it")! }
          handler http POST "/fn" (req) -> { respond.json(200, { door: door() }) }
        }
        """)

      assert post(mod, "/", %{}) == {200, %{"door" => "Open"}}
      assert post(mod, "/fn", %{}) == {200, %{"door" => "Open"}}
    end

    test "is an InvalidRequest when it was going to a server" do
      mod =
        compile!("""
        module LooseClient {
          capability http.out("api.example.com")
          capability memory.kv("loose")
          enum A { Open Shut }
          enum B { Open Gone(why: String) }
          fn send() -> Result[Int, HttpError] {
            let it = memory.put("it", A.Open)!
            Ok(http.post("https://api.example.com/", { it: it })?.status)
          }
        }
        """)

      assert {:error, {:invalid_request, "Cannot write :open as JSON: " <> _}} = mod.send()
    end

    test "never stops the program when it is only being logged" do
      mod =
        compile!("""
        module LooseLog {
          capability event.log
          capability memory.kv("loose")
          enum A { Open Shut }
          enum B { Open Gone(why: String) }
          fn note() -> Result[String, MemoryError] {
            memory.put("it", A.Open)?
            event.log("noted", { it: memory.get("it")? })
            Ok("done")
          }
        }
        """)

      assert mod.note() == {:ok, "done"}
      assert [%{data: data}] = EventStore.query(kind: :user_event, event: "noted")
      assert json(data) == %{"it" => ":open"}
    end
  end

  # What a sink sees once a value is really JSON text.
  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  defp run_agent(name, args) do
    agent = Module.concat(["Skein", "Agent" | name])
    Process.flag(:trap_exit, true)
    {:ok, pid} = agent.start_link(args)
    reference = Process.monitor(pid)
    assert_receive {:DOWN, ^reference, _, _, _}, 2000
  end

  defp sent_body(fun), do: fun |> sent_text() |> Jason.decode!()

  # Runs `fun` with a stand-in for the network and returns the body it was sent.
  defp sent_text(fun) do
    test_pid = self()

    provider = fn request ->
      send(test_pid, {:sent, request.body})
      {:ok, %{status: 204, body: "", headers: %{}}}
    end

    assert {:ok, 204} =
             CapabilityStack.with_envelope(
               %{tool: "T", providers: %{"http.out" => provider}, nested: %{}},
               fun
             )

    assert_received {:sent, body}
    body
  end

  defp decode_order do
    {:ok, tokens} = Skein.Lexer.tokenize("module M { #{@declarations} }")
    {:ok, %{declarations: declarations}} = Skein.Parser.parse(tokens)

    env =
      Map.new(declarations, fn
        %Skein.AST.TypeDecl{} = decl -> {decl.name, {:type, decl}}
        %Skein.AST.EnumDecl{} = decl -> {decl.name, {:enum, decl}}
      end)

    {:type, order} = env["Order"]
    JsonSchema.decode(@order, Skein.CodeGen.SchemaGen.to_json_schema(order, env))
  end
end
