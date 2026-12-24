defmodule Skein.Runtime.ToolEnvelopeTest do
  @moduledoc """
  In a scenario, `tool.call` runs the tool with the envelope that the scenario has
  for it, and an effect of the tool (here `uuid`) asks the `implement` provider in
  that envelope first. Outside a scenario `tool.call` only runs the tool.
  """
  use ExUnit.Case, async: false

  alias Skein.Runtime.{CapabilityStack, Http, LiveEffectError, Llm, Nondeterminism, Tool}

  setup do
    Tool.clear_registry()
    CapabilityStack.clear()
    on_exit(fn -> CapabilityStack.clear() end)
    :ok
  end

  @caps [%{kind: "tool.use", params: ["Ids.New"]}]

  defp register_uuid_tool do
    Tool.register("Ids.New", %{}, fn _input -> {:ok, %{id: Nondeterminism.uuid()}} end)
  end

  # Runs `fun` as a scenario that declares these envelopes, and these providers for
  # its own calls.
  defp in_scenario(envelopes, providers \\ %{}, fun),
    do: CapabilityStack.with_envelope(%{providers: providers, nested: envelopes}, fun)

  defp envelope(tool, providers, nested \\ %{}),
    do: %{tool: tool, providers: providers, nested: nested}

  test "tool.call runs the tool with its envelope, and the scenario goes on with its own" do
    register_uuid_tool()
    envelopes = %{"Ids.New" => envelope("Ids.New", %{"uuid" => fn -> "TOOL" end})}

    in_scenario(envelopes, %{"uuid" => fn -> "SCENARIO" end}, fn ->
      assert Nondeterminism.uuid() == "SCENARIO"
      assert {:ok, %{id: "TOOL"}} = Tool.call("Ids.New", %{}, @caps)
      assert Nondeterminism.uuid() == "SCENARIO"
    end)

    assert CapabilityStack.depth() == 0
  end

  test "a tool does not get the providers of the scenario" do
    register_uuid_tool()
    envelopes = %{"Ids.New" => envelope("Ids.New", %{})}

    in_scenario(envelopes, %{"uuid" => fn -> "SCENARIO" end}, fn ->
      assert {:ok, %{id: id}} = Tool.call("Ids.New", %{}, @caps)
      assert id != "SCENARIO"
    end)
  end

  test "in a scenario, a tool without an envelope is refused, with what to write" do
    register_uuid_tool()

    error =
      assert_raise LiveEffectError, fn ->
        in_scenario(%{}, fn -> Tool.call("Ids.New", %{}, @caps) end)
      end

    assert error.message =~ "The scenario calls tool 'Ids.New'"
    assert error.message =~ "`capability tool.use(Ids.New) { ... }` directly in the scenario"
  end

  test "outside a scenario, tool.call only runs the tool (live uuid)" do
    register_uuid_tool()

    assert {:ok, %{id: id}} = Tool.call("Ids.New", %{}, @caps)
    # A live v4 UUID, not a provider value.
    assert is_binary(id)
    assert id != "PROVIDED-UUID"
    assert String.length(id) == 36
  end

  test "a nested tool envelope controls a nested tool.call's effects" do
    # Outer tool calls the inner tool; the inner tool mints a uuid. The nested
    # envelope under Outer controls Inner's uuid provider.
    Tool.register("Inner.Make", %{}, fn _input -> {:ok, %{id: Nondeterminism.uuid()}} end)

    Tool.register("Outer.Run", %{}, fn _input ->
      caps = [%{kind: "tool.use", params: ["Inner.Make"]}]
      {:ok, inner} = Tool.call("Inner.Make", %{}, caps)
      {:ok, %{inner_id: inner.id}}
    end)

    inner = envelope("Inner.Make", %{"uuid" => fn -> "NESTED-UUID" end})
    caps = [%{kind: "tool.use", params: ["Outer.Run"]}]

    in_scenario(%{"Outer.Run" => envelope("Outer.Run", %{}, %{"Inner.Make" => inner})}, fn ->
      assert {:ok, %{inner_id: "NESTED-UUID"}} = Tool.call("Outer.Run", %{}, caps)
    end)

    # An envelope counts where it is written: this one is for calls of the scenario.
    error =
      assert_raise LiveEffectError, fn ->
        in_scenario(%{"Outer.Run" => envelope("Outer.Run", %{}), "Inner.Make" => inner}, fn ->
          Tool.call("Outer.Run", %{}, caps)
        end)
      end

    assert error.message =~ "Tool 'Outer.Run' calls tool 'Inner.Make'"
    assert CapabilityStack.depth() == 0
  end

  describe "http.out provider" do
    @http_caps [%{kind: "http.out", params: []}]

    test "an http.out provider intercepts http.get; no network call" do
      provider = fn _req -> {:ok, %{status: 200, body: %{ok: true}, headers: %{}}} end

      result =
        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"http.out" => provider}, nested: %{}},
          fn -> Http.get("https://api.example.com/x", @http_caps) end
        )

      # The body has string keys, like the body of a real JSON response.
      assert {:ok, %{status: 200, body: %{"ok" => true}}} = result
    end

    test "the provider receives the request method and url" do
      provider = fn req ->
        {:ok, %{status: 201, body: %{seen: req.method <> " " <> req.url}, headers: %{}}}
      end

      result =
        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"http.out" => provider}, nested: %{}},
          fn -> Http.get("https://api.example.com/y", @http_caps) end
        )

      assert {:ok, %{status: 201, body: %{"seen" => "GET https://api.example.com/y"}}} = result
    end

    test "a provider can return an HttpError (Err) the caller matches on" do
      provider = fn _req -> {:error, {:status, 400, "missing id header"}} end

      result =
        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"http.out" => provider}, nested: %{}},
          fn -> Http.get("https://api.example.com/z", @http_caps) end
        )

      assert {:error, {:status, 400, "missing id header"}} = result
    end
  end

  describe "model (llm) provider" do
    @model_caps [%{kind: "model", params: ["anthropic", "claude-opus-4-8"]}]

    test "a model provider serves llm.chat from LlmResponse.text" do
      provider = fn _req -> {:ok, %{text: "PROVIDED ANSWER"}} end

      result =
        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"model" => provider}, nested: %{}},
          fn -> Llm.chat("claude-opus-4-8", "sys", "hi", @model_caps) end
        )

      assert {:ok, "PROVIDED ANSWER"} = result
    end

    test "a model provider's text is decoded for llm.json against the schema" do
      provider = fn _req -> {:ok, %{text: ~s({"answer": "42"})}} end
      schema = %{"type" => "object", "properties" => %{"answer" => %{"type" => "string"}}}

      result =
        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"model" => provider}, nested: %{}},
          fn -> Llm.json("claude-opus-4-8", "sys", "q", schema, @model_caps) end
        )

      assert {:ok, %{answer: "42"}} = result
    end

    test "the model provider receives an LlmRequest with model/system/prompt" do
      provider = fn req -> {:ok, %{text: "#{req.model}|#{req.system}|#{req.prompt}"}} end

      result =
        CapabilityStack.with_envelope(
          %{tool: "T", providers: %{"model" => provider}, nested: %{}},
          fn -> Llm.chat("claude-opus-4-8", "be terse", "hello", @model_caps) end
        )

      assert {:ok, "claude-opus-4-8|be terse|hello"} = result
    end
  end
end
