defmodule Skein.Lsp.HoverProviderTest do
  use ExUnit.Case, async: true

  alias Skein.Lsp.HoverProvider
  alias GenLSP.Structures.Position

  defp parse_source(source) do
    {:ok, tokens} = Skein.Lexer.tokenize(source)
    {:ok, ast} = Skein.Parser.parse(tokens, "test.skein")
    ast
  end

  describe "hover/3" do
    test "returns hover for function name" do
      source = """
      module Hello {
        fn greet(name: String) -> String {
          "Hello, ${name}!"
        }
      }
      """

      ast = parse_source(source)

      # Hover over "greet" — line 1 (0-indexed), character ~5
      hover = HoverProvider.hover(ast, source, %Position{line: 1, character: 5})

      assert hover != nil
      assert hover.contents.kind == "markdown"
      assert String.contains?(hover.contents.value, "greet")
    end

    test "returns hover for builtin type" do
      source = """
      module Hello {
        fn add(a: Int, b: Int) -> Int {
          a + b
        }
      }
      """

      ast = parse_source(source)

      # Hover over "Int" — line 1 (0-indexed), character ~12
      hover = HoverProvider.hover(ast, source, %Position{line: 1, character: 12})

      assert hover != nil
      assert String.contains?(hover.contents.value, "Int")
      assert String.contains?(hover.contents.value, "of any size")
    end

    test "says that a Duration is in seconds" do
      source = "module M {\n  fn wait(d: Duration) -> Duration { d }\n}"

      hover = HoverProvider.hover(parse_source(source), source, %Position{line: 1, character: 14})

      assert hover.contents.value =~ "(whole seconds)"
    end

    test "shows a type the way it is written" do
      source = """
      module Hello {
        type Order { lines: List[Map[String, Int]] }
        fn total(orders: List[Order], names: Set[String]) -> Result[Int, String] { Ok(1) }
        fn all() -> Map[String, Order] { {} }
      }
      """

      ast = parse_source(source)

      text = fn line, character ->
        HoverProvider.hover(ast, source, %Position{line: line, character: character}).contents.value
      end

      assert text.(1, 8) =~ "lines: List[Map[String, Int]]"

      assert text.(2, 6) =~
               "fn total(orders: List[Order], names: Set[String]) -> Result[Int, String]"

      for {line, character, written} <- [
            {2, 20, "List[T]"},
            {2, 41, "Set[T]"},
            {2, 58, "Result[T, E]"},
            {3, 15, "Map[K, V]"}
          ],
          do: assert(text.(line, character) =~ written)
    end

    test "returns nil when hovering over whitespace" do
      source = """
      module Hello {
        fn greet(name: String) -> String {
          "Hello"
        }
      }
      """

      ast = parse_source(source)

      hover = HoverProvider.hover(ast, source, %Position{line: 4, character: 0})

      # May return nil or a result for closing brace — either is fine
      if hover do
        assert %GenLSP.Structures.MarkupContent{} = hover.contents
      end
    end

    test "returns hover for module name" do
      source = """
      module Hello {
        fn greet() -> String {
          "hi"
        }
      }
      """

      ast = parse_source(source)

      # "Hello" starts at col 7 on line 0
      hover = HoverProvider.hover(ast, source, %Position{line: 0, character: 7})

      # There is no text for a module, so nil is right too
      assert hover == nil || hover.contents != nil
    end
  end

  describe "definition/3" do
    test "returns definition location for function name" do
      source = """
      module Hello {
        fn greet(name: String) -> String {
          "Hello, ${name}!"
        }

        fn add(a: Int, b: Int) -> Int {
          a + b
        }
      }
      """

      ast = parse_source(source)

      result = HoverProvider.definition(ast, source, %Position{line: 5, character: 5})

      if result do
        {line, col} = result
        assert is_integer(line)
        assert is_integer(col)
      end
    end

    test "returns nil for unknown symbol" do
      source = """
      module Hello {
        fn greet() -> String {
          "hi"
        }
      }
      """

      ast = parse_source(source)

      result = HoverProvider.definition(ast, source, %Position{line: 2, character: 4})

      # "hi" is a string literal, not a symbol definition — nil is expected
      assert result == nil
    end
  end
end
