defmodule Skein.Runtime.AgentStartTest do
  @moduledoc """
  Agents that a program starts with `RefundAgent.start(...)`, and that a person
  resumes with `RefundAgent.resume(id, Phase.X)`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias Skein.Runtime.Agent
  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Llm
  alias Skein.Runtime.Llm.AskingBackend
  alias Skein.Runtime.TestPolicy

  @source """
  module Refunds {
    capability process.spawn("refunds")
    capability http.in
    capability model("anthropic", "claude-opus-4-8")
    capability memory.kv

    enum Problem { NoTicket(id: String)  Closed }
    fn missing() -> Result[Int, Problem] { Err(Problem.NoTicket("t-2")) }

    agent RefundAgent {
      state { ticket_id: String }

      enum Phase {
        Analyze -> [Review, Denied]
        Review -> [Refund, Denied, NeedsReview]
        NeedsReview -> [Review]
        Refund -> []
        Denied -> []
      }

      on start(ticket_id: String) -> {
        memory.put("ticket", ticket_id)
        emit Received { ticket_id: ticket_id }
        transition(Phase.Analyze)
      }

      on phase(Phase.Analyze) -> {
        match llm.chat("claude-opus-4-8", "Refund?", state.ticket_id)! {
          "yes" -> transition(Phase.Review)
          _ -> transition(Phase.Denied)
        }
      }

      on phase(Phase.Review) -> { suspend("Approve ${state.ticket_id}?") }
      on phase(Phase.NeedsReview) -> { transition(Phase.Review) }

      on phase(Phase.Refund) -> {
        emit Refunded { ticket_id: state.ticket_id }
        stop()
      }

      on phase(Phase.Denied) -> {
        emit Denied { ticket_id: state.ticket_id }
        stop()
      }
    }

    agent Starter {
      enum Phase { Later -> [] }
      on start(how: String) -> {
        match how {
          "fails" -> Err("no such ticket")
          "fails with a variant" -> Err(Problem.NoTicket("t-1"))
          "unwraps an Err" -> { let _x = missing()!  stop() }
          "crashes" -> { let _x = Int.parse("x")!  stop() }
          "asks" -> { let _a = llm.chat("claude-opus-4-8", "", "from on start")!  stop() }
          "waits" -> suspend("in on start")
          "crashes later" -> transition(Phase.Later)
          _ -> stop()
        }
      }
      on phase(Phase.Later) -> { let _x = Int.parse("x")!  stop() }
    }

    agent Letter {
      enum Phase {
        Ask -> [Write]
        Write -> [Ask]
      }
      on start() -> { transition(Phase.Ask) }
      on phase(Phase.Ask) -> { suspend("write a letter?") }
      on phase(Phase.Write) -> {
        let _text = llm.chat("claude-opus-4-8", "Write", "a letter")!
        transition(Phase.Ask)
      }
    }

    fn letter() -> Result[String, String] { Letter.start() }
    fn write(id: String) -> Result[String, String] { Letter.resume(id, Phase.Write) }
    fn refund(id: String) -> Result[String, String] { RefundAgent.start(ticket_id: id) }
    fn approve(id: String) -> Result[String, String] { RefundAgent.resume(id, Phase.Refund) }
    fn deny(id: String) -> Result[String, String] { RefundAgent.resume(id, Phase.Denied) }
    fn analyze(id: String) -> Result[String, String] { RefundAgent.resume(id, Phase.Analyze) }
    fn begin(how: String) -> Result[String, String] { Starter.start(how) }
    fn begin_later(id: String) -> Result[String, String] { Starter.resume(id, Phase.Later) }

    handler http POST "/refunds/:ticket" (req) -> {
      respond.json(202, { id: RefundAgent.start(ticket_id: req.params.ticket)! })
    }
  }
  """

  setup_all do
    {:module, mod} = Skein.Compiler.compile_string(@source)
    {:ok, mod: mod}
  end

  setup do
    EventStore.clear()
    backend = Llm.get_backend()
    Llm.set_backend({AskingBackend, self()})

    on_exit(fn ->
      AgentSupervisor.stop_all()
      Llm.set_backend(backend)
    end)
  end

  defp eventually(fun, tries \\ 200) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(5) && eventually(fun, tries - 1)
    end
  end

  # Starts a refund, and has the model say yes. The agent then waits for a person.
  defp in_review(mod, ticket \\ "t-1") do
    {:ok, id} = mod.refund(ticket)
    assert_receive {:model_asked, pid, ^ticket}
    AskingBackend.answer(pid, "yes")
    eventually(fn -> Agent.is_suspended?(pid) end)
    {id, pid}
  end

  # The process of a Letter, once it waits for a person.
  defp letter_waits(id) do
    eventually(fn ->
      case AgentSupervisor.find(:"Elixir.Skein.Agent.Refunds.Letter", id) do
        {:ok, pid, suspension} when suspension != nil -> pid
        _working -> nil
      end
    end)
  end

  # The process of the registry of running agents that notices when one ends.
  defp registry_partition do
    [{_, partition, _, _}] = Supervisor.which_children(Skein.Runtime.AgentRegistry)
    partition
  end

  defp events(name), do: EventStore.query(kind: :user_event, event: name)

  describe "start" do
    test "returns the id that the event log and the memory of the agent use", %{mod: mod} do
      assert {:ok, id} = mod.refund("t-1")

      assert [%{instance_id: ^id, agent: "RefundAgent", data: %{ticket_id: "t-1"}}] =
               events("Received")

      assert [%{key: key}] = EventStore.query(kind: :state_change, operation: :put)
      assert key == "RefundAgent:#{id}:ticket"
      assert {:ok, other} = mod.refund("t-1")
      refute other == id
    end

    test "does not wait for the phases: a handler answers while the model is thinking",
         %{mod: mod} do
      [%{route: "/refunds/:ticket", handler: handler}] = mod.__handlers__()

      request = %{params: %{"ticket" => "t-1"}, headers: %{}, body: ""}
      response = apply(mod, handler, [request])
      assert elem(response, 1) == 202
      assert_receive {:model_asked, pid, "t-1"}
      assert events("Denied") == []

      AskingBackend.answer(pid, "no")
      eventually(fn -> events("Denied") != [] end)
      eventually(fn -> not Process.alive?(pid) end)
    end

    test "does not tie the agent to the process that starts it", %{mod: mod} do
      test = self()
      caller = spawn(fn -> send(test, mod.refund("t-1")) && exit(:boom) end)
      ref = Process.monitor(caller)
      assert_receive {:ok, _id}
      assert_receive {:model_asked, pid, "t-1"}
      assert_receive {:DOWN, ^ref, _, _, :boom}
      assert Process.alive?(pid)
    end

    test "does not start an agent again when it crashes, and leaves the caller alone",
         %{mod: mod} do
      log =
        capture_log(fn ->
          assert {:ok, _id} = mod.begin("crashes later")
          eventually(fn -> AgentSupervisor.running() == [] end)
        end)

      assert log =~ "invalid integer: x"
      assert [_one] = EventStore.query(kind: :agent, method: :start)
    end

    test "gives an Err that says why, when on start fails", %{mod: mod} do
      assert {:error, reason} = mod.begin("fails")
      assert reason == "Starter did not start: no such ticket"

      # A variant has the name that the program gave it.
      assert {:error, reason} = mod.begin("fails with a variant")
      assert reason == ~s|Starter did not start: {"id":"t-1","type":"NoTicket"}|
      assert {:error, reason} = mod.begin("unwraps an Err")
      assert reason == ~s|Starter did not start: {"id":"t-2","type":"NoTicket"}|

      assert {:error, reason} = mod.begin("crashes")
      assert reason =~ "Starter did not start: "
      refute reason =~ "\n"
      assert AgentSupervisor.running() == []
    end

    test "works for an agent that has nothing to do", %{mod: mod} do
      assert {:ok, id} = mod.begin("nothing")
      eventually(fn -> AgentSupervisor.running() == [] end)
      assert {:error, reason} = mod.approve(id)
      assert reason =~ "No RefundAgent"
    end

    test "does not hold up the start of another agent", %{mod: mod} do
      slow = Task.async(fn -> mod.begin("asks") end)
      assert_receive {:model_asked, pid, "from on start"}

      assert {:ok, _id} = mod.refund("t-1")
      assert_receive {:model_asked, _pid, "t-1"}

      AskingBackend.answer(pid, "")
      assert {:ok, _id} = Task.await(slow)
    end

    test "keeps the rules of the test that it is started in", %{mod: mod} do
      assert_raise LiveEffectError, fn ->
        TestPolicy.with_policy([allow_live: []], fn -> mod.begin("asks") end)
      end

      refute_received {:model_asked, _, _}
    end

    test "is in the trace", %{mod: mod} do
      {:ok, id} = mod.refund("t-1")

      assert [%{agent: "RefundAgent", instance_id: ^id, pool: "refunds", outcome: :ok}] =
               EventStore.query(kind: :agent, method: :start)
    end

    test "is held to the capability when it runs, too", %{mod: mod} do
      agent = :"Elixir.Skein.Agent.Refunds.RefundAgent"
      assert is_atom(mod)

      assert {:error, reason} = Agent.start_instance(agent, %{ticket_id: "t"}, nil, [])
      assert reason =~ "process.spawn"

      other_pool = [%{kind: "process.spawn", params: ["orders"]}]

      assert {:error, reason} =
               Agent.start_instance(agent, %{ticket_id: "t"}, "refunds", other_pool)

      assert reason =~ "refunds"
      assert {:error, _} = Agent.resume_instance(agent, "x", :refund, nil, [])
      assert AgentSupervisor.running() == []
    end
  end

  describe "resume" do
    test "sends the agent on, once", %{mod: mod} do
      {id, pid} = in_review(mod)
      ref = Process.monitor(pid)

      assert {:ok, ^id} = mod.approve(id)
      assert_receive {:DOWN, ^ref, _, _, :normal}
      assert [%{instance_id: ^id}] = events("Refunded")

      assert {:error, reason} = mod.approve(id)
      assert reason =~ "No RefundAgent with id '#{id}' is running"

      assert [
               %{
                 instance_id: ^id,
                 pool: "refunds",
                 to: "Refund",
                 outcome: :error,
                 error: ^reason
               },
               %{instance_id: ^id, phase: "Review", to: "Refund", outcome: :ok}
             ] =
               EventStore.query(kind: :agent, method: :resume)
    end

    test "does not go against the phase graph", %{mod: mod} do
      {id, pid} = in_review(mod)

      assert {:error, reason} = mod.analyze(id)
      assert reason =~ "from phase 'Review' to 'Analyze'"
      assert reason =~ "only to: Refund, Denied, NeedsReview"
      assert Agent.is_suspended?(pid)

      assert {:error, {:invalid_transition, :review, :analyze, [:refund, :denied, :needsreview]}} =
               Agent.resume(pid, :analyze)

      assert {:error, {:invalid_transition, :review, :paid, _}} = Agent.resume(pid, :paid)
      assert Agent.is_suspended?(pid)

      assert {:ok, ^id} = mod.deny(id)
      eventually(fn -> events("Denied") != [] end)
    end

    test "is refused while the agent is busy, and does not wait for it", %{mod: mod} do
      {:ok, id} = mod.refund("t-1")
      assert_receive {:model_asked, pid, "t-1"}

      # The answer to a question that the agent has not asked yet.
      assert {:error, reason} = mod.approve(id)
      assert reason =~ "is not suspended"

      AskingBackend.answer(pid, "yes")
      eventually(fn -> Agent.is_suspended?(pid) end)
      assert events("Refunded") == []
    end

    test "is refused while the agent works on the last resume, without asking it",
         %{mod: mod} do
      {:ok, id} = mod.letter()
      pid = letter_waits(id)
      assert {:ok, ^id} = mod.write(id)
      assert_receive {:model_asked, ^pid, "a letter"}

      assert {:error, reason} = mod.write(id)
      assert reason =~ "is not suspended"
      assert Process.info(pid, :message_queue_len) == {:message_queue_len, 0}
    end

    test "sends the agent on once when two people approve at the same moment", %{mod: mod} do
      {:ok, id} = mod.letter()
      pid = letter_waits(id)

      # Both see the same suspension before the agent hears from either.
      :ok = :sys.suspend(pid)
      approvals = for _ <- 1..2, do: Task.async(fn -> mod.write(id) end)
      eventually(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 2} end)
      :ok = :sys.resume(pid)

      # Both have an answer although the model is still thinking.
      assert_receive {:model_asked, ^pid, "a letter"}
      assert [{:error, reason}, {:ok, ^id}] = approvals |> Task.await_many(2_000) |> Enum.sort()
      assert reason =~ "is not suspended"

      # The agent is suspended again, with the second approval still in its mailbox.
      # That one was for the suspension before.
      AskingBackend.answer(pid, "Dear customer")
      ^pid = letter_waits(id)
      refute_receive {:model_asked, ^pid, _}, 100
      assert Agent.is_suspended?(pid)
    end

    test "waits for an agent that has not looked at the request yet", %{mod: mod} do
      {:ok, id} = mod.letter()
      pid = letter_waits(id)
      :ok = :sys.suspend(pid)
      approval = Task.async(fn -> mod.write(id) end)
      assert Task.yield(approval, 250) == nil
      :ok = :sys.resume(pid)
      assert {:ok, ^id} = Task.await(approval)
    end

    test "only knows the agents of the one that is named", %{mod: mod} do
      {:ok, id} = mod.begin("waits")
      assert {:error, reason} = mod.approve(id)
      assert reason =~ "No RefundAgent with id '#{id}'"
      assert {:error, reason} = mod.approve("no-such-id")
      assert reason =~ "No RefundAgent with id 'no-such-id'"
      assert reason =~ "or the id is wrong"
    end

    test "from on start goes to any phase, as on start does", %{mod: mod} do
      {:ok, id} = mod.begin("waits")
      assert {:ok, ^id} = mod.begin_later(id)
      eventually(fn -> AgentSupervisor.running() == [] end)
    end

    test "does not take an agent that has just ended for one that is busy", %{mod: mod} do
      {id, pid} = in_review(mod)
      ref = Process.monitor(pid)

      # Holds back the news of the end.
      :ok = :sys.suspend(registry_partition())
      assert {:ok, ^id} = mod.approve(id)
      assert_receive {:DOWN, ^ref, _, _, :normal}
      answer = mod.approve(id)
      :ok = :sys.resume(registry_partition())

      assert {:error, reason} = answer
      assert reason =~ "No RefundAgent with id '#{id}' is running"
    end

    test "works for an agent of a supervisor, by the id in the event log" do
      agent = :"Elixir.Skein.Agent.Refunds.Starter"
      {:ok, pid} = Agent.start_link(agent, %{how: "waits"})
      id = Agent.instance_id(pid)
      caps = [%{kind: "process.spawn", params: []}]
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        assert {:ok, ^id} = Agent.resume_instance(agent, id, :later, nil, caps)
        assert_receive {:EXIT, ^pid, _reason}
      end)
    end
  end

  test "a phase called Suspended is only a phase" do
    {:module, mod} =
      Skein.Compiler.compile_string("""
      agent Named {
        enum Phase { Suspended -> [Start]  Start -> [] }
        on start() -> { transition(Phase.Suspended) }
        on phase(Phase.Suspended) -> { transition(Phase.Start) }
        on phase(Phase.Start) -> { suspend("here") }
      }
      """)

    {:ok, pid} = mod.start_link(%{})
    assert Agent.get_suspend_reason(pid) == "here"
    assert {:error, {:invalid_transition, :start, :suspended, []}} = Agent.resume(pid, :suspended)
    :gen_statem.stop(pid)
  end
end
