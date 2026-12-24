defmodule Skein.PhaseNeverReachedTest do
  @moduledoc """
  E0031, the warning about a phase that is never reached: no path of arrows leads to it
  from a phase that `on start` goes to.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  # The phases that get the warning. Every handler but `on start` only stops.
  defp never_reached(graph, on_start) do
    phases = for {phase, arrows} <- graph, do: "#{phase} -> [#{Enum.join(arrows, ", ")}]\n"
    handlers = for {phase, _} <- graph, do: "on phase(Phase.#{phase}) -> { stop() }\n"

    warnings =
      diagnostics("""
      agent Welcome {
        enum Phase {
      #{phases}
        }
        #{on_start && "on start(n: Int) -> { #{on_start} }"}
      #{handlers}
      }
      """)

    for warning <- warnings do
      assert %{code: "E0031", severity: :warning, fix_changes: :rules} = warning
      assert [_, phase] = Regex.run(~r/^Phase '(\w+)' /, warning.message)
      phase
    end
  end

  # `on start`, which can go to each of these.
  defp to(targets) do
    arms = for {phase, n} <- Enum.with_index(targets), do: "#{n} -> transition(Phase.#{phase}) "
    "match n { #{arms} _ -> stop() }"
  end

  test "counts from the phases that on start goes to, wherever they are in the enum" do
    graph = [Standard: [:Done], Vip: [:Done], Done: []]
    assert never_reached(graph, to([:Vip, :Standard])) == []
    assert never_reached(graph, to([:Vip])) == ["Standard"]
    assert never_reached(graph, "transition(Phase.Done)") == ["Standard", "Vip"]
    assert never_reached(graph, "let _x = 1 + transition(Phase.Vip)") == ["Standard"]
  end

  test "is the same if on start goes to a phase from two places" do
    graph = [Work: [:Done], Old: [:Older], Older: [:Old], Done: []]
    assert never_reached(graph, to([:Work])) == ["Old", "Older"]
    assert never_reached(graph, to([:Work, :Work])) == ["Old", "Older"]
    assert never_reached(graph, to([:Done, :Work, :Done])) == ["Old", "Older"]
  end

  test "is told of phases that lead only to each other, or to themselves" do
    graph = [One: [], Two: [:Three], Three: [:Two], Four: [:Four]]
    assert never_reached(graph, "transition(Phase.One)") == ["Two", "Three", "Four"]
    assert never_reached(graph, "transition(Phase.Three)") == ["One", "Four"]
  end

  test "is every phase if on start only stops" do
    assert never_reached([One: [:Two], Two: []], "stop()") == ["One", "Two"]
  end

  test "is no phase if on start suspends, because a resume can then go to any" do
    graph = [One: [], Two: []]
    assert never_reached(graph, ~s|suspend("Which one?")|) == []

    assert never_reached(graph, ~s|match n { 1 -> transition(Phase.One) _ -> suspend("?") }|) ==
             []
  end

  test "counts from the first phase if there is no on start" do
    assert never_reached([One: [:Two], Two: [], Three: []], nil) == ["Three"]
  end

  test "is not a second report of a phase name that is wrong in on start" do
    errors =
      diagnostics("""
      agent Welcome {
        enum Phase { Standard -> [] Vip -> [] }
        on start() -> { transition(Phase.Vpi) }
        on phase(Phase.Standard) -> { stop() }
        on phase(Phase.Vip) -> { stop() }
      }
      """)

    assert [%{code: "E0030", fix_code: "transition(Phase.Vip)"}] = errors
  end

  property "is one that no arrows lead to" do
    phases = ~w(A B C D E)a

    check all(
            graph <-
              fixed_map(for p <- phases, do: {p, uniq_list_of(member_of(phases), max_length: 2)}),
            first <- list_of(member_of(phases), min_length: 1, max_length: 3)
          ) do
      # As many steps as there are phases reach everything that can be reached.
      reached =
        Enum.reduce(phases, Enum.uniq(first), fn _, seen ->
          Enum.uniq(seen ++ Enum.flat_map(seen, &graph[&1]))
        end)

      assert never_reached(Enum.sort(graph), to(first)) ==
               Enum.map(phases -- reached, &Atom.to_string/1)
    end
  end
end
