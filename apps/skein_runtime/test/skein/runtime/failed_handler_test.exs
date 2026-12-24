defmodule Skein.Runtime.FailedHandlerTest do
  @moduledoc """
  A handler that ends in an `Err`, passed up with `?` or as its last value,
  failed. Each kind of handler treats that as it treats a crash.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.HandlerError
  alias Skein.Runtime.Queue
  alias Skein.Runtime.Router
  alias Skein.Runtime.Schedule
  alias Skein.Runtime.Timer
  alias Skein.Runtime.Topic

  @crash_body ~s({"error":"Internal Server Error"})

  setup do
    reset = fn -> for server <- [Queue, Topic, Schedule, Timer], do: server.reset_all() end
    reset.()
    on_exit(reset)
    EventStore.clear()
  end

  defp compile!(source) do
    assert {:module, module} = Skein.Compiler.compile_string(source)
    module
  end

  defp request(module, method, path, body \\ nil) do
    router = Router.build(module)
    router.call(Plug.Test.conn(method, path, body), router.init([]))
  end

  defp spans(kind), do: for(%{kind: ^kind} = span <- EventStore.recent(100), do: span)

  # The work of these handlers is a message to the test.
  defp report_to_test(tag) do
    parent = self()
    fn message -> send(parent, {tag, message}) end
  end

  describe "http" do
    setup do
      module =
        compile!("""
        module FailedHttp {
          capability http.in
          capability store.table("orders", Order)

          type Order { id: String @primary }
          enum Outcome { Done Error(message: String) }

          fn check(id: String) -> Result[String, String] {
            match id {
              "ok" -> Ok("fine")
              _ -> Err("a secret\\nreason")
            }
          }

          fn outcome() -> Outcome { Outcome.Error("not an Err") }

          handler http GET "/orders/:id" (req) -> {
            let order = store.orders.get(req.params.id)?
            respond.json(200, order)
          }

          handler http GET "/last/:id" (req) -> { check(req.params.id) }

          handler http GET "/arm/:id" (req) -> {
            match check(req.params.id) {
              Ok(text) -> respond.json(200, text)
              Err(e) -> Err(e)
            }
          }

          handler http GET "/crash" (req) -> {
            let text = check("no")!
            respond.json(200, text)
          }

          handler http GET "/variant" (req) -> { outcome() }

          handler http POST "/orders" (req) -> {
            let order = req.json[Order]?
            respond.json(201, order)
          }

          handler http POST "/last" (req) -> { req.json[Order] }
        }
        """)

      %{module: module}
    end

    test "an Err passed up with ? answers like a crash", %{module: module} do
      log =
        capture_log(fn ->
          conn = request(module, :get, "/orders/9")

          assert conn.status == 500
          assert conn.resp_body == @crash_body

          assert Plug.Conn.get_resp_header(conn, "content-type") == [
                   "application/json; charset=utf-8"
                 ]
        end)

      assert log =~ ~s|Skein handler failed: GET /orders/9 ended in Err(:not_found)|
      assert [%{outcome: :error, error: error}] = spans(:handler)
      assert error =~ "not_found"
    end

    # Anyone who can reach the server can read that endpoint.
    test "the trace endpoint says that it failed, but not why", %{module: module} do
      capture_log(fn -> for path <- ["/last/x", "/crash"], do: request(module, :get, path) end)

      assert [%{error: _}, %{error: _}] = spans(:handler)

      body = request(module, :get, "/__skein/traces").resp_body
      refute body =~ "secret"

      assert [%{"outcome" => "error"}, %{"outcome" => "error"}] =
               for(%{"kind" => "handler"} = span <- Jason.decode!(body), do: span)
    end

    test "so does an Err as the last value, and in an arm of a match", %{module: module} do
      for path <- ["/last/x", "/arm/x"] do
        log =
          capture_log(fn ->
            conn = request(module, :get, path)
            assert {conn.status, conn.resp_body} == {500, @crash_body}
          end)

        assert log =~ "GET #{path} ended in Err"
      end
    end

    test "the log entry is one line, whatever the error holds", %{module: module} do
      log = capture_log(fn -> request(module, :get, "/last/x") end)

      assert [_] = log |> String.split("\n", trim: true) |> Enum.filter(&(&1 =~ ~r/[[:alnum:]]/))
      assert log =~ ~S|Err("a secret\nreason")|
    end

    test "a crash still answers 500 and is logged with its stack trace", %{module: module} do
      log =
        capture_log(fn ->
          conn = request(module, :get, "/crash")
          assert {conn.status, conn.resp_body} == {500, @crash_body}
        end)

      assert log =~ "Skein handler crashed for GET /crash"
      assert log =~ "__handler_"
    end

    test "an Ok as the last value is still the answer", %{module: module} do
      conn = request(module, :get, "/last/ok")

      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"type" => "Ok", "value" => "fine"}
    end

    test "a variant that a program calls Error is a value, not an Err", %{module: module} do
      conn = request(module, :get, "/variant")

      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"type" => "Error", "message" => "not an Err"}
    end

    test "a request body that does not fit is still a 400", %{module: module} do
      for path <- ["/orders", "/last"] do
        conn = request(module, :post, path, ~s({"name":"Ada"}))

        assert conn.status == 400

        assert %{"error" => "validation_failed", "violations" => [_]} =
                 Jason.decode!(conn.resp_body)
      end
    end
  end

  describe "queue, topic and schedule" do
    setup do
      module =
        compile!("""
        module FailedJobs {
          capability queue.consume("jobs")

          fn check(id: String) -> Result[String, String] {
            match id {
              "ok" -> Ok("fine")
              _ -> Err("no job ${id}")
            }
          }

          handler queue "jobs" (msg) -> {
            let text = check(msg.id)?
            Ok(text)
          }

          handler queue "jobs" (msg) -> { check(msg.id) }

          handler queue "jobs" (msg) -> { let text = check(msg.id)! }
        }
        """)

      %{module: module}
    end

    # `fire.(input)` runs the handlers of the source and returns when they are done.
    defp sources do
      [
        {:queue, Queue, "jobs",
         fn message ->
           Queue.publish("jobs", message)
           Queue.list_queues()
         end},
        {:topic, Topic, "jobs",
         fn message ->
           Topic.publish("jobs", message, [%{kind: "topic.publish", params: []}])
           Topic.list_topics()
         end},
        {:schedule, Schedule, "0 0 1 1 *", fn _none -> Schedule.trigger("0 0 1 1 *") end}
      ]
    end

    defp add(Schedule, source, module, handler), do: Schedule.register(source, module, handler)
    defp add(server, source, module, handler), do: server.subscribe(source, module, handler)

    defp add_fn(Schedule, source, fun), do: Schedule.register_fn(source, fun)
    defp add_fn(server, source, fun), do: server.subscribe_fn(source, fun)

    test "an Err is a failure: logged, traced, and nobody else is affected" do
      for {kind, server, source, fire} <- sources() do
        EventStore.clear()
        pid = Process.whereis(server)

        add_fn(server, source, report_to_test({kind, :before}))
        add_fn(server, source, fn _ -> {:error, "no luck"} end)
        add_fn(server, source, report_to_test({kind, :after}))

        log = capture_log(fn -> fire.(%{id: "1"}) end)

        assert log =~ ~s|Skein handler failed: #{kind} "#{source}" ended in Err("no luck")|
        assert_received {{^kind, :before}, _}
        assert_received {{^kind, :after}, _}

        assert Enum.sort(for(%{outcome: outcome} <- spans(kind), do: outcome)) ==
                 [:error, :ok, :ok]

        assert Enum.any?(spans(kind), &(Map.get(&1, :error, "") =~ "no luck"))

        # The registrations are still there for the next one.
        capture_log(fn -> fire.(%{id: "2"}) end)
        assert_received {{^kind, :after}, _}
        assert Process.whereis(server) == pid
      end
    end

    test "a crash of any kind is contained in the same way" do
      crashes = [
        {fn _ -> raise "boom" end, "boom"},
        {fn _ -> exit(:gone) end, "gone"},
        {fn _ -> throw(:ball) end, "ball"},
        {fn _ -> :erlang.error(:badarg) end, "argument error"}
      ]

      for {kind, server, source, fire} <- sources(), {crash, text} <- crashes do
        server.reset_all()
        EventStore.clear()
        pid = Process.whereis(server)

        add_fn(server, source, report_to_test({kind, :before}))
        add_fn(server, source, crash)
        add_fn(server, source, report_to_test({kind, :after}))

        log = capture_log(fn -> fire.(%{id: "1"}) end)

        assert log =~ ~s|Skein handler crashed for #{kind} "#{source}"|
        assert log =~ text
        assert_received {{^kind, :before}, _}
        assert_received {{^kind, :after}, _}
        assert Enum.any?(spans(kind), &(&1.outcome == :error and &1.error =~ text))
        assert Process.whereis(server) == pid
      end
    end

    test "the log names the module of a compiled handler", %{module: module} do
      for {kind, server, source, fire} <- sources(), kind != :schedule do
        for index <- 0..2, do: add(server, source, module, :"__handler_#{index}__")

        log = capture_log(fn -> fire.(%{id: "7"}) end)

        failed =
          ~s|Skein handler failed: #{kind} "#{source}" in FailedJobs ended in Err("no job 7")|

        assert length(String.split(log, failed)) == 3
        assert log =~ ~s|Skein handler crashed for #{kind} "#{source}" in FailedJobs|

        assert capture_log(fn -> fire.(%{id: "ok"}) end) == ""
      end
    end

    test "a compiled schedule handler", %{module: _} do
      module =
        compile!("""
        module FailedSchedule {
          capability schedule.trigger
          fn sweep() -> Result[String, String] { Err("disk full") }
          handler schedule "0 0 1 1 *" () -> { let done = sweep()?  Ok(done) }
        }
        """)

      :ok = Schedule.register("0 0 1 1 *", module, :__handler_0__)
      log = capture_log(fn -> Schedule.trigger("0 0 1 1 *") end)

      assert log =~ ~s|schedule "0 0 1 1 *" in FailedSchedule ended in Err("disk full")|
    end

    test "a message that does not fit its type says so" do
      module =
        compile!("""
        module FailedMessage {
          capability queue.consume("jobs")
          type Job { id: String }
          handler queue "jobs" (msg) -> { let job = msg.json[Job]?  Ok(job.id) }
        }
        """)

      :ok = Queue.subscribe("jobs", module, :__handler_0__)

      log =
        capture_log(fn ->
          Queue.publish("jobs", %{body: ~s({"name":"x"})})
          Queue.list_queues()
        end)

      assert log =~ ~s|queue "jobs" in FailedMessage ended in Err(required field 'id' is missing)|
    end
  end

  describe "background tasks" do
    # What OTP reports about a task that crashed.
    setup do
      config = %{config: %{parent: self()}}
      :ok = :logger.add_handler(__MODULE__, __MODULE__, config)
      on_exit(fn -> :logger.remove_handler(__MODULE__) end)
    end

    @tag :capture_log
    test "an Err ends the task as a crash does" do
      module =
        compile!("""
        module FailedTasks {
          capability timer
          capability process.spawn

          fn work() -> Result[String, String] { Err("no disk") }
          fn fine() -> Result[String, String] { Ok("done") }

          fn once() -> Result[String, String] { timer.after(1, "clean", &work) }
          fn often() -> Result[String, String] { timer.interval(5, "poll", &work) }
          fn cancel(ref: String) -> Result[String, String] { timer.cancel(ref) }
          fn start() -> String { let task = process.spawn("import", &work)!  "started" }
          fn start_fine() -> String { let task = process.spawn("fine", &fine)!  "started" }
        }
        """)

      module.start_fine()

      module.once()
      assert_receive {:terminated, %HandlerError{message: message}}, 1000
      assert message == ~s|timer "clean" ended in Err("no disk")|

      module.start()
      assert_receive {:terminated, %HandlerError{message: message}}, 1000
      assert message == ~s|task "import" ended in Err("no disk")|

      # A recurring timer goes on.
      {:ok, ref} = module.often()
      for _ <- 1..2, do: assert_receive({:terminated, %HandlerError{}}, 1000)
      module.cancel(ref)
    end
  end

  @doc false
  def log(%{msg: {:report, %{label: {Task.Supervisor, :terminating}} = report}}, handler) do
    {exception, _stacktrace} = report.report.reason
    send(handler.config.parent, {:terminated, exception})
  end

  def log(_event, _handler), do: :ok
end
