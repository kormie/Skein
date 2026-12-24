defmodule Skein.AgentParenthesesTest do
  @moduledoc """
  `on start(...)`, `on phase(...)` and `stop()` have parentheses, and an error about them
  says what to write. The argument of `transition`, `suspend` and `idempotent` may have its
  name, like that of any other call with a signature in the spec.
  """

  use ExUnit.Case, async: true

  alias Skein.Error.Edit

  @right """
  agent Greeter {
    state { name: String }
    enum Phase { Hello -> [Bye]  Bye -> [] }

    on start(name: String) -> { transition(Phase.Hello) }
    on phase(Phase.Hello) -> { transition(Phase.Bye) }
    on phase(Phase.Bye) -> { stop() }
  }
  """

  # The same, without a parameter.
  @no_params String.replace(@right, ["  state { name: String }\n", "name: String"], "")

  defp errors(source) do
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
    errors
  end

  # Applies the fix of the first error until there is none.
  defp repaired(source, tries \\ 5) do
    case errors(source) do
      [] ->
        source

      [error | _] when tries > 0 ->
        assert {:ok, better} = Edit.apply_fix(source, error), inspect(error)
        repaired(better, tries - 1)
    end
  end

  test "the programs here are right" do
    assert errors(@right) == []
    assert errors(@no_params) == []
  end

  describe "a missing pair of parentheses is put in by the fix" do
    test "after on start" do
      source = String.replace(@no_params, "on start()", "on start")
      assert [%{code: "E0001", message: message, fix_hint: hint, location: at}] = errors(source)
      assert message == "Missing '()' after 'start'"
      assert hint == "Add '()' after 'start'"
      assert %{line: 4, col: 6} = at
      assert repaired(source) == @no_params

      # Without the arrow too.
      source = String.replace(@no_params, "on start() ->", "on start")
      assert errors(repaired(source)) == []
    end

    test "around the parameters of on start" do
      source = String.replace(@right, "on start(name: String)", "on start name: String")
      assert [%{message: "Expected '(', got 'ident'", fix_hint: "Add '(' here"}] = errors(source)
      assert errors(repaired(source)) == []
    end

    test "around the phase of on phase" do
      for written <- ["on phase Phase.Bye", "on phase   Phase.Bye"] do
        source = String.replace(@right, "on phase(Phase.Bye)", written)
        assert [%{code: "E0001", message: message, fix_hint: hint}] = errors(source)
        assert message == "'on phase' needs its phase in parentheses"
        assert hint == "Write: on phase(Phase.Bye)"
        assert repaired(source) == @right
      end
    end

    test "after stop" do
      for body <- ["{ stop }", "{\n    stop\n  }", "{ match 1 { 1 -> stop  _ -> stop() } }"] do
        source = String.replace(@right, "{ stop() }", body)
        assert [%{code: "E0001", message: message, fix_hint: hint}] = errors(source)
        assert message == "Missing '()' after 'stop'"
        assert hint == "Add '()' after 'stop'"
        right = String.replace(source, ~r/stop(?!\()/, "stop()")
        assert repaired(source) == right
      end
    end
  end

  describe "where only the author knows, the error says what to write" do
    test "on phase with something else after its phase" do
      for written <- ["on phase Phase.Bye)", "on phase Phase.Bye, Phase.Hello"] do
        source = String.replace(@right, "on phase(Phase.Bye)", written)
        assert [%{code: "E0001", edit_kind: nil} = error] = errors(source)
        assert error.message == "'on phase' needs its phase in parentheses"
        assert error.fix_code == "on phase(Phase.Name)"
      end
    end

    test "on phase without its phase on the same line" do
      for written <- ["on phase", "on phase Bye", "on phase Phase", "on phase\nPhase.Bye"] do
        source = String.replace(@right, "on phase(Phase.Bye)", written)
        assert [%{code: "E0001", edit_kind: nil} = error] = errors(source)
        assert error.message == "'on phase' needs its phase in parentheses"
        assert error.fix_hint == "Write: on phase(Phase.Name), with the name of the phase"
        assert error.fix_code == "on phase(Phase.Name)"
      end
    end

    test "stop with a reason" do
      source = String.replace(@right, "stop()", ~s|stop("all is said")|)
      assert [%{code: "E0001", edit_kind: nil} = error] = errors(source)
      assert error.message == "stop() takes no arguments"

      assert error.fix_hint ==
               "Write: stop(). To record why the agent stops, put an emit before it"

      assert error.fix_code == "stop()"
    end

    test "but a name that is a reserved word is not taken for the call" do
      source = "module M { fn f() -> Int { let _x = { stop: 1 } 1 } }"
      assert [%{message: message}] = errors(source)
      refute message =~ "()"
    end
  end

  describe "the name of the argument" do
    @calls """
    module Gate {
      capability queue.consume("jobs")
      agent Asker {
        enum Phase { Ask -> [Done]  Done -> [] }
        on start() -> { transition(PHASE Phase.Ask) }
        on phase(Phase.Ask) -> { suspend(REASON "Go on?") }
        on phase(Phase.Done) -> { stop() }
      }
      handler queue "jobs" (msg) -> { idempotent(KEY msg.id) }
    }
    """

    defp calls(phase, reason, key) do
      @calls
      |> String.replace("PHASE ", phase)
      |> String.replace("REASON ", reason)
      |> String.replace("KEY ", key)
    end

    test "may be there, and makes no difference" do
      assert errors(calls("", "", "")) == []
      assert errors(calls("phase: ", "reason: ", "key: ")) == []
      assert nodes(calls("", "", "")) == nodes(calls("phase: ", "reason: ", "key: "))
    end

    # The program after parsing, without the places in the source.
    defp nodes(source) do
      {:ok, tokens} = Skein.Lexer.tokenize(source)
      {:ok, ast} = Skein.Parser.parse(tokens)
      no_places(ast)
    end

    defp no_places(%_{} = node), do: node |> Map.from_struct() |> no_places()
    defp no_places(%{} = map), do: for({k, v} <- map, k != :meta, do: {k, no_places(v)})
    defp no_places(list) when is_list(list), do: Enum.map(list, &no_places/1)
    defp no_places(pair) when is_tuple(pair), do: pair |> Tuple.to_list() |> no_places()
    defp no_places(value), do: value

    test "is the one in the spec, and the fix puts that one in" do
      right = calls("phase: ", "reason: ", "key: ")

      for {wrong, call, name} <- [
            {calls("to: ", "reason: ", "key: "), "transition", "phase"},
            {calls("phase: ", "why: ", "key: "), "suspend", "reason"},
            {calls("phase: ", "reason: ", "id: "), "idempotent", "key"}
          ] do
        assert [%{code: "E0026", message: message, fix_hint: hint}] = errors(wrong)
        assert message =~ ~r/^Unknown argument '\w+' in call to '#{call}'$/
        assert hint == "Valid argument names: #{name}"
        assert repaired(wrong) == right
      end
    end
  end
end
