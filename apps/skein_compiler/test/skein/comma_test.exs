defmodule Skein.CommaTest do
  @moduledoc """
  One rule for all of Skein: between the names or values of a list a comma may
  stand, and between pieces of code there is none.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Error.Edit
  alias Skein.Lexer
  alias Skein.Parser

  defp module(body), do: "module M {\n  #{body}\n}"

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  # The syntax tree without the places in the source.
  defp tree(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, tree} = Parser.parse(tokens)
    without_places(tree)
  end

  defp without_places(%struct{} = node),
    do:
      {struct,
       node |> Map.from_struct() |> Map.drop([:meta, :span, :kind_span]) |> without_places()}

  defp without_places(%{} = map),
    do: Map.new(map, fn {key, value} -> {key, without_places(value)} end)

  defp without_places(list) when is_list(list), do: Enum.map(list, &without_places/1)

  defp without_places(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> without_places() |> List.to_tuple()

  defp without_places(value), do: value

  describe "a comma between names and values" do
    for {list, source} <- [
          {"the variants of an enum", "enum Urgency { Now, Soon, Later }"},
          {"variants with data", "enum Answer { Yes(at: Int, by: String), No(why: String) }"},
          {"the fields of a type", "type P { x: Int, y: Int, z: Int }"},
          {"the hosts of a capability", ~s|capability http.out("a.example", "b.example")|},
          {"the input of a tool",
           "tool T { input { a: Int, b: Int } output { n: Int } implement { Ok({ n: a }) } }"},
          {"the values of a list", "fn f() -> List[Int] { [1, 2, 3] }"},
          {"the arguments of a call", "fn f(x: Int) -> Int { f(1, 2) }"},
          {"the entries of a map", "fn f() -> Int { let m = { a: 1, b: 2 } 1 }"},
          {"the values of a scenario",
           ~s|scenario "s" { given { a: 1, b: 2 } expect { assert a < b } }|}
        ] do
      test "can be left out: #{list}" do
        source = module(unquote(source))
        assert tree(source) == source |> String.replace(", ", "\n") |> tree()
      end
    end

    test "in the phases of an agent" do
      for {separator, last} <- [{",", ""}, {",", ","}, {"\n", ""}] do
        source = """
        agent A {
          enum Phase { Idle -> [Busy, Done]#{separator} Busy -> [Done]#{separator} Done -> []#{last} }
          on start(x: Int) -> { transition(Phase.Idle) }
          on phase(Phase.Idle) -> { transition(Phase.Busy) }
          on phase(Phase.Busy) -> { transition(Phase.Done) }
          on phase(Phase.Done) -> { stop() }
        }
        """

        assert errors(source) == []
      end
    end

    property "in an enum, after some variants and not after others" do
      variant =
        gen all(
              name <- string(?a..?z, min_length: 1, max_length: 6),
              data <- member_of(["", "(x: Int)", "(x: Int, y: String)"])
            ) do
          {String.capitalize(name), data}
        end

      check all(
              variants <- uniq_list_of(variant, uniq_fun: &elem(&1, 0), min_length: 1),
              separators <-
                list_of(member_of([" ", "\n", ",", ", ", " , ", ",\n"]), length: length(variants))
            ) do
        texts = Enum.map(variants, fn {name, data} -> name <> data end)
        mixed = texts |> Enum.zip_with(separators, &(&1 <> &2)) |> Enum.join()

        assert tree(module("enum E { #{mixed} }")) ==
                 tree(module("enum E { #{Enum.join(texts, "\n")} }"))
      end
    end

    test "is one comma, and comes after a variant" do
      for variants <- [", Now", "Now,, Soon"] do
        assert [%{code: "E0001"}] = errors(module("enum Urgency { #{variants} }"))
      end
    end
  end

  describe "a comma between pieces of code" do
    for {code, source, what} <- [
          {"the arms of a match",
           "fn f(x: Int) -> Int { match x { 1 -> 10, 2 -> 20, _ -> 30, } }",
           "the arms of a 'match'"},
          {"arms with braces", "fn f(x: Int) -> Int { match x { 1 -> { 10 }, _ -> { 30 } } }",
           "the arms of a 'match'"},
          {"assertions", ~s|test "t" { assert 1 < 2, assert 2 < 3 }|, "statements"},
          {"statements", "fn f(x: Int) -> Int { let y = x, y }", "statements"}
        ] do
      test "is an error, and the fix removes it: #{code}" do
        source = module(unquote(source))
        assert [%{code: "E0001"} = error] = errors(source)
        assert error.message == "There is no comma between #{unquote(what)}"

        assert fixed_with_every_fix(source) == String.replace(source, ",", "")
        assert errors(String.replace(source, ",", "")) == []
      end
    end
  end

  # The parser stops at the first mistake, so there is one fix at a time.
  defp fixed_with_every_fix(source) do
    case errors(source) do
      [] ->
        source

      [error] ->
        assert {:ok, fixed} = Edit.apply_fix(source, error)
        fixed_with_every_fix(fixed)
    end
  end
end
