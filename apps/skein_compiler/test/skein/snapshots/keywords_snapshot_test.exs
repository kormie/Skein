defmodule Skein.Snapshots.KeywordsSnapshotTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Compares the keywords with the snapshot `conformance/snapshots/keywords.json`, so that a
  change to them is made on purpose. A program can no longer use a word as a name once
  the word is reserved. A contextual keyword leaves the word free, so prefer that.

  The reserved words come from the lexer, and both lists are also in spec §2.3. The
  test fails when one of the three places is changed alone.
  """

  @snapshot Path.expand("../../../../../conformance/snapshots/keywords.json", __DIR__)
  @spec_path Path.expand("../../../../../docs/SKEIN_SPEC.md", __DIR__)

  defp snapshot, do: @snapshot |> File.read!() |> Jason.decode!()

  # The first code block of §2.3 has the reserved words, the second the contextual ones
  defp spec_keyword_blocks do
    spec = File.read!(@spec_path)
    [_, section] = String.split(spec, "### 2.3 Keywords", parts: 2)
    [section, _] = String.split(section, "### 2.4", parts: 2)

    Regex.scan(~r/```\n(.*?)```/s, section, capture: :all_but_first)
    |> Enum.map(fn [block] -> block |> String.split() |> Enum.sort() end)
  end

  test "the reserved words of the lexer match the snapshot" do
    assert Skein.Lexer.keywords() == snapshot()["reserved"],
           "the reserved words differ from conformance/snapshots/keywords.json. A program " <>
             "that uses a new reserved word as a name stops compiling, so prefer a " <>
             "contextual keyword"
  end

  test "the reserved and contextual words in spec §2.3 match the snapshot" do
    assert [spec_reserved, spec_contextual] = spec_keyword_blocks()
    assert spec_reserved == snapshot()["reserved"]
    assert spec_contextual == snapshot()["contextual"]
  end

  test "every reserved word lexes as a keyword token, never an identifier" do
    for word <- snapshot()["reserved"] do
      {:ok, tokens} = Skein.Lexer.tokenize(word)

      refute match?([{:ident, _, _} | _], tokens),
             "#{word} is in the list of reserved words, but it is lexed as an identifier"
    end
  end

  test "every contextual keyword lexes as an ordinary identifier" do
    positional = ["contextual", "strategy_values", "restart_policies"]

    for word <- Enum.flat_map(positional, &snapshot()[&1]) do
      {:ok, tokens} = Skein.Lexer.tokenize(word)

      assert match?([{:ident, _, ^word} | _], tokens),
             "#{word} is in a list of words that are not reserved, but it is not lexed " <>
               "as an identifier"
    end
  end

  test "a contextual keyword can be the name of a binding" do
    for word <- ~w(input output state given expect) do
      source = """
      module M {
        fn f() -> Int {
          let #{word} = 1
          #{word}
        }
      }
      """

      {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
      assert errors == [], "`let #{word} = 1` does not compile: #{inspect(errors)}"
    end
  end
end
