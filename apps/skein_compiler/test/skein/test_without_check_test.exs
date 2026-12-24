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
      # an Err may mean that there is nothing to read
      assert given.(~s|a: memory.put("k", "v")|) ==
               [{"W0001", "Nothing looks at the Result in 'a', which may be an Err"}]

      assert given.(~s|_a: memory.put("k", "v")|) == []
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
            # neither a Bool nor a Result
            ~s|memory.put("k", "v")!|,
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

  describe "a Result that nothing looks at" do
    # What gives a Result, and whether its Ok is a Bool.
    @results [
      {"one(1)", false},
      {"parsed(\"x\")", true},
      {"n() |> one()", false},
      {"n()\n    |> one()", false},
      {"one(\n    n()\n  )", false},
      {"Ok(1)", false},
      {"parsed(\"a) b\")", true},
      {"one(List.length([(1 + 2)]))", false},
      {"[1, 2] |> List.length() |> one()", false},
      {"holder().inside", false},
      {"Ok(one(1))!", false}
    ]

    defp unlooked(statements, test) do
      source =
        @module
        |> String.replace(
          "BODY",
          "type Holder { inside: Result[Int, String] } " <>
            "fn holder() -> Holder { Holder { inside: one(n()) } } #{test}"
        )
        |> String.replace("BODY", statements)

      {source, errors(source)}
    end

    test "is an error in every kind of test, wherever it stands, with an exact fix" do
      for test <- @tests,
          {text, bool?} <- @results,
          {before, rest} <- [
            {"", ""},
            {"assert 1 == 1 ", ""},
            {"let x = 1\n", "\n assert x == 1"},
            {"match n() { 1 -> ", " _ -> assert false }"},
            {"let y = match n() { x -> { ", " x } } assert y == 1"}
          ] do
        {source, errors} = unlooked(before <> text <> rest, test)
        assert [%{code: "E0053", fix_hint: hint} = error] = errors, source
        assert error.message =~ "Nothing looks at this Result"
        assert hint =~ "'!'" and hint =~ "'let _ = '"

        assert {:ok, fixed} = Edit.apply_fix(source, error)

        assert fixed ==
                 String.replace(source, before <> text <> rest, before <> text <> "!" <> rest)

        # What is in the Ok can be a Bool, which has to be checked as well.
        if bool? do
          assert [%{code: "E0053"} = error] = errors(fixed)
          assert {:ok, fixed} = Edit.apply_fix(fixed, error)
          assert fixed =~ before <> "assert " <> text <> "!" <> rest
          assert errors(fixed) == []
        else
          assert errors(fixed) == [], fixed
        end
      end
    end

    test "is an error although an effect gave it" do
      {source, errors} = unlooked(~s|memory.put("k", "v")|, Enum.at(@tests, 1))
      assert [%{code: "E0053"} = error] = errors

      assert {:ok, fixed} = Edit.apply_fix(source, error)
      assert fixed =~ ~s|{ memory.put("k", "v")! }|
      assert errors(fixed) == []
    end

    test "in brackets gets the sign inside them, where it means the same" do
      for {text, fixed_text} <- [
            {"(one(1))", "(one(1)!)"},
            {"(n() |> one())", "(n() |> one()!)"}
          ] do
        {source, [%{code: "E0053"} = error]} = unlooked(text, hd(@tests))
        assert {:ok, fixed} = Edit.apply_fix(source, error)
        assert fixed == String.replace(source, "{ #{text} }", "{ #{fixed_text} }")
        assert errors(fixed) == []
      end
    end

    test "is one error, also from llm.json, which gets a warning in a function" do
      source = """
      module M {
        capability model("anthropic", "m")
        type P { x: Int }
        fn ask() -> Int { llm.json[P]("m", "a", "b") 1 }
        scenario "s" { expect { llm.json[P]("m", "a", "b") assert ask() == 1 } }
      }
      """

      {:ok, %{errors: errors, warnings: warnings}} = Compiler.check_string(source)
      assert [%{code: "E0053", location: %{line: 5}}] = errors
      assert [%{code: "W0001", location: %{line: 4}}] = warnings
    end

    test "is fine if something looks at it, or if the test says that nothing does" do
      for text <- [
            "one(1)!",
            "assert one(1) == Ok(1)",
            "assert Result.is_err(one(2))",
            "let r = one(1) assert r == Ok(1)",
            "let _ = one(2)",
            "let r = match n() { x -> one(x) } assert r == Ok(1)",
            "match one(1) { Ok(x) -> assert x == 1 Err(_) -> assert false }"
          ] do
        assert {_, []} = unlooked(text, hd(@tests)), text
      end
    end

    test "in given gets a warning with an exact fix" do
      source = """
      module M {
        capability memory.kv("n")
        scenario "s" {
          given {
            a: memory.put("k", "a) b")
          }
          expect { assert memory.get("k")! == "a) b" }
        }
      }
      """

      assert {:ok, %{errors: [], warnings: [%{code: "W0001"} = warning]}} =
               Compiler.check_string(source)

      assert {:ok, fixed} = Edit.apply_fix(source, warning)
      assert fixed == String.replace(source, ~s|"a) b")\n|, ~s|"a) b")!\n|)
      assert {:ok, %{errors: [], warnings: []}} = Compiler.check_string(fixed)
    end

    # The parser takes no `!` after the `}` of a match, unless the match is in brackets.
    test "from a match gets the sign after the value of each arm" do
      matched = fn arm -> "match n() { 1 -> #{arm.(1)} _ -> #{arm.(2)} }" end

      for {code, test, arm} <- [
            {"W0001", ~s|scenario "s" { given { a: VALUE } expect { assert n() == 1 } }|,
             &~s|memory.put("k", "#{&1}")|},
            {"E0020", ~s|test "t" { assert (VALUE) }|, &~s|parsed("#{&1}")|}
          ] do
        check = fn value ->
          {:ok, %{errors: errors, warnings: warnings}} =
            Compiler.check_string("""
            module M {
              capability memory.kv("n")
              fn n() -> Int { 1 }
              fn parsed(text: String) -> Result[Bool, String] { Ok(text == "1") }
              #{String.replace(test, "VALUE", value)}
              scenario "writes" { expect { memory.put("k", "v")! } }
            }
            """)

          errors ++ warnings
        end

        assert [%{code: ^code, fix_code: nil, edit_kind: nil, fix_hint: hint}] =
                 check.(matched.(arm))

        assert hint =~ "Write '!' after the value of each arm, "
        assert check.(matched.(&(arm.(&1) <> "!"))) == []
      end
    end

    test "from a block gets the sign after its last value" do
      source = """
      module M {
        capability memory.kv("n")
        scenario "s" {
          given { a: { let k = "k" memory.put(k, "v") } }
          expect { assert memory.get("k")! == "v" }
        }
      }
      """

      assert {:ok, %{errors: [], warnings: [%{code: "W0001"} = warning]}} =
               Compiler.check_string(source)

      assert {:ok, fixed} = Edit.apply_fix(source, warning)
      assert fixed == String.replace(source, ~s|"v") }|, ~s|"v")! }|)
      assert {:ok, %{errors: [], warnings: []}} = Compiler.check_string(fixed)
    end

    # An argument of `one` can hold brackets, strings with brackets, and calls.
    defp int do
      tree(member_of(["1", "n()", "p().x", ~s|String.length("a) (b")|]), fn int ->
        one_of([
          map(int, &"(#{&1})"),
          map(int, &"Result.unwrap(one(#{&1}), 0)"),
          map({int, int}, fn {left, right} -> "List.length([#{left}, #{right}])" end),
          map({int, int}, fn {left, right} -> "#{left} +\n #{right}" end)
        ])
      end)
    end

    property "gets the sign at its end" do
      check all(
              int <- int(),
              text <- member_of(["one(#{int})", "#{int} |> one()", "(one(#{int}))"]),
              rest <- member_of(["", "\n assert n() == 1"])
            ) do
        {source, errors} = unlooked("\n #{text}#{rest}", hd(@tests))
        assert [%{code: "E0053"} = error] = errors, source
        assert {:ok, fixed} = Edit.apply_fix(source, error)
        # One character more, and nothing left to say
        assert String.length(fixed) == String.length(source) + 1
        assert errors(fixed) == [], fixed
      end
    end
  end

  describe "an assert of a value that is no Bool" do
    test "is an error with the type in it" do
      for {text, type, hint} <- [
            {"n()", "Int", "assert ... == ..."},
            {~s|"text"|, "String", "assert ... == ..."},
            {"p()", "P", "assert ... == ..."},
            {"[1]", "List[Int]", "assert ... == ..."},
            {"one(1)", "Result[Int, String]", "assert ... == Ok(...)"},
            {"List.first([1])", "Option[Int]", "Some(value)"},
            {"List.first([true])", "Option[Bool]", "Option.is_some"}
          ],
          test <- @tests do
        {source, errors} = unchecked("assert #{text}", test)
        assert [%{code: "E0020", edit_kind: nil} = error] = errors, source
        assert error.message == "'assert' needs a Bool, got #{type}"
        assert error.fix_hint =~ hint
      end
    end

    test "is an error in a function too" do
      assert [%{code: "E0020", message: "'assert' needs a Bool, got Int"}] =
               errors(~s|module M { fn f(x: Int) -> Int { assert x x } }|)
    end

    test "gets the sign that takes the Bool out of a Result" do
      for text <- ["parsed(\"x\")", "\"x\" |> parsed()", "(parsed(\"x\"))"] do
        {source, [%{code: "E0020"} = error]} = unchecked("assert #{text}", hd(@tests))
        assert error.fix_hint =~ "'!'"
        assert {:ok, fixed} = Edit.apply_fix(source, error)
        assert String.length(fixed) == String.length(source) + 1
        assert errors(fixed) == []
      end
    end

    test "is fine for a value whose type nobody knows" do
      source = """
      module M {
        capability http.out("a.test")
        scenario "s" {
          capability http.out("a.test") {
            implement(req: HttpRequest) -> Result[HttpResponse, HttpError] {
              Ok(HttpResponse { status: 200, body: { ok: true }, headers: {} })
            }
          }
          expect {
            assert http.get("https://a.test/")!.body.ok
          }
        }
      }
      """

      assert errors(source) == []
    end
  end
end
