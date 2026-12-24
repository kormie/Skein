defmodule Skein.ExamplesTest do
  @moduledoc """
  Integration tests for the canonical Skein examples.

  Each test compiles a .skein file from the examples/ directory,
  loads the resulting module, and exercises its API.
  """
  use ExUnit.Case, async: false

  # Generated and loaded at test runtime from the single-file example —
  # does not exist when this file is compiled. Scoped exception; other
  # undefined module references still warn.
  @compile {:no_warn_undefined, Skein.Agent.MarketResearch.MarketResearchAgent}

  alias Skein.Compiler

  defp project_root do
    Path.join([__DIR__, "..", "..", "..", ".."]) |> Path.expand()
  end

  # ------------------------------------------------------------------
  # All examples are diagnostic-clean
  # ------------------------------------------------------------------

  describe "examples are warning-free" do
    test "every example checks with zero errors and zero warnings" do
      examples = Path.wildcard(Path.join(project_root(), "examples/**/*.skein"))

      refute examples == []

      for path <- examples do
        relative = Path.relative_to(path, project_root())
        assert {:ok, %{errors: errors, warnings: warnings}} = Compiler.check_file(path)

        assert errors == [],
               "#{relative} has errors: " <> inspect(Enum.map(errors, &{&1.code, &1.message}))

        assert warnings == [],
               "#{relative} has warnings: " <> inspect(Enum.map(warnings, &{&1.code, &1.message}))
      end
    end
  end

  # ------------------------------------------------------------------
  # demo.exs (an Elixir script with Skein programs inside)
  # ------------------------------------------------------------------

  describe "demo.exs" do
    # Every string literal that the script gives to the compiler.
    defp demo_programs do
      {_ast, programs} =
        Path.join(project_root(), "examples/demo.exs")
        |> File.read!()
        |> Code.string_to_quoted!()
        |> Macro.prewalk([], fn
          {{:., _, [{:__aliases__, _, [:Skein, :Compiler]}, :compile_string]}, _, [source]} = node,
          programs
          when is_binary(source) ->
            {node, [source | programs]}

          node, programs ->
            {node, programs}
        end)

      refute programs == [], "found no Skein program in demo.exs"
      programs
    end

    test "every embedded program compiles without diagnostics" do
      for source <- demo_programs() do
        assert {:ok, %{errors: [], warnings: []}} = Compiler.check_string(source, "demo.exs")
      end
    end

    test "greet and classify return the results that the script matches on" do
      previous = Skein.Runtime.Llm.get_backend()
      on_exit(fn -> Skein.Runtime.Llm.set_backend(previous) end)
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      assert [source] = demo_programs()
      assert {:module, mod} = Compiler.compile_string(source)
      assert {:ok, greeting} = mod.greet("World")
      assert {:ok, label} = mod.classify("I love this new programming language!")
      assert is_binary(greeting) and is_binary(label)
    end
  end

  # ------------------------------------------------------------------
  # hello.skein
  # ------------------------------------------------------------------

  describe "hello.skein" do
    test "compiles and greet/1 works" do
      {:module, mod} = Compiler.compile_file(Path.join(project_root(), "examples/hello.skein"))
      assert mod.greet("World") == "Hello, World!"
    end

    test "compiles and add/2 works" do
      {:module, mod} = Compiler.compile_file(Path.join(project_root(), "examples/hello.skein"))
      assert mod.add(3, 4) == 7
    end

    test "compiles and classify/1 works" do
      {:module, mod} = Compiler.compile_file(Path.join(project_root(), "examples/hello.skein"))
      assert mod.classify(5) == "positive"
      assert mod.classify(-1) == "non-positive"
    end
  end

  # ------------------------------------------------------------------
  # hello_http.skein
  # ------------------------------------------------------------------

  describe "hello_http.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      assert is_atom(mod)
    end

    test "has handler metadata" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 5

      sources = Enum.map(handlers, & &1.source)
      assert Enum.all?(sources, &(&1 == :http))
    end

    test "health handler returns ok as text" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      result = mod.__handler_0__(%{})
      assert {:respond_text, 200, "ok"} = result
    end

    test "greet handler is callable" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      result = mod.__handler_1__(%{params: %{name: "World"}})
      assert {:respond_json, 200, "hello"} = result
    end

    test "echo handler returns the request body" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      result = mod.__handler_2__(%{body: "test data"})
      assert {:respond_json, 200, "test data"} = result
    end

    test "classify handler classifies the path parameter" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      assert {:respond_json, 200, "non-negative"} = mod.__handler_3__(%{params: %{n: "7"}})
      assert {:respond_json, 200, "negative"} = mod.__handler_3__(%{params: %{n: "-3"}})
      assert {:respond_json, 400, "not a number"} = mod.__handler_3__(%{params: %{n: "abc"}})
    end

    test "page handler returns HTML" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_http.skein"))

      result = mod.__handler_4__(%{})
      assert {:respond_html, 200, "<h1>Hello from Skein</h1>"} = result
    end
  end

  # ------------------------------------------------------------------
  # queue_worker.skein
  # ------------------------------------------------------------------

  describe "queue_worker.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      assert is_atom(mod)
    end

    test "has mixed handler types" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 5

      sources = Enum.map(handlers, & &1.source)
      assert Enum.count(sources, &(&1 == :http)) == 1
      assert Enum.count(sources, &(&1 == :queue)) == 2
      assert Enum.count(sources, &(&1 == :schedule)) == 2
    end

    test "http health handler works" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      result = mod.__handler_0__(%{})
      assert {:respond_json, 200, "ok"} = result
    end

    test "queue handler processes messages" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      Skein.Runtime.Idempotent.reset_all()
      result = mod.__handler_1__(%{body: "job-data", id: "msg-001"})
      assert {:respond_json, 200, 2} = result
    end

    test "queue handler skips duplicate messages via idempotent" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      Skein.Runtime.Idempotent.reset_all()
      # First call succeeds
      result = mod.__handler_1__(%{body: "job-data", id: "msg-dup"})
      assert {:respond_json, 200, 2} = result

      # Second call with same id throws idempotent_skip
      assert catch_throw(mod.__handler_1__(%{body: "job-data", id: "msg-dup"})) ==
               {:idempotent_skip}
    end

    test "priority queue handler processes messages" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      result = mod.__handler_2__(%{body: "priority-job"})
      assert {:respond_json, 200, 4} = result
    end

    test "schedule handler returns cleanup" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      result = mod.__handler_3__(%{})
      assert {:respond_json, 200, "cleanup"} = result
    end

    test "daily schedule handler returns report" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      result = mod.__handler_4__(%{})
      assert {:respond_json, 200, "daily-report"} = result
    end

    test "handler metadata includes queue names" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      handlers = mod.__handlers__()

      queue_handlers = Enum.filter(handlers, &(&1.source == :queue))
      queue_names = Enum.map(queue_handlers, & &1.route)
      assert "jobs" in queue_names
      assert "jobs-priority" in queue_names
    end

    test "handler metadata includes cron expressions" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/queue_worker.skein"))

      handlers = mod.__handlers__()

      schedule_handlers = Enum.filter(handlers, &(&1.source == :schedule))
      crons = Enum.map(schedule_handlers, & &1.route)
      assert "*/5 * * * *" in crons
      assert "0 0 * * *" in crons
    end
  end

  # ------------------------------------------------------------------
  # refund_agent.skein — compilation test
  # ------------------------------------------------------------------

  describe "refund_agent.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/refund_agent.skein"))

      assert is_atom(mod)
    end

    test "has correct module attributes" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/refund_agent.skein"))

      info = mod.__info__(:module)
      assert info == mod
    end

    test "has Failed phase with suspend" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/refund_agent.skein"))

      phases = mod.__phases__()
      failed = Enum.find(phases, &(&1.name == :failed))
      assert failed != nil
      assert :review in failed.transitions

      # The Failed phase handler returns a suspend tuple
      result = mod.__phase_handler__(:failed, %{}, [])
      assert {:suspend, "Requires human review", %{}, []} = result
    end
  end

  # ------------------------------------------------------------------
  # hello_llm.skein
  # ------------------------------------------------------------------

  describe "hello_llm.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/hello_llm.skein"))

      assert is_atom(mod)
    end

    test "has correct phase definitions and transitions" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_llm.skein"))

      phases = mod.__phases__()
      phase_names = Enum.map(phases, & &1.name) |> Enum.sort()
      assert phase_names == [:done, :start]

      start = Enum.find(phases, &(&1.name == :start))
      assert start.transitions == [:done]

      done = Enum.find(phases, &(&1.name == :done))
      assert done.transitions == []
    end

    test "phase handlers transition and stop" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/hello_llm.skein"))

      assert {:transition, :done, _, _} = mod.__phase_handler__(:start, %{}, [])
      assert {:stop, %{}, []} = mod.__phase_handler__(:done, %{}, [])
    end
  end

  # ------------------------------------------------------------------
  # incident_triage.skein — compilation test
  # ------------------------------------------------------------------

  # ------------------------------------------------------------------
  # supervisor_pool.skein
  # ------------------------------------------------------------------

  describe "supervisor_pool.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/supervisor_pool.skein"))

      assert is_atom(mod)
    end

    test "has supervisor metadata" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/supervisor_pool.skein"))

      sups = mod.__supervisors__()
      assert length(sups) == 2
      names = Enum.map(sups, & &1.name)
      assert "Main" in names
      assert "BatchSupervisor" in names
    end

    test "main supervisor has correct structure" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/supervisor_pool.skein"))

      main = Enum.find(mod.__supervisors__(), &(&1.name == "Main"))
      assert main.strategy == :one_for_one
      assert main.max_restarts == {10, 60}
      assert length(main.children) == 3
    end

    test "describe function handles enum variant matching" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/supervisor_pool.skein"))

      assert mod.describe({:order_placed, "abc", 100}) == "Order abc"
      assert mod.describe({:order_cancelled, "xyz", "changed mind"}) == "Cancelled xyz"
      assert mod.describe(:health_check) == "ping"
    end
  end

  # ------------------------------------------------------------------
  # stdlib_demo.skein
  # ------------------------------------------------------------------

  describe "stdlib_demo.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert is_atom(mod)
    end

    test "format_greeting trims and upcases name" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert mod.format_greeting("  alice  ") == "Hello, ALICE!"
      assert mod.format_greeting("Bob") == "Hello, BOB!"
    end

    test "classify_number clamps absolute values" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert mod.classify_number(-42) == "42"
      assert mod.classify_number(200) == "100"
      assert mod.classify_number(50) == "50"
    end

    test "safe_parse returns Result tuples" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert mod.safe_parse("42") == {:ok, 42}
      assert {:error, _} = mod.safe_parse("abc")
    end

    test "temperature_label clamps with negative bounds" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert mod.temperature_label(-30) == "freezing"
      assert mod.temperature_label(20) == "normal"
      # -100 clamps to -40, which is below -18
      assert mod.temperature_label(-100) == "freezing"
      assert mod.temperature_label(-18) == "normal"
    end

    test "round_price rounds floats" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert mod.round_price(19.999, 2) == 20.0
      assert mod.round_price(3.14159, 3) == 3.142
    end

    test "normalize lowercases, trims, and deduplicates spaces" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/stdlib_demo.skein"))

      assert mod.normalize("  Hello  WORLD  ") == "hello world"
    end
  end

  # ------------------------------------------------------------------
  # incident_triage.skein — compilation test
  # ------------------------------------------------------------------

  describe "incident_triage.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/incident_triage.skein"))

      assert is_atom(mod)
    end

    test "has correct module attributes" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/incident_triage.skein"))

      info = mod.__info__(:module)
      assert info == mod
    end

    test "start handler stores the alert and transitions to Classify" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/incident_triage.skein"))

      assert {:transition, :classify, _state, _events} =
               mod.__start_handler__(%{alert_id: "alert-42"}, [])

      Skein.Runtime.Memory.clear("default")
    end
  end

  # ------------------------------------------------------------------
  # pubsub_notifications.skein
  # ------------------------------------------------------------------

  describe "pubsub_notifications.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(
                 Path.join(project_root(), "examples/pubsub_notifications.skein")
               )

      assert is_atom(mod)
    end

    test "has mixed handler types including topic" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/pubsub_notifications.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 3

      sources = Enum.map(handlers, & &1.source)
      assert Enum.count(sources, &(&1 == :http)) == 1
      assert Enum.count(sources, &(&1 == :topic)) == 2
    end

    test "handler metadata includes topic names" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/pubsub_notifications.skein"))

      handlers = mod.__handlers__()

      topic_handlers = Enum.filter(handlers, &(&1.source == :topic))
      topic_names = Enum.map(topic_handlers, & &1.route)
      assert Enum.all?(topic_names, &(&1 == "order.events"))
    end

    test "http handler publishes and returns response" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/pubsub_notifications.skein"))

      result = mod.__handler_0__(%{body: "order-data"})
      assert {:respond_json, 200, "published"} = result
    end

    test "email topic handler returns response" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/pubsub_notifications.skein"))

      result = mod.__handler_1__(%{body: "order-event"})
      assert {:respond_json, 200, "email-sent"} = result
    end

    test "analytics topic handler returns response" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/pubsub_notifications.skein"))

      result = mod.__handler_2__(%{body: "order-event"})
      assert {:respond_json, 200, "analytics-recorded"} = result
    end
  end

  # ------------------------------------------------------------------
  # semantic_search.skein
  # ------------------------------------------------------------------

  describe "semantic_search.skein" do
    test "compiles successfully" do
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/semantic_search.skein"))

      assert is_atom(mod)
    end

    test "index function embeds and stores text" do
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/semantic_search.skein"))

      assert mod.index("doc_1", "The sky is blue") == "indexed"
    end

    test "search function uses embed and chat" do
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/semantic_search.skein"))

      # Index a document first so memory.get! works
      mod.index("doc_1", "The sky is blue")

      response = mod.search("What color is the sky?")
      assert is_binary(response)
      # The answer is grounded in the retrieved document text
      assert response =~ "The sky is blue"
    end

    test "has HTTP handler metadata" do
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/semantic_search.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 2

      sources = Enum.map(handlers, & &1.source)
      assert Enum.all?(sources, &(&1 == :http))
    end
  end

  # ------------------------------------------------------------------
  # background_tasks.skein
  # ------------------------------------------------------------------

  describe "background_tasks.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/background_tasks.skein"))

      assert is_atom(mod)
    end

    test "has handler metadata with correct sources" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/background_tasks.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 5

      sources = Enum.map(handlers, & &1.source)
      assert Enum.all?(sources, &(&1 == :http))
    end

    test "health handler returns ok" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/background_tasks.skein"))

      # The last handler (index 4) is GET /health
      result = mod.__handler_4__(%{})
      assert {:respond_json, 200, "ok"} = result
    end

    test "spawn handler threads the declared pool into the runtime call" do
      Skein.Runtime.Trace.init()
      Skein.Runtime.Trace.clear()

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/background_tasks.skein"))

      # Handler 0 is POST /tasks -> process.spawn("image-resize")
      assert {:respond_json, 202, "task-spawned"} = mod.__handler_0__(%{})

      span =
        Skein.Runtime.Trace.recent_spans(10)
        |> Enum.find(&(&1[:kind] == :process and &1[:task] == "image-resize"))

      assert span
      assert span[:pool] == "workers"

      Skein.Runtime.Trace.clear()
    end

    test "timer handler threads the declared group into the runtime call" do
      Skein.Runtime.Trace.init()
      Skein.Runtime.Trace.clear()

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/background_tasks.skein"))

      # Handler 1 is POST /delayed -> timer.after(5000, "send-notification")
      assert {:respond_json, 202, "scheduled"} = mod.__handler_1__(%{})

      span =
        Skein.Runtime.Trace.recent_spans(10)
        |> Enum.find(&(&1[:kind] == :timer and &1[:method] == :after))

      assert span
      assert span[:group] == "maintenance"

      Skein.Runtime.Timer.reset_all()
      Skein.Runtime.Trace.clear()
    end
  end

  # ------------------------------------------------------------------
  # market_research/agent.skein
  # ------------------------------------------------------------------

  describe "market_research/agent.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(
                 Path.join(project_root(), "examples/market_research/agent.skein")
               )

      assert is_atom(mod)
    end

    test "has correct phase definitions" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/agent.skein"))

      phases = mod.__phases__()
      phase_names = Enum.map(phases, & &1.name)
      assert :briefing in phase_names
      assert :gathering in phase_names
      assert :analyzing in phase_names
      assert :reporting in phase_names
      assert :complete in phase_names
      assert length(phases) == 5
    end

    test "phase transitions are correct" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/agent.skein"))

      phases = mod.__phases__()

      briefing = Enum.find(phases, &(&1.name == :briefing))
      assert :gathering in briefing.transitions

      gathering = Enum.find(phases, &(&1.name == :gathering))
      assert :analyzing in gathering.transitions
      assert :briefing in gathering.transitions

      analyzing = Enum.find(phases, &(&1.name == :analyzing))
      assert :reporting in analyzing.transitions
      assert :gathering in analyzing.transitions

      reporting = Enum.find(phases, &(&1.name == :reporting))
      assert :complete in reporting.transitions

      complete = Enum.find(phases, &(&1.name == :complete))
      assert complete.transitions == []
    end

    test "Complete phase handler calls stop" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/agent.skein"))

      result = mod.__phase_handler__(:complete, %{}, [])
      assert {:stop, %{}, []} = result
    end

    test "has all phase handlers" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/agent.skein"))

      phases = mod.__phases__()
      phase_names = Enum.map(phases, & &1.name)

      for name <- phase_names do
        assert is_function(Function.capture(mod, :__phase_handler__, 3)),
               "Missing phase handler for #{name}"
      end
    end

    test "start handler triggers transition to Briefing" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/agent.skein"))

      result = mod.__start_handler__(%{topic: "AI chips", industry: "semiconductors"}, [])
      assert {:transition, :briefing, _, _} = result
    end
  end

  # ------------------------------------------------------------------
  # audit_log.skein
  # ------------------------------------------------------------------

  describe "audit_log.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(Path.join(project_root(), "examples/audit_log.skein"))

      assert is_atom(mod)
    end

    test "has handler metadata" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/audit_log.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 4

      sources = Enum.map(handlers, & &1.source)
      assert Enum.all?(sources, &(&1 == :http))
    end

    test "login handler logs event and responds" do
      Skein.Runtime.EventStore.clear()

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/audit_log.skein"))

      result = mod.__handler_0__(%{user: "alice"})
      assert {:respond_json, 200, "logged-in"} = result

      events = Skein.Runtime.EventStore.query(kind: :user_event)
      login_events = Enum.filter(events, &(&1.event == "user.login"))
      assert length(login_events) >= 1

      Skein.Runtime.EventStore.clear()
    end

    test "logged events carry the declared stream label (compiler-threaded)" do
      Skein.Runtime.EventStore.clear()

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/audit_log.skein"))

      mod.__handler_0__(%{user: "alice"})

      [event | _] = Skein.Runtime.EventStore.query(kind: :user_event)
      assert event.stream == "audit"

      Skein.Runtime.EventStore.clear()
    end

    test "health handler returns ok without logging" do
      Skein.Runtime.EventStore.clear()

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/audit_log.skein"))

      result = mod.__handler_3__(%{})
      assert {:respond_json, 200, "ok"} = result

      Skein.Runtime.EventStore.clear()
    end
  end

  # ------------------------------------------------------------------
  # market_research/service.skein
  # ------------------------------------------------------------------

  describe "market_research/service.skein" do
    test "compiles successfully" do
      assert {:module, mod} =
               Compiler.compile_file(
                 Path.join(project_root(), "examples/market_research/service.skein")
               )

      assert is_atom(mod)
    end

    test "has three HTTP handlers" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/service.skein"))

      handlers = mod.__handlers__()
      assert length(handlers) == 3

      sources = Enum.map(handlers, & &1.source)
      assert Enum.all?(sources, &(&1 == :http))
    end

    test "has correct routes" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/service.skein"))

      handlers = mod.__handlers__()
      routes = Enum.map(handlers, &{&1.method, &1.route})

      assert {:post, "/research/start"} in routes
      assert {:get, "/research/status"} in routes
      assert {:post, "/research/resume"} in routes
    end

    test "has tool declarations" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/service.skein"))

      tools = mod.__tools__()
      assert length(tools) == 3

      tool_names = Enum.map(tools, & &1.name)
      assert "Research.SearchMarket" in tool_names
      assert "Research.AnalyzeCompetitor" in tool_names
      assert "Research.GenerateSwot" in tool_names
    end

    test "has supervisor metadata" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/service.skein"))

      supervisors = mod.__supervisors__()
      assert length(supervisors) >= 1
    end

    test "start handler parses typed JSON body" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/service.skein"))

      req = %{
        body: ~s({"topic":"AI chips","industry":"semiconductors","focus_areas":"market share"})
      }

      result = mod.__handler_0__(req)
      assert {:respond_json, 201, body} = result
      assert is_map(body)
      assert body[:topic] == "AI chips"
    end

    test "resume handler parses typed JSON body" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/market_research/service.skein"))

      req = %{body: ~s({"refined_topic":"AI chips for edge","notes":"narrow to edge computing"})}
      result = mod.__handler_2__(req)
      assert {:respond_json, 200, body} = result
      assert is_map(body)
      assert body[:refined_topic] == "AI chips for edge"
    end
  end

  # ------------------------------------------------------------------
  # market_research/single_file.skein — same example, nested-agent shape
  # ------------------------------------------------------------------

  describe "market_research/single_file.skein" do
    test "compiles the module and the nested agent" do
      assert {:module, mod} =
               Compiler.compile_file(
                 Path.join(project_root(), "examples/market_research/single_file.skein")
               )

      assert mod == Skein.User.MarketResearch

      assert Code.ensure_loaded?(
               Module.concat(["Skein", "Agent", "MarketResearch", "MarketResearchAgent"])
             )
    end

    test "module keeps its tools, handlers, and supervisor" do
      {:module, mod} =
        Compiler.compile_file(
          Path.join(project_root(), "examples/market_research/single_file.skein")
        )

      assert length(mod.__tools__()) == 3
      assert length(mod.__handlers__()) == 3
      assert length(mod.__supervisors__()) >= 1
    end

    test "nested agent has the same phase machine as the two-file version" do
      {:module, _mod} =
        Compiler.compile_file(
          Path.join(project_root(), "examples/market_research/single_file.skein")
        )

      agent_mod = Skein.Agent.MarketResearch.MarketResearchAgent
      phase_names = agent_mod.__phases__() |> Enum.map(& &1.name) |> Enum.sort()
      assert phase_names == [:analyzing, :briefing, :complete, :gathering, :reporting]
    end
  end

  # ------------------------------------------------------------------
  # market_research — end-to-end, in both shapes
  # ------------------------------------------------------------------

  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.Llm
  alias Skein.Runtime.Memory
  alias Skein.Runtime.Tool
  alias Skein.Runtime.Trace

  for {shape, files, agent} <- [
        {"two files", ["service.skein", "agent.skein"], Skein.Agent.MarketResearchAgent},
        {"one file", ["single_file.skein"], Skein.Agent.MarketResearch.MarketResearchAgent}
      ] do
    describe "market_research end-to-end (#{shape})" do
      @tool_caps [%{kind: "tool.use", params: []}]
      @memory_caps [%{kind: "memory.kv", params: []}]
      @brief %{topic: "AI chips", industry: "semiconductors"}

      setup do
        [service | _] =
          for file <- unquote(files) do
            path = Path.join([project_root(), "examples/market_research", file])
            {:module, module} = Compiler.compile_file(path)
            module
          end

        previous_backend = Llm.get_backend()
        Llm.set_backend(Llm.TestBackend)
        Tool.clear_registry()
        Trace.clear()
        Memory.clear("default")

        on_exit(fn ->
          Llm.set_backend(previous_backend)
          Tool.clear_registry()
          Memory.clear("default")
        end)

        {:ok, service: service, agent: unquote(agent)}
      end

      test "service tools register from compiled metadata with implement entry points",
           %{service: service} do
        assert :ok = Tool.register_module(service)

        assert {:ok, tools} = Tool.list(@tool_caps)
        names = Enum.map(tools, & &1.name) |> Enum.sort()

        assert names == [
                 "Research.AnalyzeCompetitor",
                 "Research.GenerateSwot",
                 "Research.SearchMarket"
               ]

        for tool <- service.__tools__() do
          assert tool.impl != nil
          assert function_exported?(service, tool.impl, 1)
        end
      end

      test "tool.call runs the SearchMarket implement block and returns its data",
           %{service: service} do
        Tool.register_module(service)

        assert {:ok, found} =
                 with_research_api(fn ->
                   Tool.call("Research.SearchMarket", @brief, @tool_caps)
                 end)

        assert found == %{
                 competitors: "Acme for AI chips",
                 market_size: "$1B in semiconductors",
                 trends: "up"
               }
      end

      test "input validation applies to the registered tools", %{service: service} do
        Tool.register_module(service)

        assert {:error, {:validation_error, "Research.SearchMarket", _violations}} =
                 Tool.call("Research.SearchMarket", %{topic: "AI chips"}, @tool_caps)
      end

      test "the agent works through every phase to a finished report",
           %{service: service, agent: agent} do
        Tool.register_module(service)

        with_research_api(fn ->
          assert {:transition, :briefing, _, _} = agent.__start_handler__(@brief, [])
          assert {:transition, :gathering, _, _} = agent.__phase_handler__(:briefing, %{}, [])

          assert {:transition, :analyzing, _, [%{event: "MarketDataGathered"}]} =
                   agent.__phase_handler__(:gathering, %{}, [])

          assert {:transition, :reporting, _, [%{event: "AnalysisComplete"}]} =
                   agent.__phase_handler__(:analyzing, %{}, [])

          assert {:transition, :complete, _, [%{event: "ReportGenerated"}]} =
                   agent.__phase_handler__(:reporting, %{}, [])

          assert {:stop, _, _} = agent.__phase_handler__(:complete, %{}, [])
        end)

        assert {:ok, "report_complete"} = Memory.get("default", "phase_status", @memory_caps)
        assert {:ok, swot} = Memory.get("default", "swot", @memory_caps)

        # The last answer is built from the ones before it, so this one value
        # shows that every tool was called and handed its data on.
        assert swot.summary =~ "Acme for AI chips is fast"
        assert swot.summary =~ "trends up"

        spans = Trace.recent_spans(100)
        assert Enum.count(spans, &(&1.kind == :tool)) == 3
        assert Enum.count(spans, &(&1.kind == :http and &1.url =~ "api.research.example")) == 3
      end

      test "the agent asks for a human when the research API cannot be reached",
           %{service: service, agent: agent} do
        Tool.register_module(service)

        with_http(fn _ -> {:error, :connection_failed} end, fn ->
          assert {:error, {:execution_error, "Research.SearchMarket", error}} =
                   Tool.call("Research.SearchMarket", @brief, @tool_caps)

          assert error =~ "search_error"
          assert error =~ "connection_failed"

          agent.__start_handler__(@brief, [])
          assert {:suspend, reason, _, _} = agent.__phase_handler__(:gathering, %{}, [])
          assert reason =~ "Market search failed"
        end)

        # The Err arm recorded the failure for the resume flow
        assert {:ok, "gathering_failed"} = Memory.get("default", "phase_status", @memory_caps)
      end

      test "without registration the implement block never runs", %{agent: agent} do
        agent.__start_handler__(@brief, [])

        # tool-not-found also lands in the Err arm, so the agent still
        # suspends — but no implement executes, so no http span appears.
        # Tool registration at module load (skein build/test/run) is what
        # separates these two outcomes.
        assert {:suspend, _reason, _state, _events} = agent.__phase_handler__(:gathering, %{}, [])

        spans = Trace.recent_spans(100)
        refute Enum.any?(spans, &(&1.kind == :http))
      end
    end
  end

  # Stands in for https://api.research.example, which does not exist. The
  # permission check still runs, so a call to an undeclared host never gets here.
  defp with_research_api(fun), do: with_http(&research_api/1, fun)

  # Every tool of the example gets this answer for its HTTP calls.
  defp with_http(answer, fun) do
    envelopes =
      for tool <- ["SearchMarket", "AnalyzeCompetitor", "GenerateSwot"], into: %{} do
        name = "Research." <> tool
        {name, %{tool: name, providers: %{"http.out" => answer}}}
      end

    CapabilityStack.with_envelope(%{nested: envelopes}, fun)
  end

  defp research_api(%{method: "POST", url: "https://api.research.example" <> path, body: json}) do
    # Atom keys, because that is how `r.body.competitors` reads a body.
    {:ok, %{status: 200, headers: %{}, body: research_reply(path, Jason.decode!(json))}}
  end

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
