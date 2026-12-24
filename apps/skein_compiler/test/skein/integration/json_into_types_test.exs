defmodule Skein.Integration.JsonIntoTypesTest do
  @moduledoc """
  What comes in as JSON is a value of its type, and nothing more.

  A `Float` that a client or a model wrote as `5` is 5.0 in the program, so every function
  for a `Float` takes it, and `==` compares it. A field that the type does not have is left
  out, so a program cannot store it or send it on without knowing. Each test sends the same
  JSON through one of the places where a program reads JSON against a type.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.{CapabilityStack, Handler, Memory, Store, Tool}

  @item ~s({"id": "tea", "price": 5, "was": 6, "steps": [7, 7.5], "by_size": {"xl": 9}, "is_admin": true})

  # What the program answers for this item, and only for exactly this one
  @seen %{
    "price" => "5.0",
    "same" => true,
    "item" => %{
      "id" => "tea",
      "price" => 5.0,
      "was" => 6.0,
      "steps" => [7.0, 7.5],
      "by_size" => %{"xl" => 9.0}
    }
  }

  @program """
  module Till {
    capability http.in
    capability queue.consume("items")
    capability model("example", "m")
    capability memory.kv("till")
    capability store.table("items", Item)
    capability tool.use(Till.Read)

    type Item {
      id: String @primary
      price: Float @min(0)
      was: Option[Float]
      steps: List[Float]
      by_size: Map[String, Float]
    }
    type Seen { price: String, same: Bool, item: Item }

    fn tea() -> Item {
      Item { id: "tea", price: 5.0, was: 6.0, steps: [7.0, 7.5], by_size: { xl: 9.0 } }
    }

    fn seen(item: Item) -> Seen {
      let price = Float.to_string(item.price)
      Seen { price: price, same: List.contains([tea()], item), item: item }
    }

    tool Till.Read {
      input { item: Item }
      output { item: Item }
      implement { Ok({ item: item }) }
    }

    fn ask() -> Result[Item, LlmError] { llm.json[Item]("m", "An item", "tea") }
    fn remembered() -> Item { memory.get("item")! }

    handler http POST "/request" (req) -> { respond.json(200, seen(req.json[Item]()?)) }
    handler http POST "/model" (req) -> { respond.json(200, seen(ask()!)) }
    handler http POST "/tool" (req) -> {
      respond.json(200, seen(tool.call(Till.Read, { item: remembered() })!.item))
    }
    handler http POST "/store" (req) -> {
      let _key = store.items.put(remembered())!
      respond.json(200, List.map(store.items.query({ price: 5.0 })!, &seen))
    }
    handler queue "items" (msg) -> { memory.put("seen", seen(msg.json[Item]()!))! }

    scenario "a stand-in for the model" {
      capability model("example", "m") {
        implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
          Ok(LlmResponse { text: "ITEM" })
        }
      }
      expect {
        assert seen(ask()!).same
      }
    }

    golden "a recorded run" from trace "TRACE" {
      assert seen(ask()!).same
      assert seen(tool.call(Till.Read, { item: tea() })!.item).same
    }
  }
  """

  setup do
    Skein.TestPrograms.unload()
    Memory.clear_all()
    Store.clear_all()
    on_exit(fn -> Skein.TestPrograms.unload() end)
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    trace = Path.join(tmp_dir, "trace.json")

    File.write!(trace, """
    [{"kind": "llm", "method": "json", "response": #{Jason.encode!(@item)}},
     {"kind": "tool", "method": "call", "name": "Till.Read", "response": {"item": #{@item}}}]
    """)

    source =
      @program
      |> String.replace("TRACE", trace)
      |> String.replace("ITEM", String.replace(@item, "\"", "\\\""))

    assert {:module, module} = Compiler.compile_string(source)
    Tool.register_module(module)
    on_exit(&Tool.clear_registry/0)
    %{module: module}
  end

  defp post(module, path, body \\ "") do
    {:ok, status, text, :json} = Handler.dispatch(module, :post, path, [], body)
    {status, Jason.decode!(text)}
  end

  # A value in memory has no type, so the compiler cannot say what is in it
  defp remember(module) do
    caps = [%{kind: "memory.kv", params: ["till"]}]
    {:ok, _} = Memory.put("till", "item", Jason.decode!(@item), Jason.decode!(@item), caps)
    module
  end

  test "in a request", %{module: module} do
    assert post(module, "/request", @item) == {200, @seen}
  end

  test "in a message, as text and as a value of the program", %{module: module} do
    for body <- [@item, Jason.decode!(@item)] do
      module.__handler_4__(%{body: body})
      caps = [%{kind: "memory.kv", params: ["till"]}]
      assert {:ok, %{price: "5.0", same: true}} = Memory.get("till", "seen", caps)
    end
  end

  test "in the answer of a model", %{module: module} do
    provider = fn _request -> {:ok, %{text: @item}} end
    envelope = %{tool: "T", providers: %{"model" => provider}, nested: %{}}

    assert CapabilityStack.with_envelope(envelope, fn -> post(module, "/model") end) ==
             {200, @seen}
  end

  test "in the input and the output of a tool", %{module: module} do
    assert module |> remember() |> post("/tool") == {200, @seen}
  end

  test "in a record that goes into a store", %{module: module} do
    assert module |> remember() |> post("/store") == {200, [@seen]}
  end

  test "in a stand-in, and in a recorded run", %{module: module} do
    assert module.__test_0__() == :ok
    assert module.__test_1__() == :ok
  end

  test "an integer that no Float can hold is a violation, and not a crash", %{module: module} do
    body = String.replace(@item, "5,", "1#{String.duplicate("0", 400)},")

    assert post(module, "/request", body) ==
             {400,
              %{
                "error" => "validation_failed",
                "violations" => ["price: out of range for a Float"]
              }}
  end
end
