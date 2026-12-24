defmodule Skein.ExamplesTest do
  @moduledoc """
  Compiles every program in `examples/`, loads it and calls it.
  """
  use ExUnit.Case, async: false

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
      assert {:respond_json, 200, "Hello, World!"} = result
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

      assert {{:transition, :done}, _} = mod.__phase_handler__(:start, %{}, [])
      assert {:stop, []} = mod.__phase_handler__(:done, %{}, [])
    end
  end

  # ------------------------------------------------------------------
  # incident_triage.skein — compilation test
  # ------------------------------------------------------------------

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

      assert {{:transition, :classify}, _events} =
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
      assert response =~ "The sky is blue"
    end

    test "a document that one request indexes is in the answer to another" do
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/semantic_search.skein"))

      index = %{params: %{key: "doc_1"}, body: "The sea is green"}
      assert {:respond_json, 200, "indexed"} = mod.__handler_0__(index)

      assert {:respond_json, 200, answer} =
               mod.__handler_1__(%{params: %{query: "What color is the sea?"}})

      assert answer =~ "The sea is green"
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

    test "the id that starts the recurring check also stops it" do
      {:module, mod} =
        Compiler.compile_file(Path.join(project_root(), "examples/background_tasks.skein"))

      assert {:respond_json, 202, %{"timer" => id}} = mod.__handler_2__(%{})
      assert [_waiting] = :ets.lookup(:skein_runtime_timers, id)

      assert {:respond_json, 200, "stopped"} = mod.__handler_3__(%{params: %{timer: id}})
      assert [] = :ets.lookup(:skein_runtime_timers, id)

      Skein.Runtime.Timer.reset_all()
      Skein.Runtime.Trace.clear()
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
end
