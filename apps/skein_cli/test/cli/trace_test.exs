defmodule Skein.CLI.TraceTest do
  @moduledoc """
  `skein trace` runs in a process of its own, so all it can know about a service
  is what the service wrote to the project's `.skein/events.db`.
  """
  use ExUnit.Case, async: false

  alias Skein.CLI
  alias Skein.CLI.{Json, Render}
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.EventStore.{Persistence, SqliteBackend}
  alias Skein.Runtime.Trace

  @tmp_dir Path.expand("../../tmp/trace_test", __DIR__)

  setup do
    File.rm_rf!(@tmp_dir)
    File.mkdir_p!(@tmp_dir)
    EventStore.clear()

    on_exit(fn ->
      stop_service()
      EventStore.clear()
      File.rm_rf!(@tmp_dir)
    end)

    %{tmp_dir: @tmp_dir}
  end

  defp db_path(project_dir), do: Path.join([project_dir, ".skein", "events.db"])

  defp stop_service do
    Persistence.flush()
    Persistence.disable()

    try do
      GenServer.stop(Skein.Runtime.Repo, :normal, 1000)
    catch
      :exit, _ -> :ok
    end
  end

  # Records the spans as a running service would, then stops the service and
  # forgets everything that was in memory.
  defp service_recorded(project_dir, spans) do
    :ok = Persistence.enable(db_path(project_dir))
    Enum.each(spans, &Trace.record_span/1)
    stop_service()
    EventStore.clear()
  end

  defp http_span(url, extra \\ %{}) do
    Map.merge(%{kind: :http, method: :get, url: url, outcome: :ok, duration_us: 1500}, extra)
  end

  defp llm_span, do: %{kind: :llm, method: :chat, model: "m", outcome: :ok, duration_us: 3200}

  defp targets({:ok, result}), do: Enum.map(result.spans, & &1.target)

  describe "which events it shows" do
    test "those that a service wrote to the project's database", %{tmp_dir: tmp} do
      service_recorded(tmp, [http_span("/first"), http_span("/second")])

      assert {:ok, %{count: 2}} = result = CLI.trace([tmp])
      assert targets(result) == ["/second", "/first"]
    end

    test "not those in the memory of its own process", %{tmp_dir: tmp} do
      service_recorded(tmp, [http_span("/on-disk")])
      Trace.record_span(http_span("/in-memory"))

      assert targets(CLI.trace([tmp])) == ["/on-disk"]
    end

    test "also while the service still runs", %{tmp_dir: tmp} do
      :ok = Persistence.enable(db_path(tmp))
      Trace.record_span(http_span("/one"))
      Persistence.flush()
      assert targets(CLI.trace([tmp])) == ["/one"]

      Trace.record_span(http_span("/two"))
      Persistence.flush()
      assert targets(CLI.trace([tmp])) == ["/two", "/one"]
    end

    test "those of the current directory without an argument", %{tmp_dir: tmp} do
      service_recorded(tmp, [http_span("/here")])
      File.cd!(tmp, fn -> assert targets(CLI.trace([])) == ["/here"] end)
    end

    test "newest run first, although an earlier run has larger timestamps", %{tmp_dir: tmp} do
      service_recorded(tmp, [])
      :ok = Persistence.enable(db_path(tmp))

      for {name, timestamp} <- [{"run 1", 900}, {"run 1, later", 990}, {"run 2", 10}] do
        SqliteBackend.persist(Map.merge(http_span(name), %{id: name, timestamp: timestamp}))
      end

      stop_service()
      assert targets(CLI.trace([tmp])) == ["run 2", "run 1, later", "run 1"]
    end
  end

  describe "a project without a database" do
    test "is an error that says where it looked and what to run", %{tmp_dir: tmp} do
      assert {:error, message} = CLI.trace([tmp])
      assert message =~ db_path(tmp)
      assert message =~ "skein run"
      assert message =~ "--no-persist"
      assert message =~ "skein trace <project-dir>"
      refute File.exists?(Path.join(tmp, ".skein"))
    end

    test "is ok: false under --json", %{tmp_dir: tmp} do
      assert %{ok: false, data: %{message: message}} = Json.trace(CLI.trace([tmp]))
      assert message =~ "skein run"
    end
  end

  test "a database that cannot be read is an error that names the file", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, ".skein"))
    File.write!(db_path(tmp), "not a database at all, only some text that is long enough")
    assert {:error, message} = CLI.trace([tmp])
    assert message =~ db_path(tmp)
  end

  describe "--last" do
    test "limits the result", %{tmp_dir: tmp} do
      service_recorded(tmp, for(i <- 1..20, do: http_span("/item/#{i}")))

      assert {:ok, %{count: 5}} = result = CLI.trace([tmp, "--last", "5"])
      assert targets(result) == for(i <- 20..16//-1, do: "/item/#{i}")
    end

    test "can be larger than any number of events", %{tmp_dir: tmp} do
      service_recorded(tmp, [http_span("/a")])
      assert {:ok, %{count: 1}} = CLI.trace([tmp, "--last", "99999999999999999999"])
    end

    test "is 10 by default", %{tmp_dir: tmp} do
      service_recorded(tmp, for(i <- 1..15, do: http_span("/item/#{i}")))
      assert {:ok, %{count: 10}} = CLI.trace([tmp])
    end

    test "must be a positive integer", %{tmp_dir: tmp} do
      for bad <- ["foo", "0", "-3"] do
        assert {:error, message} = CLI.trace([tmp, "--last", bad])
        assert message =~ "--last"
        assert message =~ bad
      end
    end
  end

  describe "--kind" do
    test "keeps one kind, and --last counts what is left", %{tmp_dir: tmp} do
      service_recorded(tmp, [http_span("/old"), llm_span(), llm_span(), http_span("/new")])

      assert targets(CLI.trace([tmp, "--kind", "http"])) == ["/new", "/old"]
      assert targets(CLI.trace([tmp, "--kind", "http", "--last", "2"])) == ["/new", "/old"]
    end

    test "gives an empty result for a kind that has no events, and names the others",
         %{tmp_dir: tmp} do
      service_recorded(tmp, [http_span("/a"), llm_span()])

      assert {:ok, %{spans: [], count: 0}} =
               result = CLI.trace([tmp, "--kind", "definitely_not_an_existing_kind"])

      text = Render.trace(elem(result, 1))
      assert text =~ "definitely_not_an_existing_kind"
      assert text =~ "http, llm"
      assert Json.trace(result).data == %{spans: [], count: 0}
    end
  end

  test "a service that was started and not used has recorded nothing, which is no error",
       %{tmp_dir: tmp} do
    service_recorded(tmp, [])

    for args <- [[tmp], [tmp, "--kind", "http"]] do
      assert {:ok, %{spans: [], count: 0}} = result = CLI.trace(args)
      assert Render.trace(elem(result, 1)) =~ "No events are recorded yet"
      assert Json.trace(result).data == %{spans: [], count: 0}
    end
  end

  test "--no-tui and --interactive do not change the plain output", %{tmp_dir: tmp} do
    service_recorded(tmp, [http_span("/a")])

    assert {:ok, plain} = CLI.trace([tmp])
    assert {:ok, ^plain} = CLI.trace([tmp, "--no-tui"])
    assert {:ok, ^plain} = CLI.trace([tmp, "--interactive"])
    assert Render.trace(plain) =~ "[http] get /a ok (1.5ms)"
  end

  describe "what each line says" do
    test "the time of day, what was called, and the outcome", %{tmp_dir: tmp} do
      # 2026-12-23 21:25:02.123456 UTC
      time = 1_798_061_102_123_456

      service_recorded(tmp, [
        http_span("https://example.com/x", %{status: 200, wall_time: time})
      ])

      assert {:ok, result} = CLI.trace([tmp])

      assert Render.trace(result) == """
             Traces (1):
               2026-12-23T21:25:02.123Z [http] get https://example.com/x -> 200 ok (1.5ms)
             """

      assert %{ok: true, data: %{spans: [span]}} = Json.trace({:ok, result})

      assert span == %{
               time: "2026-12-23T21:25:02.123Z",
               kind: "http",
               method: "get",
               target: "https://example.com/x",
               url: "https://example.com/x",
               status: 200,
               outcome: "ok",
               duration_us: 1500
             }
    end

    test "an event written before the time was recorded has no time", %{tmp_dir: tmp} do
      :ok = Persistence.enable(db_path(tmp))
      SqliteBackend.persist(Map.merge(http_span("/old"), %{id: "old", timestamp: 1}))
      stop_service()

      assert {:ok, result} = CLI.trace([tmp])
      assert Render.trace(result) == "Traces (1):\n  [http] get /old ok (1.5ms)\n"
      assert %{data: %{spans: [span]}} = Json.trace({:ok, result})
      refute Map.has_key?(span, :time)
    end

    test "every kind of event names its own target", %{tmp_dir: tmp} do
      events = [
        {%{kind: :handler, method: :get, path: "/users/7", route: "/users/:id"}, "/users/7"},
        {%{kind: :llm, method: :chat, model: "claude-opus-4-8"}, "claude-opus-4-8"},
        {%{kind: :store, method: :put, table: "users"}, "users"},
        {%{kind: :tool, method: :call, name: "Stripe.Refund"}, "Stripe.Refund"},
        {%{kind: :memory, method: :get, namespace: "sessions"}, "sessions"},
        {%{kind: :queue, queue: "orders"}, "orders"},
        {%{kind: :topic, topic: "alerts"}, "alerts"},
        {%{kind: :schedule, cron: "* * * * *"}, "* * * * *"},
        {%{kind: :process, method: :spawn, task: "sync", pool: "background"}, "sync"},
        {%{kind: :user_event, event: "user.login", data: %{}}, "user.login"},
        {%{kind: :annotation, key: "user", value: "Bob"}, "user"},
        {%{kind: :supervisor, event: :child_started, supervisor: "Main", child: "Poller"},
         "Poller"},
        {%{kind: :supervisor, event: :child_ended, child: "Mailer", reason: "no connection"},
         "Mailer"}
      ]

      service_recorded(tmp, Enum.map(events, &elem(&1, 0)))

      assert targets(CLI.trace([tmp])) ==
               events |> Enum.map(&elem(&1, 1)) |> Enum.reverse() |> Enum.take(10)

      assert targets(CLI.trace([tmp, "--last", "1", "--kind", "handler"])) == ["/users/7"]

      # Which child it was does not replace what happened to it, and why.
      assert {:ok, result} = CLI.trace([tmp, "--kind", "supervisor"])
      assert Render.trace(result) =~ "[supervisor] child_started Poller"
      assert Render.trace(result) =~ "[supervisor] child_ended Mailer no connection"
    end
  end
end
