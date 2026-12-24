defmodule Skein.TypeParameterTest do
  @moduledoc """
  A type has the number of parameters that it takes (E0056), wherever a program can write
  one, and there is one error for each that has not.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  # Every place where a program can write a type. Each text is one line, and the type is
  # the only thing that can be wrong with it.
  @places %{
    "a field" => "type T { f: TYPE }",
    "a variant" => "enum E { A(f: TYPE) }",
    "a parameter" => "fn f(x: TYPE) -> Int { g(x) } fn g(x: Int) -> Int { f(x) }",
    "a return type" => "fn f(x: Int) -> TYPE { x } fn g() -> Int { f(1) }",
    "the input of a tool" =>
      "tool T { input { x: TYPE } output { y: Int } implement { Ok({ y: x }) } }",
    "the output of a tool" =>
      "tool T { input { x: Int } output { y: TYPE } implement { Ok({ y: x }) } }",
    "a request" =>
      "capability http.in handler http POST \"/\" (req) -> { respond.json(200, req.json[TYPE]()!) }",
    "a message" =>
      "capability queue.consume(\"q\") handler queue \"q\" (msg) -> { let x = msg.json[TYPE]()! let y = f(x) } fn f(x: Int) -> Int { x }",
    "a model" =>
      "capability model(\"anthropic\", \"m\") fn f() -> Int { llm.json[TYPE](\"m\", \"s\", \"i\")! }",
    "a state" =>
      "agent A { state { n: TYPE } enum Phase { W -> [] } on start(n: Int) -> { transition(Phase.W) } on phase(Phase.W) -> { let x = state.n trace.annotate(\"n\", x) stop() } }",
    "the start of an agent" =>
      "agent A { state { n: Int } enum Phase { W -> [] } on start(n: TYPE) -> { transition(Phase.W) } on phase(Phase.W) -> { trace.annotate(\"n\", state.n) stop() } }",
    "a function of an agent" =>
      "agent A { enum Phase { W -> [] } on start() -> { trace.annotate(\"n\", f(1)) transition(Phase.W) } on phase(Phase.W) -> { stop() } fn f(n: TYPE) -> TYPE { n } }"
  }

  @wrong [
    {"Int[String]", "'Int' takes 0 type parameter(s), got 1", "Int"},
    {"Json[Int]", "'Json' takes 0 type parameter(s), got 1", "Json"},
    {"U[Int]", "'U' takes 0 type parameter(s), got 1", "U"},
    {"List", "'List' takes 1 type parameter(s), got 0", "List[T]"},
    {"Map", "'Map' takes 2 type parameter(s), got 0", "Map[K, V]"},
    {"Option", "'Option' takes 1 type parameter(s), got 0", "Option[T]"},
    {"List[Int, String]", "'List' takes 1 type parameter(s), got 2", "List[T]"},
    {"Set[Int, Int]", "'Set' takes 1 type parameter(s), got 2", "Set[T]"},
    {"Map[Int]", "'Map' takes 2 type parameter(s), got 1", "Map[K, V]"},
    {"Result[Int]", "'Result' takes 2 type parameter(s), got 1", "Result[T, E]"}
  ]

  for {place, declaration} <- @places do
    test "#{place} is right with the right number" do
      source = String.replace(unquote(declaration), "TYPE", "Int")
      assert errors("module M {\ntype U { a: Int }\n#{source}\n}") == []
    end

    test "#{place} with a wrong number is one error" do
      for {type, message, form} <- @wrong do
        source = String.replace(unquote(declaration), "TYPE", type)
        uses = length(String.split(unquote(declaration), "TYPE")) - 1

        errors = errors("module M {\ntype U { a: Int }\n#{source}\n}")

        assert Enum.map(errors, &{&1.code, &1.message}) ==
                 List.duplicate({"E0056", message}, uses)

        for error <- errors do
          assert %{severity: :error, fix_code: ^form, fix_changes: :code} = error
          assert error.fix_hint =~ "'#{form}'"
          %{line: 3, col: column} = error.location
          assert source |> String.slice((column - 1)..-1//1) |> String.starts_with?(type)
        end
      end
    end

    # An agent did not look at the types of its functions
    test "#{place} with an unknown type is an error at the type" do
      source = String.replace(unquote(declaration), "TYPE", "Nope")

      assert Enum.any?(
               errors("module M {\ntype U { a: Int }\n#{source}\n}"),
               &(&1.code == "E0024" and &1.message == "Unknown type 'Nope'")
             )
    end
  end

  test "the signature of a stand-in has one error" do
    source = """
    module M {
      capability uuid
      fn f() -> Uuid { uuid.new() }
      scenario "s" {
        capability uuid { implement() -> Uuid[Int] { "6ba7b810-9dad-41d1-80b4-00c04fd430c8" } }
        expect { assert Uuid.to_string(f()) != "" }
      }
    }
    """

    assert [%{code: "E0056", location: %{line: 5}}] = errors(source)
  end

  # Nothing can be a value of such a type, so do not ask for one
  test "a function that returns something unknown has no error about its return type" do
    for {type, column} <- [{"Option", 22}, {"List[List]", 27}, {"Result[Int]", 22}] do
      assert [%{code: "E0056", location: %{col: ^column}}, %{code: "E0010"}] =
               errors("module M { fn f() -> #{type} { None } }")
    end
  end

  test "a wrong number inside a type" do
    assert [%{code: "E0056", message: "'Int' takes 0" <> _, location: %{col: 25}}] =
             errors("module M { fn f(x: List[Int[Int]]) -> Int { List.length(x) } }")
  end

  test "an agent in a file of its own" do
    source = """
    agent A {
      enum Phase { W -> [] }
      on start(n: List) -> { trace.annotate("n", n) transition(Phase.W) }
      on phase(Phase.W) -> { stop() }
      fn f(n: Nope) -> Int[Int] { n }
    }
    """

    assert [{"E0056", 3}, {"E0024", 5}, {"E0056", 5}] =
             for(error <- errors(source), do: {error.code, error.location.line})
  end

  test "empty brackets" do
    # In some languages this is a list of texts
    for declaration <- [
          "type T { f: String[] }",
          "enum E { A(f: String[]) }",
          "fn f() -> List[] { [] }",
          "capability http.in handler http POST \"/\" (req) -> { req.json[String[]]() }"
        ] do
      assert [%{code: "E0001"} = error] = errors("module M { #{declaration} }")
      assert error.message == "There is no type between '[' and ']'"
      assert error.fix_hint =~ "'List[String]'"
    end
  end

  test "two types for a call that takes one" do
    source = ~s|module M { fn f() -> Int { llm.json[Int, Int]("m", "s", "i")! } }|
    assert [%{code: "E0001", message: "Expected ']', got 'comma'"}] = errors(source)
  end

  property "any number of parameters but the right one is an error" do
    takes = %{
      "Int" => 0,
      "Url" => 0,
      "Option" => 1,
      "List" => 1,
      "Set" => 1,
      "Map" => 2,
      "Result" => 2
    }

    check all(
            name <- member_of(Map.keys(takes)),
            given <- list_of(member_of(["Int", "String"]), max_length: 4)
          ) do
      type = if given == [], do: name, else: "#{name}[#{Enum.join(given, ", ")}]"
      codes = for error <- errors("module M { type T { f: #{type} } }"), do: error.code
      assert codes == if(length(given) == takes[name], do: [], else: ["E0056"])
    end
  end

  describe "a type parameter on a call" do
    test "is an error if the call takes none" do
      for {call, callee} <- [
            {"h[Int](1)", "'h'"},
            {"List.length[Int]([1])", "'List.length'"},
            {"E.A[Int](1)", "'E.A'"},
            {"Ok[Int](1)", "'Ok'"},
            {"memory.get[Int](\"a\")", "'memory.get'"},
            {"store.t.get[Int](1)", "this call"},
            {"respond.json[Int](200, 1)", "'respond.json'"},
            {"tool.call[T](Shop.Price, { a: 1 })", "'tool.call'"},
            {"1 |> h[Int]()", "'h'"}
          ] do
        source = """
        module M {
          capability http.in
          capability memory.kv("a")
          capability store.table("t", T)
          capability tool.use(Shop.Price)
          type T { id: Int @primary }
          enum E { A(x: Int) }
          fn h(x: Int) -> Int { x }
          handler http GET "/" (req) -> {
            let x = #{call}
            respond.text(200, "ok")
          }
        }
        """

        assert [error] = errors(source)
        assert %{code: "E0056", severity: :error, location: %{line: 10}} = error
        assert error.message == "A type parameter on #{callee}, which takes none"
        assert error.fix_hint =~ "Delete"
      end
    end
  end
end
