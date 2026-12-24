defmodule Skein.EditorGrammarTest do
  @moduledoc """
  Keeps the VS Code grammar honest about the language.

  The grammar is a hand-written JSON file, and the docs site uses it too. When
  it colours a word that Skein does not have, readers take that word for a
  feature. These tests compare its word lists, operators and escapes with the
  lexer, the contextual keyword list and the list of effects.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @grammar Path.join(@root, "editors/vscode/skein.tmLanguage.json")
  @keywords Path.join(@root, "conformance/snapshots/keywords.json")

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

  test "a reserved word before a ':' has the colour of a name" do
    patterns = Enum.map(grammar()["patterns"], & &1["include"])
    rule = Enum.find_index(patterns, &(&1 == "#field-name"))

    # The first rule that matches wins
    for other <- ["#constant", "#keyword", "#identifier"],
        do: assert(rule < Enum.find_index(patterns, &(&1 == other)))

    %{"name" => "variable.other.skein", "match" => regex} = grammar()["repository"]["field-name"]

    for word <- reserved_words() do
      assert highlighted([regex], "#{word}: Int") == word
      assert highlighted([regex], "#{word} Name") == nil
    end

    for text <- ["description: \"a\"", "strategy: one_for_one", "max_restarts: 1 per 5 s"],
        do: assert(highlighted([regex], text) == nil)
  end

  test "the highlighted effect namespaces are exactly the ones the language has" do
    highlighted = Enum.flat_map(effect_rules(), &alternatives(&1["match"]))
    effects = Map.keys(Skein.EffectABI.effect_methods())

    assert Enum.sort(highlighted) == Enum.sort(Enum.uniq(["store" | effects]))
  end

  test "the methods of a store table are highlighted, and so is its capability" do
    for {code, colours} <- [
          {"store.users.get(id)", ["store", "users", "get"]},
          {~s|store.table("users", User)|, ["store", "table"]},
          {"memory.get(key)", ["memory", "get"]},
          {"llm.json[Person](", ["llm", "json"]}
        ] do
      assert [_ | names] =
               Enum.find_value(effect_rules(), &Regex.run(Regex.compile!(&1["match"]), code))

      assert Enum.reject(names, &(&1 == "")) == colours
    end
  end

  test "the highlighted operators are exactly the ones the language has" do
    symbols = String.graphemes("!#$%&'()*+,-./:;<=>?@[]^`{|}~")
    # The grammar has other rules for these, or leaves them alone. The lexer reads a
    # single `|`, but nothing in the language is written with it.
    not_operators = String.graphemes("(){}[],.:@&|")

    operators =
      for %{"match" => regex} <- grammar()["repository"]["operator"]["patterns"], do: regex

    for first <- symbols, second <- ["" | symbols], text = first <> second do
      highlighted? = highlighted(operators, text) == text

      operator? =
        match?({:ok, [_token, {:eof, _}]}, Skein.Lexer.tokenize(text)) and
          text not in not_operators

      assert {text, highlighted?} == {text, operator?}
    end
  end

  test "the highlighted escapes are exactly the ones the language has" do
    [regex] =
      for %{"name" => "constant.character.escape.skein", "match" => regex} <-
            grammar()["repository"]["string"]["patterns"],
          do: regex

    for character <- ?\s..?~, escape = <<?\\, character>> do
      # An escape stands for one character, and any other pair for itself
      escape? =
        match?(
          {:ok, [{:string, _, [literal: <<_>>]}, {:eof, _}]},
          Skein.Lexer.tokenize(~s|"#{escape}"|)
        )

      assert {escape, highlighted([regex], escape) == escape} == {escape, escape?}
    end
  end

  defp effect_rules do
    Enum.filter(
      grammar()["repository"]["function-call"]["patterns"],
      &(get_in(&1, ["captures", "1", "name"]) == "support.class.effect.skein")
    )
  end

  # What the first of the rules that applies to the start of the text colours.
  defp highlighted(regexes, text) do
    Enum.find_value(regexes, fn regex ->
      case Regex.run(~r/\A(?:#{regex})/, text) do
        [match | _] -> match
        nil -> nil
      end
    end)
  end

  defp grammar, do: @grammar |> File.read!() |> Jason.decode!()

  defp reserved_words, do: Skein.Lexer.keywords()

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
