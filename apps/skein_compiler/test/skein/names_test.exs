defmodule Skein.NamesTest do
  @moduledoc """
  A name in a program is either accepted and means what it says, or it is refused in
  the words of Skein. It never ends in a report of the compiler behind Skein.
  """
  use ExUnit.Case, async: true

  alias Skein.CodeGen.CoreErlang
  alias Skein.Compiler

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  # The agent `A` with these declarations, in a module with those.
  defp agent(in_agent, in_module \\ ""),
    do: """
    module M {
      #{in_module}
      agent A {
        enum Phase { Done -> [] }
        on start(x: Int) -> { transition(Phase.Done) }
        on phase(Phase.Done) -> { stop() }
        #{in_agent}
      }
    }
    """

  describe "one name twice" do
    @answer "enum Answer { Yes(at: Int, by: Int), No(why: Answer) }"

    for {place, source, line, message} <- [
          {"the parameters of a function", "module M {\n fn f(a: Int,\n a: Int) -> Int { a }\n}",
           3, "parameter 'a' is already defined"},
          {"three parameters", "module M {\n fn f(a: Int, b: Int,\n a: Int) -> Int { a }\n}", 3,
           "parameter 'a' is already defined"},
          {"parameters that are not used", "module M {\n fn f(_: Int,\n _: Int) -> Int { 1 }\n}",
           3, "parameter '_' is already defined"},
          {"a pattern",
           "module M { #{@answer}\n fn f(a: Answer) -> Int { match a {\n Yes(x, x) -> x _ -> 0 } }\n}",
           3, "'x' is already the name of a value in this pattern"},
          {"a pattern inside a pattern",
           "module M { #{@answer}\n fn f(a: Answer) -> Int { match a {\n No(Yes(x, x)) -> x _ -> 0 } }\n}",
           3, "'x' is already the name of a value in this pattern"},
          {"a pattern in a test",
           "module M { #{@answer}\n test \"t\" { match Answer.Yes(1, 2) {\n Yes(x, x) -> assert x == 1 _ -> assert false } }\n}",
           3, "'x' is already the name of a value in this pattern"},
          {"the values of a scenario",
           "module M {\n scenario \"s\" { given { a: 1\n a: 2 } expect { assert a == 2 } }\n}", 3,
           "'a' is already defined in 'given'"}
        ] do
      test "is an error: #{place}" do
        assert [%{code: "E0011"} = error] = errors(unquote(source))
        assert error.message == "Duplicate definition: " <> unquote(message)
        assert error.location.line == unquote(line)
        assert error.fix_hint
      end
    end

    test "is an error in an agent too" do
      for source <- [
            agent("fn f(a: Int, a: Int) -> Int { a }"),
            agent("fn f() -> Int { 1 } fn f() -> Int { 2 }"),
            String.replace(agent(""), "x: Int", "x: Int, x: Int")
          ] do
        assert [%{code: "E0011"}] = errors(source)
      end
    end

    test "is fine for a value that is skipped, in two arms, and with 'let'" do
      assert errors("""
             module M {
               #{@answer}
               fn f(a: Answer) -> Int { match a { Yes(_, _) -> 1 No(Yes(x, _)) -> x No(No(x)) -> f(x) } }
               fn g(a: Int) -> Int { let a = a + 1 let a = a * 2 a }
             }
             """) == []
    end
  end

  describe "a function with a name that the compiled module uses" do
    test "is an error, for every function that a module or an agent gets" do
      {:ok, tokens} =
        Skein.Lexer.tokenize("""
        module M {
          capability topic.consume("t")
          handler topic "t" (e) -> { trace.annotate("a", "b") }
          tool T { input { a: Int } output { n: Int } implement { Ok({ n: a }) } }
          test "t" { assert true }
          agent A {
            enum Phase { Done -> [] }
            on start(x: Int) -> { transition(Phase.Done) }
            on phase(Phase.Done) -> { stop() }
          }
        }
        """)

      {:ok, ast} = Skein.Parser.parse(tokens)
      {:ok, compiled} = CoreErlang.generate(ast)

      for {module, beam} <- compiled do
        {:ok, {^module, [exports: exports]}} = :beam_lib.chunks(beam, [:exports])
        assert exports != []

        for {name, arity} <- exports do
          function =
            "fn #{name}(#{Enum.map_join(1..arity//1, ", ", &"a#{&1}: Int")}) -> Int { 1 }"

          source =
            if module == Skein.User.M, do: "module M { #{function} }", else: agent(function)

          assert [%{code: "E0054"} = error] = errors(source), source
          assert error.message =~ "'#{name}'"
          assert error.fix_hint =~ "another name"
        end
      end
    end

    test "is an error in the module of an agent, which gets the functions of the module" do
      function = "fn start_link(x: Int) -> Int { x }"
      assert [%{code: "E0054", message: message}] = errors(agent("", function))
      assert message =~ "agent"
      assert errors("module M { #{function} }") == []
    end

    test "is told a name that is free" do
      assert [%{fix_hint: hint}] = errors("module M { fn __handlers__() -> Int { 1 } }")
      assert hint =~ "'handlers'"
    end
  end
end
