defmodule Skein.BracketAfterValueTest do
  @moduledoc """
  `[` directly behind a value is an error (E0001) that says what to write.

  It used to be the start of a list, which is an expression of its own. So
  `req.headers["host"]` was all the headers and then a list that nobody looked at.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  defp errors(body, before \\ "") do
    source = """
    module M {
      capability http.in
      enum Level { Low High }
      type Order { quantity: Int }
      #{before}
      fn double(x: Int) -> Int { x * 2 }
      handler http POST "/:id" (req) -> {
        let xs = [1, 2]
        let m = { a: 1 }
        #{body}
        respond.json(200, 1)
      }
    }
    """

    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  defp refused!(body) do
    case errors(body) do
      [%{code: "E0001", location: %{line: 10}} = error] -> error
      other -> flunk("#{body}\n#{inspect(other)}")
    end
  end

  test "the error says how to read a key, an element or a field" do
    for {body, hint} <- [
          {~s|let h = req.headers["host"]|,
           ~s|A map is read with Map.get(req.headers, "host"), which gives an Option. | <>
             ~s|A field of a record is req.headers.host|},
          {~s|let h = req.headers["content-type"]|,
           ~s|A map is read with Map.get(req.headers, "content-type"), which gives an Option|},
          {~s|let i = req.params["id"]|,
           ~s|A map is read with Map.get(req.params, "id"), which gives an Option. | <>
             ~s|A field of a record is req.params.id|},
          {"let x = xs[0]",
           "A list is read with List.first(xs), and a map with Map.get(xs, 0). Both give an Option"},
          {"let x = xs[2]",
           "A list is read with List.first(List.drop(xs, 2)), and a map with Map.get(xs, 2). " <>
             "Both give an Option"},
          {"let x = xs[-1]",
           "A list is read with List.last(xs), and a map with Map.get(xs, -1). Both give an Option"},
          {"let x = xs[-2]",
           "A list is read with List.first(List.drop(List.reverse(xs), 1)), and a map with " <>
             "Map.get(xs, -2). Both give an Option"},
          {"let i = 1 let x = xs[i]",
           "A map is read with Map.get(xs, i), and a list with List.first(List.drop(xs, i)). " <>
             "Both give an Option"},
          {"let x = m[Level.Low]",
           "A map is read with Map.get(m, Level.Low), which gives an Option"},
          {"let x = xs[double(1)]",
           "A map is read with Map.get(xs, key), and a list with List.first(List.drop(xs, key)). " <>
             "Both give an Option"}
        ] do
      error = refused!(body)
      assert {body, error.fix_hint} == {body, hint}
    end

    assert refused!(~s|let h = req.headers["host"]|).message ==
             "Skein has no 'req.headers[...]': '[' cannot stand directly behind a value"

    assert refused!(~s|let h = req.headers["content-type"]|).fix_code ==
             ~s|Map.get(req.headers, "content-type")|
  end

  test "a key is written back as a program has it" do
    for key <- [
          ~S|"$ref"|,
          ~S|"US$"|,
          ~S|"say \"hi\""|,
          ~S|"a\nb\tc"|,
          ~S|"C:\\new"|,
          ~S|"\${name}"|,
          ~S|"key with spaces"|,
          ~S|"Größe"|
        ] do
      error = refused!("let x = m[#{key}]")
      assert error.fix_code == "Map.get(m, #{key})"
      assert error.fix_hint == "A map is read with Map.get(m, #{key}), which gives an Option"
      assert [] = errors("let x = #{error.fix_code}")
    end

    # There is no other way to write a carriage return
    error = refused!("let x = m[\"a\rb\"]")
    assert error.fix_hint == "A map is read with Map.get(m, key), which gives an Option"
    assert error.fix_code == nil

    assert refused!(~S|let x = m["a ${req.body}"]|).fix_hint =~ "Map.get(m, key)"
  end

  test "the element that a hint for a negative number finds is the right one" do
    for {index, element} <- [{-1, 3}, {-2, 2}, {-3, 1}] do
      [_, found] =
        Regex.run(~r/read with (.*), and a map/, refused!("let x = xs[#{index}]").fix_hint)

      {:module, mod} =
        Compiler.compile_string("""
        module Element#{abs(index)} {
          fn found(xs: List[Int]) -> Option[Int] { #{found} }
        }
        """)

      assert mod.found([1, 2, 3]) == {:some, element}
    end
  end

  test "json has a type in its brackets" do
    for {body, hint} <- [
          {~s|let n = req.json["name"]|,
           "Write req.json[T]() with a type in the place of T that has the field 'name'. " <>
             "The field is read from what that gives, as in body.name"},
          {~s|let n = req.json["content-type"]()|,
           "Write req.json[T]() with a type in the place of T, or with Json for any JSON"},
          {"let n = req.json[0]",
           "Write req.json[T]() with a type in the place of T, or with Json for any JSON"},
          {"let n = req.json[]()!",
           "Write req.json[T]() with a type in the place of T, or with Json for any JSON"}
        ] do
      error = refused!(body)
      assert error.message == "'req.json[...]' has a type in its brackets, and nothing else"
      assert {body, error.fix_hint} == {body, hint}
      assert error.fix_code == "req.json[T]()"
    end

    assert refused!(~s|let n = llm.json["name"]|).fix_code == "llm.json[T](model, system, input)"
  end

  test "behind every kind of value" do
    for body <- [
          ~s|let x = req.json[Order]()!["quantity"]|,
          ~s|let x = req.json[Order]()["quantity"]|,
          "let x = List.reverse(xs)[0]",
          "let x = (xs)[0]",
          "let x = [1, 2][0]",
          "let x = [[1][2]]",
          ~s|let x = { a: 1 }["a"]|,
          ~s|let x = "abc"[0]|,
          "let x = 12[0]",
          "let x = 1_000[0]",
          "let x = 1.5[0]",
          "let x = true[0]",
          "let x = req.params.type[0]",
          "let x = req.body.High[0]",
          "let x = Level.High[0]",
          "let x = Level[0]",
          "let x = Level[Level.Low]",
          "let x = m[Low]",
          "let x = double(xs[0])",
          "let x = match 1 { _ -> xs }[0]",
          "xs[0]"
        ],
        do: refused!(body)
  end

  test "a list that starts there needs a space" do
    for body <- ["let x = double(1)[1, 2]", "let x = xs[]"] do
      assert refused!(body).fix_hint ==
               "If a list starts here, put a space or a line break in front of it"
    end
  end

  test "a list, a type and a line break are what they were" do
    for body <- [
          "let x = double(1) [1, 2]",
          "let x = double(1)\n[1, 2]",
          "let x = double(1) -- a comment\n[1, 2]",
          "let x = xs\n[3]",
          "let x = [[1, 2], [3]]",
          "let x = [[1, 2],[3]]",
          "let x = [ [1] [2] ]",
          "let x = List.concat(xs,[1])",
          "let x = { a:[1] }",
          "let x = req.json[List[Order]]()!",
          "let x = req.json [Order]()!",
          "let x = match 1 { 1 ->[1] _ ->[2] }",
          "let x = 1 == 1 &&![1 == 2, true] == [1 == 1]"
        ] do
      assert Enum.reject(errors(body), &(&1.code == "E0020")) == [], body
    end

    before = "fn first(xs: List[Int], o: Option [Int]) -> Map[String, List[Int]] { { a:xs } }"
    assert errors("", before) == []
  end

  property "a bracket after a space or on a new line starts a list" do
    check all(
            value <- member_of(["xs", "double(1)", "req.headers", "\"a\"", "[1]", "m", "7"]),
            space <- member_of([" ", "  ", "\n", "\t", " \n ", "--c\n"]),
            list <- member_of(["[]", "[1]", "[\"host\"]", "[xs]", "[1, 2]"])
          ) do
      assert errors("let x = #{value}#{space}#{list}") == []
      assert [%{code: "E0001"}] = errors("let x = #{value}#{list}")
    end
  end
end
