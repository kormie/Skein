defmodule Skein.CallArityTest do
  @moduledoc """
  A call has the right number of arguments, or it is an error. A call with another number
  would compile to a function that does not exist, and stop the program when it runs.

  This tries every effect, every function of the standard library and every other name
  that can be called, with 0 to 5 arguments. The lists come from the registry and from the
  runtime, so a new function is in here without a change to this file.
  """
  use ExUnit.Case, async: true

  # A module that may call everything. `x` has a type that the compiler does not know, so
  # it fits every parameter that is not a function.
  defp program(call) do
    """
    module CallArity {
      capability http.out("api.example.com")
      capability memory.kv("m")
      capability model("anthropic", "a-model")
      capability tool.use(Shop.Price)
      capability topic.publish("t")
      capability queue.publish("q")
      capability event.log("l")
      capability process.spawn("p")
      capability timer("t")
      capability uuid
      capability instant
      capability store.table("rows", Row)
      type Row { id: String @primary }
      enum Shape { Dot Box(width: Int, height: Int) }
      tool Shop.Price {
        input { sku: String }
        output { price: Int }
        errors { SoldOut }
        implement { Ok({ price: 1 }) }
      }
      fn add(a: Int, b: Int) -> Int { a + b }
      fn work() -> Json { 1 }
      fn change(a: Json) -> Json { a }
      fn change_option(a: Json) -> Option[Json] { List.first([a]) }
      fn change_result(a: Json) -> Result[Json, Json] { Ok(a) }
      fn fold(a: Json, b: Json) -> Json { [a, b] }
      fn check(a: Json) -> Bool { a == 1 }
      fn check_both(a: Json, b: Json) -> Bool { a == b }
      agent Clerk {
        enum Phase { Work -> [] }
        on start(a: Int) -> { transition(Phase.Work) }
        on phase(Phase.Work) -> { stop() }
      }
      fn f() -> Int { let x = memory.get("k")! let _y = #{call} 1 }
    }
    """
  end

  defp errors(call) do
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(program(call))
    errors
  end

  # The functions that the compiled program calls and that do not exist
  defp missing_functions(call) do
    source = program(call)
    {:ok, tokens} = Skein.Lexer.tokenize(source)
    {:ok, ast} = Skein.Parser.parse(tokens)
    {:ok, ast, _warnings} = Skein.Analyzer.analyze(ast)
    {:ok, modules} = Skein.CodeGen.CoreErlang.generate(ast)

    for {_name, beam} <- modules,
        {:ok, {_, [imports: imports]}} = :beam_lib.chunks(beam, [:imports]),
        {module, function, arity} <- imports,
        module != :erlang,
        not (Code.ensure_loaded?(module) and function_exported?(module, function, arity)),
        do: {module, function, arity}
  end

  # A function of the program for a parameter of this type, and `x` for every other one
  defp argument({:fn, [], _}), do: "&work"
  defp argument({:fn, [_], :bool}), do: "&check"
  defp argument({:fn, [_], {:option, _}}), do: "&change_option"
  defp argument({:fn, [_], {:result, _, _}}), do: "&change_result"
  defp argument({:fn, [_], _}), do: "&change"
  defp argument({:fn, [_, _], :bool}), do: "&check_both"
  defp argument({:fn, [_, _], _}), do: "&fold"
  defp argument(_type), do: "x"

  # The first argument of a tool call is a name, and the second one of a resume is a phase.
  defp call(name, count, types) do
    args =
      case {name, for(index <- 1..count//1, do: types |> Enum.at(index - 1) |> argument())} do
        {name, [_ | rest]} when name in ["tool.call", "tool.schema"] -> ["Shop.Price" | rest]
        {"Clerk.resume", [id, _ | rest]} -> [id, "Phase.Work" | rest]
        {_name, args} -> args
      end

    # Without its type, llm.json has an error of its own.
    type = if name == "llm.json", do: "[Json]", else: ""
    "#{name}#{type}(#{Enum.join(args, ", ")})"
  end

  # Refused, and by nothing but the number
  defp assert_takes(name, counts, types \\ []) do
    for count <- 0..5 do
      call = call(name, count, types)

      if count in counts do
        assert errors(call) == [], call
        assert missing_functions(call) == [], call
      else
        assert [%{code: "E0020"} = error] = errors(call), call
        assert error.message =~ name, error.message
        assert error.message =~ "#{count}", error.message
        assert error.fix_hint, call
      end
    end
  end

  defp split(module) do
    case Atom.to_string(module) do
      "Elixir." <> _ -> Module.split(module)
      _erlang -> []
    end
  end

  test "of an effect" do
    for %{ns: namespace, method: method, params: params} <- Skein.EffectABI.entries() do
      required = Enum.count(params, &(not &1.optional))

      assert_takes(
        "#{namespace}.#{method}",
        required..length(params),
        Enum.map(params, & &1.type)
      )
    end
  end

  test "of a store" do
    for %{method: method} <- Skein.EffectABI.store_entries(),
        do: assert_takes("store.rows.#{method}", [1])
  end

  test "of respond" do
    for name <- ~w(respond.json respond.text respond.html), do: assert_takes(name, [2])

    assert [error] = errors("respond.json(x)")
    assert error.message == "Function 'respond.json' expects 2 argument(s) (status, body), got 1"
    assert error.fix_code == "respond.json(arg1, arg2)"
  end

  test "of a function of the standard library" do
    Application.load(:skein_runtime)
    modules = Application.spec(:skein_runtime, :modules)

    stdlib =
      for name <- modules,
          ["Skein", "Runtime", "Stdlib", short] <- [split(name)],
          do: {short, name}

    assert length(stdlib) > 10

    for {module, name} <- stdlib do
      for {function, arity} <- name.__info__(:functions),
          # The compiler has no such call: they are effects, `uuid.new()` and `instant.now()`
          {module, function} not in [{"Uuid", :new}, {"Instant", :now}],
          %{params: types} = Skein.Analyzer.Library.signatures()[module]["#{function}"],
          do: assert_takes("#{module}.#{function}", [arity], types)
    end
  end

  test "of everything else that has arguments" do
    for {name, count} <- [
          {"add", 2},
          {"Ok", 1},
          {"Err", 1},
          {"Shape.Box", 2},
          {"Box", 2},
          {"Shape.Dot", 0},
          {"Dot", 0},
          {"Clerk.start", 1},
          {"Clerk.resume", 2}
        ],
        do: assert_takes(name, [count])

    # These have a syntax of their own, or say it in other words
    for name <- ~w(SoldOut.from assert idempotent stop transition suspend emit), count <- 0..5 do
      call = call(name, count, [])
      assert errors(call) != [] or missing_functions(call) == [], call
    end
  end

  test "in a pipe, where the value before it is the first one" do
    assert [%{code: "E0020", message: message}] = errors("x |> respond.json()")
    assert message =~ "got 1"
    assert [%{code: "E0020", message: message}] = errors("x |> tool.schema(x)")
    assert message =~ "got 2"
  end
end
