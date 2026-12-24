defmodule Skein.Integration.ResponseBodyTest do
  @moduledoc """
  The body of an HTTP response, from a real server and from a stand-in.

  A test is only worth something if the stand-in behaves like the server. So
  the tools here run twice, once against a server on this machine and once
  against an `implement` block that gives the same answer, and both runs must
  have the same outcome.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.{Dynamic, EventStore, Memory, Tool}

  # The refund tool, as section 8.4 of the spec prints it.
  @spec_file Path.expand("../../../../../docs/SKEIN_SPEC.md", __DIR__)
  @external_resource @spec_file
  @refund_tool ~r/^  tool Stripe\.CreateRefund \{.*?^  \}$/ms
               |> Regex.run(File.read!(@spec_file))
               |> hd()

  defmodule Service do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(answer), do: answer

    @impl true
    def call(conn, {status, content_type, body}) do
      {:ok, _request_body, conn} = read_body(conn)
      conn |> put_resp_content_type(content_type) |> send_resp(status, body)
    end
  end

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:bandit)
    :ok
  end

  setup do
    Skein.TestPrograms.unload()
    Tool.clear_registry()
    EventStore.clear()
    on_exit(fn -> Tool.clear_registry() end)
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  # Starts a server that gives one answer, and returns its address.
  defp serve(answer) do
    server =
      start_supervised!(
        {Bandit, plug: {Service, answer}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  # Calls `tool` against the server, and then in a scenario where `stub` answers.
  # The scenario fails unless its outcome is the same. Returns the outcome.
  defp outcome(tool_source, tool, input, stub) do
    mod =
      compile!("""
      module Shop {
        capability http.out("127.0.0.1")
        capability tool.use(#{tool})
        capability memory.kv("shop")

        #{tool_source}

        fn call_the_server() -> Result[String, MemoryError] {
          memory.put("outcome", tool.call(#{tool}, #{input}))?
          Ok("done")
        }

        scenario "the same outcome without the server" {
          capability tool.use(#{tool}) {
            capability http.out("127.0.0.1") {
              implement(req: HttpRequest) -> Result[HttpResponse, HttpError] { Ok(#{stub}) }
            }
          }
          expect {
            assert tool.call(#{tool}, #{input}) == memory.get("outcome")!
          }
        }
      }
      """)

    Tool.register_module(mod)
    assert mod.call_the_server() == {:ok, "done"}
    assert mod.__test_0__() == :ok

    {:ok, outcome} = Memory.get("shop", "outcome", [%{kind: "memory.kv", params: ["shop"]}])
    outcome
  end

  describe "the refund tool of the spec" do
    @input ~s({ customer_id: "cus_1", amount: 2500 })

    defp refund_tool(url) do
      assert @refund_tool =~ "https://api.stripe.com"
      String.replace(@refund_tool, "https://api.stripe.com", url)
    end

    test "reads the fields of the body" do
      url = serve({200, "application/json", ~s({"id":"re_1","amount":2500,"status":"succeeded"})})

      stub = """
      HttpResponse {
        status: 200,
        body: { id: "re_1", amount: 2500, status: "succeeded" },
        headers: {}
      }
      """

      assert outcome(refund_tool(url), "Stripe.CreateRefund", @input, stub) ==
               {:ok, %{id: "re_1", amount: 2500, status: "succeeded"}}
    end

    test "an error status is an Err, from a stub too" do
      url = serve({402, "application/json", ~s({"error":"card declined"})})

      stub =
        ~s(HttpResponse { status: 402, body: { error: "card declined" }, headers: {} })

      assert {:error, {:execution_error, "Stripe.CreateRefund", message}} =
               outcome(refund_tool(url), "Stripe.CreateRefund", @input, stub)

      assert message =~ "402"
      assert message =~ "card declined"
    end
  end

  describe "a body" do
    defp fetch_tool(url, output, value) do
      """
      enum State { Draft Live }
      tool Shop.Fetch {
        description: "Fetch"
        input { path: String }
        output { value: #{output} }
        implement {
          let response = http.get("#{url}/${path}")!
          Ok({ value: #{value} })
        }
      }
      """
    end

    defp fetched(answer, output, value, stub_body) do
      stub = "HttpResponse { status: 200, body: #{stub_body}, headers: {} }"
      tool = answer |> serve() |> fetch_tool(output, value)
      outcome(tool, "Shop.Fetch", ~s({ path: "x" }), stub)
    end

    @page {200, "application/json", ~s({"page":{"items":[{"id":7},{"id":8}],"state":"Live"}})}
    @stub_page "{ page: { items: [{ id: 7 }, { id: 8 }], state: State.Live } }"

    test "is read at any depth" do
      assert fetched(@page, "Json", "response.body.page.items", @stub_page) ==
               {:ok, %{value: [%{"id" => 7}, %{"id" => 8}]}}
    end

    test "can be read with Map.get, in a test too" do
      assert fetched(
               @page,
               "Bool",
               ~s|Option.is_some(Map.get(response.body, "page"))|,
               @stub_page
             ) == {:ok, %{value: true}}
    end

    test "gives an enum field its variant when it leaves through a declared output" do
      assert fetched(@page, "State", "response.body.page.state", @stub_page) ==
               {:ok, %{value: :live}}
    end

    test "gives an enum field its variant in a stored record" do
      order = """
      type Order { id: String @primary, state: State }
      capability store.table("orders", Order)
      """

      save = """
      match response.body.page.state {
        found -> {
          store.orders.put(Order { id: "o1", state: found })!
          match store.orders.get("o1")!.state { Live -> "is live"  Draft -> "is a draft" }
        }
      }
      """

      stub = "HttpResponse { status: 200, body: #{@stub_page}, headers: {} }"
      tool = order <> (@page |> serve() |> fetch_tool("String", save))

      assert outcome(tool, "Shop.Fetch", ~s({ path: "x" }), stub) == {:ok, %{value: "is live"}}
    end

    test "that is text stays text" do
      assert fetched({200, "text/plain", "hello"}, "String", "response.body", ~s("hello")) ==
               {:ok, %{value: "hello"}}
    end

    test "that is text holding JSON is read as JSON, whatever the server calls it" do
      assert fetched(
               {200, "text/plain", ~s({"id":"a"})},
               "String",
               "response.body.id",
               ~S("{\"id\":\"a\"}")
             ) ==
               {:ok, %{value: "a"}}
    end

    test "that is a list stays a list" do
      assert fetched({200, "application/json", "[1,2]"}, "List[Int]", "response.body", "[1, 2]") ==
               {:ok, %{value: [1, 2]}}
    end

    test "has the header names in lower case, as they are from a server" do
      stub = ~s|HttpResponse { status: 200, body: {}, headers: Map.put({}, "X-Kind", "draft") }|
      url = serve({200, "application/json", "{}"})
      has_kind = ~s|Option.is_some(Map.get(response.headers, "content-type"))|

      assert {:ok, %{value: true}} =
               url
               |> fetch_tool(
                 "Bool",
                 "#{has_kind} || Option.is_some(Map.get(response.headers, \"x-kind\"))"
               )
               |> outcome("Shop.Fetch", ~s({ path: "x" }), stub)
    end
  end

  describe "a field that is not there" do
    defp read(value, expression) do
      mod =
        compile!("""
        module Reader {
          capability memory.kv("reader")
          fn read() -> Result[Json, MemoryError] {
            let it = memory.get("it")?
            Ok(#{expression})
          }
        }
        """)

      {:ok, _} = Memory.put("reader", "it", value, [%{kind: "memory.kv", params: ["reader"]}])
      mod.read()
    end

    test "is named, with the fields that are" do
      error =
        assert_raise Dynamic.FieldError, fn -> read(%{"id" => 1, "stauts" => 2}, "it.status") end

      assert error.message ==
               "There is no field 'status' in this value. Its fields are: id, stauts."
    end

    test "a value that has no fields says what it is" do
      error = assert_raise Dynamic.FieldError, fn -> read(%{"id" => "x"}, "it.id.name") end

      assert error.message ==
               "Cannot read the field 'name': the value is text, not an object."
    end

    test "fails the tool that read it, with that message" do
      url = serve({200, "application/json", ~s({"refund_id":"re_1"})})
      mod = compile!("module Shop { capability http.out(\"127.0.0.1\") #{refund_tool(url)} }")
      Tool.register_module(mod)

      error =
        assert_raise Dynamic.FieldError, fn ->
          Tool.call("Stripe.CreateRefund", %{"customer_id" => "cus_1", "amount" => 1}, [
            %{kind: "tool.use", params: ["Stripe.CreateRefund"]}
          ])
        end

      assert error.message == "There is no field 'id' in this value. Its fields are: refund_id."
    end
  end

  describe "in the guard of a match arm" do
    setup do
      mod =
        compile!("""
        module Guards {
          capability memory.kv("guards")
          type Limit { most: Int }
          fn size() -> Result[String, MemoryError] {
            let it = memory.get("it")?
            let limit = Limit { most: 100 }
            Ok(match it.amount {
              0 -> "none"
              n if it.vip && n < 1000 -> "vip"
              n if n < limit.most -> "small"
              n if it.state.flagged -> "flagged"
              _ -> "large"
            })
          }
        }
        """)

      caps = [%{kind: "memory.kv", params: ["guards"]}]

      size = fn value ->
        {:ok, _} = Memory.put("guards", "it", value, caps)
        mod.size()
      end

      {:ok, size: size}
    end

    test "a field is read by name, and the arms are tried in order", %{size: size} do
      body = fn amount, vip, flagged ->
        %{"amount" => amount, "vip" => vip, "state" => %{"flagged" => flagged}}
      end

      assert size.(body.(0, true, false)) == {:ok, "none"}
      assert size.(body.(500, true, false)) == {:ok, "vip"}
      assert size.(body.(5, false, false)) == {:ok, "small"}
      assert size.(body.(500, false, true)) == {:ok, "flagged"}
      assert size.(body.(500, false, false)) == {:ok, "large"}
    end

    test "&& and || stop as soon as the answer is known" do
      mod =
        compile!("""
        module Checks {
          capability memory.kv("checks")
          fn both() -> Result[String, MemoryError] {
            let it = memory.get("it")?
            Ok(match it.kind {
              kind if kind == "paid" && it.amount > 5 -> "large"
              kind if kind == "paid" && !(it.amount > 5) && it.amount > 1 -> "small"
              _ -> "other"
            })
          }
          fn either() -> Result[String, MemoryError] {
            let it = memory.get("it")?
            Ok(match it.kind {
              kind if kind == "free" || it.amount == 0 -> "nothing to pay"
              _ -> "to pay"
            })
          }
        }
        """)

      check = fn function, value ->
        {:ok, _} = Memory.put("checks", "it", value, [%{kind: "memory.kv", params: ["checks"]}])
        apply(mod, function, [])
      end

      assert check.(:both, %{"kind" => "free"}) == {:ok, "other"}
      assert check.(:both, %{"kind" => "paid", "amount" => 9}) == {:ok, "large"}
      assert check.(:both, %{"kind" => "paid", "amount" => 2}) == {:ok, "small"}
      assert check.(:both, %{"kind" => "paid", "amount" => 1}) == {:ok, "other"}
      assert_raise Dynamic.FieldError, fn -> check.(:both, %{"kind" => "paid"}) end

      assert check.(:either, %{"kind" => "free"}) == {:ok, "nothing to pay"}
      assert check.(:either, %{"kind" => "paid", "amount" => 0}) == {:ok, "nothing to pay"}
      assert check.(:either, %{"kind" => "paid", "amount" => 3}) == {:ok, "to pay"}
      assert_raise Dynamic.FieldError, fn -> check.(:either, %{"kind" => "paid"}) end
    end

    test "a missing field is an error, not an arm that quietly never matches", %{size: size} do
      error = assert_raise Dynamic.FieldError, fn -> size.(%{"amount" => 5}) end
      assert error.message =~ "There is no field 'vip'"
    end
  end
end
