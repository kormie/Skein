defmodule Skein.EditorGrammarTest do
  @moduledoc """
  Keeps the VS Code grammar honest about the language.

  The grammar is a hand-written JSON file, and the docs site uses it too. When
  it colours a word that Skein does not have, readers take that word for a
  feature. These tests compare its word lists with the lexer, the contextual
  keyword list and the effect registry.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @grammar Path.join(@root, "editors/vscode/skein.tmLanguage.json")
  @keywords Path.join(@root, "conformance/freeze/keywords.json")

  test "every highlighted keyword is a keyword of the language" do
    language = MapSet.new(reserved_words() ++ contextual_words())

    highlighted =
      words_in_rule("keyword.control.skein") ++ words_in_rule("keyword.declaration.skein")

    assert highlighted != []
    assert Enum.reject(highlighted, &(&1 in language)) == []
  end

  test "every reserved word is highlighted by some rule" do
    known = grammar() |> regexes() |> Enum.flat_map(&words/1) |> MapSet.new()

    assert Enum.reject(reserved_words(), &(&1 in known)) == []
  end

  test "the highlighted effect namespaces are exactly the ones the language has" do
    [rule] =
      Enum.filter(
        grammar()["repository"]["function-call"]["patterns"],
        &(get_in(&1, ["captures", "1", "name"]) == "support.class.effect.skein")
      )

    effects = Map.keys(Skein.EffectABI.effect_methods())

    assert Enum.sort(alternatives(rule["match"])) == Enum.sort(Enum.uniq(["store" | effects]))
  end

  defp grammar, do: @grammar |> File.read!() |> Jason.decode!()

  defp reserved_words, do: Enum.map(Skein.Lexer.keywords(), &to_string/1)

  defp contextual_words do
    @keywords |> File.read!() |> Jason.decode!() |> Map.fetch!("contextual")
  end

  defp words_in_rule(name) do
    grammar()["repository"]["keyword"]["patterns"]
    |> Enum.filter(&(&1["name"] == name))
    |> Enum.flat_map(&alternatives(&1["match"]))
  end

  # The words of the first group: `\b(match|emit)\b` gives ["match", "emit"].
  defp alternatives(regex) do
    [_, group] = Regex.run(~r/\(([^()]*)\)/, regex)
    String.split(group, "|")
  end

  defp words(regex), do: ~r/[a-z_]{2,}/ |> Regex.scan(regex) |> List.flatten()

  defp regexes(%{} = node) do
    own = for key <- ["match", "begin", "end"], is_binary(node[key]), do: node[key]
    own ++ Enum.flat_map(Map.values(node), &regexes/1)
  end

  defp regexes(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &regexes/1)
  defp regexes(_other), do: []
end
