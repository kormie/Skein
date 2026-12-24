defmodule Skein.TestWithoutCheckTest do
  @moduledoc """
  A test that checks nothing passes whatever the program does. What looks like a
  check and is none is therefore an error.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Error.Edit

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  describe "the blocks of a scenario" do
    test "a second expect is an error: the first was thrown away" do
      assert [%{code: "E0001"} = error] =
               errors(
                 ~s|module M { scenario "s" { expect { assert 1 == 2 } expect { assert 1 == 1 } } }|
               )

      assert error.message =~ "second 'expect'"
      assert error.fix_hint =~ "one"
    end

    test "a scenario without expect is an error, not a crash" do
      for text <- ["", "given { n: 1 }", "capability uuid"] do
        assert [%{code: "E0001"} = error] = errors(~s|module M { scenario "s" { #{text} } }|)
        assert error.message =~ "'expect'"
        assert error.fix_code == "expect { assert ... }"
      end
    end
  end

  describe "a value that nothing uses" do
    defp warnings(source) do
      {:ok, %{errors: [], warnings: warnings}} = Compiler.check_string(source)
      Enum.map(warnings, &{&1.code, &1.message})
    end

    test "gets a warning in every kind of test, as in a function" do
      for test <- [
            ~s|test "t" { BODY }|,
            ~s|scenario "t" { expect { BODY } }|,
            ~s|golden "t" from trace "t.json" { BODY }|
          ] do
        source =
          "module M { #{String.replace(test, "BODY", "let a = 1 let b = 2 assert b == 2")} }"

        assert [{"W0001", "Unused binding 'a'"}] = warnings(source)
        assert warnings(String.replace(source, "let a", "let _a")) == []
      end
    end

    test "gets a warning in given, unless it is there for what it does" do
      given = fn values ->
        warnings("""
        module M {
          capability memory.kv("n")
          fn saved(key: String) -> Bool { Result.is_ok(memory.put(key, "v")) }
          fn n() -> Int { 1 }
          scenario "s" {
            given { #{values} }
            expect { assert memory.get("k")! == "v" }
          }
        }
        """)
      end

      assert given.("a: 1") == [{"W0001", "Unused binding 'a'"}]
      assert given.("a: n()") == [{"W0001", "Unused binding 'a'"}]
      assert given.("_a: 1") == []
      # writes what the test then reads
      assert given.(~s|a: memory.put("k", "v")!|) == []
      assert given.(~s|a: saved("k")|) == []
      # used by the next value
      assert given.(~s|key: "k" done: saved(key)|) == []
      assert given.(~s|key: "k" done: saved("${key}")|) == []
    end
  end

  test "a value in the name of a test is an error: it was left out" do
    for {test, rest} <- [
          {"test", "{ assert 1 == 1 }"},
          {"scenario", "{ given { n: 1 } expect { assert n == 1 } }"},
          {"golden", ~s|from trace "t.json" { assert 1 == 1 }|}
        ] do
      assert [%{code: "E0001"} = error] = errors(~s|module M { #{test} "case ${n}" #{rest} }|)
      assert error.message =~ "The name of a test is a fixed text"
      assert error.fix_hint =~ "\\$"
      assert errors(~s|module M { #{test} "case \\${n}" #{rest} }|) == []
    end
  end

  describe "a Bool that nothing checks" do
    @module """
    module M {
      capability memory.kv("n")
      type P { x: Int ok: Bool }
      fn n() -> Int { 1 }
      fn p() -> P { P { x: 1, ok: true } }
      fn even(x: Int) -> Bool { x == 2 }
      fn both() -> Bool { even(1) && even(2) }
      fn saved(key: String) -> Bool { Result.is_ok(memory.put(key, "v")) }
      fn must(x: Bool) -> Bool { assert x true }
      fn down(x: Int) -> Bool { match x { 1 -> must(true) 0 -> assert false _ -> { let y = x - 1 down(y) } } }
      fn asserts_and_compares(x: Int) -> Bool { assert x > 0 x == 1 }
      fn one(x: Int) -> Result[Int, String] { match x { 1 -> Ok(x) _ -> Err("none") } }
      fn parsed(text: String) -> Result[Bool, String] { Ok(text == "true") }
      BODY
    }
    """

    @tests [
      ~s|test "t" { BODY }|,
      ~s|scenario "t" { given { given_ok: true name: "x" } expect { BODY } }|,
      ~s|golden "t" from trace "t.json" { BODY }|
    ]

    defp unchecked(statements, test) do
      source = @module |> String.replace("BODY", test) |> String.replace("BODY", statements)
      {source, errors(source)}
    end

    test "is an error in every kind of test, wherever it stands" do
      for test <- @tests,
          text <- [
            "n() == 1",
            "even(1)",
            "both()",
            "p().ok",
            "Result.is_ok(parsed(\"x\"))",
            "n() |> even()",
            "true",
            # fails if there is no value, but not if the value is false
            "parsed(\"x\")!",
            # its assert is about something else than its value
            "asserts_and_compares(2)"
          ],
          {before, rest} <- [
            {"", ""},
            {"assert 1 == 1 ", ""},
            {"let x = 1\n", "\n assert x == 1"}
          ] do
        {source, errors} = unchecked(before <> text <> rest, test)
        assert [%{code: "E0053"} = error] = errors, source

        assert {:ok, fixed} = Edit.apply_fix(source, error)
        assert fixed =~ before <> "assert " <> text
        assert errors(fixed) == []
      end
    end

    test "is an error in the arms of a match, each on its own" do
      for test <- @tests,
          {statement, unchecked} <- [
            {"match one(1) { Ok(x) -> #x == 2 Err(_) -> assert false }", 1},
            {"match one(1) { Ok(x) -> { let y = x + 1 #y == 1 } Err(_) -> assert false }", 1},
            {"match one(1) { Ok(x) -> { #x == 2 assert true } Err(_) -> assert false }", 1},
            {"match one(1) { Ok(x) if x > 0 -> #even(x) _ -> #false }", 2},
            {"match one(1) { Ok(x) -> match x { 1 -> #x == 2 _ -> assert false } Err(_) -> assert true }",
             1},
            # The value of the match is used, and what comes before it is not
            {"let z = match one(1) { Ok(x) -> { #x == 2 x } Err(_) -> 0 } assert z == 1", 1},
            {"match one(1) { Ok(x) -> { #x == 2 x } Err(_) -> 0 }", 1},
            {"assert List.length([match n() { x -> { #x == 2 x } }]) == 1", 1},
            {"let z = down(match n() { x -> { #x == 2 x } }) assert z", 1}
          ] do
        {source, errors} = unchecked(String.replace(statement, "#", ""), test)
        assert Enum.map(errors, & &1.code) == List.duplicate("E0053", unchecked), source

        fixed =
          Enum.reduce(Enum.reverse(errors), source, fn error, source ->
            assert {:ok, fixed} = Edit.apply_fix(source, error)
            fixed
          end)

        assert fixed =~ String.replace(statement, "#", "assert ")
        assert errors(fixed) == []
      end
    end

    test "is no error if the value of the match is used" do
      for text <- [
            "let yes = match one(1) { Ok(x) -> x == 1 Err(_) -> false } assert yes",
            "let yes = match one(1) { Ok(x) -> { let y = x y == 1 } Err(_) -> false } assert yes"
          ] do
        assert {_, []} = unchecked(text, hd(@tests)), text
      end
    end

    test "is an error although an effect gave it" do
      for text <- [
            # writes to memory
            ~s|saved("k")|,
            ~s|"k" \|> saved()|,
            ~s|Result.is_ok(memory.get("k"))|,
            ~s|Result.is_ok(memory.get("k")) == true|
          ] do
        assert {_, [%{code: "E0053"}]} = unchecked(text, Enum.at(@tests, 1)), text
      end
    end

    test "can use what is bound before it" do
      {_, errors} = unchecked("given_ok", Enum.at(@tests, 1))
      assert [%{code: "E0053"}] = errors
      {_, errors} = unchecked("let yes = even(2) yes", hd(@tests))
      assert [%{code: "E0053"}] = errors
    end

    test "is fine from a function that ends in true, after asserts of its own" do
      scenario = Enum.at(@tests, 1)

      for text <- [
            "must(true)",
            "down(3)",
            "n() |> down()",
            "match n() { 1 -> must(true) _ -> assert false }",
            "match n() { x -> assert x == 1 }",
            "let _ = even(1)",
            # not a Bool
            ~s|memory.put("k", "v")!|,
            "parsed(\"x\")",
            "n()",
            "p()"
          ] do
        assert {_, []} = unchecked(text, scenario), text
      end
    end

    # Expressions with their first sign at every kind of node.
    defp expression do
      operand =
        member_of(
          ["1", "-1", "n()", "p().x", "List.length([1, 2])", "(1 + 2)"] ++
            [~s|String.length("a")|, ~s|String.length("${name}")|]
        )

      comparison =
        gen all(left <- operand, right <- operand, sign <- member_of(~w(== != < > <= >=))) do
          "#{left} #{sign} #{right}"
        end

      condition =
        one_of([
          comparison,
          map(comparison, &"!(#{&1})"),
          map(comparison, &"(#{&1})"),
          member_of([
            "p().ok",
            "!p().ok",
            "even(1)",
            "true",
            ~s|"${name}" == "b"|,
            "[1] == [n()]"
          ])
        ])

      gen all(
            conditions <- list_of(condition, min_length: 1, max_length: 3),
            signs <- list_of(member_of([" && ", " \n|| "]), length: 2)
          ) do
        conditions |> Enum.zip_with(["" | signs], &(&2 <> &1)) |> Enum.join()
      end
    end

    property "has an exact fix, unless it starts with a bracket" do
      check all(text <- expression()) do
        {source, errors} = unchecked("\n  #{text}", Enum.at(@tests, 1))
        assert [%{code: "E0053"} = error] = errors, source

        if String.starts_with?(text, "(") do
          assert Edit.apply_fix(source, error) == :not_applicable
        else
          assert {:ok, fixed} = Edit.apply_fix(source, error)
          assert fixed == String.replace(source, "\n  " <> text, "\n  assert " <> text)
          assert errors(fixed) == []
        end
      end
    end
  end
end
