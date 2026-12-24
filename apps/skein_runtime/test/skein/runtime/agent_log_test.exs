defmodule Skein.Runtime.AgentLogTest do
  @moduledoc """
  The life of an agent in the event log, and the runs that its events belong to.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias Skein.Runtime.{Agent, AgentSupervisor, EventStore, Handler, Llm, Queue, Run, Timer}

  @source """
  module Tickets {
    capability process.spawn
    capability timer
    capability http.in
    capability queue.consume("jobs")
    capability model("m")
    capability event.log("tickets")
    capability tool.use(Search)

    enum Problem { NoTicket(id: String)  Closed }
    fn problem() -> Result[String, Problem] { Err(Problem.Closed) }
    fn note(text: String) -> Result[String, String] { event.log(text, text) }
    fn sync() -> Result[String, String] { note("from the task") }
    fn broken() -> Result[String, String] { Err("no connection") }

    tool Search {
      description: "Finds"
      input { text: String }
      output { found: String }
      implement {
        let _id = Ticket.start("done")!
        Ok({ found: llm.chat("m", "find", text)! })
      }
    }

    agent Ticket {
      enum Phase {
        Analyze -> [Review, Close]
        Review -> [Close]
        Close -> []
      }

      on start(how: String) -> {
        note("in on start")!
        match how {
          "does not start" -> Err(Problem.Closed)
          "breaks in on start" -> { let _x = Int.parse("x")!  stop() }
          "waits in on start" -> suspend("Ready?")
          "is done" -> stop()
          _ -> transition(Phase.Analyze)
        }
      }

      on phase(Phase.Analyze) -> {
        match state.how {
          "fails" -> Err(Problem.NoTicket("t-9"))
          "breaks" -> { let _x = Int.parse("x")!  stop() }
          "unwraps" -> { let _x = problem()!  stop() }
          "stays" -> note("nothing to do")
          "waits" -> transition(Phase.Review)
          _ -> transition(Phase.Close)
        }
      }

      on phase(Phase.Review) -> { suspend("Close it?\\nIt is \e[1mold\e[0m.") }
      on phase(Phase.Close) -> { stop() }

      state { how: String }
    }

    fn begin(how: String) -> Result[String, String] { Ticket.start(how) }
    fn close(id: String) -> Result[String, String] { Ticket.resume(id, Phase.Close) }
    fn analyze(id: String) -> Result[String, String] { Ticket.resume(id, Phase.Analyze) }

    handler http POST "/tickets/:how" (req) -> {
      note("in the request")!
      let id = Ticket.start(req.params.how)!
      process.spawn("sync", &sync)!
      timer.after(0, "later", &sync)!
      respond.json(200, { id: id })
    }

    handler http POST "/search" (req) -> {
      let _found = tool.call(Search, { text: "a" })!
      note("after the tool")!
      respond.json(200, "ok")
    }

    handler http POST "/broken" (req) -> {
      process.spawn("broken", &broken)!
      timer.after(0, "broken later", &broken)!
      respond.json(200, "ok")
    }

    handler queue "jobs" (msg) -> { note("in the message")! }
  }
  """

  @agent :"Elixir.Skein.Agent.Tickets.Ticket"

  setup_all do
    case Skein.Compiler.compile_string(@source) do
      {:module, mod} -> {:ok, mod: mod}
      {:error, errors} -> raise inspect(errors)
    end
  end

  setup do
    backend = Llm.get_backend()
    Llm.set_backend(Llm.TestBackend)
    EventStore.clear()

    on_exit(fn ->
      AgentSupervisor.stop_all()
      Timer.reset_all()
      Queue.reset_all()
      Skein.Runtime.Tool.clear_registry()
      Llm.set_backend(backend)
    end)
  end

  # What the log says about agents, oldest first, once the agent has nothing left to do.
  defp told(id) do
    settled(id)
    for %{kind: :agent, instance_id: ^id} = event <- oldest_first(), do: event
  end

  defp sentences(events, id),
    do: for(event <- events, do: event |> Agent.describe_event() |> String.replace(id, "ID"))

  defp settled(id) do
    with {:ok, pid, _suspension} <- AgentSupervisor.find(@agent, id) do
      try do
        Agent.instance_id(pid)
      catch
        :exit, _ended -> :ok
      end
    end
  end

  defp oldest_first, do: EventStore.snapshot()

  defp eventually(fun, tries \\ 400) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(5) && eventually(fun, tries - 1)
    end
  end

  describe "the log tells" do
    test "a start, a suspend with its reason, a resume and the end", %{mod: mod} do
      log =
        capture_log(fn ->
          {:ok, id} = mod.begin("waits")
          settled(id)
          assert {:error, _} = mod.analyze(id)
          assert {:ok, ^id} = mod.close(id)
          send(self(), {:id, id})
        end)

      assert_received {:id, id}

      assert sentences(told(id), id) == [
               "Ticket started (id ID)",
               "Ticket went to Analyze (id ID)",
               "Ticket went from Analyze to Review (id ID)",
               # On one line, and without what could change the terminal.
               "Ticket suspended in Review: Close it? It is [1mold [0m. (id ID)",
               "Resume refused: Ticket 'ID' cannot go from phase 'Review' to 'Analyze'. " <>
                 "The phase graph lets it go only to: Close (id ID)",
               "Ticket was resumed and went from Review to Close (id ID)",
               "Ticket finished in Close (id ID)"
             ]

      assert [%{reason: "Close it?\nIt is \e[1mold\e[0m."}] =
               EventStore.query(kind: :agent, method: :suspend)

      # Whoever runs the service sees at once that somebody must do something.
      assert log =~ "[info] Ticket suspended in Review: Close it?"
      assert log =~ "(id #{id})"
    end

    test "a crash, with its reason, and never as something that went well", %{mod: mod} do
      for {how, reason} <- [
            {"fails", ~s({"id":"t-9","type":"NoTicket"})},
            {"breaks", "invalid integer: x"},
            {"unwraps", ~s({"type":"Closed"})}
          ] do
        {:ok, id} = mod.begin(how)

        assert [start, _to_analyze, crash] = told(id)
        assert %{method: :start, outcome: :ok} = start
        assert %{method: :crash, outcome: :error, phase: "Analyze", error: ^reason} = crash
        assert sentences([crash], id) == ["Ticket crashed in Analyze: #{reason} (id ID)"]
      end
    end

    test "an agent that did not start, once", %{mod: mod} do
      for {how, reason} <- [
            {"does not start", ~s({"type":"Closed"})},
            {"breaks in on start", "invalid integer: x"}
          ] do
        EventStore.clear()
        assert {:error, "Ticket did not start: " <> ^reason} = mod.begin(how)
        assert [%{method: :start, outcome: :error, error: ^reason} = event] = agent_events()

        assert sentences([event], event.instance_id) ==
                 ["Ticket did not start: #{reason} (id ID)"]

        # The same, when Elixir or a supervisor starts it.
        EventStore.clear()
        Process.flag(:trap_exit, true)
        assert {:error, _} = Agent.start_link(@agent, %{how: how})
        assert [%{method: :start, outcome: :error, error: ^reason}] = agent_events()
      end
    end

    test "an agent that was killed while it started" do
      Llm.set_backend({Llm.AskingBackend, self()})

      {:module, slow} =
        Skein.Compiler.compile_string("""
        module Slow {
          capability process.spawn
          capability model("m")
          agent Thinker {
            enum Phase { A -> [] }
            on start() -> { let _x = llm.chat("m", "s", "i")!  stop() }
            on phase(Phase.A) -> { stop() }
          }
          fn begin() -> Result[String, String] { Thinker.start() }
        }
        """)

      start = Task.async(fn -> slow.begin() end)
      assert_receive {:model_asked, pid, "i"}
      eventually(fn -> {:monitored_by, [start.pid]} == Process.info(pid, :monitored_by) end)
      Process.exit(pid, :kill)

      assert {:error, "Thinker did not start: :killed"} = Task.await(start)
      assert [%{method: :start, outcome: :error, error: ":killed"}] = agent_events()
    end

    test "the other ways to come to rest", %{mod: mod} do
      {:ok, id} = mod.begin("waits in on start")

      assert sentences(told(id), id) == [
               "Ticket started (id ID)",
               "Ticket suspended in 'on start': Ready? (id ID)"
             ]

      {:ok, id} = mod.begin("is done")

      assert sentences(told(id), id) == [
               "Ticket started (id ID)",
               "Ticket finished in 'on start' (id ID)"
             ]

      capture_log(fn ->
        {:ok, id} = mod.begin("stays")

        assert "Ticket does nothing more in Analyze: the handler ended without transition, " <>
                 "stop or suspend (id ID)" == told(id) |> sentences(id) |> List.last()
      end)
    end
  end

  defp agent_events, do: for(%{kind: :agent} = event <- oldest_first(), do: event)

  property "an agent event is one line that ends with the id" do
    check all(
            method <- member_of(~w(start transition suspend resume idle stop crash)a),
            text <- string(:printable),
            control <- member_of(["\n", "\r", "\t", "\e[2J", "\0", "\u2028", "\u0085"]),
            phase <- member_of([nil, "Review"]),
            failed? <- boolean()
          ) do
      line =
        %{method: method, agent: "A", instance_id: "8e4c", phase: phase, to: "B"}
        |> Map.merge(%{reason: text <> control <> text, error: if(failed?, do: text <> control)})
        |> then(&if &1.method == :crash, do: %{&1 | error: text <> control}, else: &1)
        |> Agent.describe_event()

      assert String.ends_with?(line, "(id 8e4c)")
      refute line =~ ~r/[[:cntrl:]\x{2028}\x{2029}]/u
    end
  end

  test "a long reason is cut for the line, and whole in the event" do
    long = String.duplicate("x", 5_000)
    event = %{method: :suspend, agent: "A", instance_id: "8e4c", phase: "B", reason: long}
    line = Agent.describe_event(event)
    assert String.length(line) < 2_100
    assert line =~ ~r/xxx\.\.\. \(id 8e4c\)$/
  end

  describe "a run" do
    test "is one request, with the agents and tasks that it starts", %{mod: mod} do
      post = fn how -> Handler.dispatch(mod, :post, "/tickets/#{how}", %{}, "") end

      {:ok, 200, body, :json} = post.("waits")
      %{"id" => id} = Jason.decode!(body)
      settled(id)
      {:ok, 200, _body, :json} = post.("is done")

      # The work of the timers and tasks of both requests.
      eventually(fn -> EventStore.count(kind: :process, method: :run) == 2 end)
      eventually(fn -> EventStore.count(kind: :timer, event: :fire) == 2 end)

      [%{run: second}, %{run: first}] = EventStore.query(kind: :handler)
      assert first != second

      {:ok, ^id} = mod.close(id)
      settled(id)

      events = for %{run: ^first} = event <- oldest_first(), do: event
      by = fn by -> for event <- events, event[:by] == by, do: event end

      # What the request did itself.
      assert [
               %{kind: :user_event, event: "in the request"},
               %{kind: :agent, method: :start, instance_id: ^id},
               %{kind: :process, method: :spawn, instance_id: task},
               %{kind: :timer, method: :after},
               %{kind: :handler, outcome: :ok}
             ] = by.(nil)

      # What the agent did, also after the request, and after it was resumed from outside.
      assert [%{kind: :user_event, event: "in on start"} | life] = by.(id)

      assert Enum.map(life, & &1.method) ==
               [:transition, :transition, :suspend, :resume, :stop]

      # What the task did.
      assert [
               %{kind: :user_event, event: "from the task"},
               %{kind: :process, method: :run, task: "sync", outcome: :ok}
             ] = by.(task)

      # A timer fires in a run of its own.
      for %{run: run} <- EventStore.query(kind: :timer, event: :fire) do
        assert run not in [first, second]

        assert [%{event: "from the task"}, %{event: :fire}] =
                 Enum.filter(oldest_first(), &(&1[:run] == run))
      end
    end

    test "is one message", %{mod: mod} do
      Queue.subscribe("jobs", mod, :__handler_3__)
      for _ <- 1..2, do: Queue.publish("jobs", "x")
      Queue.list_queues()

      assert [%{run: second}, %{run: first}] = EventStore.query(kind: :queue)
      assert first != second

      assert [%{run: ^second}, %{run: ^first}] =
               EventStore.query(kind: :user_event, event: "in the message")
    end

    test "is an agent that nobody in a run started" do
      {:ok, pid} = Agent.start_link(@agent, %{how: "waits"})
      id = Agent.instance_id(pid)

      assert [%{event: "in on start"} | _] = events = oldest_first()
      assert Enum.all?(events, &(&1.run == id))
      assert [%{method: :start} = start] = Enum.reject(events, &(&1[:by] == id))
      refute is_map_key(start, :by)
      :gen_statem.stop(pid)
    end

    test "says what a tool did", %{mod: mod} do
      Skein.Runtime.Tool.register_module(mod)
      assert {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/search", %{}, "")

      {in_tool, others} = Enum.split_with(oldest_first(), &(&1[:in_tool] == "Search"))

      assert Enum.any?(in_tool, &match?(%{kind: :llm}, &1))
      # Also what the agent did that the tool started.
      assert Enum.any?(in_tool, &match?(%{kind: :agent, method: :transition}, &1))

      assert [
               %{kind: :tool, input: %{"text" => "a"}},
               %{event: "after the tool"},
               %{kind: :handler}
             ] =
               others
    end

    test "ends with the request", %{mod: mod} do
      {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/tickets/is done", %{}, "")
      assert Run.context() == %{}

      # Also when it fails.
      assert_raise Skein.Runtime.HandlerError, fn ->
        Handler.dispatch(failing(), :get, "/", %{}, "")
      end

      assert Run.context() == %{}
    end

    defp failing do
      {:module, mod} =
        Skein.Compiler.compile_string("""
        module Failing {
          capability http.in
          handler http GET "/" (req) -> { Err("no") }
        }
        """)

      mod
    end
  end

  test "the end of a task and of the work of a timer says how it went", %{mod: mod} do
    capture_log(fn ->
      {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/broken", %{}, "")
      eventually(fn -> EventStore.count(kind: :timer, event: :fire) == 1 end)
      eventually(fn -> EventStore.count(kind: :process, method: :run) == 1 end)
    end)

    assert [%{task: "broken", outcome: :error, error: ended}] =
             EventStore.query(kind: :process, method: :run)

    assert ended =~ "no connection"

    assert [%{task: "broken later", outcome: :error, error: ended}] =
             EventStore.query(kind: :timer, event: :fire)

    assert ended =~ "no connection"
  end
end
