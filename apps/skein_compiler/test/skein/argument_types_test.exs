defmodule Skein.ArgumentTypesTest do
  @moduledoc """
  What a program hands to `respond`, `idempotent`, `assert`, the filter of a query and a few
  effects has the right type (E0020). A value whose type is not known goes through.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  # What a handler can have, with its type
  @values [
    {~s|"text"|, "String"},
    {"req.body", "String"},
    {"req.params.id", "String"},
    {~s|"order ${order.id}"|, "String"},
    {"200", "Int"},
    {"order.quantity", "Int"},
    {"1.5", "Float"},
    {"true", "Bool"},
    {"order.id", "Uuid"},
    {"order.stage", "Stage"},
    {"order.email", "Email"},
    {"order.page", "Url"},
    {"order.note", "Option[String]"},
    {"order", "Order"},
    {"[1]", "List[Int]"},
    {"{ a: 1 }", "Map[String, Int]"},
    {"req", "request"},
    {"req.params", "params"},
    {"req.headers", "Map[String, String]"},
    {"store.orders.get(order.id)", "Result[Order, StoreError]"},
    {"&total", "fn(Order) -> Int"}
  ]

  @not_known [
    "order.extra",
    ~s|memory.get("k")!|,
    ~s|http.get("http://a.example/")!.body|,
    ~s|http.get("http://a.example/")!.body.text|
  ]

  defp errors(statement, test \\ "assert 1 == 1") do
    source = """
    module Shop {
      capability http.in
      capability http.out("a.example")
      capability memory.kv("ns")
      capability timer("t")
      capability event.log("e")
      capability model("anthropic", "a-model")
      capability store.table("orders", Order)
      enum Stage { Packed Sent }
      type Order {
        id: Uuid @primary
        quantity: Int
        stage: Stage
        email: Email
        page: Url
        note: Option[String]
        extra: Json
      }
      fn total(order: Order) -> Int { order.quantity }
      fn is_big(order: Order) -> Bool { order.quantity > 10 }
      fn work() -> Int { 1 }
      handler http POST "/:id" (req) -> {
        let order = req.json[Order]()!
        #{statement}
        respond.json(200, 1)
      }
      test "t" { #{test} }
    }
    """

    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  defp refused!(statement) do
    case errors(statement) do
      [%{code: "E0020"} = error] -> error
      other -> flunk("#{statement}\n#{inspect(other, pretty: true)}")
    end
  end

  describe "respond" do
    test "the status is an Int" do
      for {value, type} <- @values, kind <- ["json", "text", "html"] do
        found = errors(~s|respond.#{kind}(#{value}, "")|)

        if type == "Int" do
          assert {value, found} == {value, []}
        else
          assert [%{code: "E0020", message: message, fix_hint: hint}] = found

          assert message ==
                   "The status of 'respond.#{kind}' is an Int, got #{type}"

          assert hint =~ "respond.#{kind}(200, body)" or value =~ ~r/^req/
        end
      end
    end

    test "a status that is written out is one of HTTP" do
      for status <- ["100", "200", "404", "599"],
          do: assert(errors("respond.json(#{status}, 1)") == [])

      for status <- ["0", "2", "99", "600", "2000", "-200"] do
        error = refused!("respond.json(#{status}, 1)")
        assert error.message == "HTTP has no status #{status}: it is a number from 100 to 599"
        assert error.fix_hint =~ "200"
      end
    end

    test "the body of text and html is a String" do
      for {value, type} <- @values, kind <- ["text", "html"] do
        found = errors(~s|respond.#{kind}(200, #{value})|)

        # An Email and a Url are texts
        if type in ["String", "Email", "Url"] do
          assert {value, found} == {value, []}
        else
          assert [%{code: "E0020", message: message}] = found
          assert message == "The body of 'respond.#{kind}' is a String, got #{type}"
        end
      end
    end

    test "the hint says how the value becomes a String" do
      assert refused!("respond.text(200, order.quantity)").fix_hint =~
               "Int.to_string(value) gives its text"

      assert refused!("respond.text(200, true)").fix_hint =~ ~s|A text can hold it: "${value}"|

      assert refused!("respond.text(200, order)").fix_hint =~ "respond.json(200, body)"
      assert refused!("respond.text(200, req)").fix_hint =~ "The type of a request has no name"
    end

    test "the body of json is any value but a function" do
      for {value, type} <- @values, not String.starts_with?(type, "fn") do
        assert {value, errors("respond.json(200, #{value})")} == {value, []}
      end

      for value <- [
            "&total",
            "[&total]",
            "{ total: &total }",
            "Ok(&total)",
            "Map.put({ a: 1 }, req.body, &total)",
            "match order.quantity { 1 -> { a: 1 } _ -> { a: &total } }"
          ] do
        error = refused!("respond.json(200, #{value})")
        assert error.message =~ "The body of 'respond.json' is Json, got "
        assert error.fix_hint =~ "A function is not data"
      end
    end

    test "a value of unknown type goes through" do
      for value <- @not_known do
        assert errors("respond.json(#{value}, #{value})") == []
        assert errors("respond.text(#{value}, #{value})") == []
        assert errors("respond.html(200, #{value})") == []
      end
    end
  end

  describe "idempotent" do
    test "the key is a String" do
      for {value, type} <- @values do
        found = errors("idempotent(#{value})")

        if type in ["String", "Email", "Url"] do
          assert {value, found} == {value, []}
        else
          assert [%{code: "E0020", message: message}] = found
          assert message == "The key of 'idempotent' is a String, got #{type}"
        end
      end

      for value <- @not_known, do: assert(errors("idempotent(#{value})") == [])
    end

    test "the hint has the text around an id" do
      assert refused!("idempotent(order.id)").fix_hint =~ "Uuid.to_string(value) gives its text"
    end
  end

  describe "assert" do
    test "takes a Bool" do
      for good <- [
            "total(order()) == 1",
            "is_big(order())",
            "!is_big(order())",
            "true && 1 < 2",
            ~s|String.contains("a", "b")|
          ] do
        source_errors = errors("let a = 1 a", "assert #{good}")
        assert {good, Enum.reject(source_errors, &(&1.code == "E0010"))} == {good, []}
      end

      for {bad, type} <- [
            {"5", "Int"},
            {~s|"a"|, "String"},
            {"Ok(1)", "Result[Int, _]"},
            {"List.first([1])", "Option[Int]"},
            {"List.first([true])", "Option[Bool]"},
            {"&is_big", "fn(Order) -> Bool"}
          ] do
        assert [%{code: "E0020", message: message, fix_hint: hint}] = errors("1", "assert #{bad}")
        assert message =~ "'assert' needs a Bool, got "
        if type != "Result[Int, _]", do: assert(message =~ type)
        assert hint =~ "assert"
      end
    end

    test "takes a value of unknown type" do
      assert errors("1", ~s|assert memory.get("k")!|) |> Enum.filter(&(&1.code == "E0020")) == []
    end
  end

  describe "effects" do
    test "timer.cancel takes the ref that timer.after gives" do
      assert errors(~s|timer.cancel(timer.after(10, "a", &work)!)!|) == []
      assert errors(~s|timer.cancel(memory.get("ref")!)!|) == []

      assert refused!(~s|timer.cancel(timer.after(10, "a", &work))!|).message ==
               "Type mismatch in call to 'timer.cancel': argument 'ref' expects String, " <>
                 "got Result[String, String]"

      assert refused!("timer.cancel(5)!").message =~ "expects String, got Int"
    end

    test "what goes out as JSON has no function in it" do
      model = ~s|"a-model"|

      for {call, argument} <- [
            {~s|http.post("http://a.example/", VALUE)!|, "json"},
            {~s|http.put("http://a.example/", VALUE)!|, "json"},
            {~s|http.patch("http://a.example/", VALUE)!|, "json"},
            {~s|llm.chat(#{model}, "system", VALUE)!|, "input"},
            {~s|llm.json[Order](#{model}, "system", VALUE)!|, "input"},
            {~s|llm.stream(#{model}, "system", VALUE)!|, "input"}
          ] do
        for value <- ["order", "[1]", "{ a: order }", "req.body", ~s|memory.get("k")!|],
            do: assert(errors(String.replace(call, "VALUE", value)) == [], call)

        for value <- ["&total", "[&total]", "{ total: &total }"] do
          error = refused!(String.replace(call, "VALUE", value))
          assert error.message =~ "argument '#{argument}' expects Json, got "
          assert error.fix_hint =~ "A function is not data"
        end
      end
    end
  end

  describe "the output of a tool" do
    defp tool_errors(use, output) do
      source = """
      module Shop {
        capability http.in
        capability tool.use(Shop.Buy, Bank.Pay)
        tool Shop.Buy {
          description: "Buys"
          input { n: Int }
          output { total: Int }
          implement { Ok({ total: n }) }
        }
        type Receipt { total: Int }
        fn double(x: Int) -> Int { x * 2 }
        fn sum(xs: List[Int]) -> Int { List.length(xs) }
        fn total(receipt: Receipt) -> Int { receipt.total }
        fn keys(m: Map[String, Json]) -> Int { Map.size(m) }
        handler http POST "/" (req) -> {
          let r = tool.call(#{output}, { n: 1 })!
          respond.json(200, 1)
          #{use}
        }
      }
      """

      {:ok, %{errors: errors}} = Compiler.check_string(source)
      errors
    end

    test "is an object, and no number, text, list or map" do
      for tool <- ["Shop.Buy", "Bank.Pay"] do
        for use <- [
              "double(r)",
              "sum(r)",
              "respond.text(200, r)",
              "respond.json(r, 1)",
              "String.length(r)",
              "List.length(r)",
              "Int.max(r, 3)",
              "Int.to_string(r)",
              "List.map([r], &double)",
              "keys(r)",
              "Map.size(r)"
            ] do
          assert [%{code: "E0020", message: message, fix_hint: hint}] = tool_errors(use, tool)
          assert message =~ "the output of a tool"
          assert hint =~ "Read the field that is needed, as in result.id"
        end

        for use <- [
              "double(r.total)",
              "total(r)",
              "Int.max(r.total, 3)",
              "List.map([r], &total)",
              "List.contains([r], r)",
              "respond.json(200, r)",
              "respond.json(200, [r])",
              "respond.json(r.total, r.total)"
            ],
            do: assert({use, tool_errors(use, tool)} == {use, []})
      end
    end
  end

  describe "the filter of a query" do
    test "names fields of the record, with a value of their type" do
      for filter <- [
            "{}",
            "{ quantity: 1 }",
            "{ id: order.id, stage: Stage.Packed }",
            "{ stage: order.stage }",
            "{ email: req.body, page: req.body }",
            "{ email: order.email }",
            "{ note: \"x\" }",
            "{ note: order.note }",
            "{ note: order.email }",
            "{ email: order.page }",
            "{ quantity: match req.body { \"a\" -> 1 _ -> 2 } }",
            "match req.body { \"a\" -> { quantity: 1 } _ -> { note: \"a\" } }",
            "Map.put({ quantity: 1 }, req.body, 2)",
            "Map.delete({ quantity: 1, extra: 2 }, req.body)",
            "order",
            ~s|memory.get("filter")!|,
            ~s|{ quantity: memory.get("n")! }|
          ],
          do: assert({filter, errors("store.orders.query(#{filter})!")} == {filter, []})
    end

    test "and nothing else" do
      for {filter, message} <- [
            {"{ quantty: 1 }", "Unknown field 'quantty' in the filter of store.orders.query"},
            {"{ quantity: \"1\" }",
             "Field 'quantity' in the filter of store.orders.query expects Int, got String"},
            {"{ stage: \"Packed\" }",
             "Field 'stage' in the filter of store.orders.query expects Stage, got String"},
            {"{ id: req.params.id }",
             "Field 'id' in the filter of store.orders.query expects Uuid, got String"},
            {"{ note: 1 }",
             "Field 'note' in the filter of store.orders.query expects String, got Int"},
            {"match req.body { \"a\" -> { quantity: 1 } _ -> { quantity: \"1\" } }",
             "Field 'quantity' in the filter of store.orders.query expects Int, got String"},
            {"match req.body { \"a\" -> { quantity: 1 } _ -> { quantty: 1 } }",
             "Unknown field 'quantty' in the filter of store.orders.query"},
            {"5", "The filter of store.orders.query is a map, got Int"},
            {"order.id", "The filter of store.orders.query is a map, got Uuid"}
          ] do
        assert {filter, refused!("store.orders.query(#{filter})!").message} == {filter, message}
      end

      assert refused!("store.orders.query({ quantty: 1 })!").fix_hint ==
               "Did you mean 'quantity'? 'Order' has fields: email, extra, id, note, page, quantity, stage"

      assert refused!("store.orders.query({ id: req.params.id })!").fix_hint =~ "Uuid.parse(text)"
    end
  end

  property "an accepted answer is one that can be sent" do
    check all(
            {status, status_type} <- member_of(@values),
            {body, body_type} <- member_of(@values),
            kind <- member_of(["json", "text", "html"])
          ) do
      sent? =
        status_type == "Int" and
          if(kind == "json",
            do: not String.starts_with?(body_type, "fn"),
            else: body_type in ["String", "Email", "Url"]
          )

      assert errors("respond.#{kind}(#{status}, #{body})") == [] == sent?
    end
  end
end
