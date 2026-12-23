defmodule Skein.AgentPositionsTest do
  @moduledoc """
  Agent state, `given` bindings and the lifecycle calls, in every place where
  they can be written: the program compiles and does what it says, or there is
  an error at the place.
  """
  use ExUnit.Case, async: true

  alias Skein.Error.Edit

  defp check(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    {errors, warnings}
  end

  defp codes(source), do: source |> check() |> elem(0) |> Enum.map(& &1.code)

  # An agent with this body in its `Work` phase.
  defp agent(name \\ "A", body) do
    """
    agent #{name} {
      state { count: Int name: String }
      enum Phase { Work -> [Done] Done -> [] }
      on start(limit: Int) -> { transition(Phase.Work) }
      on phase(Phase.Work) -> {
        #{body}
      }
      on phase(Phase.Done) -> { stop() }
    }
    """
  end

  defp run_work_phase(name, body, state) do
    {:module, module} = Skein.Compiler.compile_string(agent(name, body))
    module.__phase_handler__(:work, state, [])
  end

  describe "agent state in a handler" do
    test "is a value, whole or field by field" do
      assert run_work_phase("StateWhole", "let all = state\nall.count", %{count: 7}) == 7
      assert run_work_phase("StateField", "let n = state.count\nn", %{count: 7}) == 7
    end

    test "gives way to a parameter of the same name" do
      source = """
      agent StateParam {
        enum Phase { Work -> [] }
        on start(state: HttpRequest) -> { state.url }
        on phase(Phase.Work) -> { stop() }
      }
      """

      {:module, module} = Skein.Compiler.compile_string(source)
      assert module.__start_handler__(%{state: %{url: "mine"}}, %{url: "state"}) == "mine"
    end

    test "is not reached by the bare name of a field (E0010)" do
      for body <- ["let n = count\nn", "\"${count}\"", "match 1 { 1 if count > 0 -> 1 _ -> 2 }"] do
        source = agent(body)
        assert {[error], _warnings} = check(source)
        assert %{code: "E0010", fix_code: "state.count", edit_kind: :replace} = error
        assert error.fix_hint == "Did you mean 'state.count'?"

        assert {:ok, fixed} = Edit.apply_fix(source, error)
        assert fixed == agent(String.replace(body, "count", "state.count"))
        assert codes(fixed) == []
      end
    end
  end

  test "a given binding sees the ones before it" do
    source = """
    module GivenOrder {
      scenario "in order" {
        given { a: 1 b: a + 1 c: [a, b] }
        expect { assert c == [1, 2] }
      }
    }
    """

    {:module, module} = Skein.Compiler.compile_string(source)
    assert module.__test_0__() == :ok
  end

  test "code after stop() and suspend() is dropped, with a warning (W0003)" do
    for {name, call, result} <- [
          {"AfterStop", "stop()", {:stop, %{}, []}},
          {"AfterSuspend", ~s|suspend("wait")|, {:suspend, "wait", %{}, []}}
        ] do
      body = "#{call}\nlet n = state.count\nn"
      assert {[], [%{code: "W0003"}]} = check(agent(body))
      # The state has no `count`, so the last lines would crash
      assert run_work_phase(name, body, %{}) == result
    end
  end

  describe "a lifecycle call that cannot do its work" do
    @lifecycle [
      {"transition(Phase.Done)", "E0033"},
      {~s|suspend("wait")|, "E0034"},
      {"stop()", "E0036"},
      {"emit Seen { n: 1 }", "E0039"}
    ]

    test "is an error where a value is expected" do
      for {call, code} <- @lifecycle,
          wrapper <- [
            "let x = { CALL }\nx",
            "[{ CALL }]",
            "1 + ({ CALL })",
            "match ({ CALL }) { _ -> 1 }",
            "emit Seen { n: { CALL } }",
            "-({ CALL })",
            "Ok({ CALL })",
            # Not the last step, so what follows it would run all the same
            "match 1 { 1 -> CALL _ -> 2 }\nstop()"
          ] do
        body = String.replace(wrapper, "CALL", call)
        assert codes(agent(body)) == [code], body
      end
    end

    test "says that it goes last" do
      assert {[error], _} = check(agent("transition(Phase.Done)\nlet n = 1\nn"))
      assert error.code == "E0033"
      assert error.message == "transition() must be the last step of an agent handler"
      assert error.fix_hint =~ "decides what the agent does next"

      # `emit` may also stand alone before the last step
      assert codes(agent("emit Seen { n: 1 }\ntransition(Phase.Done)")) == []
      assert {[error], _} = check(agent("match 1 { 1 -> emit Seen _ -> 2 }\nstop()"))
      assert error.code == "E0039"
      assert error.message =~ "on its own line"
    end

    test "is an error in every place outside a handler of an agent" do
      for {call, code} <- @lifecycle,
          place <- [
            "fn f() -> List[Int] { [{ BODY }] }",
            "fn f() -> Int { let _x = { BODY } 1 }",
            "tool A.B { input { a: Int } output { y: Int } implement { Ok({ y: { BODY } }) } }",
            ~s|test "t" { let x = { BODY } assert x == 1 }|,
            ~s|scenario "s" { given { a: { BODY } } expect { assert 1 == 1 } }|
          ] do
        source = "module M { enum Phase { Done } #{String.replace(place, "BODY", call)} }"
        assert code in codes(source), source
      end

      for {call, code} <- @lifecycle do
        source = """
        agent A {
          enum Phase { Work -> [Done] Done -> [] }
          on start(n: Int) -> { transition(Phase.Work) }
          on phase(Phase.Work) -> { transition(Phase.Done) }
          on phase(Phase.Done) -> { stop() }
          fn helper() -> Int { let _x = { #{call} } 1 }
        }
        """

        assert codes(source) == [code], call
      end
    end

    test "is fine at the end of every arm" do
      body = """
      match state.count {
        0 -> transition(Phase.Done)
        1 -> { emit Seen { n: 1 } stop() }
        2 -> match state.name { "x" -> suspend("wait") _ -> stop() }
        _ -> emit Seen { n: 2 }
      }
      """

      assert codes(agent(body)) == []

      assert run_work_phase("EveryArm", body, %{count: 2, name: "x"}) ==
               {:suspend, "wait", %{}, []}
    end
  end
end
