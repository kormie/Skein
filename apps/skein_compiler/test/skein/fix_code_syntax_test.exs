defmodule Skein.FixCodeSyntaxTest do
  @moduledoc """
  `fix_code` is Skein. People and agents paste it into a program, so it must at
  least consist of words and signs that Skein has: no comments in the style of
  another language, no types that cannot be written down.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error.Edit
  alias Skein.Lexer

  @root Path.expand("../../../..", __DIR__)

  defp sources(pattern),
    do: @root |> Path.join(pattern) |> Path.wildcard() |> Enum.map(&File.read!/1)

  defp real_programs do
    sources("examples/**/*.skein") ++
      sources("conformance/dogfood/**/*.skein") ++
      sources("apps/skein_compiler/test/skein/conformance/positive/*.skein")
  end

  # Skein tokens, in an order that some program can have. To the lexer `//` is two
  # divisions, and `<unknown>`, how a message writes a type that the compiler does
  # not know, is a comparison.
  defp skein?(text) do
    case Lexer.tokenize(text) do
      {:ok, tokens} ->
        kinds = Enum.map(tokens, &elem(&1, 0))

        :pipe_single not in kinds and
          Enum.all?([[:slash, :slash], [:slash, :star], [:lt, :ident, :gt]], fn never ->
            never not in Enum.chunk_every(kinds, length(never), 1, :discard)
          end)

      {:error, _} ->
        false
    end
  end

  # The template of a scenario envelope, once in a scenario, is what is asked for.
  # This scenario only makes no call that it could be for (E0052).
  defp envelope?(text) do
    {:ok, %{errors: errors}} =
      Skein.Compiler.check_string(
        ~s|module M { scenario "s" { #{text} expect { assert 1 == 1 } } }|
      )

    Enum.all?(errors, &(&1.code == "E0052"))
  end

  # Checks each fix for this program and returns how many there were.
  defp check_fixes(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)

    for %{fix_code: fix_code} = error when is_binary(fix_code) <- errors ++ warnings do
      case Edit.apply_fix(source, error, allow: :rules) do
        # An edit makes sense in its place only, so look at the program after it.
        # When this program has more mistakes of this kind, it needs more edits.
        {:ok, fixed} ->
          if match?({:ok, _}, Lexer.tokenize(source)),
            do: assert({:ok, _} = Lexer.tokenize(fixed), fixed)

        :not_applicable ->
          assert skein?(fix_code), "#{error.code}: #{fix_code}\n#{source}"
          if error.code == "E0028", do: assert(envelope?(fix_code), fix_code)
      end
    end
    |> length()
  end

  test "every fix for the rejected programs is Skein" do
    programs = sources("apps/skein_compiler/test/skein/conformance/negative/*.skein")
    assert programs |> Enum.map(&check_fixes/1) |> Enum.sum() > 40
  end

  # The words and signs of a program, each with the text that follows it.
  defp pieces(source),
    do: Regex.scan(~r/(?:\w+|"[^"\n]*"|[^\w\s"])\s*/u, source) |> List.flatten()

  property "every fix for a program with a slip in it is Skein" do
    programs = Enum.map(real_programs(), &pieces/1)

    check all(
            pieces <- member_of(programs),
            at <- integer(0..(length(pieces) - 1)),
            slip <-
              one_of([
                constant([]),
                member_of(
                  Enum.map(["x", "Foo", "42", ~s|"text"|, "{", ")", "->", "="], &[&1 <> " "])
                ),
                map(integer(0..(length(pieces) - 1)), &[Enum.at(pieces, &1)])
              ]),
            max_runs: 400
          ) do
      pieces |> List.replace_at(at, slip) |> Enum.join() |> check_fixes()
    end
  end

  test "a scenario envelope that lacks something is told what, in Skein" do
    whole = "capability tool.use(A.B) {\n  -- the effects that this tool uses\n}"

    for {capability, call, missing} <- [
          {~s|http.out("api.example")|, ~s|http.get("https://api.example/")|,
           ~s|capability http.out("api.example")|},
          {~s|model("anthropic", "claude")|, ~s|llm.chat("claude", "a", "b")|,
           ~s|capability model("anthropic", "claude")|},
          {"uuid", "uuid.new()", "capability uuid"}
        ],
        {envelope, fix} <- [{"", whole}, {"capability tool.use(A.B) { }", missing}] do
      source = """
      module M {
        capability #{capability}
        tool A.B { input { a: Int } output { y: Int } implement { let _x = #{call} Ok({ y: 1 }) } }
        scenario "s" { #{envelope} expect { let _r = tool.call(A.B, { a: 1 }) assert 1 == 1 } }
      }
      """

      assert {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
      assert %{fix_code: ^fix} = Enum.find(errors, &(&1.code == "E0028")), source
      check_fixes(source)
    end
  end

  # ------------------------------------------------------------------
  # The fixes that no program above asks for
  # ------------------------------------------------------------------

  # The texts written for `fix_code:` in this code. What is interpolated into
  # them is read as a name.
  defp written_fixes(code, file) do
    {_, texts} =
      code
      |> Code.string_to_quoted!(file: file)
      |> Macro.prewalk([], fn
        {:fix_code, value} = node, texts -> {node, texts(value) ++ texts}
        node, texts -> {node, texts}
      end)

    texts
  end

  defp texts(text) when is_binary(text), do: [text]

  defp texts({:<<>>, _, parts}),
    do: [Enum.map_join(parts, fn part -> if is_binary(part), do: part, else: "name" end)]

  defp texts({_, _, arguments}) when is_list(arguments), do: Enum.flat_map(arguments, &texts/1)
  defp texts({:do, value}), do: texts(value)
  defp texts({:else, value}), do: texts(value)
  defp texts(values) when is_list(values), do: Enum.flat_map(values, &texts/1)
  defp texts(_), do: []

  test "every fix written in the compiler is Skein" do
    fixes =
      for path <- Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex")),
          text <- written_fixes(File.read!(path), path),
          # The end of a string is not a token by itself
          text != "\"",
          do: text

    assert length(fixes) > 60
    for text <- fixes, do: assert(skein?(text), text)
  end
end
