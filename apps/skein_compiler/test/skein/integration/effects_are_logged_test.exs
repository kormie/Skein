defmodule Skein.Integration.EffectsAreLoggedTest do
  @moduledoc """
  Every effect of a program is in the event log.

  A compiled program calls every method of the effect registry once, and after each
  call the log must hold an event for it. A method that is added to the registry
  fails here until the program calls it.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.EffectABI
  alias Skein.Runtime.{EventStore, Llm, Store, Timer, Tool}

  # In this order: what is read has been written.
  @calls [
    {"http.get", ~S|http.get(url)!.status|, %{kind: :http, method: :get}},
    {"http.post", ~S|http.post(url, { a: 1 })!.status|, %{kind: :http, method: :post}},
    {"http.put", ~S|http.put(url, { a: 1 })!.status|, %{kind: :http, method: :put}},
    {"http.patch", ~S|http.patch(url, { a: 1 })!.status|, %{kind: :http, method: :patch}},
    {"http.delete", ~S|http.delete(url)!.status|, %{kind: :http, method: :delete}},
    {"memory.put", ~S|memory.put("k", 1)!|, %{kind: :state_change, operation: :put, key: "k"}},
    {"memory.get", ~S|memory.get("k")|, %{kind: :memory, method: :get, namespace: "everything"}},
    {"memory.delete", ~S|memory.delete("k")|,
     %{kind: :state_change, operation: :delete, key: "k"}},
    {"memory.list", ~S|memory.list("k")|, %{kind: :memory, method: :list}},
    {"llm.chat", ~S|llm.chat("m", "s", "i")!|, %{kind: :llm, method: :chat, model: "m"}},
    {"llm.json", ~S|llm.json[Ticket]("m", "s", "i")!|, %{kind: :llm, method: :json}},
    {"llm.stream", ~S|llm.stream("m", "s", "i")!|, %{kind: :llm, method: :stream}},
    {"llm.embed", ~S|llm.embed("m", "i")!|, %{kind: :llm, method: :embed}},
    {"tool.call", ~S|tool.call(Echo, { text: "t" })!|, %{kind: :tool, method: :call}},
    {"tool.list", ~S|tool.list()!|, %{kind: :tool, method: :list}},
    {"tool.schema", ~S|tool.schema(Echo)!|, %{kind: :tool, method: :schema}},
    {"topic.publish", ~S|topic.publish("news", { a: 1 })!|,
     %{kind: :topic, method: :publish, topic: "news"}},
    {"queue.publish", ~S|queue.publish("jobs", { a: 1 })!|,
     %{kind: :queue, method: :publish, queue: "jobs"}},
    {"trace.annotate", ~S|trace.annotate("k", "v")|, %{kind: :annotation, key: "k"}},
    {"event.log", ~S|event.log("seen", "v")!|, %{kind: :user_event, event: "seen"}},
    {"process.spawn", ~S|process.spawn("sync", &nothing)!|,
     %{kind: :process, method: :spawn, task: "sync"}},
    {"timer.after", ~S|timer.after(60000, "t", &nothing)!|, %{kind: :timer, method: :after}},
    {"timer.interval", ~S|timer.interval(60000, "t", &nothing)!|,
     %{kind: :timer, method: :interval}},
    {"timer.cancel", ~S|timer.cancel(timer.after(60000, "t")!)!|,
     %{kind: :timer, method: :cancel}},
    {"uuid.new", ~S|uuid.new()|, %{kind: :uuid}},
    {"instant.now", ~S|instant.now()|, %{kind: :instant}},
    {"store.put", ~S|store.tickets.put(Ticket { id: "t-1", text: "x" })!|,
     %{kind: :store, method: :put}},
    {"store.get", ~S|store.tickets.get("t-1")|, %{kind: :store, method: :get}},
    {"store.query", ~S|store.tickets.query({ text: "x" })!|, %{kind: :store, method: :query}},
    {"store.delete", ~S|store.tickets.delete("t-1")|, %{kind: :store, method: :delete}}
  ]

  setup_all do
    {:ok, _started} = Application.ensure_all_started(:bandit)

    {:ok, server} =
      Bandit.start_link(
        plug: fn conn, _opts -> Plug.Conn.send_resp(conn, 200, "fine") end,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {:ok, url: "http://127.0.0.1:#{port}/"}
  end

  setup do
    Skein.TestPrograms.unload()
    backend = Llm.get_backend()
    Llm.set_backend(Llm.TestBackend)
    Tool.clear_registry()

    on_exit(fn ->
      Llm.set_backend(backend)
      Tool.clear_registry()
      Skein.TestPrograms.reset(Timer)
      Store.clear_all()
      Skein.TestPrograms.unload()
    end)
  end

  test "a call of every method in the effect registry leaves an event", %{url: url} do
    registry =
      Enum.map(EffectABI.entries(), &"#{&1.ns}.#{&1.method}") ++
        Enum.map(EffectABI.store_entries(), &"store.#{&1.method}")

    assert Enum.sort(registry) == @calls |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
           "call every effect of Skein.EffectABI in this program"

    program = compile!(source())
    Tool.register_module(program)

    without_event =
      for {{name, _call, expected}, index} <- Enum.with_index(@calls),
          EventStore.clear(),
          apply(program, :"call_#{index}", [url]),
          expected = Map.merge(expected, outcome(expected)),
          not Enum.any?(EventStore.all(), &(Map.take(&1, Map.keys(expected)) == expected)) do
        {name, EventStore.all()}
      end

    assert without_event == []
  end

  # What a program says about itself has no outcome.
  defp outcome(%{kind: kind}) when kind in [:annotation, :user_event, :state_change], do: %{}
  defp outcome(_effect), do: %{outcome: :ok}

  defp source do
    functions =
      for {{_name, call, _event}, index} <- Enum.with_index(@calls) do
        "  fn call_#{index}(url: String) -> String {\n    let _result = #{call}\n    \"done\"\n  }\n"
      end

    """
    module Everything {
      capability http.out("127.0.0.1")
      capability memory.kv("everything")
      capability model("m")
      capability tool.use(Echo)
      capability topic.publish("news")
      capability queue.publish("jobs")
      capability process.spawn
      capability timer
      capability event.log("everything")
      capability uuid
      capability instant
      capability store.table("tickets", Ticket)

      type Ticket {
        id: String @primary
        text: String
      }

      tool Echo {
        description: "Says it again"
        input { text: String }
        output { text: String }
        implement {
          Ok({ text: text })
        }
      }

      fn nothing() -> String {
        "nothing"
      }

    #{functions}
    }
    """
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, module} -> module
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end
end
