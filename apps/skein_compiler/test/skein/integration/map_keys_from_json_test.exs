defmodule Skein.Integration.MapKeysFromJsonTest do
  @moduledoc """
  The keys of a JSON object are texts. For a `Map[K, V]` the runtime reads each as a `K`, so
  that a program finds it, and the compiler refuses a `K` that no text stands for.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.Handler
  alias Skein.Runtime.Tool

  @uuid "7d8f4a6e-9f57-4a7b-8c56-0f0f6f1c9a11"

  setup do
    Skein.TestPrograms.unload()
    Tool.clear_registry()

    on_exit(fn ->
      Tool.clear_registry()
      Skein.TestPrograms.unload()
    end)
  end

  defp source(key, read, more \\ "") do
    """
    module Stock {
      capability http.in
      enum Size { Small Large }
      enum Shape { Round Box(side: Int) }
      type Place { row: Int }
      #{more}
      handler http POST "/" (req) -> {
        let m = req.json[Map[#{key}, Int]]()!
        #{read}
      }
    }
    """
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("#{inspect(errors, pretty: true)}\n#{source}")
    end
  end

  defp post(mod, body) do
    {:ok, status, answer, :json} = Handler.dispatch(mod, :post, "/", [], Jason.encode!(body))
    {status, Jason.decode!(answer)}
  end

  test "a program finds the keys that JSON has as texts" do
    for {key, text, value} <- [
          {"Int", "12", "12"},
          {"Int", "-3", "-3"},
          {"Int", "0", "0"},
          {"Bool", "true", "1 == 1"},
          {"String", "12", ~s("12")},
          {"Uuid", @uuid, ~s|Uuid.parse("#{@uuid}")!|},
          {"Instant", "2026-07-02T12:00:00Z", ~s|Instant.parse("2026-07-02T12:00:00Z")!|},
          {"Duration", "PT1M30S", "Duration.seconds(90)"},
          {"Size", "Large", "Size.Large"}
        ] do
      mod =
        compile!(
          source(key, "respond.json(200, { one: Map.get(m, #{value}), all: Map.keys(m), m: m })")
        )

      assert {200, %{"one" => 7, "all" => [_], "m" => written}} = post(mod, %{text => 7})
      # A Duration is written in seconds
      assert written == if(key == "Duration", do: %{"PT90S" => 7}, else: %{text => 7})
      assert post(mod, %{}) == {200, %{"all" => [], "m" => %{}}}
    end
  end

  test "a text that is no key of the type is refused, and the answer names it" do
    for {key, text, violation} <- [
          {"Int", "abc", ~s(key "abc": expected integer)},
          {"Int", "1.0", ~s(key "1.0": expected integer)},
          {"Int", "01", ~s(key "01": expected integer)},
          {"Int", "+1", ~s(key "+1": expected integer)},
          {"Int", " 1", ~s(key " 1": expected integer)},
          {"Int", "", ~s(key "": expected integer)},
          {"Bool", "yes", ~s(key "yes": expected boolean)},
          {"Uuid", "u1", ~s(key "u1": expected a uuid)},
          {"Size", "small", ~s(key "small": must be one of "Large", "Small", got "small")}
        ] do
      mod = compile!(source(key, "respond.json(200, m)"))
      assert {400, %{"violations" => [^violation]}} = post(mod, %{text => 7})
    end
  end

  test "two texts for one key are refused, and none of the two is lost" do
    mod = compile!(source("Duration", "respond.json(200, m)"))

    assert {400, %{"violations" => ["two keys are the same: \"PT1M\" and \"PT60S\""]}} =
             post(mod, %{"PT1M" => 1, "PT60S" => 2})
  end

  test "a Uuid and an Instant are found, however JSON writes them" do
    for {key, sent, others} <- [
          {"Uuid", String.upcase(@uuid), [@uuid, String.capitalize(@uuid)]},
          {"Instant", "2026-07-02T14:00:00+02:00",
           ["2026-07-02T12:00:00Z", "2026-07-02 13:00:00+01:00"]}
        ] do
      mod =
        compile!("""
        module Stock {
          capability http.in
          type Asked { counts: Map[#{key}, Int], one: #{key}, text: String }
          handler http POST "/" (req) -> {
            let asked = req.json[Asked]()!
            respond.json(200, {
              one: Map.get(asked.counts, asked.one),
              text: Map.get(asked.counts, #{key}.parse(asked.text)!)
            })
          }
        }
        """)

      for text <- [sent | others] do
        body = %{"counts" => %{sent => 7}, "one" => text, "text" => text}
        assert post(mod, body) == {200, %{"one" => 7, "text" => 7}}

        body = %{"counts" => %{text => 7}, "one" => sent, "text" => sent}
        assert post(mod, body) == {200, %{"one" => 7, "text" => 7}}
      end

      [other | _] = others
      body = %{"counts" => %{sent => 1, other => 2}, "one" => sent, "text" => sent}
      assert {400, %{"violations" => ["counts: two keys are the same: " <> _]}} = post(mod, body)
    end
  end

  test "a map in a record, a list and the input of a tool" do
    mod =
      compile!("""
      module Stock {
        capability http.in
        capability tool.use(Stock.Count)
        type Shelf { places: Map[Int, Int] }
        tool Stock.Count {
          description: "Counts"
          input { shelf: Map[Int, Int], at: Int }
          output { found: Map[Int, Int] }
          implement {
            let found = Option.unwrap(Map.get(shelf, at), 0)
            Ok({ found: Map.put(shelf, at + 1, found) })
          }
        }
        fn at_two(shelf: Shelf) -> Int { Option.unwrap(Map.get(shelf.places, 2), 0) }
        handler http POST "/" (req) -> {
          let shelves = req.json[List[Shelf]]()!
          let first = List.first(shelves)
          let sum = List.reduce(List.map(shelves, &at_two), 0, &add)
          match first {
            Some(shelf) -> {
              let counted = tool.call(Stock.Count, { shelf: shelf.places, at: 2 })!
              respond.json(200, { sum: sum, next: Map.get(counted.found, 3) })
            }
            None -> respond.json(404, "nothing")
          }
        }
        fn add(a: Int, b: Int) -> Int { a + b }
      }
      """)

    Tool.register_module(mod)

    assert post(mod, [%{"places" => %{"2" => 5}}, %{"places" => %{"2" => 4, "9" => 1}}]) ==
             {200, %{"sum" => 9, "next" => 5}}

    # A model gives the input of a tool as JSON
    assert {:ok, %{found: %{1 => 8, 2 => 8}}} =
             Tool.call(
               "Stock.Count",
               %{"shelf" => %{"1" => 8}, "at" => 1},
               [%{kind: "tool.use", params: ["Stock.Count"]}]
             )

    assert {400, %{"violations" => [~s(value[0].places: key "x": expected integer)]}} =
             post(mod, [%{"places" => %{"x" => 5}}])
  end

  describe "a key that no text stands for" do
    test "is an error where JSON is read" do
      for {key, name} <- [
            {"Place", "Place"},
            {"Shape", "Shape"},
            {"Float", "Float"},
            {"List[Int]", "List[Int]"},
            {"Option[Int]", "Option[Int]"},
            {"Map[Int, Int]", "Map[Int, Int]"}
          ],
          {read, called} <- [
            {"req.json[Map[#{key}, Int]]()!", "req.json"},
            {"req.json[Box]()!", "req.json"},
            {"req.json[List[Option[Box]]]()!", "req.json"},
            {"req.json[Boxed]()!", "req.json"},
            {"llm.json[Box](\"claude-sonnet-4-20250514\", \"s\", \"i\")!", "llm.json"}
          ] do
        {:ok, %{errors: errors}} =
          Compiler.check_string("""
          module Stock {
            capability http.in
            capability model("anthropic", "claude-sonnet-4-20250514")
            enum Shape { Round Box(side: Int) }
            type Place { row: Int }
            type Box { places: Map[#{key}, Int], next: Option[Box] }
            enum Boxed { Nothing Full(box: Box) }
            handler http POST "/" (req) -> {
              let m = #{read}
              respond.json(200, m)
            }
          }
          """)

        assert [%{code: "E0020", location: %{line: 9}} = error] = errors

        assert error.message ==
                 "'#{called}' cannot read a Map[#{name}, Int]: a key in JSON is a text, and " <>
                   "no text stands for #{if name =~ ~r/^[AEIO]/, do: "an", else: "a"} #{name}"

        assert error.fix_hint =~ "read a list of records"
      end
    end

    test "is fine where the map stays in the program" do
      mod =
        compile!("""
        module Board {
          type Place { row: Int }
          fn at(row: Int) -> Option[Int] {
            let board = board()
            Map.get(board, Place { row: row })
          }
          fn board() -> Map[Place, Int] { Map.put({}, Place { row: 1 }, 5) }
        }
        """)

      assert mod.at(1) == {:some, 5}
      assert mod.at(2) == :none
    end
  end

  property "every whole number is a key, and no other text is" do
    mod = compile!(source("Int", "respond.json(200, List.map(Map.keys(m), &next))", "
      fn next(n: Int) -> Int { n + 1 }"))

    check all(numbers <- uniq_list_of(integer(), max_length: 5), text <- string(:printable)) do
      assert {200, next} = post(mod, Map.new(numbers, &{Integer.to_string(&1), 1}))
      assert Enum.sort(next) == numbers |> Enum.map(&(&1 + 1)) |> Enum.sort()

      expected = if text =~ ~r/\A(0|-?[1-9][0-9]*)\z/, do: 200, else: 400
      assert {^expected, _} = post(mod, %{text => 1})
    end
  end
end
