defmodule Skein.Integration.MapLiteralTest do
  @moduledoc """
  A map literal is a `Map[String, T]` like any other: it has the same keys as a
  map that was built with `Map.put` or that came in as JSON.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.{Handler, Memory, Store}
  alias Skein.Runtime.Stdlib.Map, as: SkeinMap

  setup do
    Store.clear_all()
    :ok
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  # The body text as it is sent, so that a name that is there twice shows.
  defp get(mod, path) do
    {:ok, status, body, :json} = Handler.dispatch(mod, :get, path, [], "")
    {status, body}
  end

  test "the functions of Map find the keys of a map literal" do
    mod =
      compile!("""
      module Prices {
        fn prices() -> Map[String, Int] { { tea: 3, cake: 5 } }
        fn get(name: String) -> Option[Int] { Map.get(prices(), name) }
        fn has(name: String) -> Bool { Map.has(prices(), name) }
        fn keys() -> List[String] { List.sort(Map.keys({ tea: 3, cake: 5 })) }
        fn delete() -> Map[String, Int] { Map.delete({ tea: 3, cake: 5 }, "tea") }
        fn change() -> Map[String, Int] { Map.put({ tea: 3 }, "tea", 4) }
        fn merge() -> Map[String, Int] { Map.merge({ tea: 3 }, Map.put({}, "tea", 4)) }
        fn is_tea(name: String, price: Int) -> Bool { name == "tea" }
        fn only_tea() -> Map[String, Int] { Map.filter({ tea: 3, cake: 5 }, &is_tea) }
        fn same() -> Bool { { tea: 3 } == Map.put({}, "tea", 3) }
      }
      """)

    assert mod.get("tea") == {:some, 3}
    assert mod.get("milk") == :none
    assert {mod.has("tea"), mod.has("milk")} == {true, false}
    assert mod.keys() == ["cake", "tea"]
    assert mod.delete() == %{"cake" => 5}
    assert mod.change() == %{"tea" => 4}
    assert mod.merge() == %{"tea" => 4}
    assert mod.only_tea() == %{"tea" => 3}
    assert mod.same()
  end

  test "a name is in the JSON once" do
    mod =
      compile!("""
      module Answer {
        capability http.in
        handler http GET "/" (req) -> {
          respond.json(200, Map.put({ a: 1 }, "a", 2))
        }
      }
      """)

    assert get(mod, "/") == {200, ~s({"a":2})}
  end

  test "a field of a map literal is still read by its name" do
    mod =
      compile!("""
      module Fields {
        fn first() -> Int {
          match List.first([{ size: 7 }]) {
            Some(it) -> it.size
            None -> 0
          }
        }
      }
      """)

    assert mod.first() == 7
  end

  test "a query finds the records that have the values of its filter" do
    mod =
      compile!("""
      module Shelf {
        capability store.table("books", Book)
        type Book {
          id: String @primary
          title: String
          lent: Bool
        }
        fn add(id: String, title: String, lent: Bool) -> Result[Book, StoreError] {
          store.books.put(Book { id: id, title: title, lent: lent })
        }
        fn titled(title: String) -> Result[Int, StoreError] {
          Ok(List.length(store.books.query({ title: title })?))
        }
        fn lent(lent: Bool) -> Result[Int, StoreError] {
          Ok(List.length(store.books.query({ lent: lent })?))
        }
        fn both() -> Result[Int, StoreError] {
          Ok(List.length(store.books.query({ title: "Dune", lent: true })?))
        }
        fn built(name: String, value: String) -> Result[Int, StoreError] {
          Ok(List.length(store.books.query(Map.put({}, name, value))?))
        }
      }
      """)

    {:ok, _} = mod.add("1", "Dune", true)
    {:ok, _} = mod.add("2", "Dune", false)
    {:ok, _} = mod.add("3", "Emma", false)

    assert mod.titled("Dune") == {:ok, 2}
    assert mod.titled("Ulysses") == {:ok, 0}
    assert mod.lent(true) == {:ok, 1}
    assert mod.lent(false) == {:ok, 2}
    assert mod.both() == {:ok, 1}
    assert mod.built("title", "Emma") == {:ok, 1}
    assert {:error, {:failed, message}} = mod.built("colour", "red")
    assert message =~ ~s(Unknown filter field "colour")
  end

  test "a filter has the value of an Option field itself, as a record literal has" do
    mod =
      compile!("""
      module Loans {
        capability store.table("loans", Loan)
        type Loan {
          id: String @primary
          reader: Option[String]
        }
        fn add(id: String, reader: Option[String]) -> Result[Loan, StoreError] {
          match reader {
            Some(name) -> store.loans.put(Loan { id: id, reader: name })
            None -> store.loans.put(Loan { id: id })
          }
        }
        fn of(reader: String) -> Result[Int, StoreError] {
          Ok(List.length(store.loans.query({ reader: reader })?))
        }
        fn like(loan: Loan) -> Result[Int, StoreError] {
          Ok(List.length(store.loans.query({ reader: loan.reader })?))
        }
      }
      """)

    {:ok, ada} = mod.add("1", {:some, "Ada"})
    {:ok, _} = mod.add("2", {:some, "Ada"})
    {:ok, nobody} = mod.add("3", :none)

    assert mod.of("Ada") == {:ok, 2}
    assert mod.of("Bo") == {:ok, 0}
    assert mod.like(ada) == {:ok, 2}
    assert mod.like(nobody) == {:ok, 1}
  end

  test "a filter finds a Float that JSON has as a whole number" do
    mod =
      compile!("""
      module Prices {
        capability http.in
        capability store.table("prices", Price)
        type Price {
          id: String @primary
          amount: Float
          old: Option[Float]
        }
        type Wanted { amount: Float }
        handler http POST "/add" (req) -> {
          let price = req.json[Price]()!
          respond.json(200, store.prices.put(price)!)
        }
        handler http POST "/find" (req) -> {
          let wanted = req.json[Wanted]()!
          respond.json(200, List.length(store.prices.query({ amount: wanted.amount })!))
        }
        fn five() -> Int { List.length(store.prices.query({ amount: 5.0 })!) }
        fn was_five() -> Int { List.length(store.prices.query({ old: 5.0 })!) }
      }
      """)

    # The JSON of 5.0 can be `5`, and the program that wrote it does not matter
    for {id, amount} <- [{"1", "5.0"}, {"2", "5"}, {"3", "5.5"}] do
      body = ~s({"id": "#{id}", "amount": #{amount}, "old": #{amount}})
      assert {:ok, 200, _, :json} = Handler.dispatch(mod, :post, "/add", [], body)
    end

    assert mod.five() == 2
    assert mod.was_five() == 2

    for amount <- ["5", "5.0"] do
      assert {:ok, 200, "2", :json} =
               Handler.dispatch(mod, :post, "/find", [], ~s({"amount": #{amount}}))
    end
  end

  test "a message that is a map literal is read like any other" do
    mod =
      compile!("""
      module Mail {
        capability queue.consume("letters")
        capability memory.kv("letters")
        type Letter { text: String }
        fn message() -> Map[String, Json] { { to: "Ada", body: { text: "hello" } } }
        handler queue "letters" (msg) -> {
          let letter = msg.json[Letter]()!
          memory.put("last", "${msg.to}: ${letter.text}")
        }
      }
      """)

    assert {:ok, _} = mod.__handler_0__(mod.message())

    assert Memory.get("letters", "last", [%{kind: "memory.kv", params: ["letters"]}]) ==
             {:ok, "Ada: hello"}
  end

  # The compiler does not know the type of a message or of a stored value, so it
  # cannot report the second case as E0020.
  test "a function that takes a record gets it through memory, but not as a map literal" do
    mod =
      compile!("""
      module Games {
        capability memory.kv("games")
        capability queue.consume("games")
        type Game { name: String }
        fn name(game: Game) -> String { game.name }
        fn record() -> Game { Game { name: "Go" } }
        fn literal() -> Map[String, String] { { name: "Go" } }
        fn stored_record() -> Result[String, MemoryError] {
          let _put = memory.put("game", record())?
          Ok(name(memory.get("game")?))
        }
        fn stored_literal() -> Result[String, MemoryError] {
          let _put = memory.put("game", literal())?
          Ok(name(memory.get("game")?))
        }
        handler queue "games" (msg) -> { memory.put("seen", name(msg)) }
      }
      """)

    assert mod.stored_record() == {:ok, "Go"}
    assert mod.__handler_0__(mod.record()) == {:ok, "Go"}
    assert_raise KeyError, fn -> mod.stored_literal() end
    assert_raise KeyError, fn -> mod.__handler_0__(mod.literal()) end
  end

  property "a map literal and the same map built with Map.put cannot be told apart" do
    name = member_of(~w(a b c id kind body))

    entries =
      map(list_of({name, integer()}, max_length: 8), &Enum.uniq_by(&1, fn {name, _} -> name end))

    check all(fields <- entries, key <- name, value <- integer(), max_runs: 40) do
      literal = Enum.map_join(fields, ", ", fn {name, value} -> "#{name}: #{value}" end)

      built =
        Enum.reduce(fields, "{}", fn {name, value}, map ->
          "Map.put(#{map}, \"#{name}\", #{value})"
        end)

      mod =
        compile!("""
        module Twins {
          capability http.in
          fn literal() -> Map[String, Int] { { #{literal} } }
          fn built() -> Map[String, Int] { #{built} }
          handler http GET "/literal" (req) -> {
            respond.json(200, Map.put({ #{literal} }, "#{key}", #{value}))
          }
          handler http GET "/built" (req) -> {
            respond.json(200, Map.put(#{built}, "#{key}", #{value}))
          }
        }
        """)

      assert mod.literal() == mod.built()
      assert SkeinMap.get(mod.literal(), key) == SkeinMap.get(mod.built(), key)
      assert get(mod, "/literal") == get(mod, "/built")
    end
  end
end
