defmodule Skein.Lsp.CompletionsTest do
  use ExUnit.Case, async: true

  alias Skein.Lsp.Completions

  alias GenLSP.Enumerations.CompletionItemKind
  alias GenLSP.Structures.Position

  # The words the parser knows only in certain places, such as `from` in a golden test.
  @contextual_words Path.expand("../../../../../conformance/snapshots/keywords.json", __DIR__)
                    |> File.read!()
                    |> Jason.decode!()
                    |> Map.fetch!("contextual")

  describe "complete/3" do
    test "every keyword it offers is a keyword of the language" do
      items = Completions.complete(nil, "", %Position{line: 0, character: 0})
      offered = for item <- items, item.kind == CompletionItemKind.keyword(), do: item.label

      assert offered != []
      assert offered -- (Skein.Lexer.keywords() ++ @contextual_words) == []
    end

    test "says that the store keeps its records in memory" do
      [store] = Completions.complete(nil, "store", %Position{line: 0, character: 5})

      assert store.detail =~ "In-memory"
    end

    test "provides keyword completions" do
      items = Completions.complete(nil, "fn", %Position{line: 0, character: 2})

      labels = Enum.map(items, & &1.label)
      assert "fn" in labels
    end

    test "provides type completions" do
      items = Completions.complete(nil, "St", %Position{line: 0, character: 2})

      labels = Enum.map(items, & &1.label)
      assert "String" in labels
    end

    test "annotation completions offer exactly the spec 4.2 set" do
      items = Completions.complete(nil, "@", %Position{line: 0, character: 1})

      labels = items |> Enum.map(& &1.label) |> Enum.sort()

      # The annotations of spec section 4.2, and no others
      assert labels ==
               Enum.sort([
                 "@min",
                 "@max",
                 "@one_of",
                 "@default",
                 "@primary",
                 "@unique",
                 "@description"
               ])
    end

    test "provides effect namespace completions" do
      items = Completions.complete(nil, "ll", %Position{line: 0, character: 2})

      labels = Enum.map(items, & &1.label)
      assert "llm" in labels
    end

    test "provides method completions after dot" do
      # "llm." — cursor is at position 4
      source = "llm."
      items = Completions.complete(nil, source, %Position{line: 0, character: 4})

      labels = Enum.map(items, & &1.label)
      assert "chat" in labels
      assert "json" in labels
      assert "stream" in labels
    end

    test "provides respond method completions" do
      source = "respond."
      items = Completions.complete(nil, source, %Position{line: 0, character: 8})

      labels = Enum.map(items, & &1.label)
      assert "json" in labels
    end

    test "provides memory method completions" do
      source = "memory."
      items = Completions.complete(nil, source, %Position{line: 0, character: 7})

      labels = Enum.map(items, & &1.label)
      assert "get" in labels
      assert "put" in labels
      assert "delete" in labels
    end

    # What is offered at the end of the text, as `{label, documentation}`.
    defp offered_after(source) do
      lines = String.split(source, "\n")
      position = %Position{line: length(lines) - 1, character: String.length(List.last(lines))}

      for item <- Completions.complete(nil, source, position),
          do: {item.label, item.documentation}
    end

    test "every effect is offered with the signatures that it has" do
      for {namespace, entries} <- Enum.group_by(Skein.EffectABI.entries(), & &1.ns) do
        signatures = for entry <- entries, do: {entry.method, Enum.join(entry.spec_lines, "\n")}

        assert Enum.sort(offered_after("#{namespace}.")) == Enum.sort(signatures)
      end
    end

    test "every effect namespace is offered" do
      items = Completions.complete(nil, "", %Position{line: 0, character: 0})
      labels = Enum.map(items, & &1.label)

      assert Map.keys(Skein.EffectABI.effect_methods()) -- labels == []
    end

    test "the store offers its tables, and a table its methods" do
      source = """
      module M {
        capability store.table("users", User)
        capability store.table("orders", Order)
        -- capability store.table("later", Later)
        fn f() -> Int { store.\
      """

      assert offered_after(source) == [{"users", nil}, {"orders", nil}]
      assert offered_after("store.") == []

      signatures =
        for entry <- Skein.EffectABI.store_entries(),
            do: {entry.method, Enum.join(entry.spec_lines, "\n")}

      assert {"get", "store.<table>.get(id: Uuid) -> Result[T, StoreError]"} in signatures
      assert Enum.sort(offered_after("store.users.")) == Enum.sort(signatures)
    end

    test "an agent offers start and resume" do
      source = """
      module M {
        agent RefundAgent { on start(order: String) -> { stop() } }
        -- agent Later {
        fn f() -> Int { \
      """

      assert offered_after(source <> "RefundAgent.") == [
               {"start",
                "RefundAgent.start(<the parameters of on start>) -> Result[String, String]"},
               {"resume",
                "RefundAgent.resume(id: String, phase: Phase.<Name>) -> Result[String, String]"}
             ]

      assert [_start, _resume] =
               offered_after("module M { agent Bot { on start() -> { stop() } } fn f() -> Int { Bot.")

      assert offered_after(source <> "Later.") == []
      assert offered_after(source <> "Refund.") == []
    end

    test "a request offers its fields, and the parameters of its route" do
      source = """
      module M {
        handler http GET "/users/:id/:name" (req) -> { respond.json(200, req.path) }
        handler queue "q" (msg) -> { msg.id }
        -- handler http GET "/later/:day" (request) -> {
      """

      labels = fn text -> for {label, _} <- offered_after(source <> text), do: label end
      fields = ~w(params headers body method path json)

      assert labels.(~s|  handler http POST "/orders/:id" (req) -> { req.|) == fields
      assert labels.(~s|  handler http POST "/orders/:id" (r) -> {\n let a = r.|) == fields
      assert labels.(~s|  handler http POST "/orders/:id" (req) -> { req.params.|) == ["id"]
      assert labels.(~s|  handler http POST "/a/:b/:user-id" (req) -> { req.params.|) == ["b"]
      assert labels.(~s|  handler http POST "/orders" (req) -> { req.params.|) == []

      assert {"json", "req.json[T]() -> Result[T, JsonError]"} in offered_after(
               source <> ~s|  handler http POST "/orders" (req) -> { req.|
             )

      # Not a request, or not the one of this handler
      assert labels.(~s|  handler http POST "/orders" (req) -> { msg.|) == []
      assert labels.(~s|  handler http POST "/orders" (req) -> { user.params.|) == []
      assert labels.(~s|  handler queue "orders" (req) -> { req.|) == []
      assert labels.(~s|  fn f() -> Int { request.|) == []
    end

    test "a value with the name of a request that ended, or that another replaced, is no request" do
      labels = fn text -> for {label, _} <- offered_after(text), do: label end

      source = """
      module M {
        capability http.in
        handler http POST "/orders/:id" (req) -> {
          respond.json(200, req.path)
        }
      """

      for text <- [
            "  fn total(req: Order) -> Int { req.",
            "  test \"a total\" { let a = req.",
            """
              scenario "the shop answers" {
                capability http.out("shop.example") {
                  implement(req: HttpRequest) -> Result[HttpResponse, HttpError] {
                    respond.json(200, req.\
            """,
            "  tool Shop.Buy { input { req: Order } output { n: Int } implement { req.",
            "  agent Bot {\n    on start(req: Order) -> { req."
          ] do
        assert labels.(source <> text) == [], text
      end

      handler = ~s|module M {\n  handler http POST "/orders/:id" (req) -> {\n|

      for body <- [
            "let req = req.json[Order]()? respond.json(200, req.",
            "let req = req.json[Order]()?\n respond.json(200, req.",
            "match req.json[Order]() { Ok(req) -> respond.json(200, req.",
            "match req.json[Order]() {\n Err(e) -> 1\n Ok(req) -> req.",
            "match shape() { Rectangle(req, height) -> req.",
            "match total() { req if req > 1 -> req.",
            "match total() { Some(req) if req > 1 -> req."
          ] do
        assert labels.(handler <> body) == [], body
      end

      # Still the request
      for body <- [
            "let req = req.",
            "match Map.get(req.headers, \"a\") { Some(a) -> respond.json(200, req.",
            "let a = {\n type: 1 }\n req.",
            "let requested = 1\n req."
          ] do
        assert labels.(handler <> body) == ~w(params headers body method path json), body
      end
    end

    test "a type is described the way it is written" do
      items = Completions.complete(nil, "", %Position{line: 0, character: 0})
      details = Map.new(items, &{&1.label, &1.detail})

      assert details["Duration"] =~ "whole seconds"
      assert details["List"] =~ "List[T]"
      assert details["Map"] =~ "Map[K, V]"
      assert details["Set"] =~ "Set[T]"
      assert details["Option"] =~ "Option[T]"
      assert details["Result"] =~ "Result[T, E]"

      source = "module M { fn f(xs: List[Int]) -> Map[String, List[Int]] { {} } }"
      {:ok, tokens} = Skein.Lexer.tokenize(source)
      {:ok, ast} = Skein.Parser.parse(tokens)
      items = Completions.complete(ast, "f", %Position{line: 0, character: 1})

      assert Enum.find(items, &(&1.label == "f")).detail == "fn f(xs) -> Map[String, List[Int]]"
    end

    test "a state field is inserted the way it is read" do
      source = "agent A { state { count: Int } enum Phase { Work -> [] } on start() -> { stop() } }"
      {:ok, tokens} = Skein.Lexer.tokenize(source)
      {:ok, ast} = Skein.Parser.parse(tokens)

      for {written, inserted} <- [
            {"cou", "state.count"},
            {"  let n = co", "state.count"},
            {"let n = 1 + (co", "state.count"},
            {"  let n = state.co", "count"},
            {"let n = user.co", "count"}
          ] do
        position = %Position{line: 0, character: String.length(written)}
        items = Completions.complete(ast, written, position)

        assert %{insert_text: ^inserted} = Enum.find(items, &(&1.label == "count")), written
      end
    end

    test "provides function completions from AST" do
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

      {:ok, tokens} = Skein.Lexer.tokenize(source)
      {:ok, ast} = Skein.Parser.parse(tokens, "test.skein")

      items = Completions.complete(ast, "gre", %Position{line: 5, character: 3})

      labels = Enum.map(items, & &1.label)
      assert "greet" in labels
    end

    test "provides builtin type completions" do
      items = Completions.complete(nil, "In", %Position{line: 0, character: 2})

      labels = Enum.map(items, & &1.label)
      assert "Int" in labels
      assert "Instant" in labels
    end

    test "returns completions when prefix is empty" do
      items = Completions.complete(nil, "", %Position{line: 0, character: 0})

      # Should return keywords, types, etc.
      assert length(items) > 0
    end
  end
end
