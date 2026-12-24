defmodule Skein.SupervisorTest do
  @moduledoc """
  What the compiler accepts as a child of a `supervisor`, and what it puts in the
  metadata that the runtime starts.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  @policies ~w(permanent transient temporary)

  # A module with agents, in which `body` is the body of a supervisor.
  defp desk(body, extra \\ "") do
    """
    module Desk {
      supervisor Main {
        #{body}
      }

      enum Priority { Low High Custom(level: Int) }
      type Shift { name: String hours: Int note: Option[String] }

      agent Plain { on start() -> { stop() } }

      agent Poller {
        on start(source: String, every: Duration) -> { stop() }
      }

      agent Clerk {
        on start(name: String, limit: Int, rate: Float, urgent: Bool) -> { stop() }
      }

      agent Picky {
        on start(priority: Priority, shift: Shift, tags: List[String]) -> { stop() }
      }

      agent NoStart {
        enum Phase { Only -> [] }
        on phase(Phase.Only) -> { stop() }
      }

      agent Again { on start(restart: String) -> { stop() } }

      fn limit() -> Int { 5 }
      #{extra}
    }
    """
  end

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Compiler.check_string(source)
    errors ++ warnings
  end

  defp error(body, extra \\ "") do
    assert [error] = diagnostics(desk(body, extra)), body
    error
  end

  # The one child that `body` declares, as the runtime sees it.
  defp child(body) do
    assert {:module, module} = Compiler.compile_string(desk(body)), body
    assert [%{name: "Main", children: [child]}] = module.__supervisors__()
    child
  end

  describe "a child" do
    test "is an agent of the module, and the metadata names the compiled agent" do
      assert child("child Plain") == %{
               target: "Plain",
               agent: :"Elixir.Skein.Agent.Desk.Plain",
               args: %{},
               restart: :transient
             }
    end

    test "that is no agent of the module is an error that names the agents there are" do
      for name <- ~w(HttpServer AgentPool MetricsCollector Desk Shift) do
        error = error("child #{name}")
        assert %{code: "E0047", severity: :error, location: %{line: 3}} = error
        assert error.message =~ "'#{name}'"
        assert error.message =~ "'Main'"
        assert error.fix_hint =~ "Plain, Poller, Clerk, Picky"
        assert error.fix_code == nil
      end
    end

    test "that is misspelled gets a suggestion" do
      error = error("child Plian")
      assert error.code == "E0047"
      assert error.fix_code == "child Plain"
      assert error.fix_changes == :code

      # A name that is only similar can be a wrong guess, so the rest is there too.
      assert error.fix_hint =~
               "Did you mean 'Plain'? The agents of this module are: Plain, Poller"

      assert error.fix_hint =~ "The HTTP server and the handlers of a module start without"
    end

    test "of another module is an error that says where it has to be" do
      for body <- ["child Other.Clerk", "child Other.Clerk { limit: 5 }"] do
        error = error(body)
        assert %{code: "E0047", severity: :error, location: %{line: 3, col: 11}} = error
        assert error.message =~ "'Other.Clerk'"
        assert error.message =~ "an agent of the same module"
        assert error.fix_hint =~ "child Clerk"
        assert error.fix_hint =~ "move the supervisor"
      end
    end

    test "in a module without agents: the hint says what to do" do
      assert [%{code: "E0047", fix_hint: hint, fix_code: nil}] =
               diagnostics("module M { supervisor Main { child HttpServer } }")

      assert hint =~ "Declare 'agent HttpServer { ... }' in this module"
      assert hint =~ "HTTP server"
    end

    test "is checked, however many there are" do
      assert ["E0047", "E0047"] =
               "child Plain child One child Two"
               |> desk()
               |> diagnostics()
               |> Enum.map(& &1.code)
    end

    test "is not a pool: the hint says how to start an agent for each request" do
      for body <- ["child AgentPool(Clerk)", "child AgentPool(Clerk) { max: 5000 }"] do
        error = error(body)
        assert error.code == "E0047"
        assert error.message =~ "'AgentPool(Clerk)'"
        assert error.fix_hint =~ "Clerk.start(...)"
      end

      for body <- ["child AgentPool(Clerk, Plain)", "child AgentPool(Clerk, max: 5000)"] do
        error = error(body)
        assert error.code == "E0047"
        assert error.message =~ "'AgentPool(Clerk, ...)'"
        assert error.fix_hint =~ "Clerk.start(...)"
      end
    end

    test "has its arguments in braces, not in parentheses" do
      for body <- [
            "child Clerk(limit: 5)",
            "child Clerk(5)",
            ~s|child Clerk("a")|,
            "child Clerk(Priority.High, 5)",
            "child Clerk(Some(5))"
          ] do
        error = error(body)
        assert error.code == "E0001"
        assert error.message =~ "in braces"
        assert error.fix_hint =~ "child Clerk { name: value }"
      end

      assert error("child Plain()").fix_hint =~ "child Plain"
    end

    test "without an 'on start' handler cannot be started, as with NoStart.start()" do
      for body <- ["child NoStart", "child NoStart { max: 1 }"] do
        assert %{code: "E0046", message: message} = error(body)
        assert message =~ "'NoStart'"
      end
    end
  end

  describe "the options of a child" do
    test "are the parameters of 'on start'" do
      child = child(~s|child Clerk { name: "a\\"b", limit: -5, rate: 0.5, urgent: false }|)
      assert child.args == %{name: ~s|a"b|, limit: -5, rate: 0.5, urgent: false}
    end

    test "may have a type that has no literal" do
      child = child(~s|child Poller { source: "eu", every: Duration.minutes(5) }|)
      assert child.args == %{source: "eu", every: 300}

      child =
        child("""
        child Picky {
          priority: Priority.Custom(3)
          shift: Shift { name: "late", hours: 8 }
          tags: ["a", "b"]
        }
        """)

      assert child.args == %{
               priority: {:custom, 3},
               shift: %{name: "late", hours: 8, note: :none},
               tags: ["a", "b"]
             }
    end

    test "and 'restart' are all there are" do
      error = error(~s|child Poller { source: "eu", every: Duration.minutes(5), max: 1000 }|)
      assert error.code == "E0026"
      assert error.message =~ "'Poller' has no option 'max'"
      assert error.fix_hint =~ "source, every, restart"
      assert error.fix_code == nil

      error = error("child Plain { max: 1000 }")
      assert error.fix_hint =~ "only option is restart"

      error = error(~s|child Poller { sorce: "eu", every: Duration.minutes(5) }|)
      assert error.message =~ "'sorce'"
      assert error.fix_code == "source:"
    end

    test "are all needed" do
      error = error(~s|child Clerk { name: "a", rate: 1.0 }|)
      assert error.code == "E0026"
      assert error.message =~ "'Clerk'"
      assert error.message =~ "'limit', 'urgent'"
      assert error.fix_hint =~ "limit: ..., urgent: ..."

      assert error("child Poller").message =~ "'source', 'every'"
    end

    test "are given once" do
      assert %{code: "E0026", message: message} =
               error(~s|child Poller { source: "a", every: Duration.days(1), source: "b" }|)

      assert message =~ "'source'"
      assert message =~ "twice"

      assert %{code: "E0001", message: message} =
               error("child Plain { restart: permanent, restart: transient }")

      assert message =~ "'restart'"
      assert message =~ "twice"
    end

    test "have the type of the parameter" do
      clerk = fn limit ->
        ~s|child Clerk { name: "a", limit: #{limit}, rate: 1.0, urgent: true }|
      end

      for {limit, type} <- [{~s|"5"|, "String"}, {"5.0", "Float"}, {"true", "Bool"}] do
        error = error(clerk.(limit))
        assert error.code == "E0020"
        assert error.message =~ "'limit' of child 'Clerk' must be Int, but this is #{type}"
      end

      assert %{code: "E0020"} =
               error(~s|child Poller { source: "eu", every: 5 }|)
    end

    test "are written out, because nothing of the program runs before its agents" do
      for value <- [
            "limit()",
            "limit",
            "1 + 1",
            ~s|Int.parse("5")!|,
            "http.get(\"x\")!",
            "&limit"
          ] do
        error =
          error(~s|child Clerk { name: "a", limit: #{value}, rate: 1.0, urgent: true }|)

        assert error.code == "E0020", value
        assert error.message =~ "'limit' of child 'Clerk'"
        assert error.message =~ "written out"
        assert error.fix_hint =~ "on start"
      end

      assert %{code: "E0020", message: message} =
               error(~s|child Poller { source: "${region}", every: Duration.minutes(5) }|)

      assert message =~ "written out"
    end

    test "cannot start an agent on the side" do
      assert %{code: "E0020", message: message} =
               error(~s|child Clerk { name: Plain.start(), limit: 5, rate: 1.0, urgent: true }|)

      assert message =~ "written out"
    end

    test "are checked like any other value" do
      body =
        ~s|child Picky { priority: Priority.Hgih, shift: Shift { name: "a", hours: 1 }, tags: [] }|

      assert %{code: "E0010"} = error(body)
    end

    test "cannot be given to a parameter called restart" do
      for body <- ["child Again", "child Again { restart: permanent }"] do
        error = error(body)
        assert error.code == "E0026"
        assert error.fix_hint =~ "Rename the parameter"
      end
    end
  end

  describe "restart" do
    test "is transient unless the program says otherwise" do
      assert child("child Plain").restart == :transient
      assert child("child Plain { }").restart == :transient

      for policy <- @policies do
        assert child("child Plain { restart: #{policy} }").restart == String.to_atom(policy)
      end
    end

    test "is one of the three policies of OTP" do
      for policy <- ["always", ~s|"permanent"|, "5"] do
        assert %{code: "E0001", message: message, fix_code: "transient"} =
                 error("child Plain { restart: #{policy} }")

        assert message =~ "permanent, transient, temporary"
      end
    end
  end

  describe "max_restarts" do
    test "needs two positive numbers, and the fix keeps the number that is right" do
      for {written, fixed} <- [
            {"-3 per 60s", "3 per 60s"},
            {"3 per -60s", "3 per 60s"},
            {"- 3 per - 60 s", "3 per 60s"},
            {"0 per 60s", "3 per 60s"},
            {"7 per 0s", "7 per 5s"}
          ] do
        assert %{code: "E0041", severity: :error, fix_code: ^fixed} =
                 error = error("child Plain\n    max_restarts: #{written}")

        # The place of the numbers, and not of the supervisor
        assert %{line: 4, col: 19} = error.location
        assert error.message =~ "greater than 0"

        assert error.fix_hint =~
                 "'max_restarts: 3 per 60s' allows at most 3 restarts in 60 seconds"
      end
    end

    test "that is not of the form 'N per Ns' is a syntax error" do
      for written <- ["3", "3 per", "per 5s", "3 per 5", "3 per 5m", "3.0 per 5s", "+3 per 5s"] do
        assert %{code: "E0001", message: message} = error("child Plain max_restarts: #{written}")
        assert message =~ "'N per Ns'"
      end
    end
  end

  test "strategy and max_restarts are written once" do
    for {name, one, other} <- [
          {"strategy", "one_for_one", "one_for_all"},
          {"strategy", "one_for_one", "one_for_one"},
          {"max_restarts", "3 per 5s", "9 per 60s"}
        ] do
      # The second one can come right after the first, or later, and need not be complete.
      for between <- ["", "child Plain"], second <- [other, ""] do
        body = "#{name}: #{one}\n#{between}\n#{name}: #{second}"
        assert %{code: "E0001", location: %{line: 5, col: 1}} = error = error(body)
        assert error.message == "'#{name}' is given twice for this supervisor"
        assert error.fix_hint == "Keep one of the two"
      end
    end
  end

  describe "the name of a supervisor" do
    test "belongs to one supervisor of the module" do
      second = "supervisor Main { child Plain }"

      assert %{code: "E0011", severity: :error, location: %{line: 31}} =
               error = error("child Plain", second)

      assert error.message ==
               "Duplicate definition: supervisor 'Main' is already defined in this scope"

      assert [%{code: "E0011"}, %{code: "E0011"}] =
               diagnostics(desk("child Plain", second <> "\n" <> second))
    end

    # Nothing in a program refers to a supervisor by its name.
    test "can be that of an agent, a type or an enum" do
      for name <- ~w(Plain Shift Priority) do
        assert [] = diagnostics(desk("child Plain", "supervisor #{name} { child Plain }"))
      end
    end
  end

  test "an empty supervisor: the fix is an agent that needs no options" do
    assert %{code: "E0042", severity: :warning, fix_code: "child Plain"} = error("")

    # Any other agent as a child would turn the warning into an error.
    for agents <- [
          "",
          "agent Clerk { on start(name: String) -> { stop() } }",
          "agent NoStart { enum Phase { Only -> [] } on phase(Phase.Only) -> { stop() } }"
        ] do
      assert [%{code: "E0042", fix_hint: hint, fix_code: nil, fix_changes: nil}] =
               diagnostics("module M { supervisor Main { } #{agents} }")

      assert hint =~ "an agent of this module"
    end
  end

  # ------------------------------------------------------------------
  # Properties
  # ------------------------------------------------------------------

  property "max_restarts takes two positive numbers, and the fix of any other two works" do
    check all(count <- integer(), period <- integer()) do
      source = desk("child Plain\n    max_restarts: #{count} per #{period}s")

      if count > 0 and period > 0 do
        assert diagnostics(source) == []
      else
        assert [%{code: "E0041"} = error] = diagnostics(source)
        assert {:ok, fixed} = Skein.Error.Edit.apply_fix(source, error)
        assert diagnostics(fixed) == []
      end
    end
  end

  # A type, with the source text of a value of that type.
  defp typed_value do
    scalar =
      one_of([
        tuple({constant("Int"), map(integer(), &to_string/1)}),
        tuple({constant("Float"), map(float(min: -1.0e6, max: 1.0e6), &float_text/1)}),
        tuple({constant("Bool"), map(boolean(), &to_string/1)}),
        tuple({constant("String"), map(string(:alphanumeric), &inspect/1)}),
        tuple({constant("Duration"), map(positive_integer(), &"Duration.minutes(#{&1})")}),
        tuple({constant("Color"), member_of(["Color.Red", "Color.Mixed(1, \"x\")"])})
      ])

    tree(scalar, fn inner ->
      one_of([
        map(inner, fn {type, text} -> {"List[#{type}]", "[#{text}, #{text}]"} end),
        map(inner, fn {type, text} -> {"Map[String, #{type}]", "{ a: #{text}, b: #{text} }"} end)
      ])
    end)
  end

  defp float_text(float), do: :erlang.float_to_binary(float, decimals: 4)

  property "an option is the value that the same text has in a function" do
    check all(options <- list_of(typed_value(), min_length: 1, max_length: 4), max_runs: 40) do
      options = Enum.with_index(options)
      params = Enum.map_join(options, ", ", fn {{type, _}, i} -> "p#{i}: #{type}" end)
      given = Enum.map_join(options, ", ", fn {{_, text}, i} -> "p#{i}: #{text}" end)

      fns =
        Enum.map_join(options, "\n", fn {{type, text}, i} ->
          "fn f#{i}() -> #{type} { #{text} }"
        end)

      source = """
      module Given {
        enum Color { Red Mixed(a: Int, b: String) }
        supervisor Main { child Worker { #{given} } }
        agent Worker { on start(#{params}) -> { stop() } }
        #{fns}
      }
      """

      assert {:module, module} = Compiler.compile_string(source), source
      assert [%{children: [%{args: args}]}] = module.__supervisors__()

      for {_, i} <- options do
        assert args[:"p#{i}"] === apply(module, :"f#{i}", []), source
      end
    end
  end

  # Expressions of any kind, also those that make no sense where they are.
  defp any_expression do
    leaf =
      member_of([
        "1",
        "2.5",
        "true",
        ~s|"a"|,
        ~s|"${x}"|,
        "x",
        "limit",
        "limit()",
        "&limit",
        "None",
        "Priority.High",
        "Nope.Nope",
        "transition(Phase.Only)",
        "stop()",
        ~s|suspend("w")|,
        ~s|idempotent("k")|,
        "state.x",
        "Phase.Only",
        "uuid.new()",
        "instant.now()",
        "Desk",
        "Plain",
        "Plain.start()",
        ~s|Plain.resume("x", Phase.Only)|,
        "trace.annotate(\"a\", \"b\")"
      ])

    tree(leaf, fn inner ->
      one_of([
        map(inner, &"[#{&1}]"),
        map(inner, &"{ a: #{&1} }"),
        map(inner, &"Some(#{&1})"),
        map(inner, &"Priority.Custom(#{&1})"),
        map(inner, &"Shift { name: #{&1} }"),
        map(inner, &"Duration.minutes(#{&1})"),
        map(inner, &"-#{&1}"),
        map(inner, &"#{&1}!"),
        map(inner, &"#{&1}?"),
        map(inner, &"#{&1} |> List.first()"),
        map(tuple({inner, inner}), fn {a, b} -> "#{a} + #{b}" end),
        map(tuple({inner, inner}), fn {a, b} -> "match #{a} { _ -> #{b} }" end)
      ])
    end)
  end

  property "whatever an option is, the compiler answers with a program or with diagnostics" do
    check all(value <- any_expression(), max_runs: 150) do
      source =
        desk(
          ~s|child Clerk { name: "a", limit: #{value}, rate: 1.0, urgent: true }|,
          ~s|test "t" { assert true }|
        )

      case Compiler.compile_string(source) do
        {:error, [_ | _] = errors} ->
          assert Enum.all?(errors, &(&1.message != nil and &1.fix_hint != nil)), source

        {:module, module} ->
          assert [%{children: [%{args: %{limit: limit}}]}] = module.__supervisors__()
          assert is_integer(limit), source
      end
    end
  end
end
