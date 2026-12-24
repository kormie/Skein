defmodule Skein.Integration.ShortCircuitTest do
  @moduledoc """
  `&&` and `||` stop as soon as the answer is known, wherever they are written.

  The left side is always evaluated, and first. The right side is evaluated only
  when the left side does not decide the answer, and then it may do whatever an
  expression can do: read a store, leave the function with `?`, or move an agent
  to another phase.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.{Agent, Memory}

  @memory [%{kind: "memory.kv", params: ["seen"]}]

  # `note` leaves a trace of every operand that was evaluated, in order.
  @operands """
    capability memory.kv("seen")
    fn note(id: String) -> Result[String, MemoryError] {
      let before = match memory.get("ids") {
        Ok(ids) -> ids
        Err(_) -> ""
      }
      memory.put("ids", "${before}${id} ")
    }
    fn plain(id: String, answer: Bool) -> Bool {
      let _noted = note(id)
      answer
    }
    fn fallible(id: String, answer: Bool, fails: Bool) -> Result[Bool, String] {
      let _noted = note(id)
      match fails {
        true -> Err(id)
        false -> Ok(answer)
      }
    }
  """

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  defp error_codes(source) do
    assert {:error, errors} = Compiler.compile_string(source)
    Enum.map(errors, & &1.code)
  end

  # What a call gives, and the operands it evaluated.
  defp observe(fun) do
    Memory.delete("seen", "ids", @memory)

    outcome =
      try do
        fun.()
      rescue
        error -> {:raised, error.__struct__}
      end

    seen =
      case Memory.get("seen", "ids", @memory) do
        {:ok, ids} -> String.split(ids)
        {:error, _} -> []
      end

    {outcome, seen}
  end

  describe "in a function" do
    test "the left side protects the right side" do
      mod =
        compile!("""
        module Guarded {
          fn and_also(x: Int) -> Bool { x != 0 && 10 / x > 1 }
          fn or_else(x: Int) -> Bool { x == 0 || 10 / x > 1 }
        }
        """)

      assert Enum.map([0, 5, 20], &mod.and_also/1) == [false, true, false]
      assert Enum.map([0, 5, 20], &mod.or_else/1) == [true, true, false]
    end

    test "an effect on the right runs only when the left does not decide" do
      mod =
        compile!("""
        module Effects {
          #{@operands}
          fn and_also(left: Bool) -> Bool { left && plain("right", true) }
          fn or_else(left: Bool) -> Bool { left || plain("right", false) }
        }
        """)

      assert observe(fn -> mod.and_also(false) end) == {false, []}
      assert observe(fn -> mod.and_also(true) end) == {true, ["right"]}
      assert observe(fn -> mod.or_else(true) end) == {true, []}
      assert observe(fn -> mod.or_else(false) end) == {false, ["right"]}
    end

    test "`?` and `!` on the right leave the function only when they are reached" do
      mod =
        compile!("""
        module Leaves {
          fn positive(text: String, check: Bool) -> Result[Bool, String] {
            Ok(check && Int.parse(text)? > 0)
          }
          fn positive_or_crash(text: String, skip: Bool) -> Bool {
            skip || Int.parse(text)! > 0
          }
        }
        """)

      assert mod.positive("7", true) == {:ok, true}
      assert mod.positive("-7", true) == {:ok, false}
      assert {:error, _} = mod.positive("seven", true)
      assert mod.positive("seven", false) == {:ok, false}

      assert mod.positive_or_crash("seven", true) == true
      assert mod.positive_or_crash("7", false) == true
      assert_raise ErlangError, fn -> mod.positive_or_crash("seven", false) end
    end

    test "the positions an operator can be written in" do
      mod =
        compile!("""
        module Positions {
          fn half_is_big(x: Int) -> Bool { 10 / x > 1 }
          fn id(answer: Bool) -> Bool { answer }
          fn in_let(x: Int) -> Bool {
            let answer = x != 0 && half_is_big(x)
            answer
          }
          fn in_argument(x: Int) -> Bool { id(x != 0 && half_is_big(x)) }
          fn in_subject(x: Int) -> String {
            match x != 0 && half_is_big(x) {
              true -> "yes"
              false -> "no"
            }
          }
          fn in_arm(x: Int) -> Bool {
            match x {
              0 -> x != 0 && half_is_big(x)
              _ -> x == 0 || half_is_big(x)
            }
          }
          fn negated(x: Int) -> Bool { !(x != 0 && half_is_big(x)) }
          test "in an assert" {
            assert !(0 != 0 && half_is_big(0))
            assert 0 == 0 || half_is_big(0)
          }
        }
        """)

      for x <- [0, 5, 20] do
        expected = x == 5
        assert mod.in_let(x) == expected
        assert mod.in_argument(x) == expected
        assert mod.in_subject(x) == if(expected, do: "yes", else: "no")
        assert mod.in_arm(x) == expected
        assert mod.negated(x) == not expected
      end

      assert mod.__test_0__() == :ok
    end

    test "a value that turns out not to be a Bool is still an error" do
      mod =
        compile!("""
        module NotBool {
          capability memory.kv("seen")
          fn left() -> Result[Bool, MemoryError] {
            let it = memory.get("it")?
            Ok(it.flag && true)
          }
          fn right() -> Result[Bool, MemoryError] {
            let it = memory.get("it")?
            Ok(false || it.flag)
          }
        }
        """)

      {:ok, _} = Memory.put("seen", "it", %{"flag" => true}, @memory)
      assert mod.left() == {:ok, true}
      assert mod.right() == {:ok, true}

      {:ok, _} = Memory.put("seen", "it", %{"flag" => "yes"}, @memory)
      assert_raise ArgumentError, fn -> mod.left() end
      assert_raise ArgumentError, fn -> mod.right() end
    end
  end

  describe "in the handler of an agent" do
    defp triage(on_start, on_urgent \\ "suspend(\"urgent\")") do
      compile!("""
      module Triage {
        agent Triage {
          enum Phase {
            Urgent -> []
          }
          on start(level: Int) -> { #{on_start} }
          on phase(Phase.Urgent) -> { #{on_urgent} }
        }
      }
      """)

      Skein.Agent.Triage.Triage
    end

    defp run_agent(agent, level) do
      {:ok, pid} = Agent.start(agent, %{level: level})
      suspended = Agent.is_suspended?(pid)
      events = Enum.map(Agent.get_events(pid), & &1.event)
      GenServer.stop(pid)
      {if(suspended, do: :moved, else: :stayed), events}
    end

    test "transition() on the right happens only when it is reached" do
      agent = triage("level > 5 && transition(Phase.Urgent)")
      assert run_agent(agent, 9) == {:moved, []}
      assert run_agent(agent, 1) == {:stayed, []}

      agent = triage("level <= 5 || transition(Phase.Urgent)")
      assert run_agent(agent, 9) == {:moved, []}
      assert run_agent(agent, 1) == {:stayed, []}
    end

    test "what was emitted before is kept either way" do
      agent = triage("emit Seen { level: level } level > 5 && transition(Phase.Urgent)")
      assert run_agent(agent, 9) == {:moved, ["Seen"]}
      assert run_agent(agent, 1) == {:stayed, ["Seen"]}
    end

    test "suspend() and stop() work there too" do
      agent = triage("level > 5 && level > 7 && suspend(\"look\")")
      assert run_agent(agent, 9) == {:moved, []}
      assert run_agent(agent, 6) == {:stayed, []}

      agent = triage("transition(Phase.Urgent)", "1 > 2 && stop()")
      assert run_agent(agent, 1) == {:stayed, []}

      agent = triage("transition(Phase.Urgent)", "1 < 2 && stop()")
      {:ok, pid} = Agent.start(agent, %{level: 1})
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc]
    end

    test "a transition that the phases do not allow is found there" do
      assert "E0030" in error_codes("""
             module Lost {
               agent Lost {
                 enum Phase {
                   Working -> [Done]
                   Done -> []
                 }
                 on start(ready: Bool) -> { transition(Phase.Working) }
                 on phase(Phase.Working) -> { transition(Phase.Done) }
                 on phase(Phase.Done) -> { true && transition(Phase.Working) }
               }
             }
             """)
    end

    test "outside an agent it is a compile error, as everywhere" do
      for {call, code} <- [
            {"transition(Phase.Done)", "E0033"},
            {"suspend(\"why\")", "E0034"},
            {"stop()", "E0036"}
          ] do
        assert code in error_codes("module Out { fn f(b: Bool) -> Bool { b && #{call} } }")
      end
    end
  end

  # An expression of `&&`, `||` and `!` over operands that each note that they
  # were evaluated. Some of them leave the function, or crash it.
  defp tree(leaf) do
    StreamData.tree(leaf, fn child ->
      one_of([
        tuple({member_of([:&&, :||]), child, child}),
        tuple({constant(:!), child})
      ])
    end)
  end

  defp operand do
    tuple({
      member_of([:plain, :plain, :propagate, :unwrap]),
      member_of([true, false, true, false, :fails])
    })
  end

  defp number_leaves(tree), do: tree |> number_leaves(0) |> elem(0)

  defp number_leaves({op, left, right}, next) do
    {left, next} = number_leaves(left, next)
    {right, next} = number_leaves(right, next)
    {{op, left, right}, next}
  end

  defp number_leaves({:!, inner}, next) do
    {inner, next} = number_leaves(inner, next)
    {{:!, inner}, next}
  end

  defp number_leaves({kind, answer}, next), do: {{:leaf, kind, "#{next}", answer}, next + 1}

  defp source({op, left, right}), do: "(#{source(left)} #{op} #{source(right)})"
  defp source({:!, inner}), do: "!#{source(inner)}"
  defp source({:leaf, :plain, id, answer}), do: "plain(\"#{id}\", #{answer == true})"

  defp source({:leaf, kind, id, answer}) do
    suffix = if kind == :propagate, do: "?", else: "!"
    "fallible(\"#{id}\", #{answer == true}, #{answer == :fails})#{suffix}"
  end

  # The meaning of an expression, written with the operators of the host.
  defp meaning({:&&, left, right}), do: meaning(left) && meaning(right)
  defp meaning({:||, left, right}), do: meaning(left) || meaning(right)
  defp meaning({:!, inner}), do: !meaning(inner)

  defp meaning({:leaf, kind, id, answer}) do
    send(self(), {:evaluated, id})

    case {kind, answer} do
      {:plain, answer} -> answer == true
      {:propagate, :fails} -> throw({:error, id})
      {:unwrap, :fails} -> throw({:raised, ErlangError})
      {_, answer} -> answer
    end
  end

  defp expected(tree) do
    outcome =
      try do
        {:ok, meaning(tree)}
      catch
        early -> early
      end

    {outcome, evaluated()}
  end

  defp evaluated do
    receive do
      {:evaluated, id} -> [id | evaluated()]
    after
      0 -> []
    end
  end

  property "the answer, the operands evaluated and their order are those of the definition" do
    check all(tree <- operand() |> tree() |> map(&number_leaves/1), max_runs: 60) do
      mod =
        compile!("""
        module Trees {
          #{@operands}
          fn run() -> Result[Bool, String] { Ok(#{source(tree)}) }
        }
        """)

      assert observe(&mod.run/0) == expected(tree)
    end
  end

  property "a guard gives the same answer as the expression it is made of" do
    name = member_of(["a", "b", "c", "d"])

    check all(tree <- tree(name), max_runs: 60) do
      expression = guard_source(tree)

      mod =
        compile!("""
        module Guards {
          fn guard(a: Bool, b: Bool, c: Bool, d: Bool) -> Bool {
            match a {
              _ if #{expression} -> true
              _ -> false
            }
          }
          fn expression(a: Bool, b: Bool, c: Bool, d: Bool) -> Bool { #{expression} }
        }
        """)

      for a <- [true, false], b <- [true, false], c <- [true, false], d <- [true, false] do
        assert mod.guard(a, b, c, d) == mod.expression(a, b, c, d)
      end
    end
  end

  defp guard_source({op, left, right}), do: "(#{guard_source(left)} #{op} #{guard_source(right)})"
  defp guard_source({:!, inner}), do: "!#{guard_source(inner)}"
  defp guard_source(name), do: name
end
