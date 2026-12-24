defmodule Skein.NamedArgsTest do
  @moduledoc """
  Named arguments in calls: `f(name: value)`.

  Covers the parser (`AST.NamedArg` nodes), the analyzer rewrite pass
  (named args validated against parameter names and reordered into
  positional order), the E0026 error family, and end-to-end execution.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.AST
  alias Skein.Analyzer
  alias Skein.Compiler
  alias Skein.EffectABI
  alias Skein.Lexer
  alias Skein.Parser

  defp parse(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    Parser.parse(tokens)
  end

  defp analyze(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, ast} = Parser.parse(tokens)

    case Analyzer.analyze(ast) do
      {:ok, analyzed_ast, _warnings} -> {:ok, analyzed_ast}
      other -> other
    end
  end

  defp analyze_errors(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, ast} = Parser.parse(tokens)

    case Analyzer.analyze(ast) do
      {:error, errors} -> errors
      {:ok, _, warnings} -> warnings
      {:ok, _} -> []
    end
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  # Digs the first Call expression out of the body of the named fn.
  defp call_in_fn(%AST.Module{declarations: decls}, fn_name) do
    %AST.Fn{body: %AST.Block{expressions: exprs}} =
      Enum.find(decls, &match?(%AST.Fn{name: ^fn_name}, &1))

    Enum.find_value(exprs, fn
      %AST.Call{} = call -> call
      %AST.Let{value: %AST.Call{} = call} -> call
      _ -> nil
    end)
  end

  # ------------------------------------------------------------------
  # Parser
  # ------------------------------------------------------------------

  describe "parser" do
    test "parses a single named argument" do
      {:ok, ast} =
        parse("""
        module M {
          fn f(a: Int) -> Int { a }
          fn g() -> Int { f(a: 1) }
        }
        """)

      call = call_in_fn(ast, "g")
      assert [%AST.NamedArg{name: "a", value: %AST.IntLit{value: 1}}] = call.args
    end

    test "parses positional followed by named arguments" do
      {:ok, ast} =
        parse("""
        module M {
          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(1, b: 2) }
        }
        """)

      call = call_in_fn(ast, "g")

      assert [
               %AST.IntLit{value: 1},
               %AST.NamedArg{name: "b", value: %AST.IntLit{value: 2}}
             ] = call.args
    end

    test "parses named arguments in an unwrapped call (bang)" do
      {:ok, ast} =
        parse("""
        module M {
          capability memory.kv("ns")
          fn g() -> String { memory.get(key: "k")! }
        }
        """)

      %AST.Fn{body: %AST.Block{expressions: [expr]}} =
        Enum.find(ast.declarations, &match?(%AST.Fn{name: "g"}, &1))

      assert %AST.UnaryOp{op: :unwrap, operand: %AST.Call{args: args}} = expr
      assert [%AST.NamedArg{name: "key"}] = args
    end

    test "parses named arguments in a type-parameterized call" do
      {:ok, ast} =
        parse("""
        module M {
          capability model("anthropic", "claude-opus-4-8")
          type T { action: String }
          fn g(ticket: String) -> String {
            llm.json[T](model: "claude-opus-4-8", system: "Decide.", input: ticket)
          }
        }
        """)

      call = call_in_fn(ast, "g")
      assert %AST.Call{type_param: %AST.TypeRef{name: "T"}} = call

      assert [
               %AST.NamedArg{name: "model"},
               %AST.NamedArg{name: "system"},
               %AST.NamedArg{name: "input"}
             ] = call.args
    end

    test "map literal arguments still parse as map literals" do
      {:ok, ast} =
        parse("""
        module M {
          fn f(m: Map) -> Map { m }
          fn g() -> Map { f({ a: 1 }) }
        }
        """)

      call = call_in_fn(ast, "g")
      assert [%AST.MapLit{entries: [{"a", %AST.IntLit{value: 1}}]}] = call.args
    end

    test "named argument values can be arbitrary expressions" do
      {:ok, ast} =
        parse("""
        module M {
          fn f(a: Int) -> Int { a }
          fn g(x: Int) -> Int { f(a: x + 1) }
        }
        """)

      call = call_in_fn(ast, "g")
      assert [%AST.NamedArg{name: "a", value: %AST.BinaryOp{op: :+}}] = call.args
    end
  end

  # ------------------------------------------------------------------
  # Analyzer: rewrite to positional order
  # ------------------------------------------------------------------

  describe "analyzer rewrite" do
    test "reorders named arguments into declared parameter order" do
      {:ok, ast} =
        analyze("""
        module M {
          fn f(a: Int, b: Int, c: Int) -> Int { a }
          fn g() -> Int { f(c: 3, a: 1, b: 2) }
        }
        """)

      call = call_in_fn(ast, "g")

      assert [
               %AST.IntLit{value: 1},
               %AST.IntLit{value: 2},
               %AST.IntLit{value: 3}
             ] = call.args
    end

    test "positional-then-named fills remaining parameters by name" do
      {:ok, ast} =
        analyze("""
        module M {
          fn f(a: Int, b: Int, c: Int) -> Int { a }
          fn g() -> Int { f(1, c: 3, b: 2) }
        }
        """)

      call = call_in_fn(ast, "g")

      assert [
               %AST.IntLit{value: 1},
               %AST.IntLit{value: 2},
               %AST.IntLit{value: 3}
             ] = call.args
    end

    test "effect call with named arguments analyzes and reorders" do
      {:ok, ast} =
        analyze("""
        module M {
          capability model("anthropic", "claude-opus-4-8")
          fn g(ticket: String) -> Result[String, LlmError] {
            llm.chat(input: ticket, model: "claude-opus-4-8", system: "Analyze.")
          }
        }
        """)

      call = call_in_fn(ast, "g")

      assert [
               %AST.StringLit{},
               %AST.StringLit{},
               %AST.Identifier{name: "ticket"}
             ] = call.args
    end

    test "named arguments work in agent fns" do
      {:ok, _ast} =
        analyze("""
        agent A {
          capability memory.kv("ns")

          state {
            count: Int
          }

          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(b: 2, a: 1) }
        }
        """)
    end

    test "an agent calls a function of its module by name, and its own function first" do
      {:ok, ast} =
        analyze("""
        module M {
          fn f(a: Int, b: Int) -> Int { a - b }
          fn own(a: Int, b: Int) -> Int { a - b }
          agent A {
            on start() -> { stop() }
            fn own(b: Int, a: Int) -> Int { a - b }
            fn g() -> Int { f(b: 2, a: 1) }
            fn h() -> Int { own(a: 1, b: 2) }
          }
        }
        """)

      agent = %AST.Module{declarations: ast |> agent_in() |> Map.fetch!(:fns)}
      assert [%AST.IntLit{value: 1}, %AST.IntLit{value: 2}] = call_in_fn(agent, "g").args
      assert [%AST.IntLit{value: 2}, %AST.IntLit{value: 1}] = call_in_fn(agent, "h").args
    end

    test "all-positional calls are untouched" do
      {:ok, ast} =
        analyze("""
        module M {
          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(1, 2) }
        }
        """)

      call = call_in_fn(ast, "g")
      assert [%AST.IntLit{value: 1}, %AST.IntLit{value: 2}] = call.args
    end

    test "process.spawn by name may omit the optional work parameter" do
      {:ok, ast} =
        analyze("""
        module M {
          capability process.spawn("workers")
          fn g() -> Result[String, String] { process.spawn(task: "job") }
        }
        """)

      call = call_in_fn(ast, "g")
      assert [%AST.StringLit{}] = call.args
    end

    test "process.spawn accepts the optional work parameter by name" do
      {:ok, ast} =
        analyze("""
        module M {
          capability process.spawn("workers")
          fn do_work() -> String { "done" }
          fn g() -> Result[String, String] { process.spawn(task: "job", work: &do_work) }
        }
        """)

      call = call_in_fn(ast, "g")
      assert [%AST.StringLit{}, %AST.FnRef{name: "do_work"}] = call.args
    end

    test "process.spawn with only work named is missing the required task" do
      errors =
        analyze_errors("""
        module M {
          capability process.spawn("workers")
          fn do_work() -> String { "done" }
          fn g() -> Result[String, String] { process.spawn(work: &do_work) }
        }
        """)

      assert Enum.any?(errors, &(&1.code == "E0026" and &1.message =~ "task"))
    end

    test "process.spawn(name:) is unknown — the spec §6.11 parameter is 'task'" do
      errors =
        analyze_errors("""
        module M {
          capability process.spawn("workers")
          fn g() -> Result[String, String] { process.spawn(name: "job") }
        }
        """)

      assert Enum.any?(errors, &(&1.code == "E0026" and &1.fix_hint =~ "task"))
    end
  end

  # ------------------------------------------------------------------
  # Analyzer: E0026 errors
  # ------------------------------------------------------------------

  describe "analyzer errors" do
    test "positional argument after named argument is E0026" do
      errors =
        analyze_errors("""
        module M {
          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(a: 1, 2) }
        }
        """)

      assert Enum.any?(errors, fn e ->
               e.code == "E0026" and e.message =~ "Positional argument"
             end)
    end

    test "unknown argument name is E0026 with valid names in the fix_hint" do
      errors =
        analyze_errors("""
        module M {
          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(a: 1, oops: 2) }
        }
        """)

      error = Enum.find(errors, &(&1.code == "E0026"))
      assert error
      assert error.message =~ "oops"
      assert error.fix_hint =~ "a"
      assert error.fix_hint =~ "b"
    end

    test "duplicate named argument is E0026" do
      errors =
        analyze_errors("""
        module M {
          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(a: 1, a: 2) }
        }
        """)

      assert Enum.any?(errors, fn e ->
               e.code == "E0026" and e.message =~ "Duplicate"
             end)
    end

    test "naming a parameter already filled positionally is E0026" do
      errors =
        analyze_errors("""
        module M {
          fn f(a: Int, b: Int) -> Int { a }
          fn g() -> Int { f(1, a: 2) }
        }
        """)

      assert Enum.any?(errors, fn e ->
               e.code == "E0026" and e.message =~ "'a'"
             end)
    end

    test "a piped value is the first argument, so it cannot be named again" do
      errors = fn call ->
        analyze_errors("""
        module M {
          fn f(a: Int, b: Int) -> Int { a - b }
          fn g(x: Int) -> Int { #{call} }
        }
        """)
      end

      assert [%{code: "E0026", message: message} | _] = errors.("x |> f(b: 1, a: 2)")
      assert message == "Argument 'a' in call to 'f' is already provided positionally"

      assert [%{code: "E0026", message: message} | _] = errors.("x |> f(c: 1)")
      assert message == "Unknown argument 'c' in call to 'f'"
    end

    test "missing parameter in a named call is E0026" do
      errors =
        analyze_errors("""
        module M {
          fn f(a: Int, b: Int, c: Int) -> Int { a }
          fn g() -> Int { f(a: 1, c: 3) }
        }
        """)

      assert Enum.any?(errors, fn e ->
               e.code == "E0026" and e.message =~ "'b'"
             end)
    end

    test "named arguments on a callee without a known signature is E0026" do
      errors =
        analyze_errors("""
        module M {
          fn g(s: String) -> Bool { String.contains(s, needle: "x") }
        }
        """)

      error = Enum.find(errors, &(&1.code == "E0026"))
      assert error
      assert error.message =~ "not supported"
      assert error.fix_hint =~ "positional"
    end

    # The spec names these exceptions in section 3.11.
    test "an effect takes names, except store.*, tool.call and tool.schema" do
      effects = for %{params: [_ | _]} = e <- EffectABI.entries(), do: {e.ns, e.method, e.params}
      stores = for m <- ~w(get put delete query), do: {"store.users", m, [%{name: "id"}]}

      without_names =
        for {namespace, method, params} <- effects ++ stores,
            args = Enum.map_join(params, ", ", &"#{&1.name}: x"),
            source = "module M { fn f(x: String) -> Int { #{namespace}.#{method}(#{args}) 1 } }",
            Enum.any?(analyze_errors(source), &(&1.code == "E0026")),
            do: "#{namespace}.#{method}"

      assert without_names ==
               ~w(tool.call tool.schema store.users.get store.users.put store.users.delete) ++
                 ["store.users.query"]
    end

    test "unknown named argument on an effect call lists the effect's parameters" do
      errors =
        analyze_errors("""
        module M {
          capability model("anthropic", "claude-opus-4-8")
          fn g(t: String) -> Result[String, LlmError] {
            llm.chat(model: "claude-opus-4-8", prompt: t, system: "x")
          }
        }
        """)

      error = Enum.find(errors, &(&1.code == "E0026"))
      assert error
      assert error.message =~ "prompt"
      assert error.fix_hint =~ "input"
    end

    test "named arguments are not allowed in match patterns" do
      {:ok, tokens} =
        Lexer.tokenize("""
        module M {
          enum Event {
            Charge(amount: Int)
          }

          fn g(e: Event) -> Int {
            match e {
              Event.Charge(amount: 5) -> 5
              _ -> 0
            }
          }
        }
        """)

      assert {:error, _errors} = Parser.parse(tokens)
    end
  end

  # ------------------------------------------------------------------
  # Integration: compile and run
  # ------------------------------------------------------------------

  describe "integration" do
    setup do
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)
      :ok
    end

    test "named arguments are passed in declared order at runtime" do
      mod =
        compile!("""
        module NamedOrder {
          fn describe(name: String, suffix: String) -> String {
            "${name}:${suffix}"
          }

          fn flipped() -> String {
            describe(suffix: "three", name: "widget")
          }

          fn mixed() -> String {
            describe("gadget", suffix: "seven")
          }
        }
        """)

      assert mod.flipped() == "widget:three"
      assert mod.mixed() == "gadget:seven"
    end

    test "a pipe goes on with named arguments" do
      mod =
        compile!("""
        module PipedNames {
          capability memory.kv("piped")
          fn minus(a: Int, b: Int, c: Int) -> Int { a - b - c }
          fn chain(x: Int) -> Int { x |> minus(c: 1, b: 10) |> minus(100, c: 1000) }
          fn note(x: Int) -> Int {
            let _ = "key" |> memory.put(value: x)
            memory.get("key")!
          }
        }
        """)

      assert mod.chain(5000) == 5000 - 11 - 1100
      assert mod.note(7) == 7
    end

    test "llm.chat with named arguments compiles and runs" do
      mod =
        compile!("""
        module NamedLlm {
          capability model("anthropic", "claude-opus-4-8")

          fn ask(question: String) -> Result[String, LlmError] {
            llm.chat(model: "claude-opus-4-8", system: "You are helpful.", input: question)
          }
        }
        """)

      assert {:ok, response} = mod.ask("What is 2+2?")
      assert is_binary(response)
    end

    test "memory effects with named arguments compile and run" do
      mod =
        compile!("""
        module NamedMemory {
          capability memory.kv("named_args_test")

          fn save(k: String, v: String) -> Result[String, MemoryError] {
            memory.put(key: k, value: v)
          }

          fn load(k: String) -> Result[String, MemoryError] {
            memory.get(key: k)
          }
        }
        """)

      Skein.Runtime.Memory.clear("named_args_test")
      assert {:ok, _} = mod.save("greeting", "hello")
      assert {:ok, "hello"} = mod.load("greeting")
    end
  end

  # ------------------------------------------------------------------
  # Property: any permutation of named args resolves to declared order
  # ------------------------------------------------------------------

  @param_names ~w(z_a z_b z_c z_d)

  # The nested agent of a module.
  defp agent_in(%AST.Module{declarations: declarations}),
    do: Enum.find(declarations, &match?(%AST.Agent{}, &1))

  property "named arguments in any order resolve to declared positional order" do
    check all(
            arity <- StreamData.integer(1..4),
            sort_keys <- StreamData.list_of(StreamData.integer(), length: arity)
          ) do
      # A permutation of 0..arity-1 derived from random sort keys
      # (index breaks ties, so every key list yields a valid permutation).
      order = Enum.sort_by(0..(arity - 1), fn i -> {Enum.at(sort_keys, i), i} end)
      params = Enum.take(@param_names, arity)
      param_list = Enum.map_join(params, ", ", &"#{&1}: Int")
      by_name = fn order -> Enum.map_join(order, ", ", &"#{Enum.at(params, &1)}: #{&1}") end

      # The first argument may also come through a pipe
      callers = """
      fn caller() -> Int { target(#{by_name.(order)}) }
      fn piped() -> Int { 0 |> target(#{by_name.(order -- [0])}) }
      """

      {:ok, ast} =
        analyze("""
        module P {
          fn target(#{param_list}) -> Int { #{hd(params)} }
          #{callers}
          agent A {
            on start() -> { stop() }
            #{callers}
          }
        }
        """)

      for declarations <- [ast.declarations, agent_in(ast).fns] do
        call = call_in_fn(%AST.Module{declarations: declarations}, "caller")
        assert Enum.map(call.args, & &1.value) == Enum.to_list(0..(arity - 1))

        %AST.Fn{body: body} = Enum.find(declarations, &match?(%AST.Fn{name: "piped"}, &1))
        assert [%AST.Pipe{left: %AST.IntLit{value: 0}, right: call}] = body.expressions
        assert Enum.map([%{value: 0} | call.args], & &1.value) == Enum.to_list(0..(arity - 1))
      end
    end
  end
end
