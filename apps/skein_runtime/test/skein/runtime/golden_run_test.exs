defmodule Skein.Runtime.GoldenRunTest do
  @moduledoc """
  A whole run, recorded and played back: with the agents and tasks that it starts, and
  with a program that is no longer the recorded one.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog, only: [with_log: 1]

  @moduletag :capture_log

  alias Skein.Runtime.{AgentSupervisor, EventStore, Handler, Http, Llm, Replay, ReplayError}
  alias Skein.Runtime.{Memory, Store, TestPolicy, Tool}

  @program """
  module Desk {
    capability process.spawn
    capability http.in
    capability http.out("127.0.0.1")
    capability model("m")
    capability memory.kv("desk")
    capability store.table("notes", Note)
    capability tool.use(Search)
    capability uuid
    capability instant

    type Note { id: String @primary  text: String }

    fn ask(prompt: String) -> Result[String, LlmError] { llm.chat("m", "SYSTEM", prompt) }

    tool Search {
      description: "Finds"
      input { text: String }
      output { found: String }
      implement { Ok({ found: ask("search ${text}")! }) }
    }

    agent Helper {
      state { topic: String }
      enum Phase { Think -> [Done]  Done -> [] }
      on start(topic: String) -> { transition(Phase.Think) }
      on phase(Phase.Think) -> {
        let answer = ask("help with ${state.topic}")!
        store.notes.put(Note { id: state.topic, text: answer })!
        transition(Phase.Done)
      }
      on phase(Phase.Done) -> { stop() }
    }

    agent Refund {
      state { ticket: String }
      enum Phase {
        Analyze -> [Review, Pay]
        Review -> [Pay]
        Pay -> []
      }
      on start(ticket: String) -> {
        memory.put("id", uuid.new())!
        transition(Phase.Analyze)
      }
      on phase(Phase.Analyze) -> {
        let _helper = Helper.start("${state.ticket} rules")!
        let _advice = ask("look at ${state.ticket}")!
        transition(Phase.NEXT)
      }
      on phase(Phase.Review) -> {
        let id = memory.get("id")!
        suspend("Pay ${id}?")
      }
      on phase(Phase.Pay) -> {
        let id = memory.get("id")!
        store.notes.put(Note { id: "paid", text: ask("pay ${id}")! })!
        stop()
      }
    }

    fn background() -> Result[String, LlmError] {
      let answer = ask("in the background")?
      store.notes.put(Note { id: "task", text: answer })!
      Ok(answer)
    }

    fn text(id: String) -> String { store.notes.get(id)!.text }

    fn refund(ticket: String) -> String {
      let id = Refund.start(ticket)!
      let _said = ask("tell the customer")!
      id
    }
    fn pay(id: String) -> Result[String, String] { Refund.resume(id, Phase.Pay) }

    fn both() -> String {
      let _task = process.spawn("background", &background)!
      ask("in front")!
    }

    agent Clerk {
      enum Phase { Look -> [] }
      on start() -> { transition(Phase.Look) }
      on phase(Phase.Look) -> {
        let _found = tool.call(Search, { text: "cats" })!
        stop()
      }
    }
    fn clerk() -> String { Clerk.start()! }

    fn translate(piece: String) -> Result[String, LlmError] { ask("translate ${piece}") }
    fn pass_on(piece: String) -> Result[Int, HttpError] {
      Ok(http.post("URL", { text: piece })?.status)
    }
    fn story(how: String) -> String {
      match how {
        "translated" -> llm.stream("m", "SYSTEM", "a story", &translate)!
        "passed on" -> llm.stream("m", "SYSTEM", "a story", &pass_on)!
        _ -> llm.stream("m", "SYSTEM", "a story")!
      }
    }

    fn search() -> String { tool.call(Search, { text: "cats" })!.found }
    fn fallback() -> String {
      match ask("FALLBACK") { Ok(answer) -> answer  Err(_) -> "sorry" }
    }
    fn stamps() -> String {
      let first = uuid.new()
      let now = instant.now()
      let second = uuid.new()
      "${first} ${now} ${second}"
    }
    fn send(url: String) -> Int { http.post(url, { amount: AMOUNT, to: "Ada" })!.status }

    handler http POST "/refunds/:ticket" (req) -> { respond.json(200, refund(req.params.ticket)) }
    handler http POST "/both" (req) -> { respond.json(200, both()) }
    handler http POST "/search" (req) -> { respond.json(200, search()) }
  }
  """

  defmodule Echo do
    @moduledoc "A model that answers with what it is asked. It is slow in the background."
    def chat(_model, _system, "in the background" = input) do
      Process.sleep(20)
      {:ok, "answer to " <> input}
    end

    def chat(_model, _system, input), do: {:ok, "answer to " <> input}
    def stream(_model, _system, _input), do: {:ok, ["Once ", "upon ", "a time"]}
  end

  setup do
    backend = Llm.get_backend()
    Llm.set_backend(Echo)
    clear()

    on_exit(fn ->
      AgentSupervisor.stop_all()
      clear()
      Llm.set_backend(backend)
    end)
  end

  defp clear do
    EventStore.clear()
    Memory.clear_all()
    Store.clear_all()
  end

  # The program, with other words in it.
  defp compile!(changes \\ %{}, program \\ @program) do
    source =
      %{"SYSTEM" => "Be kind.", "AMOUNT" => "5", "Phase.NEXT" => "Phase.Review"}
      |> Map.merge(%{"URL" => "http://127.0.0.1:1/"})
      |> Map.merge(%{"START" => "", "WORK" => "", "TASK" => ""})
      |> Map.merge(changes)
      |> Enum.reduce(program, fn {word, by}, source -> String.replace(source, word, by) end)

    case Skein.Compiler.compile_string(source) do
      {:module, mod} ->
        Tool.clear_registry()
        Tool.register_module(mod)
        mod

      {:error, errors} ->
        flunk(Enum.map_join(errors, "\n", &"#{&1.location.line}: #{&1.message}"))
    end
  end

  # What `skein trace --golden` writes to the file, read again.
  defp recorded,
    do: EventStore.snapshot() |> Replay.recording() |> Jason.encode!() |> Jason.decode!()

  # Nothing may be left of the recorded run, and nothing may be called.
  defp replay(trace, body) do
    AgentSupervisor.stop_all()
    clear()
    Llm.set_backend(Skein.Runtime.Llm.FailingBackend)
    TestPolicy.with_policy([], fn -> Replay.with_replay(trace, body) end)
  after
    AgentSupervisor.stop_all()
  end

  # What the test says, and nobody else: OTP reports no crash next to it.
  defp difference(trace, body) do
    {error, log} =
      with_log(fn -> assert_raise(ReplayError, fn -> replay(trace, body) end) end)

    refute log =~ "terminating"
    refute error.message =~ "(id )"
    error.message
  end

  defp eventually(fun, tries \\ 400) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(5) && eventually(fun, tries - 1)
    end
  end

  # A server on this computer that says yes to everything.
  defp web_service do
    plug = fn conn, _opts -> Plug.Conn.send_resp(conn, 200, "yes") end

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/"
  end

  # A request that starts an agent, and an approval.
  defp record_refund(mod) do
    {:ok, 200, body, _} = Handler.dispatch(mod, :post, "/refunds/t-1", %{}, "")
    id = Jason.decode!(body)
    eventually(fn -> EventStore.count(kind: :agent, method: :suspend) == 1 end)
    {:ok, ^id} = mod.pay(id)
    # The agent, and the helper that it started.
    eventually(fn -> EventStore.count(kind: :agent, method: :stop) == 2 end)
    {id, mod.text("paid"), recorded()}
  end

  describe "an agent in a golden test" do
    test "gets the recorded answers, and so does an agent that it starts" do
      mod = compile!()
      {id, paid, trace} = record_refund(mod)
      assert paid =~ ~r/^answer to pay [0-9a-f-]{36}$/

      replay(trace, fn ->
        # It has the recorded id, and the start waits until it has done all it can.
        assert mod.refund("t-1") == id
        assert mod.text("t-1 rules") == "answer to help with t-1 rules"
        assert {:ok, ^id} = mod.pay(id)
        assert mod.text("paid") == paid
      end)
    end

    test "fails the test when it asks something else" do
      {id, _paid, trace} = record_refund(compile!())
      changed = compile!(%{"pay ${id}" => "please pay ${id}"})

      message =
        difference(trace, fn ->
          changed.refund("t-1")
          changed.pay(id)
        end)

      assert message =~
               "In Refund: llm.chat with model 'm' has another input than in the recording."

      assert message =~ ~s(recorded: "pay )
      assert message =~ ~s(now:      "please pay )
    end

    test "fails the test when it goes another way" do
      {_id, _paid, trace} = record_refund(compile!())
      changed = compile!(%{"Phase.NEXT" => "Phase.Pay"})

      message = difference(trace, fn -> changed.refund("t-1") end)
      assert message =~ ~r/recorded: Refund went from Analyze to Review/
      assert message =~ ~r/now:      Refund went from Analyze to Pay/
    end

    test "fails the test when the reason that a person reads is another" do
      {_id, _paid, trace} = record_refund(compile!())
      changed = compile!(%{~s|suspend("Pay | => ~s|suspend("Refund |})

      message = difference(trace, fn -> changed.refund("t-1") end)

      assert message =~
               ~r/^Refund suspended in Review \(id \w+\), with another reason than in the/

      assert message =~ ~s(now:      "Refund )
    end

    test "fails the test when the recording knows nothing of it" do
      mod = compile!()

      assert difference([], fn -> mod.refund("t-1") end) =~
               "does not have, or not as often:\n  Refund started"
    end

    test "fails the test when it is not started" do
      {_id, _paid, trace} = record_refund(compile!())
      message = difference(trace, fn -> :ok end)
      assert message =~ "The recording has more than the program did:\n  Refund started"
    end

    test "that crashed crashes again, and one that did not is a difference" do
      Llm.set_backend(Skein.Runtime.Llm.FailingBackend)
      mod = compile!()
      # The answer to the request fails as well, so it is not there to wait for.
      assert_raise ErlangError, fn -> Handler.dispatch(mod, :post, "/refunds/t-1", %{}, "") end
      eventually(fn -> EventStore.count(kind: :agent, method: :crash) == 2 end)
      trace = recorded()

      assert_raise ErlangError, ~r/Internal server error/, fn ->
        replay(trace, fn -> mod.refund("t-1") end)
      end

      well = fn event -> Map.merge(event, %{"response" => "fine"}) |> Map.delete("error") end
      changed = for event <- trace, do: if(event["kind"] == "llm", do: well.(event), else: event)

      assert difference(changed, fn -> mod.refund("t-1") end) =~
               "recorded: Helper crashed in Think"
    end
  end

  describe "a task in a golden test" do
    test "gets its own answers, whatever the order was" do
      mod = compile!()
      {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/both", %{}, "")
      eventually(fn -> EventStore.count(kind: :process, method: :run) == 1 end)
      trace = recorded()

      # The request was faster than its task.
      assert ["in front", "in the background"] = for(%{"input" => input} <- trace, do: input)

      replay(trace, fn ->
        assert mod.both() == "answer to in front"
        assert mod.text("task") == "answer to in the background"
      end)

      changed = compile!(%{"in the background" => "in the back"})
      assert difference(trace, fn -> changed.both() end) =~ ~s(now:      "in the back")
    end
  end

  describe "a tool in a golden test" do
    test "gives its recorded answer, and what it did is not part of the recording" do
      mod = compile!()
      {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/search", %{}, "")
      assert EventStore.count(kind: :llm) == 1
      assert [%{"kind" => "tool", "input" => %{"text" => "cats"}}] = trace = recorded()
      replay(trace, fn -> assert mod.search() == "answer to search cats" end)

      changed = compile!(%{"text: \"cats\"" => "text: \"dogs\""})
      assert difference(trace, fn -> changed.search() end) =~ ~s(now:      {"text":"dogs"})
    end

    test "that failed fails again, with the same error" do
      capabilities = [%{kind: "tool.use", params: []}]
      Tool.register("Broken", %{}, fn _input -> {:error, "no connection"} end)
      call = fn -> Tool.call("Broken", %{}, capabilities) end
      failed = call.()
      assert {:error, {:execution_error, "Broken", "no connection"}} = failed

      trace = recorded()
      Tool.clear_registry()
      assert replay(trace, call) == failed
    end
  end

  describe "a stream in a golden test" do
    test "comes in the recorded pieces, also when each of them causes a call" do
      mod = compile!(%{"URL" => web_service()})

      for how <- ["translated", "passed on", "alone"] do
        EventStore.clear()
        Llm.set_backend(Echo)
        assert mod.story(how) == "Once upon a time"
        trace = recorded()
        assert %{"method" => "stream", "response" => ["Once " | _]} = hd(trace)
        assert replay(trace, fn -> mod.story(how) end) == "Once upon a time"
      end
    end

    test "fails the test when a piece causes another call" do
      mod = compile!()
      mod.story("translated")
      changed = compile!(%{"translate ${piece}" => "please translate ${piece}"})
      message = difference(recorded(), fn -> changed.story("translated") end)
      assert message =~ ~s(recorded: "translate Once "\n  now:      "please translate Once ")
    end
  end

  describe "a crash in a golden test" do
    test "of a tool happens again, and takes the agent down for the same reason" do
      Llm.set_backend(Skein.Runtime.Llm.FailingBackend)
      mod = compile!()
      id = mod.clerk()
      eventually(fn -> EventStore.count(kind: :agent, method: :crash) == 1 end)
      trace = recorded()

      assert %{"error" => reason} = Enum.find(trace, &(&1["kind"] == "tool"))
      assert %{"type" => "ProviderError", "code" => "500"} = Jason.decode!(reason)
      assert %{"error" => ^reason} = Enum.find(trace, &(&1["method"] == "crash"))

      assert replay(trace, fn -> mod.clerk() end) == id
      # The body of the test crashes there too.
      assert_raise RuntimeError, reason, fn ->
        replay(for(%{"kind" => "tool"} = event <- trace, do: Map.delete(event, "by")), fn ->
          mod.search()
        end)
      end
    end

    # The agent does not start, the agent crashes, and the task crashes.
    @crashes """
    module Crashes {
      capability process.spawn
      agent Worker {
        enum Phase { Work -> [] }
        on start() -> { START transition(Phase.Work) }
        on phase(Phase.Work) -> { WORK stop() }
      }
      fn task() -> Result[String, String] { TASK Ok("done") }
      fn go() -> String {
        let _task = process.spawn("the task", &task)!
        match Worker.start() { Ok(id) -> id  Err(why) -> why }
      }
    }
    """

    test "for another reason is a difference, and so is one that did not happen before" do
      crash = &~s|let _x = Int.parse("#{&1}")!|

      for {place, what} <- [
            {"START", "Worker did not start"},
            {"WORK", "Worker crashed in Work"},
            {"TASK", ~s(the task "the task" crashed)}
          ] do
        program = fn text -> compile!(%{place => text}, @crashes) end

        traces =
          for text <- [crash.("one"), crash.("two"), ""] do
            EventStore.clear()
            program.(text).go()

            eventually(fn ->
              Replay.unfinished(EventStore.snapshot()) -- ["what started the run"] == []
            end)

            trace = recorded()
            replay(trace, fn -> program.(text).go() end)
            trace
          end

        [one, two, fine] = traces

        message = crash_difference(one, fn -> program.(crash.("two")).go() end)
        assert message =~ ~r/^#{what}( \(id \w+\))?, with another error than in the recording/
        assert message =~ ~s(recorded: "invalid integer: one")
        assert message =~ ~s(now:      "invalid integer: two")

        assert crash_difference(two, fn -> program.("").go() end) =~ "recorded: #{what}: invalid"

        assert crash_difference(fine, fn -> program.(crash.("one")).go() end) =~
                 "now:      #{what}: invalid"
      end
    end

    # Here OTP does report a crash: that of the program.
    defp crash_difference(trace, body),
      do: assert_raise(ReplayError, fn -> replay(trace, body) end).message
  end

  describe "a program that is not the recorded one" do
    test "cannot hide it behind its own error handling" do
      mod = compile!()
      assert mod.fallback() == "answer to FALLBACK"
      trace = recorded()

      changed = compile!(%{"FALLBACK" => "something else"})
      message = difference(trace, fn -> changed.fallback() end)
      assert message =~ "llm.chat with model 'm' has another input than in the recording."
      assert message =~ ~s(recorded: "FALLBACK"\n  now:      "something else")
      assert message =~ "skein trace --golden"
    end

    test "is told which part of a long prompt differs" do
      long = String.duplicate("é", 400)
      mod = compile!(%{"SYSTEM" => long <> "old" <> long})
      mod.fallback()
      trace = recorded()

      changed = compile!(%{"SYSTEM" => long <> "new" <> long})
      message = difference(trace, fn -> changed.fallback() end)
      assert message =~ "has another system prompt than in the recording"
      assert [_, recorded, now | _] = String.split(message, "\n")
      assert recorded =~ ~r/recorded: \.\.\. "é+oldé+" \.\.\.$/u
      assert now =~ ~r/now:      \.\.\. "é+newé+" \.\.\.$/u
      assert String.length(recorded) < 250
    end

    test "is not one whose JSON has its keys in another order" do
      trace = [%{"kind" => "llm", "input" => ~s({"b": [1, 2], "a": 1}), "response" => "x"}]
      ask = fn input -> Llm.chat("m", "s", input, [%{kind: "model", params: []}]) end

      assert replay(trace, fn -> ask.(%{a: 1, b: [1, 2]}) end) == {:ok, "x"}

      assert difference(trace, fn -> ask.(%{a: 1, b: [2, 1]}) end) =~
               ~s(now:      {"a":1,"b":[2,1]})
    end

    test "sends other data" do
      url = "http://127.0.0.1:1/pay"
      post = fn body -> Http.post(url, body, [%{kind: "http.out", params: []}]) end

      trace = [
        %{
          "kind" => "http",
          "method" => "post",
          "url" => url,
          "request_body" => ~s({"to":"Ada","amount":5}),
          "status" => 201,
          "response_body" => "paid"
        }
      ]

      assert {:ok, %{status: 201}} = replay(trace, fn -> post.(%{amount: 5, to: "Ada"}) end)

      message = difference(trace, fn -> post.(%{amount: 50, to: "Ada"}) end)
      assert message =~ "http.post #{url} has another request body than in the recording"
      assert message =~ ~s(now:      {"amount":50,"to":"Ada"})
    end
  end

  describe "a mistake in a recording" do
    test "fails the test and says what it is, also in a task or an agent" do
      mod = compile!()
      {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/both", %{}, "")
      eventually(fn -> EventStore.count(kind: :process, method: :run) == 1 end)
      in_task = recorded()
      EventStore.clear()
      {_id, _paid, in_agent} = record_refund(mod)

      for {trace, run} <- [
            {in_task, &mod.both/0},
            {in_agent, fn -> mod.refund("t-1") end}
          ],
          {broken, reason} <- [
            {%{}, "has no 'response' and no 'error'"},
            {%{"error" => %{"type" => "Sulks"}}, "does not have the form of LlmError"}
          ] do
        break = fn
          %{"kind" => "llm", "by" => _} = event ->
            event |> Map.delete("response") |> Map.merge(broken)

          event ->
            event
        end

        message = difference(Enum.map(trace, break), run)
        assert message =~ ~r/^The record.*llm.chat with model 'm' #{reason}/
      end
    end

    test "in the answer to a request" do
      message =
        difference([%{"kind" => "http", "response_body" => "hi"}], fn ->
          Http.get("http://127.0.0.1:1/x", [%{kind: "http.out", params: []}])
        end)

      assert message ==
               "The recording of http.get http://127.0.0.1:1/x has a 'response_body' and no 'status'."
    end

    test "in an identifier" do
      mod = compile!()
      message = difference([%{"kind" => "uuid"}], fn -> mod.stamps() end)
      assert message == "The recording of uuid.new has no 'value'."
    end
  end

  test "identifiers and times are the recorded ones" do
    mod = compile!()
    stamps = mod.stamps()
    trace = recorded()
    assert replay(trace, fn -> mod.stamps() end) == stamps
    assert replay(trace, fn -> :ok end) == :ok
    assert difference(tl(trace), fn -> mod.stamps() end) =~ "not as often:\n  uuid.new"
  end

  describe "an error of the model" do
    @capabilities [%{kind: "model", params: ["m"]}]

    defmodule Errors do
      @moduledoc "Fails with the error that it is set up with."
      def chat(_model, _system, _input, error), do: {:error, error}
      def json(_model, _system, _input, _schema, answer), do: {:ok, answer}
    end

    test "is given again as the same variant" do
      alias Skein.Runtime.Llm.Error

      for error <- [
            Error.rate_limit(5),
            Error.timeout(7),
            Error.refused("no"),
            Error.content_filtered("f"),
            Error.provider_error("500", "x"),
            Error.parse_failed("r", "T", "e"),
            Error.invalid_schema(["a", "b"])
          ] do
        EventStore.clear()
        Llm.set_backend({Errors, error})
        chat = fn -> Llm.chat("m", "s", "i", @capabilities) end
        assert {:error, _} = failed = chat.()
        assert replay(recorded(), chat) == failed
      end
    end

    test "that comes from the type is not one with the right type" do
      wrong = %{"type" => "object", "properties" => %{"n" => %{"type" => "string"}}}
      right = %{"type" => "object", "properties" => %{"n" => %{"type" => "integer"}}}
      ask = fn schema -> Llm.json("m", "s", "i", schema, @capabilities) end

      Llm.set_backend({Errors, ~s({"n": 1})})
      assert {:error, {:invalid_schema, _}} = failed = ask.(wrong)
      trace = recorded()

      assert replay(trace, fn -> ask.(wrong) end) == failed
      assert {:ok, %{n: 1}} = replay(trace, fn -> ask.(right) end)
    end

    test "a call that was refused is refused again, without the recording" do
      ask = fn -> Llm.chat("other", "s", "i", @capabilities) end
      assert {:error, {:denied, _}} = refused = ask.()
      assert recorded() == []
      assert replay([], ask) == refused
    end
  end

  test "a recording has only what the test needs" do
    mod = compile!()
    {_id, _paid, trace} = record_refund(mod)

    assert Enum.uniq(for event <- trace, do: event["kind"]) |> Enum.sort() ==
             ["agent", "llm", "uuid"]

    fields = trace |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

    assert fields ==
             ~w(agent by input instance_id kind method model outcome phase reason response system to value)
  end

  property "each part of a run gets its own answers in its own order" do
    check all(
            parts <- list_of(member_of([nil, "a", "b"]), max_length: 12),
            events = for({by, n} <- Enum.with_index(parts), do: event(by, n)),
            max_runs: 50
          ) do
      expected = Enum.group_by(events, & &1["by"], & &1["response"])

      Replay.with_replay(events, fn ->
        replay = Replay.context()

        # All parts at the same time.
        served =
          [nil, "a", "b"]
          |> Task.async_stream(fn by ->
            Replay.put(if by, do: Replay.part(replay, by), else: replay)

            for _ <- Map.get(expected, by, []) do
              {:ok, {:ok, answer}} = Replay.next_response(:llm)
              answer
            end
          end)
          |> Enum.map(fn {:ok, answers} -> answers end)

        assert served == for(by <- [nil, "a", "b"], do: Map.get(expected, by, []))
      end)
    end
  end

  defp event(by, n), do: %{"kind" => "llm", "by" => by, "response" => "answer #{n}"}
end
