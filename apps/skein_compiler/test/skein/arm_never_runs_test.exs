defmodule Skein.ArmNeverRunsTest do
  @moduledoc """
  The first arm that fits a value takes it, so an arm below one that takes all its values
  never runs (W0009). The warning must be right: the property runs the program to see
  which arms are reached.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @types """
  enum Inner { X Y(n: Int) }
  enum Shape { A B(n: Int) C(up: Bool, inner: Inner) }
  """

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  # One arm in each line, from line 2 on. Returns the lines with a warning.
  defp never_run(type, arms) do
    found =
      diagnostics("""
      module M { #{String.replace(@types, "\n", " ")} fn f(v: #{type}, ok: Bool) -> Int { match v {
      #{Enum.join(arms, "\n")}
      } } }
      """)

    assert Enum.all?(found, &(&1.code == "W0009")), inspect(found)
    Enum.map(found, & &1.location.line)
  end

  describe "an arm that can never run" do
    test "is a warning at the arm, which says which arm is in the way" do
      assert [warning] =
               diagnostics("""
               module M {
                 fn f(n: Int) -> String {
                   match n {
                     0 -> "none"
                     _ -> "some"
                     1 -> "one"
                   }
                 }
               }
               """)

      assert %{code: "W0009", severity: :warning, fix_code: nil} = warning
      assert %{line: 6, col: 7} = warning.location

      assert warning.message ==
               "This arm never runs, because the arm on line 5 takes all its values"

      assert warning.fix_hint == "Delete this arm, or move it above the one on line 5"
    end

    test "is one below '_' or a plain name, or below its own literal or variant" do
      for {type, arms, lines} <- [
            {"Int", ["_ -> 1", "_ -> 2"], [3]},
            {"Int", ["n -> n", "0 -> 1", "1 -> 2"], [3, 4]},
            {"Int", ["_other -> 1", "0 -> 1"], [3]},
            {"Int", ["1 -> 1", "2 -> 2", "1 -> 3", "_ -> 4"], [4]},
            {"String", [~s|"a" -> 1|, ~s|"a" -> 2|, ~s|"" -> 1|, ~s|"" -> 2|, "_ -> 3"], [3, 5]},
            {"Bool", ["true -> 1", "true -> 2", "false -> 3"], [3]},
            {"Shape", ["A -> 1", "Shape.A -> 2", "_ -> 3"], [3]},
            {"Shape", ["B(_) -> 1", "Shape.B(n) -> n", "B(1) -> 2", "_ -> 3"], [3, 4]},
            {"Shape", ["C(_, Y(_)) -> 1", "C(true, Y(1)) -> 2", "_ -> 3"], [3]},
            {"Option[Int]", ["Some(_) -> 1", "None -> 2", "Some(1) -> 3"], [4]},
            {"Result[Int, String]", ["Ok(_) -> 1", "Err(e) -> 2", "Result.Err(_) -> 3"], [4]}
          ] do
        assert never_run(type, arms) == lines, inspect(arms)
      end
    end

    test "is not one that some value reaches" do
      for {type, arms} <- [
            {"Int", ["1 -> 1", "2 -> 2", "n -> n"]},
            # A condition can fail
            {"Int", ["n if n > 1 -> 1", "n if ok -> 2", "_ -> 3"]},
            {"Shape", ["B(n) if n > 1 -> 1", "B(_) -> 2", "_ -> 3"]},
            {"Shape", ["B(1) -> 1", "B(2) -> 2", "B(_) -> 3", "_ -> 4"]},
            {"Shape", ["C(true, _) -> 1", "C(_, X) -> 2", "_ -> 3"]},
            {"Bool", ["true -> 1", "false -> 2"]},
            {"Result[Int, String]", ["Ok(1) -> 1", "Ok(2) -> 2", "Ok(_) -> 3", "Err(_) -> 4"]}
          ] do
        assert never_run(type, arms) == [], inspect(arms)
      end
    end

    test "is still one if it has a condition of its own" do
      assert never_run("Int", ["_ -> 1", "n if n > 1 -> 2"]) == [3]
    end
  end

  test "a name that looks like a comparison is explained" do
    source = """
    module M {
      fn same(a: Int, b: Int) -> Bool {
        match a {
          b -> true
          _ -> false
        }
      }
    }
    """

    assert [%{code: "W0009", location: %{line: 5}} = warning] = diagnostics(source)

    assert warning.fix_hint ==
             "Delete one of the two arms. The pattern 'b' is a new name for any value. To " <>
               "compare with a 'b' from outside the match, write a guard: " <>
               "'other if other == b -> ...'"

    guarded = String.replace(source, "b -> true", "other if other == b -> true")
    assert diagnostics(guarded) == []
  end

  test "is found everywhere, and once" do
    arms = "match 1 { _ -> 1 1 -> 2 }"

    for source <- [
          "module M { fn f() -> Int { #{arms} } }",
          "module M { fn f() -> Int { match 1 { 1 -> #{arms} _ -> 3 } } }",
          "module M { capability http.in handler http GET \"/\" (req) -> { #{arms} } }",
          "module M { test \"t\" { assert (#{arms}) == 1 } }",
          "module M { fn f() -> Int { #{arms} } agent A { on start() -> { let _ = f() stop() } } }",
          "module M { agent A { on start() -> { let _ = #{arms} stop() } } }",
          "agent A { on start() -> { let _ = #{arms} stop() } }",
          "module M { tool T.A { input { a: Int } output { b: Int } implement { let _ = #{arms} Ok({ b: 1 }) } } }"
        ] do
      assert [%{code: "W0009"}] = diagnostics(source), source
    end
  end

  # ------------------------------------------------------------------
  # Against the running program
  # ------------------------------------------------------------------

  # Every name in a pattern is its own, so it has its place in the pattern in it
  defp pattern(type, place \\ "v")

  defp pattern({_name, _values, literals, variants}, place) do
    variants =
      for {variant, fields} <- variants do
        parts = Enum.with_index(fields, &pattern(&1, "#{place}#{&2}"))

        map(fixed_list(parts), fn
          [] -> variant
          parts -> "#{variant}(#{Enum.join(parts, ", ")})"
        end)
      end

    frequency([
      {1, member_of(["_", place])},
      {2, one_of(Enum.map(literals, &constant/1) ++ variants)}
    ])
  end

  # {name in the source, all values that are tried, literals, variants}. The values have one
  # more than the literals, so no literal pattern covers all of them.
  defp int, do: {"Int", [0, 1, 2], ["0", "1"], []}
  defp bool, do: {"Bool", [true, false], ["true", "false"], []}
  defp text, do: {"String", ["", "a", "b"], [~s|""|, ~s|"a"|], []}
  defp inner, do: {"Inner", [:x | for(n <- 0..2, do: {:y, n})], [], [{"X", []}, {"Y", [int()]}]}

  defp shape do
    {_, inner_values, _, _} = inner()

    {"Shape",
     [:a] ++
       for(n <- 0..2, do: {:b, n}) ++
       for(up <- [true, false], value <- inner_values, do: {:c, up, value}), [],
     [{"A", []}, {"Shape.A", []}, {"B", [int()]}, {"C", [bool(), inner()]}]}
  end

  defp result do
    {_, inner_values, _, _} = inner()

    {"Result[Int, Inner]",
     for(n <- 0..2, do: {:ok, n}) ++ for(value <- inner_values, do: {:error, value}), [],
     [{"Ok", [int()]}, {"Err", [inner()]}, {"Result.Ok", [int()]}]}
  end

  property "a warning means that no value gets there, and an arm that one other covers has one" do
    check all(
            {name, values, _, _} = type <-
              member_of([int(), bool(), text(), inner(), shape(), result()]),
            arms <-
              list_of(tuple({pattern(type), member_of(["", "", "", " if ok"])}),
                min_length: 1,
                max_length: 6
              ),
            max_runs: 150
          ) do
      arms = arms ++ [{"_", ""}]
      numbered = Enum.with_index(arms)
      in_lines = for {{pattern, guard}, index} <- numbered, do: "#{pattern}#{guard} -> #{index}"

      warned = Enum.map(never_run(name, in_lines), &(&1 - 2))

      # The program, and for each pattern a function that says which values fit it
      fits =
        for {{pattern, _guard}, index} <- numbered,
            do:
              "fn fits_#{index}(v: #{name}) -> Bool { match v { #{pattern} -> true _ -> false } }"

      {:module, module} =
        Skein.Compiler.compile_string("""
        module ArmsThatRun {
          #{@types}
          fn f(v: #{name}, ok: Bool) -> Int { match v { #{Enum.join(in_lines, "\n")} } }
          #{Enum.join(fits, "\n")}
        }
        """)

      reached = for value <- values, ok <- [true, false], do: module.f(value, ok)
      assert reached -- (reached -- warned) == [], "#{name}: #{inspect(in_lines)}"

      fitting =
        for {_arm, index} <- numbered,
            do: Enum.filter(values, &apply(module, :"fits_#{index}", [&1]))

      covered =
        for {_arm, index} <- numbered,
            {{_pattern, ""}, above} <- Enum.take(numbered, index),
            Enum.at(fitting, index) -- Enum.at(fitting, above) == [],
            uniq: true,
            do: index

      assert Enum.sort(warned) == covered, "#{name}: #{inspect(in_lines)}"
    end
  end
end
