defmodule Skein.ToolInputTest do
  @moduledoc """
  What a program hands to `tool.call` has the fields that the tool declares.

  The compiler knows a tool if it is in the same file, or in another file of the project.
  Then the input is checked like a record. A value whose type is not known goes through,
  and the runtime checks it: `ToolError.ValidationError`.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.Tool

  setup do
    Tool.clear_registry()
    on_exit(&Tool.clear_registry/0)
  end

  @shop """
    capability tool.use(Shop.Buy)
    capability memory.kv("x")
    enum Size { Small Large }
    type Buyer { name: String, age: Option[Int] }
    type Basket { id: Int, n: String, more: Bool }
    type Half { id: Int }
    tool Shop.Buy {
      input { id: Int, n: String, note: Option[String] }
      output { ok: Bool }
      implement { Ok({ ok: true }) }
    }
  """

  # The errors of a module with the tool above, and `body` as the input of a call
  defp errors(input, before \\ ""),
    do: errors_in("#{before}\nlet _r = tool.call(Shop.Buy, #{input})")

  defp errors_in(body, declarations \\ "") do
    source = """
    module Shop {
      #{@shop}
      #{declarations}
      fn run(j: Json, id: Int, o: Option[String], b: Basket, h: Half) -> Int {
        #{body}
        1
      }
    }
    """

    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  defp messages(errors) do
    assert Enum.all?(errors, &(&1.code == "E0020" and is_binary(&1.fix_hint))), inspect(errors)
    Enum.map(errors, & &1.message)
  end

  describe "a map that is written out" do
    test "has every field, and no other" do
      assert errors(~s|{ id: 1, n: "a" }|) == []
      assert errors(~s|{ id: id, n: "a", note: "b" }|) == []

      assert [unknown, missing] = errors(~s|{ idd: 1, n: "a" }|)
      assert unknown.message == "Tool 'Shop.Buy' input has no field 'idd'"

      assert unknown.fix_hint ==
               "Did you mean 'id'? 'Shop.Buy' declares input fields: id, n, note"

      assert missing.message == "Missing required input field 'id' in the call to 'Shop.Buy'"
      assert missing.fix_hint == "Add 'id: ...' to the input"
      assert missing.fix_code == "id: ..."

      assert messages(errors("{}")) == [
               "Missing required input field 'id' in the call to 'Shop.Buy'",
               "Missing required input field 'n' in the call to 'Shop.Buy'"
             ]
    end

    test "has values of the right types" do
      assert [error] = errors(~s|{ id: "1", n: "a" }|)
      assert error.message == "Tool 'Shop.Buy' input field 'id' expects Int, got String"
      assert error.fix_hint =~ "Int.parse(text)"
      assert error.location.line > 0

      assert messages(errors(~s|{ id: 1, n: 2, note: 3 }|)) == [
               "Tool 'Shop.Buy' input field 'n' expects String, got Int",
               "Tool 'Shop.Buy' input field 'note' expects String, got Int"
             ]
    end

    test "an Option is a value, an Option, or left out" do
      assert errors(~s|{ id: 1, n: "a", note: o }|) == []
      assert errors(~s|{ id: 1, n: "a", note: j }|) == []

      assert messages(errors(~s|{ id: 1, n: o }|)) == [
               "Tool 'Shop.Buy' input field 'n' expects String, got Option[String]"
             ]
    end

    test "also if it is in a variable, or built with Map.put" do
      assert messages(errors("input", "let input = { id: 1 }")) == [
               "Missing required input field 'n' in the call to 'Shop.Buy'"
             ]

      assert errors(~s|Map.put({ id: 1 }, "n", "a")|) == []

      assert messages(errors(~s|Map.put({ id: 1 }, "n", 2)|)) == [
               "Tool 'Shop.Buy' input field 'n' expects String, got Int"
             ]
    end
  end

  describe "another value" do
    test "a record can have more fields than the tool" do
      assert errors("b") == []

      assert messages(errors("h")) == [
               "Missing required input field 'n' in the call to 'Shop.Buy'"
             ]
    end

    test "something without fields" do
      assert [error] = errors("id")

      assert error.message ==
               "Tool 'Shop.Buy' input expects { id: Int, n: String, note: Option[String] }, got Int"

      assert error.fix_hint == "Pass a map with these fields. An Option can be left out"

      for wrong <- ["[1]", ~s|"a"|, "o", "Size.Small"], do: assert([_] = errors(wrong))
    end

    test "a request, and its parameters" do
      handler = fn input ->
        source = """
        module Shop {
          #{@shop}
          capability http.in
          handler http POST "/buy/:n/:user-id" (req) -> {
            let _r = tool.call(Shop.Buy, #{input})
            respond.json(200, 1)
          }
        }
        """

        {:ok, %{errors: errors}} = Compiler.check_string(source)
        errors
      end

      assert [error] = handler.("req")
      assert error.message =~ "got request"
      assert error.fix_hint =~ "Pass the parts that are needed, such as req.body or req.params.n"

      assert messages(handler.("req.params")) == [
               "Missing required input field 'id' in the call to 'Shop.Buy'"
             ]

      assert messages(handler.("{ id: req.params.n, n: req.body }")) == [
               "Tool 'Shop.Buy' input field 'id' expects Int, got String"
             ]
    end

    test "each of the values that it can be has to fit" do
      either = fn a, b -> "match flag { true -> #{a} false -> #{b} }" end
      before = "let flag = id > 0"

      for {input, message} <- [
            {either.("{ id: 1 }", ~s|{ id: 2, n: "a" }|),
             "Missing required input field 'n' in the call to 'Shop.Buy'"},
            {either.(~s|{ id: 1, n: "a" }|, ~s|{ id: "2", n: "a" }|),
             "Tool 'Shop.Buy' input field 'id' expects Int, got String"},
            {either.(~s|{ id: 1, n: "a", x: 1 }|, ~s|{ id: 2, n: "a" }|),
             "Tool 'Shop.Buy' input has no field 'x'"},
            {~s|Option.unwrap(List.first([{ id: 1 }, { id: 2, n: "a" }]), { id: 3, n: "b" })|,
             "Missing required input field 'n' in the call to 'Shop.Buy'"},
            {~s|Map.merge({ id: "1", n: "a" }, #{either.("{ id: 1 }", "{}")})|,
             "Tool 'Shop.Buy' input field 'id' expects Int, got String"}
          ] do
        assert {input, input |> errors(before) |> messages()} == {input, [message]}
      end

      assert [error] = errors(either.("{ id: 1 }", ~s|{ id: 2, n: "a" }|), before)

      assert error.fix_hint ==
               "One of the values that can get here has no 'n'. Add 'n: ...' to it"

      for input <- [
            either.(~s|{ id: 1, n: "a", note: "b" }|, ~s|{ id: 2, n: "a" }|),
            ~s|Map.merge({ id: "1", n: "a" }, #{either.("{ id: 1 }", "{ id: 2 }")})|,
            ~s|Map.put(#{either.("{ id: 1 }", ~s({ id: 2, n: 3 }))}, "n", "a")|
          ],
          do: assert({input, errors(input, before)} == {input, []})
    end

    test "a map whose names only the running program knows goes through" do
      for input <- [
            ~s|Map.put({ id: 1, n: "a" }, name, 1)|,
            ~s|Map.delete({ id: 1, n: "a", extra: 3 }, name)|,
            ~s|Map.filter({ id: 1, n: "a", extra: 3 }, &known)|,
            ~s|Map.merge({ id: 1 }, made("a"))|,
            ~s|made("a")|
          ] do
        more = """
        fn known(name: String, value: Json) -> Bool { name != "extra" }
        fn made(n: String) -> Map[String, Json] { { id: 1, n: n } }
        """

        call = ~s|let name = "extra" let _r = tool.call(Shop.Buy, #{input})|
        assert {input, errors_in(call, more)} == {input, []}
      end

      # What the program takes out by its name is known
      assert errors(~s|Map.delete({ id: 1, n: "a", extra: 3 }, "extra")|) == []

      assert messages(errors(~s|Map.delete({ id: 1, n: "a" }, "n")|)) == [
               "Missing required input field 'n' in the call to 'Shop.Buy'"
             ]
    end

    test "the state of an agent" do
      agent = fn state ->
        source = """
        module Shop {
          #{@shop}
          agent Clerk {
            state { #{state} }
            enum Phase { Done }
            on start(#{state}) -> {
              let _r = tool.call(Shop.Buy, state)
              transition(Phase.Done)
            }
            on phase(Phase.Done) -> { stop() }
          }
        }
        """

        {:ok, %{errors: errors}} = Compiler.check_string(source)
        errors
      end

      assert agent.("id: Int, n: String") == []

      assert messages(agent.("id: Int")) == [
               "Missing required input field 'n' in the call to 'Shop.Buy'"
             ]
    end

    test "a value whose type is not known goes through" do
      for input <- ["j", ~s|memory.get("k")!|, "Map.put({ id: 1 }, Int.to_string(id), 1)"] do
        assert {input, errors(input)} == {input, []}
      end

      assert errors(~s|{ id: memory.get("k")!, n: j }|) == []

      assert errors_in(~s|let _r = tool.call(Other.Tool, { idd: 1 })|) |> Enum.map(& &1.code) == [
               "E0014"
             ]
    end
  end

  describe "what is in a field" do
    @deep """
      tool Shop.Deep {
        input {
          buyer: Buyer
          size: Size
          sizes: List[Size]
          others: List[Buyer]
          mail: Email
          by: Map[String, Buyer]
        }
        output { ok: Bool }
        implement { Ok({ ok: true }) }
      }
    """

    @makers """
      type Contact { name: String, mail: Email, page: Url }
      fn made() -> Map[String, Json] { { name: "a" } }
      fn numbered() -> Map[Int, Json] { Map.put({}, 1, "a") }
      fn j_text() -> String { "name" }
      fn contact() -> Contact { memory.get("contact")! }
    """

    defp deep(changes) do
      fields =
        Map.merge(
          %{
            "buyer" => "Buyer { name: \"a\" }",
            "size" => "Size.Small",
            "sizes" => "[Size.Small, Size.Large]",
            "others" => "[Buyer { name: \"a\" }]",
            "mail" => "\"a@b.c\"",
            "by" => "{ a: Buyer { name: \"a\" } }"
          },
          changes
        )

      input = Enum.map_join(fields, ", ", fn {name, value} -> "#{name}: #{value}" end)

      "let _r = tool.call(Shop.Deep, { #{input} })"
      |> errors_in("capability tool.use(Shop.Deep)\n" <> @deep <> @makers)
      |> messages()
    end

    test "a map literal does for a record, if it has its fields" do
      assert deep(%{}) == []

      assert deep(%{
               "buyer" => "{ name: \"a\", age: 3 }",
               "others" => "[{ name: \"a\" }]",
               "by" => "{ a: { name: \"a\" } }"
             }) == []

      assert deep(%{"buyer" => "{ nam: \"a\" }"}) == [
               "Tool 'Shop.Deep' input has no field 'buyer.nam'",
               "Missing required input field 'buyer.name' in the call to 'Shop.Deep'"
             ]

      assert deep(%{"others" => "[{ name: 1 }]"}) == [
               "Tool 'Shop.Deep' input field 'others.name' expects String, got Int"
             ]

      assert deep(%{"by" => "{ a: { name: \"a\", age: \"b\" } }"}) == [
               "Tool 'Shop.Deep' input field 'by.a.age' expects Int, got String"
             ]
    end

    test "so does a map whose names only the running program knows" do
      assert deep(%{"buyer" => "made()", "others" => "[made()]", "by" => "{ a: made() }"}) == []
      assert deep(%{"buyer" => ~s|Map.put({}, j_text(), "a")|}) == []

      assert deep(%{"buyer" => "numbered()"}) == [
               "Tool 'Shop.Deep' input field 'buyer' expects Buyer, got Map[Int, Json]"
             ]
    end

    test "a String, an Email and a Url are texts" do
      assert deep(%{"mail" => "contact().mail"}) == []
      assert deep(%{"mail" => "contact().page"}) == []
      assert deep(%{"mail" => "contact().name"}) == []
      assert deep(%{"buyer" => "{ name: contact().mail }"}) == []
    end

    test "a value of another type does not" do
      assert deep(%{"buyer" => "h"}) == [
               "Tool 'Shop.Deep' input field 'buyer' expects Buyer, got Half"
             ]

      assert deep(%{"size" => "\"Small\""}) == [
               "Tool 'Shop.Deep' input field 'size' expects Size, got String"
             ]

      assert deep(%{"sizes" => "[1]"}) == [
               "Tool 'Shop.Deep' input field 'sizes' expects List[Size], got List[Int]"
             ]

      assert deep(%{"mail" => "1"}) == [
               "Tool 'Shop.Deep' input field 'mail' expects Email, got Int"
             ]
    end

    test "the hint names the fields of a record" do
      assert [error] =
               errors_in(
                 "let _r = tool.call(Shop.Sell, { buyer: 5 })",
                 """
                 capability tool.use(Shop.Sell)
                 tool Shop.Sell {
                   input { buyer: Buyer }
                   output { ok: Bool }
                   implement { Ok({ ok: true }) }
                 }
                 """
               )

      assert error.message == "Tool 'Shop.Sell' input field 'buyer' expects Buyer, got Int"

      assert error.fix_hint ==
               "A map with these fields will do: { name: String, age: Option[Int] }"
    end
  end

  # ------------------------------------------------------------------
  # Tools in another file
  # ------------------------------------------------------------------

  describe "a tool in another file of the project" do
    @describetag :tmp_dir

    @bank """
    module Bank {
      enum Kind { Cash Card }
      enum Level { Low High }
      enum Way { Post Pickup(shop: String) }
      type Payer { name: String, kind: Kind, friend: Option[Payer] }
      tool Bank.Pay {
        input {
          cents: Int
          payer: Payer
          id: Option[Uuid]
          level: Option[Level]
          levels: Option[List[Level]]
          way: Option[Way]
          payers: Option[List[Payer]]
        }
        output { ok: Bool }
        implement { Ok({ ok: true }) }
      }
    }
    """

    @cafe """
    module Cafe {
      capability tool.use(Bank.Pay)
      enum Kind { Cash Card }
      enum Level { Low Medium }
      enum Way { Post Pickup(shop: String) }
      enum Lost { Post Pickup(shop: Int) }
      type Guest { name: String, kind: Kind, friend: Option[Guest], table: Int }
      type Payer { name: Int }
      fn made(name: String) -> Map[String, Json] { { name: name, kind: "Cash" } }
      fn pay(g: Guest, p: Payer, j: Json, s: String, level: Level, way: Way) -> Int {
        let _r = tool.call(Bank.Pay, INPUT)
        1
      }
    }
    """

    defp in_project(dir, input, order \\ &Function.identity/1) do
      sources = [{"bank.skein", @bank}, {"cafe.skein", String.replace(@cafe, "INPUT", input)}]

      paths =
        for {name, source} <- sources do
          path = Path.join(dir, name)
          File.write!(path, source)
          path
        end

      Compiler.check_project(order.(paths), paths)
    end

    test "is known too, in any order of the files", %{tmp_dir: dir} do
      for order <- [&Function.identity/1, &Enum.reverse/1] do
        assert [error] = in_project(dir, "{ cents: 1 }", order)
        assert error.message == "Missing required input field 'payer' in the call to 'Bank.Pay'"
        assert error.location == %{file: Path.join(dir, "cafe.skein"), line: 11, col: 34}
      end
    end

    test "is not known when one file is compiled", %{tmp_dir: dir} do
      in_project(dir, "{ cents: 1 }")
      assert {:ok, %{errors: []}} = Compiler.check_file(Path.join(dir, "cafe.skein"))
    end

    test "types of the other file are compared by what is in them", %{tmp_dir: dir} do
      ok = [
        "{ cents: 1, payer: g }",
        "{ cents: 1, payer: j }",
        "j",
        ~s|{ cents: 1, payer: { name: "a", kind: Kind.Cash } }|,
        ~s|{ cents: 1, payer: { name: "a", kind: "Card", friend: g } }|,
        ~s|{ cents: 1, payer: made("a"), payers: [made("b"), g] }|,
        ~s|Map.merge({ cents: 1 }, made("a"))|
      ]

      for input <- ok, do: assert({input, in_project(dir, input)} == {input, []})

      assert messages(in_project(dir, "{ cents: 1, payer: p }")) == [
               "Tool 'Bank.Pay' input field 'payer.name' expects String, got Int",
               "Missing required input field 'payer.kind' in the call to 'Bank.Pay'"
             ]

      assert messages(in_project(dir, ~s|{ cents: "1", payer: g, id: "x" }|)) == [
               "Tool 'Bank.Pay' input field 'cents' expects Int, got String",
               "Tool 'Bank.Pay' input field 'id' expects Uuid, got String"
             ]
    end

    test "a list can have a type of the same name too", %{tmp_dir: dir} do
      assert messages(in_project(dir, "{ cents: 1, payer: g, payers: [p] }")) == [
               "Tool 'Bank.Pay' input field 'payers.name' expects String, got Int",
               "Missing required input field 'payers.kind' in the call to 'Bank.Pay'"
             ]
    end

    test "every variant that a value can be is one of the enum", %{tmp_dir: dir} do
      for field <- [
            ~s|level: "High"|,
            "level: s",
            "level: Level.Low",
            "level: Low",
            ~s|levels: ["Low", s]|,
            "levels: [Level.Low]",
            "way: way",
            ~s|way: Way.Pickup("a")|,
            "way: Lost.Post"
          ] do
        input = "{ cents: 1, payer: g, #{field} }"
        assert {input, in_project(dir, input)} == {input, []}
      end

      levels = "expects Level { Low High }, got "
      ways = "expects Way { Post Pickup(shop: String) }, got "
      name = ~s|Give the name of a variant as a String, such as "Low"|
      declare = "Declare an enum with these variants in this file too, and give one of them"

      not_one =
        &"Every variant has to be one of these, with the same data. This is not so for #{&1}. #{&2}"

      for {field, message, hint} <- [
            {~s|level: "Mid"|, "'level' " <> levels <> ~s|"Mid"|, name},
            {~s|level: "Hgih"|, "'level' " <> levels <> ~s|"Hgih"|, ~s|Did you mean "High"?|},
            {"level: 5", "'level' " <> levels <> "Int", name},
            {"level: level", "'level' " <> levels <> "Level { Low Medium }",
             not_one.("Medium", name)},
            {"level: Level.Medium", "'level' " <> levels <> "Level { Low Medium }",
             not_one.("Medium", name)},
            {~s|levels: ["Low", "Mid"]|, "'levels' " <> levels <> ~s|"Mid"|, name},
            {"levels: [Low, Medium]", "'levels' " <> levels <> "Level { Low Medium }",
             not_one.("Medium", name)},
            # JSON has an object for a variant of an enum with data, so its name is not enough
            {~s|way: "Post"|, "'way' " <> ways <> "String", declare},
            {"way: Lost.Pickup(1)", "'way' " <> ways <> "Lost { Post Pickup(shop: Int) }",
             not_one.("Pickup", declare)}
          ] do
        assert [error] = in_project(dir, "{ cents: 1, payer: g, #{field} }")
        assert {field, error.message} == {field, "Tool 'Bank.Pay' input field " <> message}
        assert {field, error.fix_hint} == {field, hint}
      end
    end

    test "the file's own mistakes are not reported a second time", %{tmp_dir: dir} do
      assert [error] = in_project(dir, "{ cents: nothing, payer: 1 }")
      assert error.message == "Tool 'Bank.Pay' input field 'payer' expects Payer, got Int"
    end
  end

  # ------------------------------------------------------------------
  # Any tool, with any input
  # ------------------------------------------------------------------

  # Types for which the compiler and the runtime agree. For a Uuid, a Float or a Set the
  # runtime also takes what JSON has for one: a text, an Int or a List. The compiler does not.
  @types %{
    "Int" => "1",
    "String" => "\"a\"",
    "Bool" => "true",
    "List[Int]" => "[1]",
    "Option[Int]" => "3",
    "Option[String]" => "\"b\"",
    "Json" => "\"c\"",
    "Map[String, Int]" => "{ left: 1 }",
    "Pair" => "Pair { left: 1 }",
    "Side" => "Side.West"
  }

  describe "the name of the tool" do
    defp name_errors(call) do
      {:ok, %{errors: errors}} =
        Skein.Compiler.check_string("""
        module Shop {
          capability http.in
          capability memory.kv("names")
          capability tool.use(Shop.Buy)
          tool Shop.Buy {
            description: "Buys"
            input { n: Int }
            output { total: Int }
            implement { Ok({ total: n }) }
          }
          fn schema(name: ToolName) -> Map[String, Json] { tool.schema(name)! }
          handler http POST "/:name" (req) -> {
            let result = #{call}
            respond.json(200, result)
          }
        }
        """)

      errors
    end

    test "comes first, and is a name" do
      hint = "The name of a tool comes first, as in tool.call(Shop.Buy, { ... })"

      for {call, got} <- [
            {"tool.call(5, { n: 1 })!", "Int"},
            {"tool.call(req, { n: 1 })!", "request"},
            {"tool.schema(5)!", "Int"}
          ] do
        assert [%{code: "E0020", message: message, fix_hint: fix_hint}] = name_errors(call)
        assert message =~ "argument 'name' expects ToolName, got #{got}"
        if got != "request", do: assert(fix_hint == hint)
      end

      # In a pipe the input would be the first argument
      for input <- ["{ n: 1 }", ~s|memory.get("input")!|] do
        assert [%{code: "E0020", message: message, fix_code: fix_code}] =
                 name_errors("#{input} |> tool.call(Shop.Buy)!")

        assert message == "The name of the tool goes first, and a pipe puts another value there"
        assert fix_code == "tool.call(Shop.Buy, input)"
      end
    end

    test "can be a String or a ToolName, such as one that the program was given" do
      for call <- [
            "tool.call(Shop.Buy, { n: 1 })!",
            ~s|tool.call("Shop.Buy", { n: 1 })!|,
            "tool.call(req.params.name, { n: 1 })!",
            ~s|tool.call(memory.get("name")!, { n: 1 })!|,
            ~s|schema(memory.get("name")!)|
          ],
          do: assert({call, name_errors(call)} == {call, []})
    end
  end

  property "an input is accepted exactly if the runtime takes it and it has no other fields" do
    check all(
            fields <- typed_names(~w(a b c d), 1),
            # The input is one of two maps
            both <- list_of(input(fields), length: 2),
            max_runs: 150
          ) do
      source = """
      module Any {
        capability tool.use(Any.Tool)
        enum Side { West East }
        type Pair { left: Int, right: Option[Int] }
        tool Any.Tool {
          input { #{Enum.map_join(fields, ", ", fn {name, type} -> "#{name}: #{type}" end)} }
          output { ok: Bool }
          implement { Ok({ ok: true }) }
        }
        fn run(first: Bool) -> Bool {
          let input = match first {
            true -> #{written(Enum.at(both, 0))}
            false -> #{written(Enum.at(both, 1))}
          }
          tool.call(Any.Tool, input)!.ok
        }
      }
      """

      # The values as they are when the program runs
      value = fn
        "Map[String, Int]" -> %{"left" => 1}
        "Pair" -> %{left: 1, right: :none}
        "Side" -> :west
        type -> @types[type] |> Code.eval_string() |> elem(0)
      end

      schema = schema(fields)

      fits? =
        Enum.all?(both, fn given ->
          input = Map.new(given, fn {name, type} -> {name, value.(type)} end)
          JsonSchema.validate(input, schema) == :ok and Map.keys(given) -- Map.keys(fields) == []
        end)

      case Compiler.compile_string(source) do
        {:module, mod} ->
          assert fits?, source
          Tool.register_module(mod)
          assert mod.run(true) and mod.run(false)

        {:error, errors} ->
          refute fits?, "#{source}\n#{inspect(messages(errors))}"
      end
    end
  end

  # Mostly right ones
  defp input(fields) do
    gen all(
          given <- typed_names(~w(a b c d e), 0),
          given <-
            member_of([
              given,
              fields,
              fields,
              Map.merge(given, fields),
              Map.merge(fields, Map.take(given, ["a"]))
            ])
        ) do
      given
    end
  end

  defp written(given),
    do: "{ #{Enum.map_join(given, ", ", fn {name, type} -> "#{name}: #{@types[type]}" end)} }"

  defp typed_names(names, min) do
    {member_of(names), member_of(Map.keys(@types))}
    |> list_of(min_length: min, max_length: 5)
    |> map(&Map.new/1)
  end

  defp schema(fields) do
    {:module, mod} =
      Compiler.compile_string("""
      module AnySchema {
        enum Side { West East }
        type Pair { left: Int, right: Option[Int] }
        tool AnySchema.Tool {
          input { #{Enum.map_join(fields, ", ", fn {name, type} -> "#{name}: #{type}" end)} }
          output { ok: Bool }
          implement { Ok({ ok: true }) }
        }
      }
      """)

    [%{input_schema: schema}] = mod.__tools__()
    schema
  end
end
