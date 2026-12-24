defmodule Skein.EditorSnippetsTest do
  @moduledoc """
  A VS Code snippet writes code for people who do not know the syntax yet, so what it
  writes has to be right before they change anything.
  """
  use ExUnit.Case, async: true

  @snippets Path.expand("../../../../editors/vscode/snippets/skein.json", __DIR__)

  # Where a snippet can be used
  @places [
    "$",
    "module M { $ }",
    "agent A { $ }",
    "module M { fn it() -> Int { $ } }"
  ]

  test "every snippet is something that the parser reads, with its placeholders as they are" do
    for {name, %{"body" => body}} <- @snippets |> File.read!() |> Jason.decode!() do
      body = body |> List.wrap() |> Enum.join("\n")

      # An empty place for the cursor may still need a value, as in `let name = `
      sources =
        for cursor <- ["", "1"],
            place <- @places,
            do: String.replace(place, "$", expand(body, cursor))

      assert Enum.any?(sources, &parses?/1), "#{name}:\n#{expand(body, "")}"
    end
  end

  defp parses?(source) do
    {:ok, tokens} = Skein.Lexer.tokenize(source)
    match?({:ok, _program}, Skein.Parser.parse(tokens))
  end

  # `${1:name}` is a place with a text in it, `${1|a,b|}` one with a choice, and `$0` or
  # `${0}` the cursor. A place can be inside another one, so this goes from the inside out.
  defp expand(body, cursor) do
    expanded =
      body
      |> String.replace(~r/\$\{\d+\|([^,|]*)[^|]*\|\}/, "\\1")
      |> String.replace(~r/\$\{\d+:([^${}]*)\}/, "\\1")
      |> String.replace(~r/\$\{\d+\}|\$\d/, cursor)

    if expanded == body, do: body, else: expand(expanded, cursor)
  end
end
