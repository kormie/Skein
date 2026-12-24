defmodule Skein.Runtime.AgentStepsTest do
  @moduledoc """
  An agent goes only where its phase graph has an arrow, whatever its phases are called,
  and the event log says where it was.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  alias Skein.Runtime.{Agent, AgentSupervisor, EventStore}

  setup do
    EventStore.clear()
    Process.flag(:trap_exit, true)
    on_exit(&AgentSupervisor.stop_all/0)
  end

  defmodule Forged do
    @moduledoc """
    What the compiler makes of an agent, but with a graph and transitions that do not have to
    agree. The compiler refuses every program like that.
    """
    alias Skein.Runtime.Agent

    # `steps` says where the handler of each phase goes. `on start` is there under `nil`.
    def put(graph, steps), do: :persistent_term.put(__MODULE__, {graph, steps})

    def __state_fields__, do: []

    def __phases__,
      do: for({phase, arrows} <- graph(), do: %{name: phase, transitions: arrows})

    def __enums__ do
      names = for {phase, _} <- graph(), into: %{}, do: {String.capitalize("#{phase}"), []}
      %{"Phase" => %{"x-skein-variants" => names}}
    end

    def __start_handler__(_args, _state), do: go_from(nil)
    def __phase_handler__(phase, _state, _events), do: go_from(phase)

    defp go_from(phase) do
      {_graph, steps} = :persistent_term.get(__MODULE__)

      Agent.run_handler(fn ->
        Agent.emit("Left", %{})
        Agent.leave_handler(if to = steps[phase], do: {:transition, to}, else: :stop)
      end)
    end

    defp graph, do: elem(:persistent_term.get(__MODULE__), 0)
  end

  # What the log says about this agent, oldest first, without its id.
  defp told(id) do
    for %{kind: :agent, instance_id: ^id} = event <- EventStore.snapshot(),
        do: event |> Agent.describe_event() |> String.replace(" (id #{id})", "")
  end

  # Waits until the agent has nothing left to do.
  defp settled(pid) do
    Agent.get_phase(pid)
  catch
    :exit, _ended -> :ended
  end

  # ------------------------------------------------------------------
  # Phases with the names of other things
  # ------------------------------------------------------------------

  # In lower case, some of these are what the runtime could call `on start`, or a state of
  # its own.
  @names ~w(Start On_Start On_start ON_START OnStart Starting Idle Finished Suspended Nil Stop Phase)

  defp gate(first) do
    {:module, mod} =
      Skein.Compiler.compile_string("""
      module Gate {
        capability process.spawn

        agent Request {
          state { how: String }
          enum Phase {
            #{first} -> [Review]
            Review -> [Pay]
            Pay -> []
          }
          on start(how: String) -> {
            emit Asked
            match how {
              "waits at once" -> suspend("Where to?")
              _ -> transition(Phase.#{first})
            }
          }
          on phase(Phase.#{first}) -> {
            emit Looked
            match state.how {
              "stops" -> stop()
              "fails" -> Err("no luck")
              "stays" -> Ok("done")
              _ -> suspend("Look at it?")
            }
          }
          on phase(Phase.Review) -> { suspend("Pay it?") }
          on phase(Phase.Pay) -> { stop() }
        }

        fn begin(how: String) -> Result[String, String] { Request.start(how) }
        fn review(id: String) -> Result[String, String] { Request.resume(id, Phase.Review) }
        fn pay(id: String) -> Result[String, String] { Request.resume(id, Phase.Pay) }
      }
      """)

    mod
  end

  defp begin(mod, how) do
    {:ok, id} = mod.begin(how)

    with {:ok, pid, _suspension} <- AgentSupervisor.find(:"Elixir.Skein.Agent.Gate.Request", id),
         do: settled(pid)

    id
  end

  for name <- @names do
    test "a phase called #{name} has its name in the log, and its own arrows" do
      name = unquote(name)
      mod = gate(name)

      for {how, last} <- [
            {"stops", "Request finished in #{name}"},
            {"fails", "Request crashed in #{name}: no luck"},
            {"stays",
             "Request does nothing more in #{name}: the handler ended without transition, " <>
               "stop or suspend"},
            {"waits", "Request suspended in #{name}: Look at it?"}
          ] do
        id = begin(mod, how)
        assert told(id) == ["Request started", "Request went to #{name}", last]

        assert [_, _, %{phase: ^name}] =
                 for(%{instance_id: ^id, kind: :agent} = e <- log(), do: e)
      end

      # It has an arrow to Review, and none to Pay.
      id = begin(mod, "waits")
      assert {:error, reason} = mod.pay(id)

      assert reason ==
               "Request '#{id}' cannot go from phase '#{name}' to 'Pay'. The phase graph lets " <>
                 "it go only to: Review"

      assert {:ok, ^id} = mod.review(id)
      assert "Request was resumed and went from #{name} to Review" in told(id)

      # One that `on start` suspended can go to any phase.
      id = begin(mod, "waits at once")
      assert List.last(told(id)) == "Request suspended in 'on start': Where to?"
      assert {:ok, ^id} = mod.pay(id)
      assert "Request was resumed and went to Pay" in told(id)
    end

    test "an event from on start does not say that it is from a phase called #{name}" do
      id = begin(gate(unquote(name)), "stops")

      assert [%{event: "Asked", phase: on_start}, %{event: "Looked", phase: phase}] =
               for(%{instance_id: ^id, kind: :user_event} = event <- log(), do: event)

      assert Atom.to_string(phase) == String.downcase(unquote(name))
      assert Atom.to_string(on_start) == "on start"
    end
  end

  defp log, do: EventStore.snapshot()

  # ------------------------------------------------------------------
  # Steps that the graph does not have
  # ------------------------------------------------------------------

  describe "a transition without an arrow" do
    @graph [analyze: [:review], review: [:refund], refund: []]

    test "stops the agent, and the log says why" do
      Forged.put(@graph, %{nil => :analyze, :analyze => :refund})
      {:ok, pid} = Agent.start_link(Forged, %{})
      assert_receive {:EXIT, ^pid, reason}

      why =
        "cannot go from phase 'Analyze' to 'Refund'. The phase graph lets it go only to: Review"

      assert reason == {:handler_failed, :analyze, why}

      assert [%{instance_id: id} | _] = EventStore.snapshot()

      assert told(id) == [
               "Forged started",
               "Forged went to Analyze",
               "Forged crashed in Analyze: #{why}"
             ]

      # What the handler did before is there.
      assert [_, _] = EventStore.query(kind: :user_event, event: "Left")
    end

    test "says so for a phase that has no arrows" do
      Forged.put(@graph, %{nil => :refund, :refund => :analyze})
      {:ok, pid} = Agent.start_link(Forged, %{})
      assert_receive {:EXIT, ^pid, {:handler_failed, :refund, why}}

      assert why ==
               "cannot go from phase 'Refund' to 'Analyze'. The phase graph lets it go nowhere"
    end

    test "in on start is a start that failed, for whoever starts it" do
      Forged.put(@graph, %{nil => :nowhere})

      why =
        "cannot go from 'on start' to 'nowhere'. The phase graph lets it go only to: " <>
          "Analyze, Review, Refund"

      caps = [%{kind: "process.spawn", params: []}]
      assert {:error, reason} = Agent.start_instance(Forged, %{}, nil, caps)
      assert reason == "Forged did not start: " <> why
      assert [%{instance_id: id, outcome: :error}] = EventStore.query(kind: :agent)
      assert told(id) == [reason]

      assert {:error, {:handler_failed, :"on start", ^why}} = Agent.start_link(Forged, %{})
    end

    property "is the first place where an agent ends that does not follow its graph" do
      phases = ~w(a b c d e)a

      # A step goes to a later phase, so that every agent comes to an end.
      step = fn from ->
        later =
          if from, do: Enum.drop(phases, Enum.find_index(phases, &(&1 == from)) + 1), else: phases

        member_of([nil | later])
      end

      check all(
              graph <-
                fixed_map(for p <- phases, do: {p, list_of(member_of(phases), max_length: 4)}),
              steps <- fixed_map(for p <- [nil | phases], do: {p, step.(p)}),
              max_runs: 200
            ) do
        EventStore.clear()
        Forged.put(Map.to_list(graph), steps)
        {:ok, pid} = Agent.start_link(Forged, %{})
        assert_receive {:EXIT, ^pid, reason}

        went =
          for %{kind: :agent, method: :transition, to: to} <- log(),
              do: to |> String.downcase() |> String.to_existing_atom()

        assert {went, reason == :normal} == walk(nil, steps, graph)
        last = if reason == :normal, do: :stop, else: :crash
        assert %{method: ^last} = EventStore.query(kind: :agent) |> hd()
      end
    end
  end

  # Where an agent gets that takes these steps, and if it ends well.
  defp walk(from, steps, graph) do
    case steps[from] do
      nil ->
        {[], true}

      to when from == nil or is_map_key(graph, from) ->
        if from == nil or to in graph[from] do
          {rest, well?} = walk(to, steps, graph)
          {[to | rest], well?}
        else
          {[], false}
        end
    end
  end
end
