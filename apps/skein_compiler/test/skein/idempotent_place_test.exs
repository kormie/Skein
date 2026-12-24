defmodule Skein.IdempotentPlaceTest do
  @moduledoc """
  `idempotent(key)` belongs in a handler of a module, because only such a handler can be
  skipped. Anywhere else it is E0035: in every declaration, and in every place in the
  syntax of its body.
  """

  use ExUnit.Case, async: true

  # Every place in a body where an expression can stand. `EXPR` is that expression.
  @places [
    {"a line of its own", "EXPR"},
    {"a let", "let _x = EXPR"},
    {"an argument", "same(EXPR)"},
    {"a named argument", "same(x: EXPR)"},
    {"an argument of an effect", ~s|trace.annotate("key", EXPR)|},
    {"the left operand", "EXPR + 1"},
    {"the right operand", "1 + EXPR"},
    {"after a minus", "-EXPR"},
    {"before a !", "EXPR!"},
    {"before a pipe", "EXPR |> same()"},
    {"after a pipe", "1 |> add(EXPR)"},
    {"the subject of a match", "match EXPR { _ -> 1 }"},
    {"an arm of a match", "match same(1) { 1 -> EXPR  _ -> 1 }"},
    {"a guard", "match same(1) { n if EXPR -> n  _ -> 1 }"},
    {"a block in an arm", "match same(1) { 1 -> { EXPR 1 }  _ -> 1 }"},
    {"parentheses", "(EXPR)"},
    {"a block", "same({ EXPR 1 })"},
    {"a list", "let _x = [1, EXPR]"},
    {"a map", "let _x = { k: EXPR }"},
    {"a record", "let _x = Point { at: EXPR }"},
    {"a Result", "let _x = Ok(EXPR)"},
    {"the subject of a field", "(EXPR).name"},
    {"the key of another one", "idempotent(EXPR)"}
  ]

  @expression ~s|idempotent("the key")|

  defp in_module(declaration) do
    """
    module Shop {
      capability http.in
      capability queue.consume("jobs")
      capability topic.consume("news")
      capability schedule.trigger("0 * * * *")
      capability process.spawn
      capability uuid
      capability tool.use(Shop.Pay)
      type Point { at: Int }
      fn same(x: Int) -> Int { x }
      fn add(a: Int, b: Int) -> Int { a + b }
      #{declaration}
    }
    """
  end

  defp agent(start, phase, function) do
    """
    agent Payer {
      enum Phase { Paying -> [] }
      on start() -> { #{start} transition(Phase.Paying) }
      on phase(Phase.Paying) -> { #{phase} stop() }
      fn same(x: Int) -> Int { x }
      fn add(a: Int, b: Int) -> Int { a + b }
      fn helper() -> Int { #{function} 1 }
    }
    """
  end

  # Each kind of declaration that has a body, with that body in it.
  defp refused(body) do
    pay =
      "tool Shop.Pay { input { n: Int } output { id: Uuid } implement { Ok({ id: uuid.new() }) } }"

    [
      {"a fn", in_module("fn helper() -> Int { #{body} 1 }")},
      {"a tool",
       in_module(
         "tool Shop.Pay { input { n: Int } output { n: Int } implement { #{body} Ok({ n: 1 }) } }"
       )},
      {"a test", in_module(~s|test "t" { #{body} assert true }|)},
      {"the expect of a scenario",
       in_module(~s|scenario "s" { expect { #{body} assert true } }|)},
      {"the given of a scenario",
       in_module(~s|scenario "s" { given { a: { #{body} 1 } } expect { assert a == 1 } }|)},
      {"a stand-in of a scenario",
       in_module("""
       #{pay}
       scenario "s" {
         capability tool.use(Shop.Pay) {
           capability uuid { implement() -> Uuid { #{body} uuid() } }
         }
         expect { assert Result.is_ok(tool.call(Shop.Pay, { n: 1 })) }
       }
       """)},
      {"a golden", in_module(~s|golden "g" from trace "t.json" { #{body} assert true }|)},
      {"the options of a child",
       in_module("""
       agent Clerk { state { n: Int } on start(n: Int) -> { stop() } }
       supervisor Main { child Clerk { n: { #{body} 1 } } }
       """)},
      {"on start of an agent", agent(body, "", "")},
      {"a phase of an agent", agent("", body, "")},
      {"a fn of an agent", agent("", "", body)},
      {"on start of an agent in a module", in_module(agent(body, "", ""))},
      {"a phase of an agent in a module", in_module(agent("", body, ""))},
      {"a fn of an agent in a module", in_module(agent("", "", body))}
    ]
  end

  @handlers [
    ~s|handler http GET "/" (req) -> { BODY respond.json(200, "ok") }|,
    ~s|handler queue "jobs" (msg) -> { BODY 1 }|,
    ~s|handler topic "news" (msg) -> { BODY 1 }|,
    ~s|handler schedule "0 * * * *" () -> { BODY 1 }|
  ]

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  defp codes(source), do: source |> diagnostics() |> Enum.map(& &1.code) |> Enum.uniq()
  defp e0035(source), do: for(%{code: "E0035"} = error <- diagnostics(source), do: error)

  # The line and column of the innermost `idempotent`.
  defp place(source) do
    {at, _length} = :binary.match(source, @expression)
    lines = source |> binary_part(0, at) |> String.split("\n")
    {length(lines), String.length(List.last(lines)) + 1}
  end

  for {where, text} <- @places do
    test "outside a handler it is an error as #{where}" do
      for {declaration, source} <- refused(String.replace(unquote(text), "EXPR", @expression)) do
        found = for %{location: at} <- e0035(source), do: {at.line, at.col}

        assert place(source) in found,
               "no E0035 in #{declaration}, but #{inspect(codes(source))}"

        assert length(found) == length(Regex.scan(~r/idempotent\(/, source)), declaration
      end
    end

    test "in a handler it is allowed as #{where}" do
      for handler <- @handlers do
        body = String.replace(unquote(text), "EXPR", @expression)
        source = in_module(String.replace(handler, "BODY", body))
        assert "E0035" not in codes(source) and "E0001" not in codes(source), source
      end
    end
  end

  test "it is an error in what only an agent or a test has" do
    for source <- [
          agent("", "emit Paid { by: #{@expression} }", ""),
          agent("suspend(#{@expression})", "", ""),
          in_module(~s|test "t" { assert #{@expression} }|)
        ] do
      assert [%{location: at}] = e0035(source)
      assert {at.line, at.col} == place(source)
    end
  end

  test "the hint says what to do with it, and the fix does not say something else" do
    errors =
      Map.new(refused(@expression), fn {declaration, source} ->
        assert [%{severity: :error, message: message} = error] = e0035(source)

        assert message ==
                 "idempotent() can only be used in a handler: http, queue, topic or schedule"

        {declaration, error}
      end)

    delete = "Only a handler can be skipped because it has run before"

    # Perhaps no handler calls it, but only an agent, a supervisor or nobody.
    for {declaration, how} <-
          [{"a fn", "calls this function"}, {"a tool", "calls this tool"}] ++
            for({name, _} <- errors, name =~ "of an agent", do: {name, "starts this agent"}) do
      error = errors[declaration]
      assert error.fix_hint == "If a handler #{how}, put it there. If not, delete it. #{delete}"
      assert "handler queue" <> _ = error.fix_code
      assert error.fix_changes == :code
    end

    for declaration <- [
          "a test",
          "the expect of a scenario",
          "a golden",
          "the options of a child"
        ] do
      error = errors[declaration]
      assert error.fix_hint == "Delete it. #{delete}"
      assert %{fix_code: nil, fix_changes: nil} = error
    end
  end
end
