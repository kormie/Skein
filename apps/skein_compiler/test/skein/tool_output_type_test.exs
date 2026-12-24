defmodule Skein.ToolOutputTypeTest do
  @moduledoc """
  The output of a tool is an object with the fields that the tool declares. So its caller can
  read no other field, the `implement` block has to give one, and the whole of it is no Int,
  String or List (E0020).
  """
  use ExUnit.Case, async: true

  alias Skein.Compiler

  @declarations """
  capability tool.use(Shop.Buy, Shop.Find, Other.Tool)
  capability memory.kv("shop")
  type Receipt { id: String total: Int note: Option[String] by: String }
  type Short { id: String }
  type Address { city: String }
  enum Level { Low High }
  tool Shop.Buy {
    description: "Buy"
    input { sku: String }
    output { id: String total: Int note: Option[String] }
    implement { Ok({ id: sku, total: 3 }) }
  }
  tool Shop.Find {
    description: "Find"
    input { sku: String }
    output { id: String level: Level address: Address }
    implement { Ok({ id: sku, level: Low, address: Address { city: "Bern" } }) }
  }
  fn receipt() -> Receipt { Receipt { id: "r", total: 4, by: "ann" } }
  fn found() -> Result[Receipt, String] { Ok(receipt()) }
  fn number() -> Result[Int, String] { Ok(5) }
  fn twice(n: Int) -> Int { n * 2 }
  """

  defp source(module, code), do: "module #{module} {\n#{@declarations}\n#{code}\n}\n"

  defp errors(code) do
    {:ok, %{errors: errors}} = Compiler.check_string(source("Shop", code))
    errors
  end

  defp body(body), do: errors("fn f(ok: Bool, j: Json) -> Int { #{body} 1 }")

  defp refused!(code) do
    case errors(code) do
      [%{code: "E0020"} = error] -> error
      other -> flunk("#{code}\nexpected one E0020, got #{inspect(other)}")
    end
  end

  defp refused_body!(body), do: refused!("fn f(ok: Bool, j: Json) -> Int { #{body} 1 }")

  @buy "tool.call(Shop.Buy, { sku: \"a\" })!"
  @find "tool.call(Shop.Find, { sku: \"a\" })!"

  describe "a field that the output does not have" do
    test "is an error that names the closest one" do
      for body <- [
            "let x = #{@buy}.totl",
            "let _x = twice(#{@buy}.totl)",
            "let out = #{@buy} let x = out.totl",
            "let x = match tool.call(Shop.Buy, { sku: \"a\" }) { Ok(out) -> out.totl Err(_) -> 1 }",
            "let x = match List.first([#{@buy}]) { Some(out) -> out.totl None -> 1 }",
            "let out = match ok { true -> #{@buy} _ -> #{@find} } let x = out.totl",
            "let out = match ok { true -> #{@buy} _ -> { id: \"a\", total: 1 } } let x = out.totl"
          ] do
        error = refused_body!(body)
        assert error.message == "The output of the tool has no field 'totl'"
        assert error.fix_hint =~ "Available fields: "
        assert error.fix_code == "total"
        assert error.fix_changes == :code
      end

      assert refused_body!("let x = #{@buy}.nope").fix_hint == "Available fields: id, note, total"
      assert refused_body!("let x = #{@find}.address.town").message =~ "'Address' has no field"
      assert refused!("fn f() -> Int { #{@buy}.nope }")
    end

    test "is one of a map literal too, once its fields can be read" do
      error =
        refused_body!("let x = match List.first([{ a: 1, b: 2 }]) { Some(m) -> m.c None -> 1 }")

      assert error.message == "The map has no field 'c'"
      assert error.fix_hint == "Available fields: a, b"

      assert refused_body!("let x = match List.first([{}]) { Some(m) -> m.c None -> 1 }").fix_hint ==
               "It has no fields"
    end

    test "is no error if the field can be there" do
      for body <- [
            "let x = #{@buy}.total",
            "let x = #{@find}.address.city",
            "let out = match ok { true -> #{@buy} _ -> #{@find} } let x = out.total",
            "let x = match List.first([{ a: 1 }, { b: 2 }]) { Some(m) -> m.b None -> 1 }",
            "let x = tool.call(Other.Tool, {})!.anything.at.all"
          ] do
        assert {body, body(body)} == {body, []}
      end
    end
  end

  # {the implement block of a tool with output `output`, what the error says}
  @wrong [
    {"{ n: Int }", "Ok(5)", "Tool 'Shop.T' output expects { n: Int }, got Int"},
    {"{ n: Int }", "let v = 5 Ok(v)", "Tool 'Shop.T' output expects { n: Int }, got Int"},
    {"{ n: Int }", "number()", "Tool 'Shop.T' output expects { n: Int }, got Int"},
    {"{ n: Int }", "Result.ok(\"a\")", "Tool 'Shop.T' output expects { n: Int }, got String"},
    {"{ n: Int }", "Ok([{ n: 1 }])", "Tool 'Shop.T' output expects { n: Int }, got List["},
    {"{ n: Int }", "let v = { n: \"a\" } Ok(v)",
     "Tool 'Shop.T' output field 'n' expects Int, got String"},
    {"{ n: Int }", "let v = { m: 1, n: 1 } Ok(v)", "Tool 'Shop.T' output has no field 'm'"},
    {"{ n: Int }", "let v = {} Ok(v)", "Missing required output field 'n'"},
    {"{ n: Int }", "Ok(receipt())", "Missing required output field 'n'"},
    {"{ n: Int }", "found()", "Missing required output field 'n'"},
    {"{ n: Int }", "Ok(#{@buy})", "Missing required output field 'n'"},
    {"{ n: Int }", "tool.call(Shop.Buy, { sku: \"a\" }) |> Result.map_err(&text)",
     "Missing required output field 'n'"},
    {"{ id: Int }", "Ok(receipt())", "Tool 'Shop.T' output field 'id' expects Int, got String"},
    {"{ a: Address }", "let v = { a: { city: \"a\", town: \"b\" } } Ok(v)",
     "Tool 'Shop.T' output has no field 'a.town'"},
    {"{ n: Int }", "match n { 1 -> Ok({ n: 1 }) _ -> number() }",
     "Tool 'Shop.T' output expects { n: Int }, got Int"},
    {"{ n: Int }", "let v = match n { 1 -> { n: 1 } _ -> {} } Ok(v)",
     "Missing required output field 'n'"},
    {"{ n: Int }", "let v = { n: 1 } Ok(Ok(v))",
     "Tool 'Shop.T' output expects { n: Int }, got Result["}
  ]

  # {the output, the implement block, what the caller gets for n = 1}
  @right [
    {"{ n: Int }", "let v = { n: 1 } Ok(v)", %{n: 1}},
    {"{ n: Int }", "let v = { n: n } |> Map.put(\"n\", 2) Ok(v)", %{n: 2}},
    {"{ n: Int }", "Result.map(number(), &boxed)", %{n: 5}},
    {"{ n: Int }", "Ok(j)", %{n: 1}},
    {"{ n: Int }", "memory.put(\"v\", { n: 1 })! Ok(memory.get(\"v\")!)", %{n: 1}},
    {"{ n: Int }", "match n { 1 -> Ok({ n: 1 }) _ -> Err(\"no\") }", %{n: 1}},
    {"{ n: Int }", "let v = match n { 1 -> { n: 1 } _ -> { n: 2 } } Ok(v)", %{n: 1}},
    {"{ n: Int }", "let _inner = Result.unwrap(Ok(5), 1) Ok({ n: 1 })", %{n: 1}},
    # A record can have more fields than the output
    {"{ id: String note: Option[String] }", "Ok(receipt())", %{id: "r", note: :none}},
    {"{ id: String }", "found()", %{id: "r"}},
    {"{ id: String }", "tool.call(Shop.Buy, { sku: \"a\" }) |> Result.map_err(&text)",
     %{id: "a"}},
    {"{ note: Option[Int] }", "let v = { note: 1 } Ok(v)", %{note: {:some, 1}}},
    {"{ note: Option[Int] }", "let v = { note: List.first([1]) } Ok(v)", %{note: {:some, 1}}},
    {"{ note: Option[Int] }", "let v = {} Ok(v)", %{note: :none}},
    {"{ a: Address }", "let v = { a: { city: \"Bern\" } } Ok(v)", %{a: %{city: "Bern"}}},
    {"{ mail: Email }", "let v = { mail: \"a@b.example\" } Ok(v)", %{mail: "a@b.example"}},
    {"{ level: Level }", "let v = { level: Low } Ok(v)", %{level: :low}}
  ]

  defp tool(output, implement) do
    """
    capability tool.use(Shop.T)
    type Box { n: Int }
    fn boxed(n: Int) -> Box { Box { n: n } }
    fn text(_e: ToolError) -> String { "failed" }
    tool Shop.T {
      description: "T"
      input { n: Int j: Json }
      output #{output}
      implement {
        #{implement}
      }
    }
    """
  end

  describe "the Ok of an implement block" do
    test "is the output of the tool, whatever makes it" do
      for {output, implement, message} <- @wrong do
        error = refused!(tool(output, implement))
        assert error.message =~ message
        assert error.fix_hint
        # The last expression of the block is what the tool gives
        assert error.location.line == length(String.split(@declarations, "\n")) + 11
      end
    end

    test "goes through if it fits, and the caller gets it" do
      for {{output, implement, expected}, index} <- Enum.with_index(@right) do
        module = "ToolOutput#{index}"

        code =
          tool(output, implement) <>
            "fn run() -> Json { tool.call(Shop.T, { n: 1, j: { n: 1 } })! }"

        # All tests share the registry of tools
        source = module |> source(code) |> String.replace("Shop.", module <> ".")
        assert {:module, module} = Compiler.compile_string(source), implement
        Skein.Runtime.Tool.register_module(module)
        assert {implement, module.run()} == {implement, expected}
      end
    end

    test "is not compared if the block has another error" do
      assert [%{code: "E0010"}] = errors(tool("{ n: Int }", "let v = { n: nobody } Ok(v)"))
      assert [%{code: "E0020"} = error] = errors(tool("{ n: Int }", "Ok({ m: 1, n: 1 })"))
      assert error.message == "Tool 'Shop.T' output has no field 'm'"
    end
  end

  describe "the whole output" do
    test "is no text, number, Bool, list, Option, Result, enum or function" do
      for type <-
            ~w(String Int Float Bool Uuid Email Url Instant Duration List[Json] Set[Int] Option[Json] Level) do
        error = refused!("fn f() -> #{type} { #{@buy} }")
        assert error.message =~ "expected #{type}, got the output of a tool"
        assert error.fix_hint =~ "Read the field that is needed, as in result.id"
      end

      error = refused!("fn f() -> Result[Int, ToolError] { tool.call(Shop.Buy, { sku: \"a\" }) }")
      assert error.fix_hint =~ "Read the field that is needed, as in result.id"
      # Here the other half is wrong
      error = refused!("fn f() -> Result[Short, Int] { tool.call(Shop.Buy, { sku: \"a\" }) }")
      refute error.fix_hint =~ "field"
      # The same goes for a tool of another file
      assert refused!("fn f() -> String { tool.call(Other.Tool, {})! }")
      assert refused!("fn f() -> List[Int] { [#{@buy}] }")
      assert refused!("fn f() -> Map[String, Int] { #{@buy} }")
      assert refused!("type Holder { n: Int } fn f() -> Holder { Holder { n: #{@buy} } }")
    end

    test "can be returned as a record, a map or Json, and one field of it as what it is" do
      for {type, value} <- [
            {"Short", @buy},
            {"Json", @buy},
            {"Map[String, Json]", @buy},
            {"Map[String, String]", "tool.call(Other.Tool, {})!"},
            {"Result[Short, ToolError]", "tool.call(Shop.Buy, { sku: \"a\" })"},
            {"List[Short]", "[#{@buy}, #{@find}]"},
            {"String", "#{@buy}.id"},
            {"Int", "#{@buy}.total"},
            {"Option[String]", "#{@buy}.note"},
            {"Level", "#{@find}.level"},
            {"Int", "tool.call(Other.Tool, {})!.n"}
          ] do
        assert {value, errors("fn f() -> #{type} { #{value} }")} == {value, []}
      end
    end

    test "has no operator, no form as text, and no variant" do
      for body <- [
            "let x = #{@buy} + 1",
            "let x = 1 - #{@buy}",
            "let x = #{@buy} < 3",
            "let x = -#{@buy}",
            "let x = !#{@buy}",
            "let x = #{@buy} && ok",
            "let x = #{@buy} == \"a\"",
            "let x = \"a\" == #{@buy}",
            "let x = [#{@buy}, 1]",
            "let x = [\"a\", #{@buy}]",
            "let x = match ok { true -> #{@buy} _ -> 1 }",
            "let x = match ok { true -> \"a\" _ -> #{@buy} }",
            "let x = match #{@buy} { \"a\" -> 1 _ -> 2 }"
          ] do
        assert refused_body!(body).message =~ "the output of a tool", body
      end

      error = refused_body!("let out = #{@buy} let x = \"got ${out}\"")
      assert error.message =~ "Cannot interpolate a tool output value"
      assert error.fix_hint =~ "Show the field that is needed, as in ${result.id}"

      assert [%{code: "E0022"}] = body("let x = #{@buy}!")
    end

    test "can be compared with an object, and be one of two" do
      for body <- [
            "let x = #{@buy} == #{@find}",
            "let x = #{@buy} == receipt()",
            "let x = #{@buy} == j",
            "let x = #{@buy} != memory.get(\"last\")!",
            "let x = match ok { true -> #{@buy} _ -> receipt() }",
            "let x = match ok { true -> #{@buy} _ -> { id: \"a\" } }",
            "let x = match ok { true -> #{@buy} _ -> Map.put({}, \"a\", 1) }",
            "let x = match ok { true -> memory.get(\"last\")! _ -> #{@buy} }",
            "let x = [#{@buy}, receipt()]",
            "let x = [#{@buy}, #{@find}, { id: \"a\" }]",
            "let x = [#{@buy}, j]"
          ] do
        assert {body, body(body)} == {body, []}
      end
    end
  end
end
