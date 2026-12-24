defmodule Skein.Runtime.RefundAgentExampleTest do
  @moduledoc """
  Runs examples/refund_agent.skein as a service, from the HTTP request that starts
  the agent to the event that says that the refund was issued.
  """
  use ExUnit.Case, async: false

  alias Skein.Runtime.Agent
  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Llm
  alias Skein.Runtime.Llm.AskingBackend
  alias Skein.Runtime.Server
  alias Skein.Runtime.Store

  @example Path.expand("../../../../../examples/refund_agent.skein", __DIR__)

  setup_all do
    {:module, refunds} = Skein.Compiler.compile_file(@example)
    {:ok, refunds: refunds}
  end

  setup %{refunds: refunds} do
    EventStore.clear()
    Store.clear_all()
    backend = Llm.get_backend()
    Llm.set_backend({AskingBackend, self()})
    server = start_supervised!({Server, module: refunds, port: 0})

    on_exit(fn ->
      AgentSupervisor.stop_all()
      Llm.set_backend(backend)
    end)

    {:ok, url: "http://127.0.0.1:#{Skein.Runtime.TestPorts.server_port(server)}"}
  end

  defp post(url, body \\ %{}) do
    request = {to_charlist(url), [], ~c"application/json", Jason.encode!(body)}
    {:ok, {{_, status, _}, _, body}} = :httpc.request(:post, request, [], body_format: :binary)
    {status, Jason.decode!(body)}
  end

  # Asks for a refund. Returns the id of the agent, and its process, which waits for
  # the model.
  defp ask_for_refund(url) do
    assert {202, %{"id" => id}} = post("#{url}/refunds", %{id: "t-1", details: "It is broken"})
    assert_receive {:model_asked, agent, "It is broken"}, 1000
    {id, agent, Process.monitor(agent)}
  end

  defp answer(agent, text) do
    AskingBackend.answer(agent, text)
    # The agent answers this when it has nothing left to do by itself.
    Agent.get_phase(agent)
  end

  defp events,
    do: for(e <- EventStore.query(kind: :user_event), do: {e.event, e.instance_id, e.data})

  test "a refund goes out when a person approves it, and not before", %{url: url} do
    {id, agent, ref} = ask_for_refund(url)

    # Nobody can approve what the model has not looked at.
    assert {409, %{"error" => error}} = post("#{url}/refunds/#{id}/approve")
    assert error =~ "is not suspended"

    assert answer(agent, "approve\n") == :suspended
    assert Agent.get_suspend_reason(agent) == "Approve the refund for ticket t-1?"
    assert events() == []

    assert {202, %{"id" => ^id}} = post("#{url}/refunds/#{id}/approve")
    assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
    assert events() == [{"RefundIssued", id, %{ticket_id: "t-1"}}]

    assert {409, %{"error" => error}} = post("#{url}/refunds/#{id}/approve")
    assert error =~ "No RefundAgent with id '#{id}' is running"
    assert [_only_one] = events()
  end

  test "a person decides when the answer of the model is unclear", %{url: url} do
    {_id, agent, _ref} = ask_for_refund(url)
    assert answer(agent, "I would approve this, but") == :suspended
    assert events() == []
  end

  test "the model can turn a refund down by itself", %{url: url} do
    {id, agent, ref} = ask_for_refund(url)
    AskingBackend.answer(agent, "deny")
    assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
    assert events() == [{"RefundDenied", id, %{ticket_id: "t-1"}}]
  end

  test "only the phase that waits for a person leads to the refund" do
    phases = Module.concat(Skein.Agent.Refunds, RefundAgent).__phases__()
    assert [:review] = for(phase <- phases, :refund in phase.transitions, do: phase.name)
  end

  test "a request without a ticket starts nothing", %{url: url} do
    assert {400, %{"error" => "validation_failed"}} = post("#{url}/refunds", %{id: "t-1"})
    assert AgentSupervisor.running() == []
  end
end
