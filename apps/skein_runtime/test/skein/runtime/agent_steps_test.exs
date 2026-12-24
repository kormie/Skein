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
end
