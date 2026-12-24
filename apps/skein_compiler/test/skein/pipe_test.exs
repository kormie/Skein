defmodule Skein.PipeTest do
  @moduledoc """
  What may stand on the right of a `|>`: a call. A `!` or `?` after that call belongs to
  the whole pipe, so `text |> parse()! |> save()!` reads from left to right.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.AST

  @helpers """
  fn inc(a: Int) -> Int { a + 1 }
  fn times(a: Int, b: Int) -> Int { a * b }
  fn even(a: Int) -> Result[Int, String] {
    match a / 2 * 2 == a { true -> Ok(a) false -> Err("odd") }
  }
  fn below(a: Int, limit: Int, note: String) -> Result[Int, String] {
    match a < limit { true -> Ok(a) false -> Err(note) }
  }
  fn or_zero(r: Result[Int, String]) -> Int { match r { Ok(n) -> n Err(_) -> 0 } }
  type User { age: Int }
  fn find(id: Int) -> Result[User, String] { Ok(User { age: id * 10 }) }
  """

  # The tests run side by side, so every program has a name of its own.
  defp compile!(functions) do
    source = "module Pipe#{System.unique_integer([:positive])} {\n#{@helpers}#{functions}\n}"

    case Skein.Compiler.compile_string(source) do
      {:module, module} -> module
      other -> flunk("#{inspect(other, pretty: true)}\n#{source}")
    end
  end

  defp value(expression, type \\ "Int"),
    do: compile!("fn it() -> #{type} { #{expression} }").it()

  # The one error of a program with this expression in it, and its place in the
  # expression, counted from 1.
  defp error(expression) do
    before = "module M { fn it() -> Int { "

    assert {:ok, %{errors: [error]}} =
             Skein.Compiler.check_string("#{before}#{expression} }\n#{@helpers}\n}")

    {error, error.location.col - String.length(before)}
  end

  describe "a '!' or '?' after a piped call" do
    test "belongs to the whole pipe" do
      assert value("4 |> even()!") == 4
      assert value("4 |> even()! |> inc()") == 5
      assert value(~s|4 \|> even()! \|> below(9, "high")! \|> times(2)|) == 8
      assert value(~s|4 \|> even()! \|> below(note: "high", limit: 9)!|) == 4
      assert value("Ok(4 |> even()? |> inc())", "Result[Int, String]") == {:ok, 5}
      assert value("Ok(3 |> even()? |> inc())", "Result[Int, String]") == {:error, "odd"}
    end

    test "is the same program as with the pipe in parentheses" do
      for {piped, grouped} <- [
            {"4 |> even()!", "(4 |> even())!"},
            {"4 |> even()! |> even()!", "((4 |> even())! |> even())!"},
            {"4 |> find()!.age", "(4 |> find())!.age"},
            {"4 |> find()!.age |> inc()", "(4 |> find())!.age |> inc()"},
            {"4 |> even()!!", "(4 |> even())!!"},
            {"4 |> Result.ok()?", "(4 |> Result.ok())?"}
          ] do
        assert tree(piped) == tree(grouped)
      end
    end

    test "can be followed by a field of the result, and by the next step" do
      assert value("4 |> find()!.age") == 40
      assert value("4 |> find()!.age |> inc()") == 41
    end

    test "stays the 'not' of the next expression on a new line" do
      assert [%AST.Pipe{}, %AST.UnaryOp{op: :not}] = tree("4 |> even()\n!flag")
    end
  end

  # The expressions of a function body, without their places
  defp tree(body) do
    {:ok, tokens} = Skein.Lexer.tokenize("module M { fn it() -> Int { #{body} } }")
    {:ok, %{declarations: [function]}} = Skein.Parser.parse(tokens)
    without_places(function.body.expressions)
  end

  defp without_places(%{meta: _} = node), do: without_places(%{node | meta: nil}, :fields)
  defp without_places(nodes) when is_list(nodes), do: Enum.map(nodes, &without_places/1)
  defp without_places(other), do: other

  defp without_places(node, :fields) do
    node
    |> Map.from_struct()
    |> Map.delete(:meta)
    |> Enum.reduce(node, fn {key, value}, acc -> %{acc | key => without_places(value)} end)
  end

  # One step of a chain: how it is written after `|>`, and around the value before it.
  # All of them take an Int and give one.
  defp step do
    gen all(
          name <- member_of(~w(inc times even below or_zero)),
          number <- integer(0..20),
          sign <- member_of(["!", "?"]),
          by_name? <- boolean()
        ) do
      case name do
        "inc" ->
          {"inc()", &"inc(#{&1})"}

        "times" ->
          {"times(#{number})", &"times(#{&1}, #{number})"}

        "even" ->
          {"even()#{sign}", &"even(#{&1})#{sign}"}

        "below" when by_name? ->
          {~s|below(note: "high", limit: #{number})#{sign}|,
           &~s|below(#{&1}, #{number}, "high")#{sign}|}

        "below" ->
          {~s|below(#{number}, "high")#{sign}|, &~s|below(#{&1}, #{number}, "high")#{sign}|}

        # This one takes the Result itself, so there is no sign before it
        "or_zero" ->
          {"even() |> or_zero()", &"or_zero(even(#{&1}))"}
      end
    end
  end

  # What a call returns, or how it fails
  defp outcome(fun) do
    {:returned, fun.()}
  rescue
    exception -> {:raised, exception}
  end

  property "a chain of piped calls, with and without '!' and '?', is the same as nested calls" do
    check all(
            start <- integer(0..12),
            steps <- list_of(step(), min_length: 1, max_length: 6),
            arrow <- member_of([" |> ", "\n  |> ", " |>\n  "])
          ) do
      piped = Enum.join([start | Enum.map(steps, &elem(&1, 0))], arrow)
      nested = Enum.reduce(steps, "#{start}", fn {_piped, around}, inner -> around.(inner) end)

      module =
        compile!("""
        fn piped() -> Result[Int, String] { Ok(#{piped}) }
        fn nested() -> Result[Int, String] { Ok(#{nested}) }
        """)

      assert outcome(&module.piped/0) == outcome(&module.nested/0), piped
    end
  end

  describe "what is not a call on the right of a pipe" do
    test "is an error that says what to write" do
      for {expression, column, what, hint, fixed} <- [
            {"1 |> inc", 6, ", and 'inc' is not one", "Write 'inc()'", "1 |> inc()"},
            {"4.5 |> Float.floor", 8, ", and 'Float.floor' is not one", "Write 'Float.floor()'",
             "4.5 |> Float.floor()"},
            {"1 |> &inc", 6, ", and '&inc' is not one", "Write 'inc()'", nil},
            {"1 |> 5", 6, "", "Write a call, such as 'String.trim()'", nil}
          ] do
        assert {%{code: "E0001"} = error, ^column} = error(expression)
        assert error.message =~ "The right side of '|>' has to be a call"
        assert error.message =~ what
        assert error.fix_hint =~ hint

        if fixed do
          source = "module M { fn it() -> Int { #{expression} } }"
          {:ok, %{errors: [error]}} = Skein.Compiler.check_string(source)
          assert {:ok, repaired} = Skein.Error.Edit.apply_fix(source, error)
          assert repaired == "module M { fn it() -> Int { #{fixed} } }"
        else
          assert error.fix_code == nil
        end
      end
    end

    test "is an error, whatever it is" do
      for right <- [
            "5",
            "\"a\"",
            "true",
            "[1]",
            "{ a: 1 }",
            "{ inc() }",
            "User { age: 1 }",
            "-inc()",
            "!inc()",
            "(even()!)",
            "(inc() + 1)",
            "stop()",
            "find().age"
          ] do
        assert {%{code: "E0001", message: message}, _column} = error("1 |> #{right}")
        assert message =~ "The right side of '|>' has to be a call"
      end
    end

    test "is not a call in parentheses, which is still a call" do
      assert value("1 |> (inc())") == 2
      assert value("4 |> (even())!") == 4
    end
  end

  test "an operator after a piped call is an error that asks for parentheses" do
    for operator <- ~w(+ - * / == != < > <= >= && ||),
        after_call <- ["", "!"],
        gap <- [" ", "\n"] do
      expression = "4 |> even()#{after_call}#{gap}#{operator} 1"

      assert {:ok, %{errors: [error]}} =
               Skein.Compiler.check_string("module M { fn it() -> Int { #{expression} } }")

      assert error.code == "E0001"
      assert error.message =~ "'#{operator}'"
      assert error.fix_hint =~ "in parentheses"
    end

    assert value("(4 |> inc()) - 1") == 4
    assert value("4 - 1 |> inc()") == 4
  end
end
