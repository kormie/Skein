defmodule Skein.CLI.RunTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Skein.CLI

  @tmp_dir Path.expand("../../tmp/run_test", __DIR__)

  setup do
    File.rm_rf!(@tmp_dir)
    File.mkdir_p!(@tmp_dir)

    src_dir = Path.join(@tmp_dir, "src")
    File.mkdir_p!(src_dir)

    on_exit(fn ->
      # run/1 enables event persistence by default — clear the global flag
      # and the Repo so other tests are unaffected.
      Skein.Runtime.EventStore.Persistence.disable()

      try do
        GenServer.stop(Skein.Runtime.Repo, :normal, 1000)
      catch
        :exit, _ -> :ok
      end

      File.rm_rf!(@tmp_dir)
    end)

    %{tmp_dir: @tmp_dir, src_dir: src_dir}
  end

  defp write_service(src_dir, module_name) do
    File.write!(Path.join(src_dir, "#{String.downcase(module_name)}.skein"), """
    module #{module_name} {
      capability http.in

      handler http GET "/health" (req) -> {
        respond.json(200, "ok")
      }
    }
    """)
  end

  describe "run/1" do
    test "compiles and starts a service with handlers", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "api.skein"), """
      module Api {
        capability http.in

        handler http GET "/health" (req) -> {
          respond.json(200, "ok")
        }
      }
      """)

      # Start the server on a random available port
      port = get_free_port()
      assert {:ok, pid} = CLI.run([tmp, "--port", "#{port}"])
      assert Process.alive?(pid)

      # Give the server a moment to start
      Process.sleep(50)

      # Verify we can connect
      case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1000) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          assert true

        {:error, _} ->
          flunk("Could not connect to server on port #{port}")
      end

      # Clean up
      GenServer.stop(pid)
    end

    test "defaults to the current directory with no arguments" do
      # The CLI app has no src/ directory, so the default-dir search fails
      assert {:error, message} = CLI.run([])
      assert message =~ "No .skein files found"
      assert message =~ Path.expand(".")
    end

    test "rejects unknown flags", %{tmp_dir: tmp} do
      assert {:error, message} = CLI.run_config([tmp, "--prot", "4000"])
      assert message =~ "Unknown option: --prot"
    end

    test "returns error when no .skein files found", %{tmp_dir: tmp} do
      assert {:error, message} = CLI.run([tmp])
      assert message =~ "No .skein files"
    end

    test "returns error when no handlers found", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "lib.skein"), """
      module Lib {
        fn helper(x: Int) -> Int { x }
      }
      """)

      assert {:error, message} = CLI.run([tmp])
      assert message =~ "No handlers"
      assert message =~ "capability http.in"
    end

    test "uses default port 4000 when not specified", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "api.skein"), """
      module Api2 {
        capability http.in

        handler http GET "/ping" (req) -> {
          respond.json(200, "pong")
        }
      }
      """)

      # We can't actually bind 4000 in tests reliably, so just verify the
      # option parsing returns the right config
      assert {:ok, config} = CLI.run_config([tmp])
      assert config.port == 4000
    end

    test "parses --port flag", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "svc.skein"), """
      module Svc {
        capability http.in

        handler http GET "/ok" (req) -> {
          respond.json(200, "ok")
        }
      }
      """)

      assert {:ok, config} = CLI.run_config([tmp, "--port", "8080"])
      assert config.port == 8080
    end

    test "malformed --port returns a structured error instead of raising", %{tmp_dir: tmp} do
      assert {:error, message} = CLI.run_config([tmp, "--port", "abc"])
      assert message =~ "--port"
      assert message =~ "abc"
    end

    test "out-of-range --port returns a structured error", %{tmp_dir: tmp} do
      assert {:error, message} = CLI.run_config([tmp, "--port", "99999"])
      assert message =~ "--port"
    end
  end

  test "a port that is in use is one plain sentence, and nothing starts", context do
    write_service(context.src_dir, "Api")
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)

    assert {:error, message} = CLI.run([context.tmp_dir, "--port", "#{port}"])
    assert message =~ "Port #{port} is already in use."
    assert message =~ "--port <port>"
    refute File.exists?(Path.join(context.tmp_dir, ".skein"))
  end

  describe "files that do not compile" do
    defp write_broken(src_dir) do
      path = Path.join(src_dir, "broken.skein")

      File.write!(path, """
      module Broken {
        capability http.in

        handler http GET "/broken" (req) -> {
          respond.json(200, nope(1))
        }
      }
      """)

      path
    end

    test "stop the service, also when other files are fine", %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "GoodApi")
      path = write_broken(src)

      assert {:error, {:compile_failed, [%{file: ^path, errors: [error]}]}} = CLI.run([tmp])
      assert error.message =~ "nope"
      refute File.exists?(Path.join(tmp, ".skein"))
    end

    test "carry the same diagnostics as skein build", %{tmp_dir: tmp, src_dir: src} do
      write_broken(src)
      {:ok, built} = CLI.build([tmp])
      assert CLI.run_config([tmp]) == {:error, {:compile_failed, built.failed}}
    end
  end

  describe "a single .skein file" do
    test "is served on its own, with the current directory as the project", %{tmp_dir: tmp} do
      write_service(tmp, "SoloApi")

      File.cd!(tmp, fn ->
        assert {:ok, config} = CLI.run_config(["soloapi.skein"])
        assert config.modules == [Skein.User.SoloApi]
        assert config.project_dir == File.cwd!()
      end)
    end

    test "keeps its events in the current directory, where skein trace looks", %{tmp_dir: tmp} do
      service_dir = Path.join(tmp, "elsewhere")
      File.mkdir_p!(service_dir)
      write_service(service_dir, "ElsewhereApi")

      File.cd!(tmp, fn ->
        capture_io(fn ->
          args = ["elsewhere/elsewhereapi.skein", "--port", "#{get_free_port()}"]
          assert {:ok, pid} = CLI.run(args)
          GenServer.stop(pid)
        end)

        assert {:ok, %{count: 0}} = CLI.trace([])
      end)

      refute File.exists?(Path.join(service_dir, ".skein"))
    end

    test "of a project is served alone, with the tools of the other files loaded",
         %{tmp_dir: tmp, src_dir: src} do
      Skein.Runtime.Tool.clear_registry()
      write_service(src, "ServedApi")

      File.write!(Path.join(src, "tools.skein"), """
      module FileTools {
        capability http.in

        handler http GET "/not-asked-for" (req) -> { respond.text(200, "no") }

        tool FileTools.Double {
          description: "Doubles an integer"
          input { n: Int }
          output { doubled: Int }
          implement { Ok({ doubled: n + n }) }
        }
      }
      """)

      File.cd!(tmp, fn ->
        assert {:ok, config} = CLI.run_config(["src/servedapi.skein"])
        assert config.modules == [Skein.User.ServedApi]
      end)

      caps = [%{kind: "tool.use", params: ["FileTools.Double"]}]
      assert {:ok, %{doubled: 8}} = Skein.Runtime.Tool.call("FileTools.Double", %{n: 4}, caps)
    end

    test "that the quickstart serves is an example with something to serve" do
      root = Path.expand("../../../..", __DIR__)

      page =
        File.read!(Path.join(root, "docs/site/src/content/docs/getting-started/quickstart.md"))

      assert [_, file] = Regex.run(~r/`skein run (\S+\.skein)`/, page)
      assert {:ok, _config} = CLI.run_config([Path.join([root, "examples", file])])
    end

    test "that does not exist is named in the error" do
      assert {:error, "File not found: no/such.skein"} = CLI.run_config(["no/such.skein"])
    end
  end

  describe "startup notices" do
    @model_module """
    module ModelApi {
      capability http.in
      capability model("anthropic", "claude-opus-4-8")

      handler http GET "/ask" (req) -> {
        respond.text(200, llm.chat("claude-opus-4-8", "Be brief.", "Hello")!)
      }
    }
    """

    # The service never uses a model itself; only the agent in it does.
    @model_agent """
    module AgentPool {
      supervisor Main {
        child Asker
      }

      agent Asker {
        capability model("anthropic", "claude-opus-4-8")

        enum Phase {
          Waiting -> []
        }

        on start() -> {
          transition(Phase.Waiting)
        }

        on phase(Phase.Waiting) -> {
          llm.chat("claude-opus-4-8", "Be brief.", "Hello")!
        }
      }
    }
    """

    setup do
      # Another test file may have left a real backend in place.
      previous = Skein.Runtime.Llm.get_backend()
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)
      on_exit(fn -> Skein.Runtime.Llm.set_backend(previous) end)
    end

    defp notices(args) do
      assert {:ok, config} = CLI.run_config(args)
      config.notices
    end

    test "say that model calls are canned when no LLM is configured",
         %{tmp_dir: tmp, src_dir: src} do
      for source <- [@model_module, @model_agent] do
        File.write!(Path.join(src, "service.skein"), source)
        assert [notice] = notices([tmp, "--no-persist"])
        assert notice =~ "canned test text"
        assert notice =~ "[llm]"
        assert notice =~ "ANTHROPIC_API_KEY"
        assert notice =~ Path.relative_to_cwd(Path.join(tmp, "skein.toml"))
      end
    end

    test "do not mention models when an LLM is configured", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "service.skein"), @model_module)

      for backend <- ["anthropic", "test"] do
        File.write!(Path.join(tmp, "skein.toml"), "[llm]\nbackend = \"#{backend}\"\n")
        assert notices([tmp, "--no-persist"]) == []
      end
    end

    test "do not mention models when no module declares one", %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "PlainApi")
      assert notices([tmp, "--no-persist"]) == []
    end

    test "say in one line where prompts are stored and how to stop it",
         %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "StoringApi")
      assert [notice] = notices([tmp])
      refute notice =~ "\n"
      assert notice =~ Path.relative_to_cwd(Path.join([tmp, ".skein", "events.db"]))
      assert notice =~ "prompts"
      assert notice =~ "plain text"
      assert notice =~ "--no-persist"
    end

    test "come with an error, not a crash, when events cannot be stored",
         %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "ReadOnlyApi")
      # A file in the place of the directory fails like a directory that is not writable.
      File.write!(Path.join(tmp, ".skein"), "")

      assert {:error, message} = CLI.run([tmp, "--port", "#{get_free_port()}"])
      assert message =~ Path.join([tmp, ".skein", "events.db"])
      assert message =~ "--no-persist"
      refute message =~ "\\"
    end

    test "are printed when the service starts", %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "PrintingApi")

      output =
        capture_io(fn ->
          assert {:ok, pid} = CLI.run([tmp, "--port", "#{get_free_port()}"])
          GenServer.stop(pid)
        end)

      assert output =~ "--no-persist"
    end
  end

  describe "supervisors" do
    defp write_pool(src_dir, module_name) do
      File.write!(Path.join(src_dir, "#{String.downcase(module_name)}.skein"), """
      module #{module_name} {
        supervisor Main {
          child Worker
        }

        agent Worker {
          enum Phase {
            Waiting -> []
          }

          on start() -> {
            transition(Phase.Waiting)
          }

          on phase(Phase.Waiting) -> {
            42
          }
        }
      }
      """)
    end

    test "a module with only a supervisor is mounted", %{tmp_dir: tmp, src_dir: src} do
      write_pool(src, "SoloPool")

      assert {:ok, config} = CLI.run_config([tmp])
      assert [mod] = config.modules
      assert mod.__supervisors__() != []
    end

    test "run boots declared supervisors with agent children", %{tmp_dir: tmp, src_dir: src} do
      write_pool(src, "RunPool")
      Skein.Runtime.EventStore.clear()

      port = get_free_port()
      assert {:ok, pid} = CLI.run([tmp, "--no-persist", "--port", "#{port}"])

      assert [event] = Skein.Runtime.EventStore.query(kind: :agent, method: :start)
      assert event.supervisor == "Main"
      assert event.agent == "Worker"

      GenServer.stop(pid)
    end

    test "an exit that the service does not explain is still put in words" do
      assert CLI.stop_reason({:shutdown, {:supervisor_gave_up, "Main gave up"}}) == "Main gave up"
      assert CLI.stop_reason(:killed) == "killed"
    end
  end

  describe "an agent that a handler starts" do
    test "runs on after the request, and a later request finds it", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "reviews.skein"), """
      module Reviews {
        capability http.in
        capability process.spawn

        agent Review {
          enum Phase { Waiting -> [Closed]  Closed -> [] }
          on start() -> { transition(Phase.Waiting) }
          on phase(Phase.Waiting) -> { suspend("Close it?") }
          on phase(Phase.Closed) -> { emit Closed {}  stop() }
        }

        handler http POST "/reviews" (_req) -> {
          respond.json(202, { id: Review.start()! })
        }

        handler http POST "/reviews/:id/close" (req) -> {
          match Review.resume(req.params.id, Phase.Closed) {
            Ok(id) -> respond.json(202, { id: id })
            Err(why) -> respond.json(409, { error: why })
          }
        }
      }
      """)

      Skein.Runtime.EventStore.clear()
      on_exit(&Skein.Runtime.AgentSupervisor.stop_all/0)

      port = get_free_port()
      assert {:ok, pid} = CLI.run([tmp, "--port", "#{port}"])

      post = fn path ->
        {:ok, {{_, status, _}, _headers, body}} =
          :httpc.request(
            :post,
            {~c"http://127.0.0.1:#{port}#{path}", [], ~c"application/json", "{}"},
            [],
            body_format: :binary
          )

        {status, Jason.decode!(body)}
      end

      assert {202, %{"id" => id}} = post.("/reviews")
      assert [agent] = Skein.Runtime.AgentSupervisor.running()
      ref = Process.monitor(agent)

      # It answers when it has nothing left to do by itself.
      assert Skein.Runtime.Agent.is_suspended?(agent)

      assert {202, %{"id" => ^id}} = post.("/reviews/#{id}/close")
      assert_receive {:DOWN, ^ref, _, _, :normal}

      assert [%{instance_id: ^id}] =
               Skein.Runtime.EventStore.query(kind: :user_event, event: "Closed")

      assert {409, %{"error" => why}} = post.("/reviews/#{id}/close")
      assert why =~ "No Review with id '#{id}' is running"

      GenServer.stop(pid)
      Skein.Runtime.EventStore.Persistence.flush()

      # All that a person needs to know is in `skein trace`.
      assert {:ok, trace} = CLI.trace([tmp, "--kind", "agent"])
      lines = trace |> Skein.CLI.Render.trace() |> String.split("\n", trim: true)

      assert [_header, refused | life] =
               Enum.map(lines, &Regex.replace(~r/^.*\[agent\] /, &1, ""))

      assert refused =~ "Resume refused: No Review with id '#{id}' is running"

      assert life == [
               "Review finished in Closed (id #{id})",
               "Review was resumed and went from Waiting to Closed (id #{id})",
               "Review suspended in Waiting: Close it? (id #{id})",
               "Review went to Waiting (id #{id})",
               "Review started (id #{id})"
             ]
    end
  end

  describe "event persistence (#299)" do
    test "run enables persistence at <project>/.skein/events.db by default",
         %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "PersistApi")

      port = get_free_port()
      assert {:ok, pid} = CLI.run([tmp, "--port", "#{port}"])

      assert Skein.Runtime.EventStore.Persistence.enabled?()
      assert File.exists?(Path.join([tmp, ".skein", "events.db"]))

      GenServer.stop(pid)
    end

    test "--no-persist skips persistence", %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "NoPersistApi")

      port = get_free_port()
      assert {:ok, pid} = CLI.run([tmp, "--no-persist", "--port", "#{port}"])

      refute Skein.Runtime.EventStore.Persistence.enabled?()
      refute File.exists?(Path.join([tmp, ".skein", "events.db"]))

      GenServer.stop(pid)
    end

    test "run_config exposes persist (default true) and project_dir",
         %{tmp_dir: tmp, src_dir: src} do
      write_service(src, "ConfigApi")

      assert {:ok, config} = CLI.run_config([tmp])
      assert config.persist == true
      assert config.project_dir == Path.expand(tmp)

      assert {:ok, config} = CLI.run_config([tmp, "--no-persist"])
      assert config.persist == false
    end
  end

  defp get_free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
