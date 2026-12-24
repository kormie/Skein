defmodule Skein.PhaseArrowsTest do
  @moduledoc """
  `Review -> [Approved]` says where an agent may go from a phase. In any other enum the
  arrow would say nothing, so it is refused, and a list of phases that is not closed is
  not read as if it were.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.AST

  defp errors(source) do
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
    errors
  end

  describe "an arrow in an enum of a module" do
    test "is an error at the arrow, also for a variant that does not exist" do
      for {enum, column} <- [
            {"enum Step { Draft -> [Sent, Nope] Sent }", 19},
            {"enum Step { Draft Sent -> [] }", 24},
            {"enum Step { Draft -> Sent Sent }", 19},
            {"enum Step { Draft(note: String) -> [Sent] Sent }", 33}
          ] do
        assert [%{code: "E0001"} = error] = errors("module M {\n#{enum}\n}")

        assert %{line: 2, col: ^column} = error.location

        assert error.message ==
                 "This arrow has no meaning: only the phases of an agent have arrows, " <>
                   "and this is not the 'enum Phase' of an agent"

        assert error.fix_hint =~ "Remove the arrow"
        assert error.fix_code == nil
      end
    end

    test "is an error in 'enum Phase' too, which belongs into the agent" do
      phases = "enum Phase { Work -> [] }"

      assert [%{code: "E0001"} = error] = errors("module M { #{phases} }")
      assert error.fix_hint =~ "move them into the agent, as its 'enum Phase'"

      # In the agent it is right
      assert errors("""
             module M {
               agent A {
                 #{phases}
                 on start() -> { transition(Phase.Work) }
                 on phase(Phase.Work) -> { stop() }
               }
             }
             """) == []
    end

    test "is not needed: the same enum without it is fine" do
      assert errors(
               "module M { enum Step { Draft Sent(at: Int) } fn f() -> Step { Step.Draft } }"
             ) ==
               []
    end
  end

  # An agent with this text for its phases, and what the parser reads
  defp agent(phases), do: "agent A {\nenum Phase {\n#{phases}\n}\non start() -> { stop() }\n}"

  defp graph(source) do
    {:ok, tokens} = Skein.Lexer.tokenize(source)

    with {:ok, %AST.Agent{phases: %{variants: variants}}} <- Skein.Parser.parse(tokens),
         do: for(%AST.Variant{name: name, transitions: next} <- variants, do: {name, next})
  end

  test "a list of phases needs both of its brackets" do
    for {phases, message} <- [
          {"Work -> [Done\nDone -> []", "Expected ']'"},
          {"Work -> [Done]\nDone -> [", "Expected ']'"},
          {"Work -> Done\nDone -> []", "Expected '['"},
          {"Work ->\nDone -> []", "Expected '['"}
        ] do
      assert {:error, [%{code: "E0001"} = error]} = graph(agent(phases))
      assert error.message =~ message
      # The phases are a rule of the program, so a person has to approve the fix
      assert error.fix_changes == :rules
    end
  end

  test "a list of phases has only names in it, and another ']' is no help" do
    for {list, got} <- [
          {"Done, 5", "a number"},
          {"done", "'done'"},
          {~s|"Done"|, "a string"},
          {"Done (", "'('"},
          {"Step.Done", "'.'"}
        ] do
      assert {:error, [%{code: "E0001"} = error]} = graph(agent("Work -> [#{list}]\nDone -> []"))
      assert error.message == "Expected the name of a phase or ']', got #{got}"
      assert error.fix_hint == "Write the names of phases, with commas: [Review, Done]"
      assert error.fix_code == nil
    end
  end

  test "a phase in a list is written without 'Phase.', and the fix takes it away" do
    source = agent("Work -> [Done, Phase.Work]\nDone -> [Done]")

    assert {:error, [%{code: "E0001"} = error]} = graph(source)
    assert %{line: 3, col: 16} = error.location
    assert error.message == "A list of phases has their names alone, and not 'Phase.Work'"
    assert error.fix_hint == "Write 'Work'"

    assert {:refused, :rules} = Skein.Error.Edit.apply_fix(source, error)
    assert {:ok, fixed} = Skein.Error.Edit.apply_fix(source, error, allow: :rules)
    assert graph(fixed) == [{"Work", ["Done", "Work"]}, {"Done", ["Done"]}]
  end

  property "a list of phases that is not closed is never read as another graph" do
    phases = ~w(Draft Review Sent Done)

    check all(
            lists <-
              list_of(list_of(member_of(phases), max_length: 3), min_length: 1, max_length: 4),
            open <- integer(1..length(lists)),
            newline <- member_of(["\n", " "])
          ) do
      phases = Enum.zip(phases, lists)

      source =
        agent(
          Enum.map_join(phases, newline, fn {name, next} ->
            "#{name} -> [#{Enum.join(next, ", ")}]"
          end)
        )

      assert graph(source) == phases

      # The source without its n-th closing bracket
      {before, rest} = source |> String.split("]") |> Enum.split(open)
      unclosed = Enum.join(before, "]") <> Enum.join(rest, "]")

      assert {:error, [error]} = graph(unclosed)
      assert {:ok, repaired} = Skein.Error.Edit.apply_fix(unclosed, error, allow: :rules)
      assert graph(repaired) == phases
    end
  end
end
