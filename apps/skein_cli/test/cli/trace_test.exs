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
  alias Skein.Runtime.{Run, Trace}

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

    test "why a call failed, in one line and without the answer of a model", %{tmp_dir: tmp} do
      answer = %{"type" => "ParseFailed", "raw" => "a whole answer"}

      service_recorded(tmp, [
        %{kind: :llm, method: :json, model: "m", outcome: :error, error: answer},
        %{
          kind: :http,
          method: :get,
          url: "https://a.example/",
          outcome: :error,
          error: "Timeout"
        },
        %{kind: :handler, method: :get, path: "/", outcome: :error, error: "one\n  two"},
        %{kind: :queue, queue: "q", outcome: :error, error: String.duplicate("long ", 100)}
      ])

      assert {:ok, result} = CLI.trace([tmp])
      trace = Render.trace(result)
      assert trace =~ "[llm] json m error: ParseFailed\n"
      assert trace =~ "[http] get https://a.example/ error: Timeout\n"
      assert trace =~ "[handler] get / error: one two\n"
      assert trace =~ ~r/\[queue\] q error: long .{150,250}\.\.\.\n/
      refute trace =~ "whole answer"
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
        {%{kind: :idempotent, method: :skip, key: "n-1"}, "n-1"},
        {%{kind: :agent, method: :start, agent: "Poller", supervisor: "Main"}, "Poller"},
        {%{kind: :supervisor, method: :gave_up, supervisor: "Main", reason: "Main gave up"},
         "Main"}
      ]

      service_recorded(tmp, Enum.map(events, &elem(&1, 0)))

      assert targets(CLI.trace([tmp])) ==
               events |> Enum.map(&elem(&1, 1)) |> Enum.reverse() |> Enum.take(10)

      assert targets(CLI.trace([tmp, "--last", "1", "--kind", "handler"])) == ["/users/7"]

      assert {:ok, result} = CLI.trace([tmp, "--last", "2"])
      assert Render.trace(result) =~ "[agent] Poller started by supervisor 'Main'\n"
      assert Render.trace(result) =~ "[supervisor] Main gave up\n"
    end
  end

  # The runs of a service: each is what one trigger caused, oldest first.
  defp service_ran(project_dir, runs) do
    :ok = Persistence.enable(db_path(project_dir))
    for {run, spans} <- runs, do: Run.within(%{run: run}, fn -> record_all(spans) end)
    stop_service()
    EventStore.clear()
  end

  defp record_all(spans), do: Enum.each(spans, &Trace.record_span/1)

  defp without_times(trace), do: Regex.replace(~r/  \S+Z \[/, trace, "  [")

  defp request(path), do: %{kind: :handler, method: :get, path: path, outcome: :ok}

  # What an agent with the id "a1" that waits for a person writes.
  defp waiting_agent do
    for event <- [
          %{method: :start},
          %{method: :transition, phase: "Triage", to: "Review"},
          %{method: :suspend, phase: "Review", reason: "Approve the refund for ticket t-1?"}
        ],
        do: Map.merge(event, %{kind: :agent, agent: "Refund", instance_id: "a1", by: "a1"})
  end

  describe "what an agent did" do
    test "is a sentence, with the reason and the id that a person needs", %{tmp_dir: tmp} do
      service_ran(tmp, [{"r1", waiting_agent() ++ [request("/refunds")]}])
      assert {:ok, result} = CLI.trace([tmp, "--kind", "agent"])

      assert without_times(Render.trace(result)) == """
             Traces (3):
               [agent] Refund suspended in Review: Approve the refund for ticket t-1? (id a1)
               [agent] Refund went from Triage to Review (id a1)
               [agent] Refund started (id a1)
             """

      assert %{
               run: "r1",
               instance_id: "a1",
               phase: "Review",
               reason: "Approve the refund for ticket t-1?"
             } = hd(Json.trace({:ok, result}).data.spans)
    end
  end

  describe "--run" do
    test "keeps the newest run with this path, or this id", %{tmp_dir: tmp} do
      service_ran(tmp, [
        {"r1", [http_span("/1"), request("/a")]},
        {"r2", [http_span("/2"), request("/a")]},
        {"r3", [http_span("/3"), request("/b")]}
      ])

      assert targets(CLI.trace([tmp, "--run", "/a"])) == ["/a", "/2"]
      assert targets(CLI.trace([tmp, "--run", "r1"])) == ["/a", "/1"]
      assert targets(CLI.trace([tmp, "--run", "/a", "--kind", "http"])) == ["/2"]
      assert targets(CLI.trace([tmp, "--run", "/a", "--last", "1"])) == ["/a"]
    end

    test "knows a run by an agent in it, also after a later request", %{tmp_dir: tmp} do
      finish = %{kind: :agent, method: :stop, agent: "Refund", instance_id: "a1", by: "a1"}

      service_ran(tmp, [
        {"r1", waiting_agent() ++ [request("/refunds")]},
        {"r2", [request("/refunds/a1/approve")]},
        {"r1", [Map.put(finish, :phase, "Refund")]}
      ])

      for what <- ["a1", "Refund", "/refunds"] do
        assert {:ok, %{count: 5}} = result = CLI.trace([tmp, "--run", what])
        assert Render.trace(elem(result, 1)) =~ "[agent] Refund finished in Refund (id a1)"
      end
    end

    test "is not led to a later request by a resume that was refused there", %{tmp_dir: tmp} do
      refused = %{
        kind: :agent,
        method: :resume,
        agent: "Refund",
        instance_id: "a1",
        outcome: :error,
        error: "Refund 'a1' is not suspended"
      }

      service_ran(tmp, [
        {"r1", waiting_agent() ++ [request("/refunds")]},
        {"r2", [refused, request("/refunds/a1/approve")]}
      ])

      for what <- ["a1", "Refund"] do
        assert targets(CLI.trace([tmp, "--run", what])) == ~w(/refunds Refund Refund Refund)
      end
    end

    test "knows a run by what started it, and not by what it sent", %{tmp_dir: tmp} do
      publish = &%{kind: &1, method: :publish, queue: "orders", topic: "alerts", outcome: :ok}

      service_ran(tmp, [
        {"by-queue", [%{kind: :queue, queue: "orders", outcome: :ok}]},
        {"by-topic", [%{kind: :topic, topic: "alerts", outcome: :ok}]},
        {"by-cron", [%{kind: :schedule, cron: "0 9 * * *", outcome: :ok}]},
        {"by-timer", [%{kind: :timer, event: :fire, task: "remind", outcome: :ok}]},
        {"by-task", [%{kind: :process, method: :spawn, task: "sync", instance_id: "t1"}]},
        {"sender", [publish.(:queue), publish.(:topic), request("/orders")]}
      ])

      for {what, run} <- [
            {"orders", "by-queue"},
            {"alerts", "by-topic"},
            {"0 9 * * *", "by-cron"},
            {"remind", "by-timer"},
            {"sync", "by-task"}
          ] do
        result = CLI.trace([tmp, "--run", what])
        assert %{data: %{spans: [%{run: ^run}]}} = Json.trace(result)
      end
    end

    test "knows a request by its method too", %{tmp_dir: tmp} do
      service_ran(tmp, [
        {"r1", [%{request("/notes") | method: :post}]},
        {"r2", [request("/notes")]}
      ])

      for {what, run} <- [
            {"/notes", "r2"},
            {"POST /notes", "r1"},
            {"post /notes", "r1"},
            {"GET /notes", "r2"}
          ] do
        result = CLI.trace([tmp, "--run", what])
        assert %{data: %{spans: [%{run: ^run}]}} = Json.trace(result)
      end
    end

    test "that is not there is an error that says what it can be", %{tmp_dir: tmp} do
      service_ran(tmp, [{"r1", [request("/a")]}])

      for args <- [[], ["--golden", "x.json"]] do
        assert {:error, message} = CLI.trace([tmp, "--run", "/b" | args])
        assert message =~ "No run is called '/b'"
        assert message =~ "path of a request"
        assert message =~ "id of an agent"
      end
    end
  end

  describe "--golden" do
    setup %{tmp_dir: tmp}, do: %{golden: Path.join(tmp, "traces/run.json")}

    defp recorded(file), do: file |> File.read!() |> Jason.decode!()

    test "saves the newest run with something to replay, and says what it saved",
         %{tmp_dir: tmp, golden: file} do
      service_ran(tmp, [
        {"r1", [http_span("/1"), request("/a")]},
        {"r2", [http_span("/2", %{status: 200}), llm_span(), request("/a")]},
        {"r3", [request("/health")]}
      ])

      assert {:ok, result} = CLI.trace([tmp, "--golden", file])

      assert without_times(Render.trace(result)) == """
             Saved this run to #{file}. A golden test needs 2 of its 3 events:
               [http] get /2 -> 200 ok (1.5ms)
               [llm] chat m ok (3.2ms)
               [handler] get /a ok
             The file holds prompts, answers and data as plain text. Read it before you commit it.
             """

      # Not when it was, or how long it took: that is another one each time.
      assert recorded(file) == [
               %{"kind" => "http", "method" => "get", "url" => "/2", "status" => 200},
               %{"kind" => "llm", "method" => "chat", "model" => "m"}
             ]

      assert %{ok: true, data: %{golden: ^file, count: 3}} = Json.trace({:ok, result})
    end

    test "saves the run of --run, over an earlier recording", %{tmp_dir: tmp, golden: file} do
      service_ran(tmp, [
        {"r1", [http_span("/1"), request("/a")]},
        {"r2", [http_span("/2"), request("/b")]}
      ])

      for {path, url} <- [{"/b", "/2"}, {"/a", "/1"}] do
        assert {:ok, _} = CLI.trace([tmp, "--golden", file, "--run", path])
        assert [%{"url" => ^url}] = recorded(file)
      end
    end

    test "passes over newer runs of that name without anything to replay",
         %{tmp_dir: tmp, golden: file} do
      service_ran(tmp, [
        {"r1", [http_span("/1"), %{request("/notes") | method: :post}]},
        {"r2", [%{kind: :store, method: :query, table: "notes"}, request("/notes")]}
      ])

      assert {:ok, _} = CLI.trace([tmp, "--golden", file, "--run", "/notes"])
      assert [%{"url" => "/1"}] = recorded(file)
    end

    test "writes where the test of the project reads", %{tmp_dir: tmp} do
      service_ran(tmp, [{"r1", [http_span("/1"), request("/a")]}])
      on_exit(fn -> File.rm_rf!("traces") end)

      # Started somewhere else.
      assert {:ok, result} = CLI.trace([tmp, "--golden", "traces/run.json"])
      assert [%{"url" => "/1"}] = recorded(Path.join(tmp, "traces/run.json"))
      refute File.exists?("traces/run.json")

      shown = Path.relative_to_cwd(Path.join(tmp, "traces/run.json"))
      assert result.golden == shown
      assert Render.trace(result) =~ "Saved this run to #{shown}. "

      # In the project, as the docs do it.
      File.cd!(tmp, fn ->
        assert {:ok, %{golden: "traces/again.json"}} =
                 CLI.trace(["--golden", "traces/again.json"])

        assert [%{"url" => "/1"}] = recorded("traces/again.json")
      end)
    end

    test "saves all events of a long run", %{tmp_dir: tmp, golden: file} do
      calls = for i <- 1..30, do: http_span("/#{i}")
      service_ran(tmp, [{"r1", calls ++ [request("/a")]}])

      assert {:ok, _} = CLI.trace([tmp, "--golden", file])
      assert Enum.map(recorded(file), & &1["url"]) == for(i <- 1..30, do: "/#{i}")
    end

    test "does not save a run that is still at work", %{tmp_dir: tmp, golden: file} do
      service_ran(tmp, [
        {"no-end", [http_span("/1")]},
        {"agent-at-work", Enum.take(waiting_agent(), 2) ++ [request("/refunds")]}
      ])

      for {run, who} <- [
            {"no-end", "what started the run was still at work"},
            {"agent-at-work", "Refund (id a1) was still at work"}
          ] do
        assert {:error, message} = CLI.trace([tmp, "--golden", file, "--run", run])
        assert message =~ "The run #{run} has not ended"
        assert message =~ who
        assert message =~ "--run"
      end

      refute File.exists?(file)
    end

    test "says so if there is nothing to replay", %{tmp_dir: tmp, golden: file} do
      service_ran(tmp, [{"r1", [%{kind: :store, method: :put, table: "t"}, request("/a")]}])

      assert {:error, message} = CLI.trace([tmp, "--golden", file])
      assert message =~ "There is no run to save"

      assert {:error, message} = CLI.trace([tmp, "--golden", file, "--run", "/a"])
      assert message =~ "A golden test could replay nothing of '/a'"
      refute File.exists?(file)
    end

    test "is a whole run", %{tmp_dir: tmp, golden: file} do
      service_ran(tmp, [{"r1", [http_span("/1"), request("/a")]}])

      for args <- [["--last", "3"], ["--kind", "http"]] do
        assert {:error, message} = CLI.trace([tmp, "--golden", file | args])
        assert message =~ "Leave out --last and --kind"
      end
    end

    test "names the file that it cannot write", %{tmp_dir: tmp} do
      service_ran(tmp, [{"r1", [http_span("/1"), request("/a")]}])

      assert {:error, message} = CLI.trace([tmp, "--golden", tmp])
      assert message =~ "Cannot write #{tmp}: "
    end
  end
end
