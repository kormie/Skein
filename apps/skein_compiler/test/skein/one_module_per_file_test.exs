defmodule Skein.OneModulePerFileTest do
  @moduledoc """
  A file holds one module or one agent. The compiler reads the whole file, so
  whatever comes after that is an error, and never left out without a word.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  @examples Path.wildcard(Path.expand("../../../../examples/**/*.skein", __DIR__))

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  @agent "agent B { on start() -> { stop() } }"

  test "a second module needs a file of its own" do
    source = "module A { fn a() -> Int { 1 } }\n  module B { fn a() -> Int { nope } }"

    assert [%{code: "E0001"} = error] = errors(source)

    assert error.message ==
             "A file holds one module or one agent, and this one already has module 'A', " <>
               "so module 'B' needs a file of its own"

    assert %{line: 2, col: 3} = error.location
    assert error.span == %{start: %{line: 2, col: 3}, end: %{line: 2, col: 9}}
    assert error.fix_hint == "Move module 'B' to another file"
  end

  test "an agent after a module needs its own file, or belongs in the module" do
    assert [%{code: "E0001"} = error] = errors("module A { }\n" <> @agent)
    assert error.message =~ "already has module 'A', so agent 'B' needs a file of its own"
    assert error.fix_hint =~ "another file, or into module 'A'"
    assert error.location.line == 2
  end

  test "nor can anything follow an agent" do
    for second <- [@agent, "module B { }"] do
      assert [%{code: "E0001"} = error] =
               errors("agent A { on start() -> { stop() } }\n" <> second)

      assert error.message =~ ~r/already has agent 'A', so \w+ 'B' needs a file of its own/
      assert error.fix_hint =~ ~r/another file\z/
    end
  end

  test "text after the last bracket is an error at its first token" do
    for {text, shown} <- [
          {"}} garbage ( [", "'}'"},
          {"fn b() -> Int { 1 }", "'fn'"},
          {"capability http.in", "'capability'"},
          {"module", "'module'"},
          {"x", "'x'"},
          {"&& true", "'&&'"},
          {"@min", "'@'"},
          {"42", "a number"},
          {"\"text\"", "a string"}
        ] do
      assert [%{code: "E0001"} = error] = errors("module A { }\n " <> text)
      assert error.message == "The file goes on with #{shown} after the end of module 'A'"
      assert %{line: 2, col: 2} = error.location
      assert error.fix_hint =~ "remove"
    end
  end

  test "what is wrong in the module comes first" do
    assert [%{location: %{line: 1}}] = errors("module A { fn }\nmodule B { }")
  end

  test "no example relies on text that the compiler left out" do
    assert length(@examples) > 10
    for file <- @examples, do: assert({file, errors(File.read!(file))} == {file, []})
  end

  # Pieces of Skein, whole declarations, and characters that Skein does not have
  defp text do
    gen all(
          parts <-
            list_of(
              one_of([
                member_of(~w(module agent fn } { [ \( type A b 1 "s" -> , . enum on # ; $)),
                constant("module B { }"),
                constant(@agent),
                string(:printable, max_length: 8),
                constant("-- a comment\n"),
                member_of([" ", "\n", "\t", "\r\n"])
              ]),
              max_length: 6
            )
        ) do
      Enum.join(parts, " ")
    end
  end

  # As the lexer reads it: `--` starts a comment, but not inside a string.
  defp only_comments_and_space?(text) do
    text
    |> String.split(["\r\n", "\n", "\r"])
    |> Enum.all?(&(&1 =~ ~r/\A[ \t]*(--.*)?\z/su))
  end

  property "after an example, only a comment or white space is no error" do
    check all(file <- member_of(@examples), text <- text(), max_runs: 150) do
      found = errors(File.read!(file) <> "\n" <> text)

      if only_comments_and_space?(text),
        do: assert(found == []),
        else: assert([%{code: _, message: _} | _] = found, inspect(text))
    end
  end
end
