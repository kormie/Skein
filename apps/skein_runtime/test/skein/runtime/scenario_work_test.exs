defmodule Skein.Runtime.ScenarioWorkTest do
  @moduledoc """
  The agents and the tasks that a test starts are part of the test: it waits until they
  have nothing left to do, it fails with them, and they end with it.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.AssertionError
  alias Skein.Runtime.EndlessWorkError
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Replay
  alias Skein.Runtime.ReplayError
  alias Skein.Runtime.TestPolicy
  alias Skein.Runtime.Timer

  @moduletag :capture_log

  @program """
  module Work {
    capability process.spawn
    capability timer
    capability uuid
    capability instant
    capability http.out("api.bank.example")
    capability memory.kv
    capability store.table("notes", Note)

    type Note { id: String @primary text: String }

    fn note(id: String, text: String) -> String { store.notes.put(Note { id: id, text: text })!.id }
    fn text(id: String) -> String { store.notes.get(id)!.text }
    fn count() -> Int { List.length(store.notes.query({})!) }

    fn pay() -> Int { http.post("https://api.bank.example/pay", { amount: 500 })!.status }
    fn check() -> Int { assert 1 == 2 1 }
    fn miss() -> String { memory.get("nobody wrote this")! }
    fn forever() -> Int { forever() }
    fn again() -> Int { process.spawn("again", &again)! 1 }
    fn tick() -> String { timer.after(0, "tick", &tick)! note(uuid.new() |> Uuid.to_string(), "tick") }

    agent Review {
      state { ticket: String }
      enum Phase { Read -> [Wait] Wait -> [Close] Close -> [] }
      on start(ticket: String) -> { transition(Phase.Read) }
      on phase(Phase.Read) -> { note(state.ticket, "read") transition(Phase.Wait) }
      on phase(Phase.Wait) -> { suspend("Close ${state.ticket}?") }
      on phase(Phase.Close) -> { note(state.ticket, "closed") stop() }
    }

    -- Does one thing in its first phase, or in `on start`.
    agent Does {
      state { what: String }
      enum Phase { Go -> [Done, Go] Done -> [] }
      on start(what: String) -> {
        match what { "assert at the start" -> check() "forever at the start" -> forever() _ -> 1 }
        transition(Phase.Go)
      }
      on phase(Phase.Go) -> {
        match state.what {
          "pay" -> pay()
          "assert" -> check()
          "circle" -> transition(Phase.Go)
          "miss" -> String.length(miss())
          "start one that pays" -> String.length(Does.start("pay")!)
          "start one that goes round" -> String.length(Does.start("circle")!)
          "start itself" -> String.length(Does.start(state.what)!)
          "spawn a check" -> { process.spawn("check", &check)! 1 }
          _ -> String.length(note("done", state.what))
        }
        transition(Phase.Done)
      }
      on phase(Phase.Done) -> { stop() }
    }

    agent Payer {
      enum Phase { Ask -> [Pay] Pay -> [] }
      on start() -> { transition(Phase.Ask) }
      on phase(Phase.Ask) -> { suspend("Shall I pay?") }
      on phase(Phase.Pay) -> { pay() stop() }
    }

    agent Buyer {
      state { item: String }
      enum Phase { Buy -> [] }
      on start(item: String) -> { transition(Phase.Buy) }
      on phase(Phase.Buy) -> { note(uuid.new() |> Uuid.to_string(), state.item) stop() }
    }

    fn review(ticket: String) -> String { Review.start(ticket: ticket)! }
    fn close(id: String) -> Result[String, String] { Review.resume(id, Phase.Close) }
    fn doing(what: String) -> Result[String, String] { Does.start(what: what) }
    fn buy(item: String) -> String { Buyer.start(item)! }
    fn spawn_pay() -> Bool { Result.is_ok(process.spawn("pay", &pay)) }
    fn spawn_check() -> Bool { Result.is_ok(process.spawn("check", &check)) }
    fn spawn_miss() -> Bool { Result.is_ok(process.spawn("miss", &miss)) }
    fn spawn_forever() -> Bool { Result.is_ok(process.spawn("forever", &forever)) }
    fn spawn_again() -> Bool { Result.is_ok(process.spawn("again", &again)) }
    fn payer() -> String { Payer.start()! }
    fn approve(id: String) -> Result[String, String] { Payer.resume(id, Phase.Pay) }
    fn time_payer() -> Bool { Result.is_ok(timer.after(0, "payer", &payer)) }
    fn approve_saved() -> String { approve(memory.get("payer")!)! }
    fn time_approval(id: String) -> Bool {
      memory.put("payer", id)!
      Result.is_ok(timer.after(0, "approve", &approve_saved))
    }
    fn buy_milk() -> String { buy("milk") }
    fn spawn_buy() -> Bool { Result.is_ok(process.spawn("buy", &buy_milk)) }
    fn time_pay() -> Bool { Result.is_ok(timer.after(0, "pay", &pay)) }
    fn time_check() -> Bool { Result.is_ok(timer.after(0, "spawn", &spawn_check)) }
    fn time_ticks() -> Bool { Result.is_ok(timer.after(0, "tick", &tick)) }
    fn time_buy() -> Bool { Result.is_ok(timer.after(0, "buy", &buy_milk)) }
    fn every_tick() -> Bool { Result.is_ok(timer.interval(1, "tick", &tick)) }
  }
  """

  setup_all do
    {:module, mod} = Skein.Compiler.compile_string(@program)
    {:ok, mod: mod}
  end

  setup do
    TestPolicy.reset_scenario_state()

    on_exit(fn ->
      TestPolicy.stop_work()
      TestPolicy.reset_scenario_state()
    end)
  end

  defp scenario(opts \\ [], body), do: TestPolicy.with_policy(opts, body)

  # How a scenario fails, and that OTP reports no crash next to it.
  defp failure(error, opts \\ [], body) do
    {raised, log} = with_log(fn -> assert_raise(error, fn -> scenario(opts, body) end) end)
    refute log =~ "terminating"
    raised
  end

  defp eventually(fun, tries \\ 400) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(5) && eventually(fun, tries - 1)
    end
  end

  describe "a scenario waits for an agent" do
    test "until it waits for a person, so that a person can answer at once", %{mod: mod} do
      for n <- 1..100 do
        scenario(fn ->
          id = mod.review("t-#{n}")
          assert mod.text("t-#{n}") == "read"
          assert mod.close(id) == {:ok, id}
          assert mod.text("t-#{n}") == "closed"
          assert {:error, "No Review with id" <> _} = mod.close(id)
        end)
      end
    end

    test "until it has ended or crashed", %{mod: mod} do
      scenario(fn ->
        assert {:ok, _id} = mod.doing("done")
        assert AgentSupervisor.running() == []

        assert {{:ok, _id}, log} = with_log(fn -> mod.doing("miss") end)
        assert log =~ "terminating"
        assert AgentSupervisor.running() == []
      end)
    end

    test "but a running service does not", %{mod: mod} do
      assert {:ok, id} = mod.doing("circle")
      assert [%{instance_id: ^id}] = EventStore.query(kind: :agent, method: :start)
    end
  end

  describe "a scenario fails with an agent" do
    test "that makes a call which the scenario did not provide for", %{mod: mod} do
      error = failure(LiveEffectError, fn -> mod.doing("pay") end)
      assert error.message =~ "an outbound HTTP request to api.bank.example"
      assert [%{phase: "Go", error: text}] = EventStore.query(kind: :agent, method: :crash)
      assert text == error.message
    end

    test "that has a false assert, in a phase or in 'on start'", %{mod: mod} do
      for what <- ["assert", "assert at the start"] do
        assert %{left: 1, right: 2} = failure(AssertionError, fn -> mod.doing(what) end)
      end
    end

    test "that another agent started, and with a task of an agent", %{mod: mod} do
      failure(LiveEffectError, fn -> mod.doing("start one that pays") end)
      failure(AssertionError, fn -> mod.doing("spawn a check") end)
    end

    test "but not with an agent that crashes by itself: that is for the program", %{mod: mod} do
      log = capture_log(fn -> assert {:ok, _id} = scenario(fn -> mod.doing("miss") end) end)
      assert log =~ "not_found"
    end

    test "and outside a test a false assert is a crash like any other", %{mod: mod} do
      assert {{:error, reason}, log} = with_log(fn -> mod.doing("assert at the start") end)
      assert reason =~ "Does did not start: Assertion failed: 1 == 2"
      assert log =~ "terminating"
    end
  end

  describe "a scenario and a task" do
    test "wait until it has ended", %{mod: mod} do
      for _ <- 1..50 do
        scenario(fn ->
          TestPolicy.reset_scenario_state()
          assert mod.spawn_buy()
          assert mod.count() == 1
        end)
      end
    end

    test "fail with it when a call is blocked or an assert is false", %{mod: mod} do
      failure(LiveEffectError, fn -> mod.spawn_pay() end)
      failure(AssertionError, fn -> mod.spawn_check() end)
    end

    test "go on when it crashes by itself, and the log has the reason", %{mod: mod} do
      log = capture_log(fn -> assert scenario(fn -> mod.spawn_miss() end) end)
      assert log =~ "Task"
      assert log =~ "not_found"
    end
  end

  describe "an agent or a task that never rests" do
    test "fails the test when the time is up", %{mod: mod} do
      error = failure(EndlessWorkError, [wait_limit: 50], fn -> mod.doing("circle") end)
      assert error.message =~ ~r/^Does \(id \w+\) was still at work after 50 ms\./
      assert error.message =~ ~r/The last step in the log: Does went from Go to Go/

      error = failure(EndlessWorkError, [wait_limit: 50], fn -> mod.spawn_forever() end)
      assert error.message =~ ~r/^The task "forever" was still at work after 50 ms\./
    end

    test "is told by its last step when another agent started it", %{mod: mod} do
      error =
        failure(EndlessWorkError, [wait_limit: 50], fn ->
          mod.doing("start one that goes round")
        end)

      assert error.message =~ ~r/The last step in the log: Does went from Go to Go/
    end

    test "cannot hide in 'on start'", %{mod: mod} do
      error =
        failure(EndlessWorkError, [wait_limit: 50], fn -> mod.doing("forever at the start") end)

      assert error.message =~ ~r/^Does \(id \w+\) was still at work after 50 ms\./
    end

    test "is found long before the memory is full when it starts itself again", %{mod: mod} do
      error = failure(EndlessWorkError, fn -> mod.spawn_again() end)
      assert error.message =~ "started another one, and so on, 1000 times."
      assert error.message =~ ~s(The last step in the log: process.spawn of "again")

      error = failure(EndlessWorkError, fn -> mod.doing("start itself") end)
      assert error.message =~ "started another one, and so on, 1000 times."
      assert error.message =~ "The last step in the log: Does went to Go"
    end

    test "gets some seconds, and minutes where a real service may answer" do
      limit = fn opts -> TestPolicy.with_policy(opts, &TestPolicy.wait_limit/0) end
      assert limit.([]) == 5_000
      assert limit.(allow_live: [{"uuid", :all}]) == 5_000
      assert limit.(allow_live: [{"model", :all}]) == 300_000
      assert limit.(allow_live: [{"http.out", "api.bank.example"}]) == 300_000
      assert TestPolicy.wait_limit() == :infinity
    end

    test "fails a golden test too", %{mod: mod} do
      trace = [
        %{"kind" => "process", "method" => "spawn", "task" => "forever", "instance_id" => "t"}
      ]

      body = fn -> Replay.with_replay(trace, fn -> mod.spawn_forever() end) end
      failure(EndlessWorkError, [wait_limit: 50], body)
    end
  end

  describe "a golden test" do
    test "of a run that crashed with a false assert passes when it does so again", %{mod: mod} do
      record = fn run ->
        EventStore.clear()
        run.()
        eventually(fn -> AgentSupervisor.running() == [] end)
        trace = EventStore.snapshot() |> Replay.recording() |> Jason.encode!() |> Jason.decode!()
        TestPolicy.reset_scenario_state()
        trace
      end

      in_task = record.(fn -> mod.spawn_check() && eventually(fn -> crashed(:process) end) end)
      in_agent = record.(fn -> mod.doing("assert") && eventually(fn -> crashed(:agent) end) end)

      capture_log(fn ->
        assert scenario(fn -> Replay.with_replay(in_task, fn -> mod.spawn_check() end) end)
        does_assert = fn -> mod.doing("assert") end
        assert {:ok, _id} = scenario(fn -> Replay.with_replay(in_agent, does_assert) end)
      end)

      ended = for event <- in_task, do: Map.merge(event, %{"outcome" => "ok", "error" => nil})
      with_replay = fn -> Replay.with_replay(ended, fn -> mod.spawn_check() end) end
      assert failure(ReplayError, with_replay).message =~ ~s(now:      the task "check" crashed)
    end

    defp crashed(kind) do
      Enum.any?(EventStore.query(kind: kind), &(&1[:outcome] == :error and &1.method != :spawn))
    end
  end

  describe "the ids and times of a test" do
    test "are counted for all its agents and tasks together", %{mod: mod} do
      scenario(fn ->
        mod.buy("tea")
        mod.spawn_buy()
        mod.buy("milk")
        assert mod.text("00000000-0000-4000-8000-000000000001") == "tea"
        assert mod.text("00000000-0000-4000-8000-000000000003") == "milk"
        assert mod.count() == 3
        assert TestPolicy.next_uuid() == "00000000-0000-4000-8000-000000000004"
      end)
    end

    test "and for the work of a timer", %{mod: mod} do
      scenario(fn ->
        mod.buy("tea")
        mod.time_buy()
        eventually(fn -> mod.count() == 2 end)
      end)
    end
  end

  describe "the work of a timer" do
    test "does not fail the test, because nobody waits for it, but the log has it", %{mod: mod} do
      for {start, in_log} <- [
            {fn -> mod.time_pay() end, "Live effect blocked"},
            # Nor does a task or an agent that it starts or resumes.
            {fn -> mod.time_check() end, "Assertion failed: 1 == 2"},
            {fn -> mod.time_approval(mod.payer()) end, "Live effect blocked"}
          ] do
        log =
          capture_log(fn ->
            scenario(fn ->
              assert start.()
              eventually(fn -> EventStore.query(kind: :timer, event: :fire) != [] end)

              eventually(fn ->
                DynamicSupervisor.count_children(Skein.Runtime.Process).active == 0
              end)
            end)
          end)

        assert log =~ in_log
        TestPolicy.reset_scenario_state()
      end
    end

    test "can start an agent. It fails the test if the test itself resumes it", %{mod: mod} do
      failure(LiveEffectError, fn ->
        mod.time_payer()
        [%{instance_id: id}] = eventually(fn -> list_or_nil(suspended()) end)
        mod.approve(id)
      end)
    end

    defp suspended, do: EventStore.query(kind: :agent, method: :suspend)
    defp list_or_nil(list), do: if(list != [], do: list)
  end

  describe "when a test ends" do
    test "its timers end, also those that set the next one", %{mod: mod} do
      for start <- [&mod.time_ticks/0, &mod.every_tick/0], _ <- 1..20 do
        scenario(fn ->
          assert start.()
          eventually(fn -> mod.count() > 3 end)
        end)

        TestPolicy.stop_work()
        TestPolicy.reset_scenario_state()
        Process.sleep(5)
        assert mod.count() == 0
        assert :ets.tab2list(:skein_runtime_timers) == []
      end
    end

    test "its tasks end", %{mod: mod} do
      failure(EndlessWorkError, [wait_limit: 20], fn -> mod.spawn_forever() end)
      TestPolicy.stop_work()
      assert DynamicSupervisor.count_children(Skein.Runtime.Process).active == 0
    end

    test "work that begins later does nothing" do
      test = self()
      work = scenario(fn -> Skein.Runtime.SpawnContext.bind(fn -> send(test, :worked) end) end)
      {pid, monitor} = spawn_monitor(work)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      refute_received :worked
    end
  end

  # An interval that fires sets itself again, and must not do that behind the back of a reset.
  test "a reset of the timers waits for one that is just firing" do
    test = self()

    callback = fn ->
      send(test, :fires)
      Process.sleep(50)
      send(test, :has_fired)
    end

    {:ok, _} = Timer.interval(nil, 1, callback, [%{kind: "timer", params: []}])
    assert_receive :fires, 1000
    Timer.reset_all()
    assert_received :has_fired
    assert :ets.tab2list(:skein_runtime_timers) == []
    refute_receive :fires, 20
  end
end
