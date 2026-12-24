defmodule Skein.ReservedFieldNameTest do
  @moduledoc """
  Before a `:` a reserved word is the name of a field, as it is after a dot.

  `type` and `match` are common keys of JSON, and a program that talks to another service
  does not choose its keys. Each test compiles a program and runs it.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.{Compiler, Lexer}
  alias Skein.Runtime.{EventStore, Handler, Store, Tool}

  setup do
    Skein.TestPrograms.unload()
    on_exit(fn -> Skein.TestPrograms.unload() end)
  end

  defp compile!(source) do
    assert {:module, module} = Compiler.compile_string(source)
    module
  end

  defp errors(source) do
    assert {:error, errors} = Compiler.compile_string(source)
    errors
  end

  test "every reserved word names a field in a type, a record, a map and a tool" do
    for word <- Lexer.keywords() do
      module =
        compile!("""
        module Hook {
          capability tool.use(Hook.Double)
          type Event { #{word}: Int, seen: Bool }

          tool Hook.Double {
            input { #{word}: Int, by: Int }
            output { #{word}: Int, note: String }
            implement { Ok({ #{word}: input.#{word} * by, note: "${input.#{word}}" }) }
          }

          fn event(n: Int) -> Event { Event { #{word}: n, seen: true } }
          fn number(event: Event) -> Int { event.#{word} }
          fn counts(n: Int) -> Map[String, Int] { { #{word}: n } }
          fn call() -> Int { tool.call(Hook.Double, { #{word}: 3, by: 2 })!.#{word} }
        }
        """)

      Tool.register_module(module)
      assert {word, module.number(module.event(2))} == {word, 2}
      assert module.counts(2) == %{word => 2}
      assert {word, module.call()} == {word, 6}
      Tool.clear_registry()
    end
  end

  test "every reserved word names a field of an event" do
    fields = Enum.map_join(Lexer.keywords(), ", ", &"#{&1}: 1")
    agent = compile!("agent A { on start() -> { emit Seen { #{fields} } stop() } }")
    EventStore.clear()
    {:ok, pid} = Skein.Runtime.Agent.start(agent, %{})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    [event] = EventStore.query(kind: :user_event, event: "Seen")
    assert event.data |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort() == Lexer.keywords()
  end

  property "JSON with any of these keys comes in, is kept and goes out as it was" do
    check all(
            words <- uniq_list_of(member_of(Lexer.keywords()), min_length: 1),
            numbers <- list_of(integer(), length: length(words)),
            max_runs: 15
          ) do
      module =
        compile!("""
        module Hook {
          capability http.in
          capability store.table("events", Event)
          type Event {
            id: String @primary
            #{Enum.map_join(words, "\n", &"#{&1}: Int")}
          }
          handler http POST "/" (req) -> {
            let event = req.json[Event]()?
            let _id = store.events.put(event)!
            respond.json(200, store.events.query({ #{hd(words)}: event.#{hd(words)} })!)
          }
        }
        """)

      Store.clear_all()
      sent = words |> Enum.zip(numbers) |> Map.new() |> Map.put("id", "a")

      assert {:ok, 200, body, :json} =
               Handler.dispatch(module, :post, "/", [], Jason.encode!(sent))

      assert Jason.decode!(body) == [sent]
    end
  end

  test "the fields of a record can stand on lines of their own, without commas" do
    module =
      compile!("""
      module Lines {
        type Step {
          kind: String
          match: Option[Int]
          type: String @default("none")
          let: Int
        }
        fn step(n: Int) -> Step {
          Step {
            kind: "k"
            type: { "t" }
            let: match n { 1 -> n + 1 _ -> -n }
          }
        }
      }
      """)

    assert module.step(1) == %{kind: "k", match: :none, type: "t", let: 2}
  end

  test "without a ':' the word is what it was: a block, a match and a stop() are no maps" do
    module =
      compile!("""
      module Blocks {
        fn picked(b: Bool) -> Int {
          let n = { match b { true -> { let one = 1 one } false -> { 2 } } }
          { let two = n * 2 two }
        }
        fn yes() -> Bool { { true } }
        fn count(b: Bool) -> String { "${b}" }
      }
      """)

    assert {module.picked(true), module.picked(false), module.yes()} == {2, 4, true}
  end

  describe "an input of a tool" do
    defp tool_source(input, implement) do
      """
      module Hook {
        capability tool.use(Hook.T)
        tool Hook.T {
          input { #{input} }
          output { kind: String }
          implement { #{implement} }
        }
        fn call(input: Map[String, String]) -> String { tool.call(Hook.T, input)!.kind }
      }
      """
    end

    test "is read as input.type, also in a match, a guard and a call" do
      for implement <- [
            "Ok({ kind: input.type })",
            "Ok({ kind: String.trim(input.type) })",
            ~s|match input.type { "a" -> Ok({ kind: "a" }) other -> Ok({ kind: other }) }|,
            ~s|match on_day { d if d == input.type -> Ok({ kind: "same" }) _ -> Ok({ kind: "a" }) }|
          ] do
        module = compile!(tool_source("type: String, on_day: String", implement))
        Tool.register_module(module)
        assert module.call(%{type: "a", on_day: "monday"}) == "a"
        Tool.clear_registry()
      end
    end

    test "has its own type, and nothing else is read like this" do
      assert [%{code: "E0020"} | _] = errors(tool_source("type: Int", "Ok({ kind: input.type })"))

      assert [%{message: "Unknown identifier 'input'"} = error | _] =
               errors(tool_source("type: String, amount: Int", "Ok({ kind: input.amount })"))

      assert error.fix_hint =~ "(input.type, amount) — use these names"
    end

    test "a variable called 'input' goes first" do
      source = """
      module Hook {
        type Inner { type: String }
        tool Hook.T {
          input { input: Inner, type: Int }
          output { kind: String }
          implement { Ok({ kind: input.type }) }
        }
        tool Hook.U {
          input { type: Int }
          output { kind: String }
          implement { let input = Inner { type: "inner" } Ok({ kind: input.type }) }
        }
      }
      """

      Tool.register_module(compile!(source))
      caps = [%{kind: "tool.use", params: ["Hook.T"]}, %{kind: "tool.use", params: ["Hook.U"]}]
      inner = %{type: "inner"}
      assert {:ok, %{kind: "inner"}} = Tool.call("Hook.T", %{input: inner, type: 1}, caps)
      assert {:ok, %{kind: "inner"}} = Tool.call("Hook.U", %{type: 1}, caps)
      Tool.clear_registry()
    end

    test "the word alone is an error that says how to read the field" do
      # The next line is another expression, whatever it starts with
      next_lines =
        for line <- [
              "Ok({ kind: t })",
              "let u = t",
              "(1 + 2)",
              ~s("a"),
              "7",
              "{ 1 }",
              "String.trim(t)"
            ],
            do: "let t = type\n#{line}"

      others = [
        "Ok({ kind: type })",
        ~s|match type { _ -> Ok({ kind: "a" }) }|,
        ~S|Ok({ kind: "a ${type}" })|,
        ~S|Ok({ kind: "${on_day} ${type.x}" })|
      ]

      for implement <- next_lines ++ others do
        assert [error] = errors(tool_source("type: String, on_day: String", implement))
        assert error.message == "Expected an expression, got 'type'"
        assert error.fix_hint =~ "read after a dot: event.type, or input.type in a tool"
      end
    end

    # `tool` starts `tool.call(...)`, and `true` is a value
    test "the word alone is an error for every reserved word but the values true and false" do
      for word <- Lexer.keywords() -- ["true", "false"],
          kind <- [word, ~s("${#{word}}")] do
        assert [%{code: "E0001"}] =
                 errors(tool_source("#{word}: String", "Ok({ kind: #{kind} })"))
      end
    end
  end

  test "a word that is a call, without its parentheses: the error shows the call" do
    source = "agent A { on start() -> { stop } }"
    assert [error] = errors(source)
    assert error.message == "Expected an expression, got 'stop'"
    assert error.fix_hint =~ "Write stop(). A field with this name is read after a dot"
    assert {:ok, fixed} = Skein.Error.Edit.apply_fix(source, error)
    assert fixed == "agent A { on start() -> { stop() } }"

    for {word, call} <- [
          {"suspend", "suspend(reason)"},
          {"transition", "transition(Phase.Name)"},
          {"idempotent", "idempotent(key)"}
        ] do
      assert [%{fix_code: nil} = error] = errors("agent A { on start() -> { #{word} } }")
      assert error.fix_hint =~ "Write #{call}. "
    end
  end

  describe "the key of a map in quotes" do
    defp map_source(entry),
      do: "module M { fn f(k: String) -> Map[String, Int] { { #{entry} } } }"

    test "the error says to leave the quotes out, and the fix does it" do
      for {entry, name} <- [
            {~s("type": 1), "type"},
            {~s("text": 1), "text"},
            {~s(a: 1, "b_2": 2), "b_2"}
          ] do
        source = map_source(entry)
        assert [error] = errors(source)
        assert {error.code, error.fix_code} == {"E0001", name}
        assert error.message == "The name of a field is written without quotes"
        assert error.fix_hint == "Write #{name}: instead of \"#{name}\":"
        assert {:ok, fixed} = Skein.Error.Edit.apply_fix(source, error)
        assert compile!(fixed).f("k") |> Map.has_key?(name)
      end
    end

    test "a key that is no name: the error shows the function that takes it" do
      for key <- ["content-type", "", "Type", "a b", "${k}", "x-${k}", "1st"] do
        assert [error] = errors(map_source(~s("#{key}": 1)))
        assert {error.code, error.fix_code} == {"E0001", nil}
        assert error.message == "The name of a field is written without quotes"
        assert error.fix_hint =~ "Map.put(map, key, value)"
      end

      module =
        compile!("""
        module M {
          fn f(k: String) -> Map[String, Int] { Map.put(Map.put({ a: 1 }, "content-type", 2), k, 3) }
        }
        """)

      assert module.f("k") == %{"a" => 1, "content-type" => 2, "k" => 3}
    end

    test "the same in a record, a type, a tool and an event" do
      for source <- [
            ~s|module M { type T { a: Int } fn f() -> T { T { "a": 1 } } }|,
            ~s|module M { type T { "a": Int } }|,
            ~s|module M { tool M.T { input { "a": Int } output { b: Int } implement { Ok({ b: 1 }) } } }|,
            ~s|agent A { on start() -> { emit Seen { "a": 1 } stop() } }|
          ] do
        assert [%{fix_code: "a"} = error] = errors(source)
        assert {:ok, fixed} = Skein.Error.Edit.apply_fix(source, error)
        assert fixed == String.replace(source, ~s("a":), "a:")
      end
    end
  end
end
