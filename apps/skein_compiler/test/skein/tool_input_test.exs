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
      |> errors_in("capability tool.use(Shop.Deep)\n" <> @deep)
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
  end

  # ------------------------------------------------------------------
  # Tools in another file
  # ------------------------------------------------------------------

  describe "a tool in another file of the project" do
    @describetag :tmp_dir

    @bank """
    module Bank {
      enum Kind { Cash Card }
      type Payer { name: String, kind: Kind, friend: Option[Payer] }
      tool Bank.Pay {
        input { cents: Int, payer: Payer, id: Option[Uuid] }
        output { ok: Bool }
        implement { Ok({ ok: true }) }
      }
    }
    """

    @cafe """
    module Cafe {
      capability tool.use(Bank.Pay)
      enum Kind { Cash Card Tab }
      type Guest { name: String, kind: Kind, friend: Option[Guest], table: Int }
      type Payer { name: Int }
      fn pay(g: Guest, p: Payer, j: Json) -> Int {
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
        assert error.location == %{file: Path.join(dir, "cafe.skein"), line: 7, col: 34}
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
        ~s|{ cents: 1, payer: { name: "a", kind: "Card", friend: g } }|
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

    test "the file's own mistakes are not reported a second time", %{tmp_dir: dir} do
      assert [error] = in_project(dir, "{ cents: nothing, payer: 1 }")
      assert error.message == "Tool 'Bank.Pay' input field 'payer' expects Payer, got Int"
    end
  end

  # ------------------------------------------------------------------
  # Any tool, with any input
  # ------------------------------------------------------------------

  @types %{
    "Int" => "1",
    "String" => "\"a\"",
    "Bool" => "true",
    "List[Int]" => "[1]",
    "Option[Int]" => "3",
    "Option[String]" => "\"b\"",
    "Json" => "\"c\"",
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
            {"tool.schema(5)!", "Int"},
            # In a pipe the input would be the first argument
            {"{ n: 1 } |> tool.call(Shop.Buy)!", "Map[String, Int]"}
          ] do
        assert [%{code: "E0020", message: message, fix_hint: fix_hint}] = name_errors(call)
        assert message =~ "argument 'name' expects ToolName, got #{got}"
        if got != "request", do: assert(fix_hint == hint)
      end

      assert [%{code: "E0020", message: message, fix_hint: ^hint}] =
               name_errors(~s/memory.get("input")! |> tool.call(Shop.Buy)!/)

      assert message == "'Shop.Buy' is in the place of the input"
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

  property "an input is accepted exactly if the runtime takes it, or it has too many fields" do
    check all(
            fields <- typed_names(~w(a b c d), 1),
            given <- typed_names(~w(a b c d e), 0),
            # Mostly right ones
            given <-
              member_of([
                given,
                fields,
                Map.merge(given, fields),
                Map.merge(fields, Map.take(given, ["a"]))
              ]),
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
        fn run() -> Bool {
          tool.call(Any.Tool, { #{Enum.map_join(given, ", ", fn {n, t} -> "#{n}: #{@types[t]}" end)} })!.ok
        }
      }
      """

      # The values as they are when the program runs
      value = fn
        "Pair" -> %{left: 1, right: :none}
        "Side" -> :west
        type -> @types[type] |> Code.eval_string() |> elem(0)
      end

      schema = schema(fields)
      input = Map.new(given, fn {name, type} -> {name, value.(type)} end)

      fits? =
        JsonSchema.validate(input, schema) == :ok and Map.keys(given) -- Map.keys(fields) == []

      case Compiler.compile_string(source) do
        {:module, mod} ->
          assert fits?, source
          Tool.register_module(mod)
          assert mod.run()

        {:error, errors} ->
          refute fits?, "#{source}\n#{inspect(messages(errors))}"
      end
    end
  end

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
