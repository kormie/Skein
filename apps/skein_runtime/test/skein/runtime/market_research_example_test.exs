defmodule Skein.Runtime.MarketResearchExampleTest do
  @moduledoc """
  Runs examples/market_research as a service, from the request that starts an agent to
  the stored report. The agent of one module calls the tools of the other.
  """
  use ExUnit.Case, async: false

  import Plug.Test, only: [conn: 2, conn: 3]

  alias Skein.Runtime.Agent
  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Llm
  alias Skein.Runtime.Router
  alias Skein.Runtime.Store
  alias Skein.Runtime.Tool

  @sources Path.expand("../../../../../examples/market_research/src/*.skein", __DIR__)
  @tool_caps [%{kind: "tool.use", params: []}]
  @brief %{topic: "AI chips", industry: "semiconductors"}

  setup_all do
    for path <- Path.wildcard(@sources), do: {:module, _} = Skein.Compiler.compile_file(path)
    {:ok, tools: Module.concat(Skein.User, ResearchTools)}
  end

  setup %{tools: tools} do
    backend = Llm.get_backend()
    Llm.set_backend(Llm.TestBackend)
    EventStore.clear()
    Store.clear_all()
    Tool.clear_registry()
    Tool.register_module(tools)

    on_exit(fn ->
      AgentSupervisor.stop_all()
      Llm.set_backend(backend)
      Tool.clear_registry()
    end)
  end

  # ------------------------------------------------------------------
  # The tools
  # ------------------------------------------------------------------

  test "every tool is registered with the code that runs it", %{tools: tools} do
    assert {:ok, registered} = Tool.list(@tool_caps)

    assert registered |> Enum.map(& &1.name) |> Enum.sort() ==
             ["Research.AnalyzeCompetitor", "Research.GenerateSwot", "Research.SearchMarket"]

    for tool <- tools.__tools__(), do: assert(function_exported?(tools, tool.impl, 1))
  end

  test "a tool answers with the data of the research API" do
    assert {:ok, found} =
             with_providers(%{}, fn -> Tool.call("Research.SearchMarket", @brief, @tool_caps) end)

    assert found == %{
             competitors: "Acme for AI chips",
             market_size: "$1B in semiconductors",
             trends: "up"
           }
  end

  test "a tool that cannot reach the research API returns its declared error" do
    with_providers(%{"http.out" => fn _ -> {:error, :connection_failed} end}, fn ->
      assert {:error, {:execution_error, "Research.SearchMarket", error}} =
               Tool.call("Research.SearchMarket", @brief, @tool_caps)

      assert error =~ "search_error"
      assert error =~ "connection_failed"
    end)
  end

  test "a tool checks its input" do
    assert {:error, {:validation_error, "Research.SearchMarket", _violations}} =
             Tool.call("Research.SearchMarket", %{topic: "AI chips"}, @tool_caps)
  end

  # ------------------------------------------------------------------
  # The service
  # ------------------------------------------------------------------

  test "a request starts an agent that works on to a stored report" do
    with_providers(%{}, fn ->
      assert {404, _} = get("/research/reports/AI%20chips")

      assert {202, %{"id" => id}} = post("/research", @brief)
      assert_finished(id)

      assert events() == ["MarketDataGathered", "AnalysisComplete", "ReportGenerated"]
      assert {200, report} = get("/research/reports/AI%20chips")
      assert report["topic"] == "AI chips"

      # Each answer is built from the ones before it, so this one shows that all the
      # tools were called, each with what the one before it had found.
      assert report["summary"] ==
               "Strengths: Acme for AI chips is fast. Weaknesses: price. " <>
                 "Positioning: premium. Strategy: expand. Market trends up."

      # Its work is done, so there is nothing to continue.
      assert {409, %{"error" => _}} = post("/research/#{id}/continue")
    end)
  end

  test "a person decides about a topic that the model finds too broad" do
    with_providers(%{"model" => fn _request -> {:ok, %{text: "yes\n"}} end}, fn ->
      assert {202, %{"id" => id}} = post("/research", @brief)
      assert waits_with(id) == "'AI chips' is a broad topic. Go on with it?"
      assert {404, _} = get("/research/reports/AI%20chips")

      assert {202, %{"id" => ^id}} = post("/research/#{id}/continue")
      assert_finished(id)
      assert {200, _report} = get("/research/reports/AI%20chips")
    end)
  end

  test "after a failure the agent waits, and a person can have it try again" do
    api = start_supervised!({Elixir.Agent, fn -> :down end})

    provider = fn request ->
      case Elixir.Agent.get(api, & &1) do
        :down -> {:error, :connection_failed}
        :up -> research_api(request)
      end
    end

    with_providers(%{"http.out" => provider}, fn ->
      assert {202, %{"id" => id}} = post("/research", @brief)
      assert waits_with(id) == "The market search did not work. Try again?"

      assert {202, _} = post("/research/#{id}/continue")
      assert waits_with(id) == "The market search did not work. Try again?"

      Elixir.Agent.update(api, fn :down -> :up end)
      assert {202, _} = post("/research/#{id}/continue")
      assert_finished(id)
      assert {200, _report} = get("/research/reports/AI%20chips")
    end)
  end

  test "a brief without an industry starts nothing" do
    assert {400, %{"error" => "validation_failed"}} = post("/research", %{topic: "AI chips"})
    assert AgentSupervisor.running() == []
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp post(path, body \\ %{}), do: call(conn(:post, path, Jason.encode!(body)))
  defp get(path), do: call(conn(:get, path))

  defp call(conn) do
    router = Router.build(Module.concat(Skein.User, MarketResearch))
    answer = router.call(conn, router.init([]))
    {answer.status, Jason.decode!(answer.resp_body)}
  end

  defp events, do: EventStore.query(kind: :user_event) |> Enum.map(& &1.event) |> Enum.reverse()

  defp process(id) do
    agent = Module.concat(Skein.Agent.MarketResearch, MarketResearchAgent)
    with {:ok, pid, _suspension} <- AgentSupervisor.find(agent, id), do: pid
  end

  # The agent answers a call when it has nothing left to do by itself.
  defp waits_with(id) do
    assert Agent.get_phase(process(id)) == :suspended
    Agent.get_suspend_reason(process(id))
  end

  defp assert_finished(id) do
    case process(id) do
      pid when is_pid(pid) ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, _, _, reason} when reason in [:normal, :noproc], 1000

      _finished ->
        :ok
    end
  end

  # Stands in for https://api.research.example, which does not exist. The permission
  # check still runs, so a call to an undeclared host never gets here. HTTP is called
  # by the tools and a model by the agent, so each stand-in is where its call is.
  defp with_providers(providers, fun) do
    {http, providers} = Map.pop(providers, "http.out", &research_api/1)

    tools =
      for tool <- ["SearchMarket", "AnalyzeCompetitor", "GenerateSwot"], into: %{} do
        name = "Research." <> tool
        {name, %{tool: name, providers: %{"http.out" => http}}}
      end

    CapabilityStack.with_envelope(%{providers: providers, nested: tools}, fun)
  end

  defp research_api(%{method: "POST", url: "https://api.research.example" <> path, body: json}),
    do: {:ok, %{status: 200, headers: %{}, body: research_reply(path, Jason.decode!(json))}}

  defp research_reply("/market/search", %{"query" => topic, "sector" => industry}),
    do: %{competitors: "Acme for #{topic}", market_size: "$1B in #{industry}", trends: "up"}

  defp research_reply("/competitor/analyze", %{"name" => name, "context" => _topic}),
    do: %{
      strengths: "#{name} is fast",
      weaknesses: "price",
      positioning: "premium",
      strategy: "expand"
    }

  defp research_reply("/swot/generate", %{"data" => analysis, "trends" => trends}),
    do: %{
      strengths: "speed",
      weaknesses: "price",
      opportunities: "new markets",
      threats: "rivals",
      summary: "#{analysis} Market trends #{trends}."
    }
end
