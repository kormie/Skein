defmodule Skein.AgentChecksTest do
  @moduledoc """
  What the compiler checks about the handlers of an agent: every transition,
  wherever it is, and everything that only a handler may do.
  """

  use ExUnit.Case, async: true

  defp check(source) do
    {:ok, tokens} = Skein.Lexer.tokenize(source)
    {:ok, ast} = Skein.Parser.parse(tokens)

    case Skein.Analyzer.analyze(ast) do
      {:ok, _ast} -> []
      {:ok, _ast, warnings} -> warnings
      {:error, errors} -> errors
    end
  end

  defp codes(source), do: source |> check() |> Enum.map(& &1.code) |> Enum.uniq()

  # `Paid` is a phase that `Review` has no arrow to.
  defp review(body, extra \\ "") do
    """
    agent Refunds {
      enum Phase {
        Review -> [Ready]
        Ready -> [Paid]
        Paid -> []
      }

      on start() -> { transition(Phase.Review) }
      on phase(Phase.Review) -> {
        #{body}
      }
      on phase(Phase.Ready) -> { transition(Phase.Paid) }
      on phase(Phase.Paid) -> { stop() }

      fn same(x: Int) -> Int { x }
      fn found() -> Option[Int] { List.head([1]) }
    #{extra}
    }
    """
  end

  @positions [
    {"on its own", "EXIT"},
    {"as an argument", "let _a = same(EXIT)\nstop()"},
    {"as an operand", "let _a = 1 + EXIT\nstop()"},
    {"after a pipe", "let _a = EXIT |> same()\nstop()"},
    {"as a subject", "match EXIT { 1 -> stop()  _ -> stop() }"},
    {"in an arm", "let _a = match found() { Some(n) -> n  None -> EXIT }\nstop()"},
    {"in a list", "let _a = [EXIT]\nstop()"},
    {"in a map", "let _a = Map.put({ k: 1 }, \"k\", EXIT)\nstop()"},
    {"in a field of an event", "emit Seen { n: EXIT }\nstop()"},
    {"in a Result", "let _a = Ok(EXIT)\nstop()"},
    {"in an unwrap", "let _a = Ok(EXIT)!\nstop()"}
  ]

  for {where, body} <- @positions do
    test "a transition against the graph is an error #{where}" do
      wrong = String.replace(unquote(body), "EXIT", "transition(Phase.Paid)")
      assert "E0030" in codes(review(wrong))

      right = String.replace(unquote(body), "EXIT", "transition(Phase.Ready)")
      assert for(%{severity: :error} = error <- check(review(right)), do: error) == []
    end

    test "in a fn of the agent, what only a handler may do is an error #{where}" do
      for {exit, code} <- [
            {"transition(Phase.Ready)", "E0033"},
            {"suspend(\"wait\")", "E0034"},
            {"stop()", "E0036"}
          ] do
        body = String.replace(unquote(body), "EXIT", exit)
        errors = check(review("stop()", "fn helper() -> Int {\n#{body}\n1 }"))

        assert %{severity: :error, message: message} = Enum.find(errors, &(&1.code == code))
        assert message =~ "agent handlers"
        assert message =~ "not in functions"
      end
    end
  end

  test "emit in a fn of the agent is an error" do
    assert "E0039" in codes(review("stop()", "fn helper() -> Int { emit Seen  1 }"))
    assert "E0039" in codes(review("stop()", "fn helper() -> Int { let _e = emit Seen  1 }"))
  end

  describe "an emit has no value" do
    test "so it is an error where one is needed" do
      for {body, column} <- [
            {"let _a = same(emit Seen)", 15},
            {"let _a = match found() { Some(n) -> n  None -> emit Seen }", 48},
            {"emit Outer { inner: emit Seen }", 21}
          ] do
        assert [%{code: "E0020", message: message, fix_hint: hint, location: location}] =
                 check(review("\n#{body}\nstop()"))

        assert message == "emit has no value, but a value is needed here"
        assert hint =~ "In an arm of a match, follow it with the value of the arm"
        assert %{line: 11, col: ^column} = location
      end
    end

    test "and is fine at the end of an arm that nobody uses the value of" do
      assert [] = check(review("match found() { Some(n) -> same(n)  None -> emit Seen }\nstop()"))
      assert [] = check(review("match found() { Some(_) -> stop()  None -> emit Seen }"))

      assert [] =
               check(
                 review(
                   "let _a = same(match found() { Some(n) -> n  None -> { emit Seen  2 } })\nstop()"
                 )
               )
    end
  end

  test "what only a handler may do is an error in every part of a scenario" do
    module = fn given, implement, expect ->
      """
      module M {
        capability tool.use(A.B)
        capability uuid.new

        tool A.B {
          input { x: Int }
          output { id: Uuid }
          implement { Ok({ id: uuid.new() }) }
        }

        scenario "s" {
          capability tool.use(A.B) {
            capability uuid.new {
              implement() -> Uuid { #{implement} }
            }
          }
          given { a: #{given} }
          expect { #{expect} }
        }
      }
      """
    end

    uuid = ~s|Uuid.parse("00000000-0000-0000-0000-000000000000")!|

    refute "E0036" in codes(module.("1", uuid, "assert a == 1"))
    assert "E0036" in codes(module.("stop()", uuid, "assert a == 1"))
    assert "E0036" in codes(module.("1", "stop()", "assert a == 1"))
    assert "E0036" in codes(module.("1", uuid, "assert stop() == 1"))
  end

  describe "the reason of a suspend" do
    test "is checked like any other expression" do
      assert "E0010" in codes(review("suspend(nobody)"))
    end

    test "is a String" do
      assert [%{code: "E0020", message: message}] = check(review("suspend(42)"))
      assert message =~ "suspend"
      assert message =~ "String"
      assert [] = check(review(~s|suspend("Refund needs a person")|))
    end
  end

  describe "W0003: code after the handler has been left" do
    defp unreachable(body) do
      for %{code: "W0003"} = warning <- check(review(body)), do: warning
    end

    test "after each way to leave" do
      for exit <- ["stop()", "transition(Phase.Ready)", ~s|suspend("wait")|] do
        [name | _] = String.split(exit, "(")

        assert [%{severity: :warning, message: message, location: %{line: 11}}] =
                 unreachable("#{exit}\nsame(1)\nsame(2)")

        assert message =~ name <> "()"
      end
    end

    test "after a match that leaves in every arm, and in a block of an arm" do
      both = "match found() { Some(_) -> stop()  None -> transition(Phase.Ready) }"
      assert [%{location: %{line: 11}}] = unreachable("#{both}\nsame(1)")

      assert [_] = unreachable("match found() { Some(n) -> { stop()\nsame(n) }  None -> stop() }")
    end

    test "after an exit in an argument" do
      assert [_] = unreachable("same(stop())\nsame(1)")
    end

    test "after an exit on the left of && and ||, not on the right, which may be skipped" do
      for expression <- ["stop() && true", "stop() || true"] do
        assert [_] = unreachable("let _a = #{expression}\nsame(1)"), expression
      end

      for expression <- ["same(1) > 1 && stop()", "same(1) == 1 || stop()"] do
        assert [] = unreachable("let _a = #{expression}\nstop()"), expression
      end
    end

    test "not after a match that may go on" do
      assert [] = unreachable("match found() { Some(_) -> stop()  None -> same(1) }\nstop()")
      assert [] = unreachable("emit Seen\nstop()")
    end
  end
end
