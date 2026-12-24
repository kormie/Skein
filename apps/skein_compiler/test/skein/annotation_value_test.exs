defmodule Skein.AnnotationValueTest do
  @moduledoc """
  The value of an annotation (spec section 4.2) is in the JSON Schema as it is written,
  and a limit holds when the program runs. Any other value is an error (E0025).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.CodeGen.SchemaGen
  alias Skein.Compiler
  alias Skein.Runtime.JsonSchema

  # The field to test is on line 6.
  defp program(field),
    do: """
    module M {
    enum Stage { Packed InTransit }
    enum Event { Placed Shipped(code: String) }
    type Money { amount: Int }
    type T {
    f: #{field}
    }
    }
    """

  defp errors(field) do
    {:ok, %{errors: errors}} = Compiler.check_string(program(field))
    errors
  end

  # The JSON Schema of the field, as the code generator writes it.
  defp schema(field) do
    {:ok, tokens} = Skein.Lexer.tokenize(program(field))
    {:ok, ast} = Skein.Parser.parse(tokens)

    env =
      Map.new(ast.declarations, fn
        %Skein.AST.TypeDecl{name: name} = decl -> {name, {:type, decl}}
        %Skein.AST.EnumDecl{name: name} = decl -> {name, {:enum, decl}}
      end)

    {:type, type} = env["T"]
    SchemaGen.to_json_schema(type, env)["properties"]["f"]
  end

  defp allows?(field, value), do: match?({:ok, _}, JsonSchema.decode(value, schema(field)))

  describe "numbers" do
    test "a negative limit is the limit" do
      for {field, below, limit, above} <- [
            {"Int @min(-5) @max(-2)", -6, -5, -1},
            {"Float @min(-90.0) @max(90.0)", -90.5, -90.0, 90.5}
          ] do
        assert errors(field) == []
        assert schema(field)["minimum"] == limit
        assert allows?(field, limit)
        refute allows?(field, below)
        refute allows?(field, above)
      end
    end

    property "any number limits a field, and is a default" do
      check all(
              low <- one_of([integer(), float(min: -1.0e6, max: 1.0e6)]),
              size <- positive_integer()
            ) do
        type = if is_integer(low), do: "Int", else: "Float"
        [low, high] = for n <- [low, low + size], do: n |> Jason.encode!() |> plain()
        field = "#{type} @min(#{low}) @max(#{high}) @default(#{low})"

        assert errors(field) == []
        {low, high} = {Jason.decode!(low), Jason.decode!(high)}
        assert %{"minimum" => ^low, "maximum" => ^high, "default" => ^low} = schema(field)
        assert allows?(field, low) and allows?(field, high)
        refute allows?(field, low - 1) or allows?(field, high + 1)
      end
    end

    test "a compiled program keeps to a negative limit" do
      {:module, mod} =
        Compiler.compile_string("""
        module Weather {
          capability tool.use(Weather.Clothes)
          tool Weather.Clothes {
            input { celsius: Float @min(-90.0) @max(60.0) }
            output { layers: Int @min(-1) }
            implement { Ok({ layers: -1 }) }
          }
          fn layers(celsius: Float) -> Int {
            match tool.call(Weather.Clothes, { celsius: celsius }) {
              Ok(out) -> out.layers
              Err(ToolError.ValidationError(t, violations)) -> List.length(violations)
              Err(_) -> 99
            }
          }
        }
        """)

      Skein.Runtime.Tool.register_module(mod)
      assert mod.layers(-90.0) == -1
      assert mod.layers(-90.5) == 1
    end

    # A whole number is a number, but half a one is never an Int
    test "a Float takes a whole number, and an Int no other" do
      field = "Float @min(0) @max(1) @default(1)"
      assert errors(field) == []
      assert %{"minimum" => 0, "maximum" => 1, "default" => 1} = schema(field)

      for annotation <- ["@min(0.5)", "@max(5.0)", "@default(1.0)"] do
        assert [%{code: "E0025"} = error] = errors("Int " <> annotation)
        assert error.message =~ "needs a value of type Int"
        assert error.fix_hint =~ "a whole number"
        assert error.fix_hint =~ "A number with a decimal point needs a Float"
      end
    end
  end

  describe "a value that cannot be used" do
    # {type, annotation, the end of the message, what the hint shows}
    @not_written_out [
      {"Int", "@min(limit)", "a value of type Int", "@min(1)"},
      {"Int", "@min(1 + 2)", "a value of type Int", "@min(1)"},
      {"Float", "@max(-limit)", "a value of type Float", "@max(0.5)"},
      {"String", ~S|@one_of(["${x}"])|, "a list of different texts", ~s|@one_of(["a", "b"])|},
      {"String", ~S|@description("${x}")|, "a value of type String", ~s|@description("text")|},
      {"Option[Int]", "@default(None)", "a value of type Int", "@default(1)"},
      {"Duration", "@default(Duration.seconds(5))", "a value of type Duration",
       ~s|@default("PT30S")|}
    ]

    for {type, annotation, needs, shown} <- @not_written_out do
      test "#{type} #{annotation} is not written out" do
        hint =
          "Write the value out as in JSON, such as '#{unquote(shown)}'. It cannot be a " <>
            "name, a calculation or a text with '${...}'"

        assert_refused(unquote(type), unquote(annotation), unquote(needs), hint)
        assert errors("#{unquote(type)} #{unquote(shown)}") == []
      end
    end

    @texts "a list of at least one text, and of no text twice"
    @seconds "a length of time in whole seconds, without months or years"
    @uuid ~s|@default("6ba7b810-9dad-41d1-80b4-00c04fd430c8")|

    # {type, annotation, the end of the message, what the hint says and shows}
    @not_of_the_type [
      {"Int", "@min", "a value of type Int", "a whole number", "@min(1)"},
      {"Int", ~s|@min("a")|, "a value of type Int", "a whole number", "@min(1)"},
      {"Float", ~s|@max("a")|, "a value of type Float", "a number", "@max(0.5)"},
      {"String", "@one_of", "a list of different texts", @texts, ~s|@one_of(["a", "b"])|},
      {"String", ~s|@one_of("a")|, "a list of different texts", @texts, ~s|@one_of(["a", "b"])|},
      {"String", "@one_of([1, 2])", "a list of different texts", @texts, ~s|@one_of(["a", "b"])|},
      {"String", "@one_of([])", "a list of different texts", @texts, ~s|@one_of(["a", "b"])|},
      {"String", ~s|@one_of(["a", "a"])|, "a list of different texts", @texts,
       ~s|@one_of(["a", "b"])|},
      {"String", "@description(5)", "a value of type String", "a text", ~s|@description("text")|},
      {"String", "@description", "a value of type String", "a text", ~s|@description("text")|},
      {"Int", "@default", "a value of type Int", "a whole number", "@default(1)"},
      {"Int", ~s|@default("a")|, "a value of type Int", "a whole number", "@default(1)"},
      {"Option[Int]", ~s|@default("a")|, "a value of type Int", "a whole number", "@default(1)"},
      {"Option[Option[Int]]", ~s|@default("a")|, "a value of type Int", "a whole number",
       "@default(1)"},
      {"Bool", "@default(1)", "a value of type Bool", "true or false", "@default(true)"},
      {"Uuid", ~s|@default("a")|, "a value of type Uuid", "a uuid", @uuid},
      {"Instant", ~s|@default("soon")|, "a value of type Instant",
       "a date and a time with a time zone", ~s|@default("2026-01-31T09:00:00Z")|},
      {"Duration", ~s|@default("P1M")|, "a value of type Duration", @seconds,
       ~s|@default("PT30S")|},
      {"Duration", ~s|@default("PT0.5S")|, "a value of type Duration", @seconds,
       ~s|@default("PT30S")|},
      {"Email", ~s|@default("ada")|, "a value of type Email", "an email address",
       ~s|@default("ada@example.com")|},
      {"Url", ~s|@default("/home")|, "a value of type Url", "a full URL",
       ~s|@default("https://example.com")|},
      {"Stage", ~s|@default("Lost")|, "a value of type Stage", ~s|one of "Packed", "InTransit"|,
       ~s|@default("Packed")|},
      {"List[Int]", ~s|@default(["a"])|, "a value of type List[Int]",
       "a list in which each value is a whole number", "@default([1])"},
      {"List[Option[Int]]", ~s|@default(["a"])|, "a value of type List[Option[Int]]",
       "a list in which each value is a whole number", "@default([1])"},
      {"List[Money]", "@default([{ amount: 1 }])", "a value of type List[Money]",
       "a list in which each value is one of type Money, which an annotation cannot hold",
       "@default([])"},
      {"Set[Int]", "@default([1, 1])", "a value of type Set[Int]",
       "a list without repeats in which each value is a whole number", "@default([1])"},
      {"Map[String, Int]", ~s|@default({ a: "b" })|, "a value of type Map[String, Int]",
       "a map from a text to a whole number", "@default({})"},
      # The names in a map are texts, so no Int is one
      {"Map[Int, Int]", "@default({ a: 1 })", "a value of type Map[Int, Int]",
       "a map from a whole number to a whole number", "@default({})"}
    ]

    for {type, annotation, needs, what, shown} <- @not_of_the_type do
      test "#{type} #{annotation} is not of the type" do
        hint = "Such a value is #{unquote(what)}, as in '#{unquote(shown)}'"
        assert_refused(unquote(type), unquote(annotation), unquote(needs), hint)
        assert errors("#{unquote(type)} #{unquote(shown)}") == []
      end
    end

    defp assert_refused(type, annotation, needs, hint) do
      assert [error] = errors("#{type} #{annotation}")
      "@" <> name = annotation |> String.split("(") |> hd()

      assert %{code: "E0025", severity: :error, location: %{line: 6}} = error
      assert error.message == "'@#{name}' needs #{needs}"
      assert error.fix_hint == hint
    end

    # As in JSON, and there is one way to write it
    test "a variant of an enum as a program writes it" do
      for value <- ["Stage.InTransit", "InTransit"] do
        assert [error] = errors("Stage @default(#{value})")
        assert error.code == "E0025"
        assert error.fix_hint =~ ~s|'@default("InTransit")'|
        assert %{fix_code: ~s|@default("InTransit")|, fix_changes: :code} = error
      end

      assert errors(~s|Stage @default("InTransit")|) == []
      assert %{"default" => "InTransit"} = schema(~s|Stage @default("InTransit")|)
    end

    test "a value for an annotation that takes none" do
      for {name, value} <- [{"primary", "3"}, {"unique", ~s|"x"|}] do
        assert [error] = errors("String @#{name}(#{value})")
        assert %{code: "E0025", fix_code: fix_code, fix_changes: :code} = error
        assert error.message == "'@#{name}' takes no value"
        assert fix_code == "@#{name}"
        assert errors("String @#{name}") == []
      end
    end

    test "a default for a type whose values need more than one kind of text or number" do
      for {type, value} <- [
            {"Money", "{ amount: 1 }"},
            {"Money", "Money { amount: 1 }"},
            {"Event", ~s|"Placed"|},
            {"Result[Int, String]", "1"},
            {"Option[Money]", "{ amount: 1 }"}
          ] do
        assert [error] = errors("#{type} @default(#{value})")
        assert %{code: "E0025", fix_code: nil} = error
        assert error.message =~ "cannot have a '@default'"
        assert error.fix_hint =~ "Delete it"
      end
    end

    # The type is wrong already, and nothing else can be said about its values
    test "is not reported when the type is wrong" do
      assert [%{code: "E0024"}] = errors("Nope @min(1) @default(1)")
      assert [%{code: "E0024"}] = errors("List[Nope] @default([1])")
      assert [%{code: "E0056"}] = errors("Int[String] @min(1) @default(1)")
      assert [%{code: "E0056"}] = errors("List[List] @default(1)")
    end
  end

  describe "two annotations that do not agree" do
    test "limits between which there is no value" do
      assert [error] = errors("Int @min(9) @max(5)")
      assert %{code: "E0025", location: %{line: 6, col: 17}} = error
      assert error.message == "'@max' is below '@min'"
      assert error.fix_hint == "Change one of the two"

      assert errors("Int @min(5) @max(5)") == []
    end

    test "a default that is not allowed" do
      for {field, message} <- [
            {"Int @default(7) @max(5)", "'@default' is above '@max'"},
            {"Int @min(-1) @default(-2)", "'@default' is below '@min'"},
            {~s|String @default("c") @one_of(["a", "b"])|, "'@default' is not in '@one_of'"}
          ] do
        assert [error] = errors(field)
        assert %{code: "E0025", message: ^message} = error
        assert error.fix_hint == "Change one of the two"
      end

      assert errors(~s|String @default("b") @one_of(["a", "b"])|) == []
    end
  end

  describe "where an annotation has an effect" do
    test "the limits of a number are not for a list or an Option of numbers" do
      for type <- ["Option[Int]", "List[Int]"], annotation <- ["@min(1)", "@max(1)"] do
        assert [%{code: "E0025", message: message}] = errors("#{type} #{annotation}")
        assert message =~ "can only be applied to Int or Float, got #{type}"
      end
    end

    # No table holds the input or the output of a tool
    test "a key is not for a tool" do
      for {part, other} <- [{"input", "output"}, {"output", "input"}],
          name <- ["primary", "unique"] do
        {:ok, %{errors: errors}} =
          Compiler.check_string("""
          module M {
            tool T {
              #{part} { id: String @#{name} }
              #{other} { id: String }
              implement { Ok({ id: id }) }
            }
          }
          """)

        assert [%{code: "E0025", location: %{line: 3}} = error] = errors
        assert error.message == "'@#{name}' has no effect on a field of a tool"
        assert error.fix_hint =~ "Delete it"
      end
    end
  end

  describe "the data of a variant" do
    @actions """
    module Refunds {
      enum Action {
        Refund(cents: Int @min(1) @max(5000), note: Option[String] @description("Why"))
        Deny(reason: String @one_of(["fraud", "late"]) @default("late"))
        Wait
      }
      type Holder { action: Action }
    }
    """

    test "has annotations, and they are in the JSON Schema" do
      {:ok, tokens} = Skein.Lexer.tokenize(@actions)
      {:ok, %{declarations: [action, holder]}} = Skein.Parser.parse(tokens)
      schema = SchemaGen.to_json_schema(holder, %{"Action" => {:enum, action}})
      schema = schema["properties"]["action"]

      properties =
        Map.new(schema["oneOf"], &{&1["properties"]["type"]["const"], &1["properties"]})

      assert %{"minimum" => 1, "maximum" => 5000} = properties["Refund"]["cents"]
      assert %{"description" => "Why"} = properties["Refund"]["note"]
      assert %{"enum" => ["fraud", "late"], "default" => "late"} = properties["Deny"]["reason"]
    end

    test "has the same rules as the fields of a type" do
      for {field, message} <- [
            {"n: Int @min(5) @max(1)", "'@max' is below '@min'"},
            {"n: Int @min(1.5)", "'@min' needs a value of type Int"},
            {"n: String @max(1)",
             "Annotation @max can only be applied to Int or Float, got String"},
            {"n: Int @mn(1)", "There is no annotation '@mn'"},
            {"n: Int @primary", "'@primary' has no effect on the data of a variant"},
            {"n: Int @unique", "'@unique' has no effect on the data of a variant"}
          ] do
        source = "module M {\nenum E { A(m: Int) B(#{field}) }\n}"
        {:ok, %{errors: errors}} = Compiler.check_string(source)
        assert [%{code: "E0025", location: %{line: 2}, message: ^message}] = errors
      end

      {:ok, %{errors: errors}} =
        Compiler.check_string("module M { enum E { A(n: Int @min(1) @min(2)) } }")

      assert [%{code: "E0011", message: "Duplicate definition: '@min' is already given" <> _}] =
               errors
    end
  end

  describe "syntax" do
    # `f: Int @min(5` used to lose the limit
    test "an annotation is closed" do
      for field <- ["Int @min(5", ~s|String @description("a"|, "Int @min(5, g: Int"] do
        assert [%{code: "E0001", message: "Expected ')'" <> _}] = errors(field)
      end
    end

    test "empty brackets hold no value" do
      for field <- ["Int @min()", "String @primary()"],
          do: assert([%{code: "E0001"}] = errors(field))
    end
  end

  # What a value can be, as a program writes it. If JSON can read it, it is in the JSON
  # Schema like this.
  @values [
    "0",
    "3",
    "-3",
    "1.5",
    "-1.5",
    "true",
    ~s|""|,
    ~s|"a"|,
    ~s|"Packed"|,
    ~s|"PT5S"|,
    ~s|"P1M"|,
    ~s|"ada@example.com"|,
    ~s|"https://example.com/a"|,
    ~s|"2026-01-31T09:00:00Z"|,
    ~s|"6ba7b810-9dad-41d1-80b4-00c04fd430c8"|,
    "[]",
    "[1, 2]",
    "[1, 1]",
    ~s|["a", "b"]|,
    "[[1]]",
    "{}",
    "limit",
    "Stage.Packed",
    "1 + 1",
    "&f",
    ~S|"${x}"|,
    ~S|["a", "${x}"]|,
    "{ a: 1 }",
    "{ a: -1.5, b: limit }"
  ]
  @scalars ~w(Int Float String Bool Uuid Instant Duration Email Url Json Stage)

  defp type_gen do
    one_of([
      member_of(@scalars),
      map(
        {member_of(["Option", "List", "Set"]), member_of(@scalars)},
        fn {holder, type} -> "#{holder}[#{type}]" end
      ),
      map(member_of(@scalars), &"Map[String, #{&1}]"),
      map(member_of(@scalars), &"List[List[#{&1}]]")
    ])
  end

  defp as_json("{ a: 1 }"), do: {:ok, %{"a" => 1}}

  defp as_json(value),
    do: if(String.contains?(value, "${"), do: {:error, :not_fixed}, else: Jason.decode(value))

  # 1.0e6 is not Skein
  defp plain(number) do
    case Jason.decode!(number) do
      whole when is_integer(whole) -> number
      float -> :erlang.float_to_binary(float, [:short, {:decimals, 6}])
    end
  end

  property "a default is one that the type allows, or an error" do
    check all(type <- type_gen(), value <- member_of(@values), max_runs: 400) do
      field = "#{type} @default(#{value})"

      right? =
        case as_json(value) do
          {:ok, json} -> match?({:ok, _}, JsonSchema.decode(json, schema(type)))
          {:error, _} -> false
        end

      case errors(field) do
        [] ->
          assert right?, "#{field} is accepted"
          {:ok, json} = as_json(value)
          assert %{"default" => ^json} = schema(field)

        [error] ->
          refute right?, "#{field} is refused: #{error.message}"
          assert error.code == "E0025"
      end
    end
  end

  @keywords %{"min" => "minimum", "max" => "maximum", "one_of" => "enum"}
            |> Map.put("description", "description")

  property "an annotation is in the JSON Schema as it is written, or an error" do
    check all(
            type <- type_gen(),
            name <- member_of(Map.keys(@keywords)),
            value <- member_of(@values),
            max_runs: 400
          ) do
      field = "#{type} @#{name}(#{value})"

      case errors(field) do
        [] ->
          {:ok, json} = as_json(value)
          assert schema(field) == Map.put(schema(type), @keywords[name], json)

        [error] ->
          assert error.code == "E0025"
      end
    end
  end
end
