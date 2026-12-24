defmodule Skein.UnterminatedStringTest do
  @moduledoc """
  A string without its closing quote.

  Such a string runs on to the opening quote of the next one. From there every
  quote pairs up with the wrong one, and the string that is still open at the end
  of the file is the last one, not the broken one. So the error has to look for
  the broken one, and its fix has to repair that.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error.Edit

  @root Path.expand("../../../..", __DIR__)

  defp unterminated(source) do
    assert {:error, [error]} = Skein.Lexer.tokenize(source)
    assert %{code: "E0002", message: "Unterminated string literal"} = error
    error
  end

  defp errors(source) do
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
    errors
  end

  # The place where the string starts that a `<<` in the source marks, and the source
  # without the mark.
  defp marked(source) do
    [before, text] = String.split(source, "<<")
    lines = String.split(before, "\n")
    {before <> text, {length(lines), String.length(List.last(lines)) + 1}}
  end

  # ------------------------------------------------------------------
  # The fix repairs the program
  # ------------------------------------------------------------------

  # Each lacks one quote, where the `|` is.
  @repaired [
    {"the last string of the file",
     """
     module M {
       fn f() -> String {
         <<"hello|
       }
     }
     """},
    {"a string with others after it",
     """
     module M {
       fn f() -> String {
         let _a = <<"hello|
         let _b = "it is"
         "late"
       }
     }
     """},
    {"a string that ends in a value",
     """
     module M {
       fn f(name: String) -> String {
         let greeting = <<"Hello ${name}|
         "${greeting}!"
       }
     }
     """},
    {"a string with quotes in it",
     """
     module M {
       fn f() -> String {
         <<"she said \\"hello\\" to me|
       }
     }
     """},
    {"a string with other letters",
     """
     module M {
       fn f() -> String {
         let _wide = "é, 日本"
         <<"naïve 日本|
       }
     }
     """},
    {"the description of a tool",
     """
     module M {
       tool A.B {
         description: <<"Says hello|
         input { name: String }
         output { text: String }
         implement { Ok({ text: "hello" }) }
       }
     }
     """}
  ]

  test "the quote goes at the end of the line where the string starts" do
    for {name, text} <- @repaired, line_end <- ["\n", "\r\n"] do
      {text, {line, col}} = text |> String.replace("\n", line_end) |> marked()
      error = unterminated(String.replace(text, "|", ""))

      assert %{location: %{line: ^line, col: ^col}, fix_changes: :code} = error, name

      assert {:ok, fixed} = Edit.apply_fix(String.replace(text, "|", ""), error), name
      assert fixed == String.replace(text, "|", "\""), name
      assert errors(fixed) == [], name
    end
  end

  test "in a capability it is a fix to the rules" do
    for source <- [
          """
          module M {
            capability http.out(
              "a.example"
              , "b.example|
            )
            fn f() -> String { "hello" }
          }
          """,
          """
          module M {
            scenario "s" {
              capability http.out(
                "a.example|
              )
              expect { assert "a" == "a" }
            }
          }
          """
        ] do
      broken = String.replace(source, "|", "")
      error = unterminated(broken)

      assert error.fix_changes == :rules
      assert Edit.apply_fix(broken, error) == {:refused, :rules}

      assert Edit.apply_fix(broken, error, allow: :rules) ==
               {:ok, String.replace(source, "|", "\"")}
    end
  end

  # ------------------------------------------------------------------
  # Where that is not known to be right, there is no fix
  # ------------------------------------------------------------------

  # The string starts at the `<<`.
  @not_repaired [
    {"the program does not parse with the quote there",
     ~S|module M { fn f() -> String { <<"oops } }|},
    {"the call is closed after the string",
     """
     module M {
       fn f() -> String {
         String.trim(<<"hello)
       }
     }
     """},
    {"a bracket that only the check of an annotation would miss",
     """
     module M {
       type Order {
         id: String @description(<<"The number of the order)
         note: String @description("What was asked for")
       }
     }
     """},
    {"the comma after the string would be in it",
     """
     module M {
       fn f() -> Map[String, String] {
         {
           name: <<"Ada,
           city: "London"
         }
       }
     }
     """},
    {"the comment after the string would be in it",
     """
     module M {
       fn f() -> String {
         <<"hello -- to all
       }
     }
     """},
    {"the code after the string would be in it",
     """
     module M {
       fn f(role: String, verified: Bool) -> Bool {
         role == <<"admin && verified
       }
     }
     """},
    {"the pipe after the string would be in it",
     """
     module M {
       fn f() -> String {
         <<" hello |> String.trim
       }
     }
     """},
    {"a bracket and a field after the string would be in it",
     """
     module M {
       type Order { id: String @description(<<"The number) note: String
       }
     }
     """},
    {"it can be the opening quote that is missing",
     """
     module M {
       fn f(name: String) -> String {
         let who = name<<"
         who
       }
     }
     """},
    {"it can be the other string of the line",
     """
     module M {
       fn f() -> List[String] {
         ["a", "b, "c<<",
          "d"]
       }
     }
     """},
    {"it can be a string that has more than one line",
     """
     module M {
       fn f() -> String {
         let _poem = <<"Roses are red,
           violets are blue"
         let _a = "hello
         "late"
       }
     }
     """},
    {"the lines end in a way that an edit cannot follow",
     "module M {\r  fn f() -> String {\r    <<\"hello\r  }\r}\r"}
  ]

  test "there is no fix where it could be wrong" do
    for {name, text} <- @not_repaired do
      {source, start} = marked(String.replace(text, "\\r", "\r"))
      error = unterminated(source)

      assert %{fix_code: nil, edit_kind: nil, fix_changes: nil} = error, name
      assert error.fix_hint =~ "Add a closing double quote", name

      if not String.contains?(source, "\r"),
        do: assert({error.location.line, error.location.col} == start, name)
    end
  end

  test "the hint says so when it may be another string" do
    {_name, text} =
      List.keyfind(@not_repaired, "it can be a string that has more than one line", 0)

    {source, _start} = marked(text)

    assert unterminated(source).fix_hint =~ "further down"
    refute unterminated("\"hello").fix_hint =~ "further down"
  end

  test "a missing quote is what is wrong, not the text of a later string" do
    {source, {line, col}} =
      marked("""
      module M {
        capability http.in
        handler http GET "/orders/:id" (req) -> {
          match req.params.id == <<"test {
            true -> respond.json(200, "ok")
            false -> respond.json(404, "Order ${req.params.id} not found")
          }
        }
      }
      """)

    assert [%{code: "E0002", location: %{line: ^line, col: ^col}, fix_code: nil}] = errors(source)
  end

  test "another error is reported when one quote is not all that is wrong" do
    for source <- [
          # No quote is missing
          "module M {\n  # a remark\n}",
          "module M {\n  # a remark\n  fn f() -> String { \"two\nlines\" }\n}",
          # A quote is missing, and that is not all
          "module M {\n  # a remark\n  fn f() -> String {\n    \"hello\n  }\n}"
        ] do
      assert [%{code: "E0001", message: "Unexpected character: #", location: %{line: 2}}] =
               errors(source)
    end
  end

  # Where the quotes of a program are, as offsets in bytes.
  defp quotes(source) do
    ~r/--[^\n]*|(")(?:[^"\\]|\\.)*(")/s
    |> Regex.scan(source, return: :index)
    |> Enum.flat_map(fn
      [_string, {opening, 1}, {closing, 1}] -> [opening, closing]
      [_comment] -> []
    end)
  end

  test "a real program that lacks any one quote has its error there, and the right fix or none" do
    results =
      for path <- Path.wildcard(Path.join(@root, "{examples,conformance}/**/*.skein")),
          source = File.read!(path),
          at <- quotes(source) do
        <<before::binary-size(at), ?", rest::binary>> = source
        broken = before <> rest
        line = length(String.split(before, "\n"))

        assert [error | _] = errors(broken)
        assert error.location.line == line, "#{path}:#{line} says line #{error.location.line}"

        case Edit.apply_fix(broken, error, allow: :rules) do
          {:ok, fixed} ->
            assert fixed == source, "#{path}:#{line}"
            :repaired

          _ ->
            :no_fix
        end
      end

    assert %{repaired: repaired, no_fix: _} = Enum.frequencies(results)
    assert repaired > 40
  end

  property "the error is where the first string starts that its line leaves open" do
    piece =
      member_of([
        "\"",
        "\"",
        "\\",
        "\\\"",
        "--",
        "-",
        "a",
        " ",
        ",",
        ")",
        "$",
        "é",
        "${a}",
        "\n",
        "\r\n",
        "\r"
      ])

    check all(pieces <- list_of(piece, max_length: 25), max_runs: 2000) do
      source = Enum.join(pieces)

      with {:error, [%{message: "Unterminated string literal"} = error]} <-
             Skein.Lexer.tokenize(source) do
        %{line: line, col: col} = error.location

        {above, [at | _]} =
          ~r/\r\n|\r|\n/ |> Regex.split(source) |> Enum.split(line - 1)

        {before, "\"" <> _ = open} = String.split_at(at, col - 1)

        assert {:ok, _} = Skein.Lexer.tokenize(Enum.join(above ++ [before], "\n"))
        assert %{line: 1, col: 1} = unterminated(open).location
      end
    end
  end
end
