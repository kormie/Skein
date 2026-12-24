defmodule Skein.Runtime.AgentTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Skein.Runtime.Agent, as: RuntimeAgent

  # Helper: compile a Skein agent source string and return the loaded module
  defp compile!(source) do
    case Skein.Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  describe "agent lifecycle" do
    test "agent starts and stops via phase transitions" do
      mod =
        compile!("""
        agent LifecycleAgent {
          enum Phase {
            Init -> [Done]
            Done -> []
          }

          on start() -> {
            transition(Phase.Init)
          }

          on phase(Phase.Init) -> {
            transition(Phase.Done)
          }

          on phase(Phase.Done) -> {
            stop()
          }
        }
        """)

      {:ok, pid} = mod.start_link(%{})
      Process.sleep(50)
      refute Process.alive?(pid)
    end

    test "agent can be queried for phase before terminal transition" do
      mod =
        compile!("""
        agent QueryableAgent {
          enum Phase {
            Waiting -> []
          }

          on start() -> {
            transition(Phase.Waiting)
          }

          on phase(Phase.Waiting) -> {
            -- keep state, do nothing (returns :keep)
            42
          }
        }
        """)

      {:ok, pid} = RuntimeAgent.start_link(mod, %{})
      # The agent should be in :waiting phase
      # Use gen_statem.call directly since the agent stays alive
      assert RuntimeAgent.get_phase(pid) == :waiting
      :gen_statem.stop(pid)
    end

    test "an agent that crashes after a successful ? goes down, so a supervisor sees it" do
      mod =
        compile!("""
        agent CrashAfterPropagate {
          enum Phase {
            Work -> [Done]
            Done -> []
          }

          on start(count: String) -> {
            transition(Phase.Work)
          }

          on phase(Phase.Work) -> {
            let one = Int.parse("1")?
            let boom = Int.parse("nope")!
            transition(Phase.Done)
          }

          on phase(Phase.Done) -> {
            stop()
          }
        }
        """)

      Process.flag(:trap_exit, true)

      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, pid} = mod.start_link(%{count: "1"})
        assert_receive {:EXIT, ^pid, reason}, 1_000
        refute reason in [:normal, :shutdown]
      end)
    end
  end

  describe "agent with multiple phases" do
    test "transitions through three phases" do
      mod =
        compile!("""
        agent MultiPhaseAgent {
          enum Phase {
            A -> [B]
            B -> [C]
            C -> []
          }

          on start() -> {
            transition(Phase.A)
          }

          on phase(Phase.A) -> {
            transition(Phase.B)
          }

          on phase(Phase.B) -> {
            transition(Phase.C)
          }

          on phase(Phase.C) -> {
            stop()
          }
        }
        """)

      {:ok, pid} = mod.start_link(%{})
      Process.sleep(50)
      refute Process.alive?(pid)
    end
  end

  describe "agent with conditional transitions" do
    test "transitions based on match expression" do
      mod =
        compile!("""
        agent ConditionalAgent {
          enum Phase {
            Check -> [Pass, Fail]
            Pass -> []
            Fail -> []
          }

          on start() -> {
            transition(Phase.Check)
          }

          on phase(Phase.Check) -> {
            match 1 > 0 {
              true -> transition(Phase.Pass)
              false -> transition(Phase.Fail)
            }
          }

          on phase(Phase.Pass) -> {
            stop()
          }

          on phase(Phase.Fail) -> {
            stop()
          }
        }
        """)

      {:ok, pid} = mod.start_link(%{})
      Process.sleep(50)
      refute Process.alive?(pid)
    end
  end

  describe "agent with start parameters" do
    test "receives parameters in start handler" do
      mod =
        compile!("""
        agent ParamLifecycleAgent {
          enum Phase {
            Ready -> []
          }

          on start(name: String, count: Int) -> {
            transition(Phase.Ready)
          }

          on phase(Phase.Ready) -> {
            stop()
          }
        }
        """)

      {:ok, pid} = mod.start_link(%{name: "test", count: 42})
      Process.sleep(50)
      refute Process.alive?(pid)
    end
  end

  describe "the state of an agent" do
    test "holds what on start got, in every phase and in on start itself" do
      mod =
        compile!("""
        agent StateReader {
          state {
            ticket_id: String
            amount: Int
            note: String
          }

          enum Phase {
            First -> [Second]
            Second -> []
          }

          on start(amount: Int, ticket_id: String, not_kept: String) -> {
            emit Started { id: state.ticket_id }
            transition(Phase.First)
          }

          on phase(Phase.First) -> {
            let twice = state.amount * 2
            emit Doubled { twice: twice }
            transition(Phase.Second)
          }

          on phase(Phase.Second) -> {
            let whole = state
            emit Whole { state: whole, id: whole.ticket_id }
            match state.amount {
              n if n > 40 -> suspend("Refund ${state.ticket_id}")
              _ -> stop()
            }
          }
        }
        """)

      {:ok, pid} = mod.start_link(%{amount: 42, ticket_id: "t-1", not_kept: "x"})

      assert RuntimeAgent.get_suspend_reason(pid) == "Refund t-1"
      assert RuntimeAgent.get_state(pid) == %{amount: 42, ticket_id: "t-1"}

      assert [
               %{event: "Started", id: "t-1"},
               %{event: "Doubled", twice: 84},
               %{event: "Whole", id: "t-1", state: %{amount: 42, ticket_id: "t-1"}}
             ] = RuntimeAgent.get_events(pid)

      :gen_statem.stop(pid)
    end

    test "a variable of the program does not get in its way" do
      mod =
        compile!("""
        agent Shadow {
          state { id: String }
          on start(id: String, state_map: String, args_map: String) -> {
            let skein_state = "a"
            let events = "b"
            suspend("${id} ${state.id} ${state_map} ${args_map} ${skein_state} ${events}")
          }
        }
        """)

      {:ok, pid} = mod.start_link(%{id: "1", state_map: "2", args_map: "3"})
      assert RuntimeAgent.get_suspend_reason(pid) == "1 1 2 3 a b"
      :gen_statem.stop(pid)
    end
  end

  describe "agent suspend and resume" do
    test "agent enters suspended state" do
      mod =
        compile!("""
        agent SuspendableAgent {
          enum Phase {
            Active -> []
          }

          on start() -> {
            transition(Phase.Active)
          }

          on phase(Phase.Active) -> {
            suspend("Waiting for human review")
          }
        }
        """)

      {:ok, pid} = RuntimeAgent.start_link(mod, %{})
      Process.sleep(50)
      # Agent should be alive but suspended
      assert Process.alive?(pid)
      assert RuntimeAgent.get_phase(pid) == :suspended
      :gen_statem.stop(pid)
    end

    test "suspended agent reports suspension reason" do
      mod =
        compile!("""
        agent ReasonAgent {
          enum Phase {
            Working -> []
          }

          on start() -> {
            transition(Phase.Working)
          }

          on phase(Phase.Working) -> {
            suspend("Need more data")
          }
        }
        """)

      {:ok, pid} = RuntimeAgent.start_link(mod, %{})
      Process.sleep(50)
      assert RuntimeAgent.is_suspended?(pid) == true
      assert RuntimeAgent.get_suspend_reason(pid) == "Need more data"
      :gen_statem.stop(pid)
    end

    test "suspended agent can be resumed" do
      mod =
        compile!("""
        agent ResumableAgent {
          enum Phase {
            Review -> [Done]
            Done -> []
          }

          on start() -> {
            transition(Phase.Review)
          }

          on phase(Phase.Review) -> {
            suspend("Awaiting approval")
          }

          on phase(Phase.Done) -> {
            stop()
          }
        }
        """)

      {:ok, pid} = RuntimeAgent.start_link(mod, %{})
      Process.sleep(50)
      assert RuntimeAgent.is_suspended?(pid) == true

      # Resume the agent to the Done phase
      :ok = RuntimeAgent.resume(pid, :done)
      Process.sleep(50)
      refute Process.alive?(pid)
    end

    test "agent is not suspended when in normal phase" do
      mod =
        compile!("""
        agent NormalAgent {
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
        """)

      {:ok, pid} = RuntimeAgent.start_link(mod, %{})
      Process.sleep(50)
      assert RuntimeAgent.is_suspended?(pid) == false
      :gen_statem.stop(pid)
    end
  end

  describe "agent user functions" do
    test "user functions are callable from outside the agent" do
      mod =
        compile!("""
        agent FnCallAgent {
          enum Phase {
            Init -> []
          }

          fn add(a: Int, b: Int) -> Int {
            a + b
          }

          fn greet(name: String) -> String {
            "Hello, ${name}!"
          }

          on start() -> {
            transition(Phase.Init)
          }

          on phase(Phase.Init) -> {
            stop()
          }
        }
        """)

      assert mod.add(3, 4) == 7
      assert mod.greet("World") == "Hello, World!"
    end
  end
end
