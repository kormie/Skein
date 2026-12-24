defmodule Skein.Runtime.AgentControlFlowTest do
  @moduledoc """
  `transition`, `stop` and `suspend` leave the handler of an agent at once, from
  any place in it, and nothing else can move the agent.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias Skein.Runtime.Agent
  alias Skein.Runtime.EventStore

  setup do
    EventStore.clear()
    Process.flag(:trap_exit, true)
    :ok
  end

  defp compile(source) do
    case Skein.Compiler.compile_string(source) do
      {:module, mod} -> {mod, []}
      {:module, mod, warnings} -> {mod, warnings}
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  # An agent whose phase `Work` has the given body. `Next` waits for a person, so
  # it can be seen from outside.
  defp work_agent(body, extra) do
    """
    agent Worker {
      enum Phase {
        Work -> [Next, Work]
        Next -> []
      }

      on start() -> { transition(Phase.Work) }
      on phase(Phase.Work) -> {
    #{body}
      }
      on phase(Phase.Next) -> { suspend("next") }

      fn same(x: Int) -> Int { x }
      fn add(a: Int, b: Int) -> Int { a + b }
      fn fails() -> Result[Int, String] { Err("no luck") }
    #{extra}
    }
    """
  end

  # Starts the agent, and says how it ended up and what it emitted.
  defp run(body, extra \\ "") do
    {mod, _warnings} = body |> work_agent(extra) |> compile()
    {:ok, pid} = mod.start_link(%{})
    {how_it_ended(pid), emitted()}
  end

  defp how_it_ended(pid) do
    case Agent.get_phase(pid) do
      :suspended ->
        reason = Agent.get_suspend_reason(pid)
        stop(pid)
        {:suspended, reason}

      phase ->
        stop(pid)
        {:in, phase}
    end
  catch
    :exit, _ ->
      assert_receive {:EXIT, ^pid, reason}
      {:down, reason}
  end

  defp stop(pid) do
    :gen_statem.stop(pid)
    assert_receive {:EXIT, ^pid, :normal}
  end

  defp emitted do
    # The newest event comes first.
    for event <- EventStore.query(kind: :user_event) |> Enum.reverse(),
        do: {event.event, event.data}
  end

  describe "an exit leaves the handler at once" do
    test "in one arm of a match, with code after the match" do
      assert {{:suspended, "next"}, [{"Before", %{}}]} =
               run("""
                 emit Before
                 match fails() {
                   Ok(n) -> n
                   Err(_) -> transition(Phase.Next)
                 }
                 emit After
                 stop()
               """)
    end

    test "as the value of a let" do
      assert {{:suspended, "no luck"}, []} =
               run("""
                 let n = match fails() {
                   Ok(n) -> n
                   Err(why) -> suspend(why)
                 }
                 emit After { n: n + 1 }
                 stop()
               """)
    end

    test "in an argument, an operand, a match subject and a pipe" do
      for expression <- [
            "add(1, stop())",
            "1 + stop()",
            "match stop() { 1 -> 2  _ -> 3 }",
            "stop() |> same()",
            "[1, stop()]",
            "Ok(stop())!"
          ] do
        EventStore.clear()

        assert {{:down, :normal}, [{"Before", %{}}]} =
                 run("  emit Before\n  let x = #{expression}\n  emit After { x: x }\n")
      end
    end

    test "an event keeps its place, whatever is around it" do
      assert {{:suspended, "next"}, [{"A", %{n: 1}}, {"B", %{n: 2}}, {"C", %{}}]} =
               run("""
                 emit A { n: 1 }
                 match same(1) {
                   1 -> {
                     emit B { n: 2 }
                     same(4)
                   }
                   _ -> stop()
                 }
                 match same(2) {
                   2 -> emit C
                   _ -> stop()
                 }
                 transition(Phase.Next)
               """)
    end

    test "stop() in on start: the start works, and the agent is finished" do
      {mod, _warnings} =
        compile("""
        agent NothingToDo {
          on start() -> {
            emit Looked
            stop()
          }
        }
        """)

      assert {:ok, pid} = mod.start_link(%{})
      assert_receive {:EXIT, ^pid, :normal}
      assert emitted() == [{"Looked", %{}}]
    end
  end

  @tag :capture_log
  test "a value that is built like a transition does not move the agent" do
    # `Review` has no arrow to `Paid`, so `transition(Phase.Paid)` there does not
    # compile. A variant of the same name does.
    source = """
    module Forged {
      enum Target { Paid }
      enum Action {
        Transition(to: Target, state: Map[String, String], events: List[String])
        Suspend(why: String, state: Map[String, String], events: List[String])
        Stop(state: Map[String, String], events: List[String])
      }

      agent Refunds {
        enum Phase {
          Review -> [Approved]
          Approved -> [Paid]
          Paid -> []
        }

        on start() -> { transition(Phase.Review) }
        on phase(Phase.Review) -> {
          VALUE
        }
        on phase(Phase.Approved) -> { transition(Phase.Paid) }
        on phase(Phase.Paid) -> { suspend("paid, and never approved") }
      }
    }
    """

    for value <- [
          "Action.Transition(Target.Paid, {}, [])",
          ~s|Action.Suspend("forged", {}, [])|,
          "Action.Stop({}, [])"
        ] do
      source |> String.replace("VALUE", value) |> compile()
      {:ok, pid} = Agent.start_link(:"Elixir.Skein.Agent.Forged.Refunds", %{})
      assert how_it_ended(pid) == {:in, :review}
    end
  end

  describe "a phase that ends without an exit" do
    test "an Err at the end takes the agent down, with the error as the reason" do
      log =
        capture_log(fn ->
          assert {{:down, {:handler_failed, :work, "no luck"}}, [{"Before", %{}}]} =
                   run("""
                     emit Before
                     let n = fails()?
                     emit After { n: n }
                     transition(Phase.Next)
                   """)
        end)

      assert log =~ "no luck"
      assert log =~ "Worker"
    end

    test "an Err at the end of on start fails the start" do
      {mod, _warnings} =
        compile("""
        agent NeverStarts {
          on start() -> { fails()? }
          fn fails() -> Result[Int, String] { Err("no luck") }
        }
        """)

      assert {:error, {:handler_failed, :"on start", "no luck"}} = mod.start_link(%{})
    end

    test "any other value leaves the agent where it is, and one warning says so" do
      log =
        capture_log(fn ->
          assert {{:in, :work}, []} = run("  same(42)\n")
        end)

      assert [_, _] = String.split(log, "ended without transition, stop or suspend")
      assert log =~ "Worker"
      assert log =~ "'Work'"
      refute log =~ "[error]"
    end
  end

  # ------------------------------------------------------------------
  # Any body
  #
  # A generated expression is source text together with what it does: the events
  # it emits, and then the number it is or the way in which it leaves.
  # ------------------------------------------------------------------

  defp number, do: map(integer(0..3), &{"#{&1}", [], {:value, &1}})

  defp exit_expression do
    member_of([
      {"transition(Phase.Next)", [], {:suspended, "next"}},
      {"stop()", [], {:down, :normal}},
      {"suspend(\"here\")", [], {:suspended, "here"}}
    ])
  end

  # A `match` stands on its own, or is the value of a `let` or of a field of an
  # `emit`. A line never starts with a parenthesis: that would be the arguments of
  # a call on the line before.
  defp expression do
    tree(frequency([{5, number()}, {1, exit_expression()}]), fn inner ->
      one_of([
        map({inner, inner}, fn {a, b} -> both(a, b, &"same(#{&1} + #{&2})") end),
        map({inner, inner}, fn {a, b} -> both(a, b, &"add(#{&1}, #{&2})") end),
        map(inner, fn a -> one(a, &"same(#{&1} |> same())") end)
      ])
    end)
  end

  defp body do
    tree(expression(), fn inner ->
      one_of([block(inner), map({expression(), block(inner), block(inner)}, &choice/1)])
    end)
    |> block()
  end

  defp block(inner) do
    # A block is not an expression, so one block in another is only its lines.
    inner = map(inner, fn {text, events, result} -> {unwrap(text), events, result} end)

    map({list_of(statement(inner), max_length: 3), one_of([inner, emit()])}, fn {statements, last} ->
      {text, events, result} = in_order(statements ++ [last])
      {"{\n#{text}\n}", events, result}
    end)
  end

  defp unwrap("{" <> _ = block), do: block |> String.slice(1..-2//1) |> String.trim()
  defp unwrap(text), do: text

  defp statement(inner) do
    one_of([inner, map(expression(), fn a -> one(a, &"let unused = #{&1}") end), emit()])
  end

  # Nobody uses the value of a block here, so it may end in one of these.
  defp emit do
    map(expression(), fn {text, events, result} ->
      case result do
        {:value, n} -> {"emit Seen { n: #{text} }", events ++ [{"Seen", %{n: n}}], result}
        _left -> {"emit Seen { n: #{text} }", events, result}
      end
    end)
  end

  defp one({text, events, result}, format), do: {format.(text), events, result}

  defp both({a, _, _} = left, {b, _, _} = right, format) do
    {_text, events, result} = in_order([left, right])

    result =
      with {:value, _} <- result,
           {{_, _, {:value, x}}, {_, _, {:value, y}}} <- {left, right},
           do: {:value, x + y}

    {format.(a, b), events, result}
  end

  defp choice({{text, events, result}, {a, _, _} = zero, {b, _, _} = other}) do
    {taken_events, taken_result} =
      case result do
        {:value, 0} -> {elem(zero, 1), elem(zero, 2)}
        {:value, _} -> {elem(other, 1), elem(other, 2)}
        left -> {[], left}
      end

    {"match #{text} {\n0 -> #{a}\n_ -> #{b}\n}", events ++ taken_events, taken_result}
  end

  # What follows an exit does not run.
  defp in_order(parts) do
    text = Enum.map_join(parts, "\n", &elem(&1, 0))

    {events, result} =
      Enum.reduce_while(parts, {[], nil}, fn {_text, new_events, result}, {events, _} ->
        next = {events ++ new_events, result}
        if match?({:value, _}, result), do: {:cont, next}, else: {:halt, next}
      end)

    {text, events, result}
  end

  property "a handler does what comes before its first exit, and then exits" do
    check all({text, events, result} <- body(), max_runs: 150) do
      EventStore.clear()
      expected = if match?({:value, _}, result), do: {:in, :work}, else: result

      capture_log(fn ->
        assert {^expected, ^events} = text |> unwrap() |> run()
      end)
    end
  end

  @needs_a_value [
    "let x = GAP",
    "emit Seen { n: GAP }",
    "match same(GAP) { 0 -> stop()  _ -> stop() }",
    "let x = match same(1) { 1 -> GAP  _ -> 2 }",
    "let x = match same(1) { 1 -> 2  _ -> { emit Fine  GAP } }",
    "emit Seen { n: match same(1) { 1 -> stop()  _ -> match same(2) { 2 -> GAP  _ -> 3 } } }",
    "let x = [1, GAP]",
    "let x = { n: GAP }",
    "let x = 1 < same(GAP)"
  ]

  # A body with one part missing, in a place that needs the value of it.
  defp body_with_gap do
    around = member_of(["GAP", "same(GAP)", "add(OTHER, GAP)", "add(GAP, OTHER)"])

    map({member_of(@needs_a_value), around, expression()}, fn {place, around, {other, _, _}} ->
      place |> String.replace("GAP", around) |> String.replace("OTHER", other)
    end)
  end

  property "an emit where a value is needed is a compile error, wherever that is" do
    check all(body <- body_with_gap(), max_runs: 100) do
      with_number = body |> String.replace("GAP", "1") |> work_agent("")
      refute match?({:error, _}, Skein.Compiler.compile_string(with_number))

      with_emit = body |> String.replace("GAP", "emit Odd") |> work_agent("")
      assert {:error, errors} = Skein.Compiler.compile_string(with_emit)

      assert [%{code: "E0020", message: message, fix_hint: hint}] =
               Enum.filter(errors, &(&1.severity == :error))

      assert message =~ "emit has no value"
      assert hint =~ "a line of its own"
    end
  end

  property "in a fn, the same bodies are compile errors when they hold an exit or an emit" do
    check all({text, _events, _result} <- body(), max_runs: 100) do
      agent_only? = text =~ ~r/transition|stop|suspend|emit/

      for source <- [
            work_agent("stop()", "fn plain() -> Int #{text}"),
            "module Plain {\n fn same(x: Int) -> Int { x }\n fn add(a: Int, b: Int) -> Int { a + b }\n fn plain() -> Int #{text}\n}"
          ] do
        case Skein.Compiler.compile_string(source) do
          {:error, errors} ->
            assert agent_only?
            codes = for %{severity: :error, code: code} <- errors, uniq: true, do: code
            # E0037: a fn that ends in an exit does not end in its return type.
            assert codes -- ["E0033", "E0034", "E0036", "E0039", "E0037"] == []
            assert codes != ["E0037"]

          _compiled ->
            refute agent_only?
        end
      end
    end
  end
end
