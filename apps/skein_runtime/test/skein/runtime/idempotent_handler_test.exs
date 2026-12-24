defmodule Skein.Runtime.IdempotentHandlerTest do
  @moduledoc """
  `idempotent(key)` in a handler lets one run per key succeed: a second run is
  skipped once the first succeeded, may try again once it failed, and is turned
  away while it is still going on.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Idempotent
  alias Skein.Runtime.Queue
  alias Skein.Runtime.Router
  alias Skein.Runtime.Tool

  # `Work.Step` does what the test tells it to do with this key.
  @source """
  module Payments {
    capability http.in
    capability queue.consume("payments")
    capability tool.use("Work.Step")

    type Payment { amount: Int }

    handler http POST "/pay/:id" (req) -> {
      idempotent(req.params.id)
      let _done = tool.call("Work.Step", { id: req.params.id })?
      respond.json(200, "paid")
    }

    handler http POST "/crash/:id" (req) -> {
      idempotent(req.params.id)
      let _done = tool.call("Work.Step", { id: req.params.id })!
      respond.json(200, "paid")
    }

    handler http POST "/answer/:id" (req) -> {
      idempotent(req.params.id)
      match tool.call("Work.Step", { id: req.params.id }) {
        Ok(_) -> respond.json(200, "paid")
        Err(_) -> respond.json(503, "try later")
      }
    }

    handler http POST "/body/:id" (req) -> {
      idempotent(req.params.id)
      let payment = req.json[Payment]()?
      respond.json(200, payment)
    }

    handler queue "payments" (msg) -> {
      idempotent(msg.id)
      tool.call("Work.Step", { id: msg.id })
    }

    handler http POST "/both/:order/:event" (req) -> {
      idempotent(req.params.order)
      idempotent(req.params.event)
      respond.json(200, "paid")
    }
  }
  """

  setup do
    Idempotent.reset_all()
    Queue.reset_all()
    EventStore.clear()
    test = self()

    Tool.register("Work.Step", %{}, fn %{"id" => id} ->
      send(test, {:working, id, self()})

      receive do
        {:finish, ^id, result} -> result
      after
        5_000 -> {:error, "the test never told this run to finish"}
      end
    end)

    on_exit(fn ->
      Queue.reset_all()
      Tool.clear_registry()
    end)

    assert {:module, module} = Skein.Compiler.compile_string(@source)
    %{module: module}
  end

  defp request(module, path, body \\ "") do
    router = Router.build(module)
    conn = router.call(Plug.Test.conn(:post, path, body), router.init([]))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # Starts a request and returns when its work has begun.
  defp start_request(module, path, id) do
    task = Task.async(fn -> request(module, "#{path}/#{id}") end)
    assert_receive {:working, ^id, worker}
    {task, worker}
  end

  # A request whose work ends in `result`.
  defp run_request(module, path, id, result) do
    {task, worker} = start_request(module, path, id)
    send(worker, {:finish, id, result})
    Task.await(task)
  end

  test "a request is not run again once it succeeded", %{module: module} do
    assert run_request(module, "/pay", "1", {:ok, %{}}) == {200, "paid"}
    assert request(module, "/pay/1") == {200, "already processed"}
    refute_received {:working, "1", _}
  end

  test "a request that failed can be sent again", %{module: module} do
    for {path, id, status} <- [{"/pay", "1", 500}, {"/crash", "2", 500}, {"/answer", "3", 503}] do
      capture_log(fn ->
        assert {^status, _} = run_request(module, path, id, {:error, "no connection"})
      end)

      assert run_request(module, path, id, {:ok, %{}}) == {200, "paid"}
      assert request(module, "#{path}/#{id}") == {200, "already processed"}
    end
  end

  test "so can one that was not valid", %{module: module} do
    assert {400, _} = request(module, "/body/1", ~s({"amount": "ten"}))
    assert request(module, "/body/1", ~s({"amount": 10})) == {200, %{"amount" => 10}}
    assert request(module, "/body/1", ~s({"amount": 10})) == {200, "already processed"}
  end

  test "a request that is skipped at its second key does not use up the first", %{module: module} do
    assert request(module, "/both/order-1/event-1") == {200, "paid"}
    assert request(module, "/both/order-2/event-1") == {200, "already processed"}
    assert request(module, "/both/order-2/event-2") == {200, "paid"}
    assert request(module, "/both/order-2/event-3") == {200, "already processed"}
  end

  test "of two requests at once one runs, and the other hears that it did", %{module: module} do
    {task, worker} = start_request(module, "/pay", "1")

    assert request(module, "/pay/1") == {409, %{"error" => "Already in progress"}}
    refute_received {:working, "1", _}

    send(worker, {:finish, "1", {:ok, %{}}})
    assert Task.await(task) == {200, "paid"}
    assert request(module, "/pay/1") == {200, "already processed"}
  end

  test "a run that was killed does not hold its key", %{module: module} do
    Process.flag(:trap_exit, true)
    {task, _worker} = start_request(module, "/pay", "1")
    Process.exit(task.pid, :kill)
    assert_receive {:EXIT, _pid, :killed}

    assert run_request(module, "/pay", "1", {:ok, %{}}) == {200, "paid"}
  end

  test "a message that failed can be published again", %{module: module} do
    Queue.subscribe("payments", module, :__handler_4__)

    log =
      capture_log(fn ->
        Queue.publish("payments", %{id: "1"})
        assert_receive {:working, "1", worker}
        send(worker, {:finish, "1", {:error, "no connection"}})
        Queue.list_queues()
      end)

    assert log =~ ~s(Skein handler failed: queue "payments" in Payments)

    Queue.publish("payments", %{id: "1"})
    assert_receive {:working, "1", worker}
    send(worker, {:finish, "1", {:ok, %{}}})

    Queue.publish("payments", %{id: "1"})
    Queue.list_queues()
    refute_received {:working, "1", _}
  end

  test "a message whose key is in use is a failure with a reason", %{module: module} do
    {task, worker} = start_request(module, "/pay", "1")
    Queue.subscribe("payments", module, :__handler_4__)

    log =
      capture_log(fn ->
        Queue.publish("payments", %{id: "1"})
        Queue.list_queues()
      end)

    assert log =~ ~s(queue "payments" in Payments)
    assert log =~ ~s(Another run with the idempotent key "1" has not finished)

    send(worker, {:finish, "1", {:ok, %{}}})
    Task.await(task)
  end
end
