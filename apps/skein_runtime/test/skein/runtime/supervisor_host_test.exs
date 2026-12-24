defmodule Skein.Runtime.SupervisorHostTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Memory
  alias Skein.Runtime.SupervisorHost

  # Wildcard memory capability for reading the memory table from the test
  # process (outside any agent scope).
  @memory_caps [%{kind: "memory.kv", params: []}]

  setup do
    EventStore.clear()
    Memory.clear_all()
    :ok
  end

  # Helper: compile a Skein source string; returns the primary module
  # (nested agent modules are loaded alongside it).
  defp compile!(source) do
    case Skein.Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  # Polls until fun.() returns a truthy value or the timeout elapses.
  defp wait_until(fun, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    case fun.() do
      result when result not in [nil, false] ->
        result

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("wait_until timed out")
        else
          Process.sleep(10)
          do_wait_until(fun, deadline)
        end
    end
  end

  # The process of the only child, once it is another one than before.
  defp restarted(sup, before) do
    case Supervisor.which_children(sup) do
      [{_id, pid, _, _}] when is_pid(pid) and pid != before -> pid
      _ -> nil
    end
  end

  defp child_pids(sup) do
    sup
    |> Supervisor.which_children()
    |> Map.new(fn {id, pid, _type, _mods} -> {id, pid} end)
  end

  defp child_started_events do
    EventStore.query(kind: :supervisor, event: :child_started)
  end

  # A module with one supervised Worker agent that writes a memory marker
  # in its start handler, then parks in a Waiting phase.
  defp pool_source(module_name) do
    """
    module #{module_name} {
      supervisor Pool {
        child Worker
      }

      agent Worker {
        capability memory.kv

        enum Phase {
          Waiting -> []
        }

        on start() -> {
          memory.put("marker", "written")
          transition(Phase.Waiting)
        }

        on phase(Phase.Waiting) -> {
          suspend("waiting")
        }
      }
    }
    """
  end

  describe "start_supervisors/1" do
    test "returns {:ok, []} for a module without supervisor declarations" do
      mod =
        compile!("""
        module SupHostNoSups {
          fn id(x: Int) -> Int { x }
        }
        """)

      assert {:ok, []} = SupervisorHost.start_supervisors(mod)
    end

    test "starts a declared supervisor with a running agent child" do
      mod = compile!(pool_source("SupHostBasic"))

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
      assert Process.alive?(sup)

      assert [{_id, pid, :worker, _mods}] = Supervisor.which_children(sup)
      assert is_pid(pid) and Process.alive?(pid)

      # The child is the compiled nested agent, which waits
      assert Skein.Runtime.Agent.is_suspended?(pid)

      # A :supervisor/:child_started event was appended
      assert [event] = child_started_events()
      assert event.supervisor == "Pool"
      assert event.child == "Worker"

      # With this id the events of the agent can be found, and `resume` finds the agent.
      assert event.instance_id == Skein.Runtime.Agent.instance_id(pid)

      Supervisor.stop(sup)
    end

    test "passes declared child args to the agent start handler" do
      mod =
        compile!("""
        module SupHostArgs {
          supervisor Pool {
            child Worker { n: 5 }
          }

          agent Worker {
            capability memory.kv

            enum Phase {
              Waiting -> []
            }

            on start(n: Int) -> {
              memory.put("n_value", n)
              transition(Phase.Waiting)
            }

            on phase(Phase.Waiting) -> {
              suspend("waiting")
            }
          }
        }
        """)

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)

      # From outside an agent process, list returns raw scoped keys
      # ("Worker:<instance>:n_value") — the value must be the declared 5.
      [key] = Memory.list("default", "", @memory_caps)
      scoped = "Worker:" <> _ = key
      assert String.ends_with?(scoped, ":n_value")
      assert {:ok, 5} = Memory.get("default", key, @memory_caps)

      Supervisor.stop(sup)
    end
  end

  describe "crash recovery" do
    test "a restarted agent starts from the beginning, as a new instance without a past" do
      mod =
        compile!("""
        module SupHostRestart {
          supervisor Pool {
            child Counter { step: 7 }
          }

          agent Counter {
            capability memory.kv
            state { step: Int }
            enum Phase { Look -> [Wait]  Wait -> [] }

            on start(step: Int) -> { transition(Phase.Look) }

            on phase(Phase.Look) -> {
              let seen = match memory.get("seen") {
                Ok(n) -> n
                Err(_) -> 0
              }
              memory.put("seen", state.step)!
              emit Looked { seen: seen, step: state.step }
              transition(Phase.Wait)
            }

            on phase(Phase.Wait) -> { suspend("waiting") }
          }
        }
        """)

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
      assert [{_id, first_pid, _, _}] = Supervisor.which_children(sup)
      first_id = Skein.Runtime.Agent.instance_id(first_pid)

      Process.exit(first_pid, :kill)
      second_pid = wait_until(fn -> restarted(sup, first_pid) end)
      second_id = Skein.Runtime.Agent.instance_id(second_pid)

      # Each start is in the trace, with the id of the agent.
      assert [second_id, first_id] == Enum.map(child_started_events(), & &1.instance_id)
      assert second_id != first_id

      # The second one was started with the same argument, went through the same
      # phases, and did not see what the first one had stored.
      assert [%{seen: 0, step: 7}, %{seen: 0, step: 7}] =
               [kind: :user_event, event: "Looked"] |> EventStore.query() |> Enum.map(& &1.data)

      # That is still there, under the id of an agent that is gone.
      assert {:ok, 7} = Memory.get("default", "Counter:#{first_id}:seen", @memory_caps)

      Supervisor.stop(sup)
    end

    test "declared max_restarts intensity shuts the supervisor down when exceeded" do
      mod =
        compile!("""
        module SupHostIntensity {
          supervisor Fragile {
            child Worker
            max_restarts: 1 per 1s
          }

          agent Worker {
            enum Phase {
              Waiting -> []
            }

            on start() -> {
              transition(Phase.Waiting)
            }

            on phase(Phase.Waiting) -> {
              suspend("waiting")
            }
          }
        }
        """)

      Process.flag(:trap_exit, true)

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
      sup_ref = Process.monitor(sup)

      assert [{_id, first_pid, _, _}] = Supervisor.which_children(sup)
      Process.exit(first_pid, :kill)

      second_pid =
        wait_until(fn -> restarted(sup, first_pid) end)

      # Second kill within the 1s window exceeds max_restarts: 1 per 1s —
      # the supervisor itself gives up and exits.
      Process.exit(second_pid, :kill)

      assert_receive {:DOWN, ^sup_ref, :process, ^sup, :shutdown}, 2_000
    after
      Process.flag(:trap_exit, false)
    end

    test "one_for_all restarts every child when one crashes" do
      mod =
        compile!("""
        module SupHostAllForOne {
          supervisor Pair {
            child Left
            child Right
            strategy: one_for_all
          }

          agent Left {
            enum Phase {
              Waiting -> []
            }

            on start() -> {
              transition(Phase.Waiting)
            }

            on phase(Phase.Waiting) -> {
              suspend("waiting")
            }
          }

          agent Right {
            enum Phase {
              Waiting -> []
            }

            on start() -> {
              transition(Phase.Waiting)
            }

            on phase(Phase.Waiting) -> {
              suspend("waiting")
            }
          }
        }
        """)

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)

      before = child_pids(sup)
      assert map_size(before) == 2

      [victim_id | _] = Map.keys(before)
      Process.exit(Map.fetch!(before, victim_id), :kill)

      after_pids =
        wait_until(fn ->
          pids = child_pids(sup)

          if map_size(pids) == 2 and Enum.all?(pids, fn {_id, pid} -> is_pid(pid) end) and
               pids != before do
            pids
          end
        end)

      # BOTH children got new pids — one_for_all took down the sibling too
      for {id, old_pid} <- before do
        assert Map.fetch!(after_pids, id) != old_pid
      end

      Supervisor.stop(sup)
    end

    test "default one_for_one restarts only the crashed child" do
      mod =
        compile!("""
        module SupHostOneForOne {
          supervisor Pair {
            child Left
            child Right
          }

          agent Left {
            enum Phase {
              Waiting -> []
            }

            on start() -> {
              transition(Phase.Waiting)
            }

            on phase(Phase.Waiting) -> {
              suspend("waiting")
            }
          }

          agent Right {
            enum Phase {
              Waiting -> []
            }

            on start() -> {
              transition(Phase.Waiting)
            }

            on phase(Phase.Waiting) -> {
              suspend("waiting")
            }
          }
        }
        """)

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)

      before = child_pids(sup)
      assert map_size(before) == 2

      [victim_id, survivor_id] = Map.keys(before)
      Process.exit(Map.fetch!(before, victim_id), :kill)

      wait_until(fn ->
        pids = child_pids(sup)
        is_pid(pids[victim_id]) and pids[victim_id] != before[victim_id]
      end)

      # The sibling kept its original pid
      assert child_pids(sup)[survivor_id] == before[survivor_id]

      Supervisor.stop(sup)
    end
  end

  # A supervisor `Main` with the given children of an agent that ends as `how` says.
  defp ending_source(module_name, children, more \\ "") do
    """
    module #{module_name} {
      capability http.in
      supervisor Main {
        #{children}
        #{more}
      }

      agent Ender {
        state { how: String }
        enum Phase { Work -> [] }

        on start(how: String) -> {
          match how {
            "no start" -> Err("the card service is closed")
            _ -> transition(Phase.Work)
          }
        }

        on phase(Phase.Work) -> {
          match state.how {
            "stops" -> stop()
            "waits" -> suspend("waiting")
            "fails" -> Err("the card service is closed")
            _ -> {
              let _n = Int.parse("five")!
              stop()
            }
          }
        }
      }

      handler http GET "/" (_req) -> { respond.text(200, "here") }
    }
    """
  end

  defp ends, do: EventStore.query(kind: :supervisor, event: :child_ended)

  describe "the restart policy" do
    test "by default an agent that stops is done, and one that crashes is started again" do
      mod =
        compile!(
          ending_source(
            "SupHostDone",
            ~s|child Ender { how: "stops" } child Ender { how: "fails" }|
          )
        )

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
        assert_receive {:EXIT, ^sup, :shutdown}, 2_000
      end)

      # 3 restarts in 5 seconds, as in OTP.
      assert Enum.sort(Enum.map(ends(), & &1.reason)) ==
               ["finished" | List.duplicate("the card service is closed", 4)] |> Enum.sort()
    end

    test "permanent also starts an agent again that has finished" do
      mod =
        compile!(
          ending_source(
            "SupHostPermanent",
            ~s|child Ender { how: "stops", restart: permanent }|,
            "max_restarts: 1 per 60s"
          )
        )

      Process.flag(:trap_exit, true)
      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
      assert_receive {:EXIT, ^sup, :shutdown}, 2_000
      assert Enum.map(ends(), & &1.reason) == ["finished", "finished"]
    end

    test "temporary never does" do
      mod =
        compile!(
          ending_source("SupHostTemporary", ~s|child Ender { how: "fails", restart: temporary }|)
        )

      capture_log(fn ->
        assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
        wait_until(fn -> Supervisor.which_children(sup) == [] end)
        assert length(child_started_events()) == 1
        Supervisor.stop(sup)
      end)
    end

    test "one_for_all runs an agent that has finished again, when another one crashes" do
      mod =
        compile!(
          ending_source(
            "SupHostAllAgain",
            ~s|child Ender { how: "stops" } child Ender { how: "waits" }|,
            "strategy: one_for_all"
          )
        )

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)

      # The supervisor sees the end of an agent a little later than the log does.
      waiting =
        wait_until(fn ->
          running = for {_id, pid, _, _} <- Supervisor.which_children(sup), is_pid(pid), do: pid
          if match?([_], running), do: hd(running)
        end)

      Process.exit(waiting, :kill)
      wait_until(fn -> length(ends()) == 2 end)
      wait_until(fn -> length(child_started_events()) == 4 end)
      Supervisor.stop(sup)
    end

    test "one_for_all stops a temporary agent too, and does not bring it back" do
      mod =
        compile!(
          ending_source(
            "SupHostAllButOne",
            ~s|child Ender { how: "waits" } child Ender { how: "waits", restart: temporary }|,
            "strategy: one_for_all"
          )
        )

      assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
      before = child_pids(sup)
      temporary = Process.monitor(before[{"Ender", 1}])
      Process.exit(before[{"Ender", 0}], :kill)

      assert_receive {:DOWN, ^temporary, :process, _pid, :shutdown}, 1_000
      wait_until(fn -> length(child_started_events()) == 3 end)
      assert [{{"Ender", 0}, _new}] = sup |> child_pids() |> Map.to_list()
      Supervisor.stop(sup)
    end
  end

  # An agent whose `on start` fails as `how` says, but not before start number `from`.
  defp loader_source(module_name, options, more \\ "") do
    """
    module #{module_name} {
      capability http.in
      capability http.out("127.0.0.1")
      capability store.table("starts", Start)
      type Start { name: String @primary }

      supervisor Main {
        child Loader { #{options} }
        #{more}
      }

      agent Loader {
        capability memory.kv
        state { how: String }
        enum Phase { Wait -> [] }

        on start(how: String, from: Int) -> {
          let starts = List.length(store.starts.query({})!) + 1
          store.starts.put(Start { name: "start ${starts}" })!
          match how {
            _ if starts < from -> transition(Phase.Wait)
            "text" -> Err("line one\nline two")
            "number" -> {
              let _n = Int.parse("a,b")!
              stop()
            }
            "api" -> {
              let _r = http.get("http://127.0.0.1:1/")!
              stop()
            }
            "row" -> {
              let _row = store.starts.get("nope")!
              stop()
            }
            "field" -> {
              memory.put("map", { a: 1 })!
              let map = memory.get("map")!
              let _b = map.b
              stop()
            }
            text -> Err(text)
          }
        }

        on phase(Phase.Wait) -> { suspend("waiting") }
      }

      handler http GET "/" (_req) -> { respond.text(200, "here") }
    }
    """
  end

  describe "an 'on start' that fails" do
    setup do
      Process.flag(:trap_exit, true)
      Skein.Runtime.Store.clear_all()
      :ok
    end

    @failures [
      {"text", "line one line two"},
      {"number", "invalid integer: a,b"},
      {"api", ~s|{"type":"ConnectionFailed"}|},
      {"row", "NotFound"},
      {"field", "There is no field 'b' in this value. Its fields are: a."}
    ]

    for {{how, reason}, index} <- Enum.with_index(@failures) do
      test "the error says why in the words of the program: #{how}" do
        mod =
          compile!(
            loader_source("SupHostLoad#{unquote(index)}", ~s|how: "#{unquote(how)}", from: 1|)
          )

        capture_log(fn ->
          assert SupervisorHost.start_supervisors(mod) ==
                   {:error, "Supervisor 'Main' could not start 'Loader': #{unquote(reason)}"}
        end)

        assert [%{reason: unquote(reason)}] = ends()
      end

      test "so does the last error of a supervisor that gives up: #{how}" do
        mod =
          compile!(
            loader_source("SupHostReload#{unquote(index)}", ~s|how: "#{unquote(how)}", from: 2|)
          )

        capture_log(fn ->
          assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
          [{_id, pid, _, _}] = Supervisor.which_children(sup)
          Process.exit(pid, :kill)
          assert_receive {:EXIT, ^sup, :shutdown}, 2_000
        end)

        [declaration] = SupervisorHost.declarations(mod)

        assert String.ends_with?(
                 SupervisorHost.gave_up(declaration),
                 "The last error was in 'Loader': #{unquote(reason)}"
               )
      end
    end

    test "a long error is cut, so that the line stays readable" do
      page = String.duplicate("<p>Service unavailable</p> ", 1_000)
      mod = compile!(loader_source("SupHostLong", ~s|how: "#{page}", from: 1|))

      capture_log(fn ->
        assert {:error, message} = SupervisorHost.start_supervisors(mod)
        assert message =~ "'Loader': <p>Service unavailable</p> <p>"
        assert String.ends_with?(message, "...")
        assert String.length(message) < 400
      end)

      # The same text is in the trace.
      assert [%{reason: reason}] = ends()
      assert String.length(reason) < 400
    end

    test "with restart: temporary the service starts without the agent, and says so" do
      mod =
        compile!(
          loader_source("SupHostSpare", ~s|how: "number", from: 1, restart: temporary|, """
          child Loader { how: "waits", from: 9 }
          strategy: one_for_all
          """)
        )

      log =
        capture_log(fn ->
          assert {:ok, [sup]} = SupervisorHost.start_supervisors(mod)
          assert Supervisor.count_children(sup).active == 1
          [{_id, waiting, _, _}] = Supervisor.which_children(sup)

          # It is not tried again with the others.
          Process.exit(waiting, :kill)
          wait_until(fn -> length(child_started_events()) == 2 end)

          assert Supervisor.count_children(sup) |> Map.take([:specs, :active]) == %{
                   specs: 1,
                   active: 1
                 }

          Supervisor.stop(sup)
        end)

      assert [%{restart: :temporary, reason: "invalid integer: a,b"}] = ends()

      assert log =~
               "Supervisor 'Main' goes on without 'Loader', which could not start: " <>
                 "invalid integer: a,b"
    end
  end

  describe "server integration" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    # Starts a server that cannot go on, and returns the reason that it ends with.
    defp ends_with(source, port \\ 0) do
      mod = compile!(source)
      me = self()

      log =
        capture_log(fn ->
          {:ok, server} = Skein.Runtime.Server.start_link(modules: [mod], port: port)
          assert_receive {:EXIT, ^server, reason}, 5_000
          send(me, {:reason, reason})
        end)

      assert_received {:reason, reason}
      {reason, log}
    end

    test "a supervisor that gives up takes the service down, and says why" do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)

      children = ~s|child Ender { how: "waits" } child Ender { how: "fails" }|
      source = ending_source("SupHostGivesUp", children, "max_restarts: 2 per 30s")

      assert {{:shutdown, {:supervisor_gave_up, message}}, _log} = ends_with(source, port)

      assert message ==
               "Supervisor 'Main' gave up: it had to restart its agents more than 2 times in " <>
                 "30 seconds. The last error was in 'Ender': the card service is closed"

      assert [%{supervisor: "Main", child: "Ender", reason: ^message}] =
               EventStore.query(kind: :supervisor, event: :gave_up)

      # The HTTP server has gone with it.
      assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, [])
    end

    test "the reason of a crash is readable" do
      assert {{:shutdown, {:supervisor_gave_up, message}}, _log} =
               ends_with(ending_source("SupHostCrashes", ~s|child Ender { how: "crashes" }|))

      assert message =~ "more than 3 times in 5 seconds. The last error was in 'Ender': "
      assert message =~ "five"
      refute message =~ "%"
      refute message =~ "\n"
    end

    test "an agent that finishes and is permanent: the message names the policy" do
      children = ~s|child Ender { how: "stops", restart: permanent }|

      assert {{:shutdown, {:supervisor_gave_up, message}}, _log} =
               ends_with(ending_source("SupHostFinishes", children))

      assert message =~ "'Ender' had finished"
      assert message =~ "restart: permanent"
    end

    test "the message names the last crash, also when other agents start or end after it" do
      children = """
      child Ender { how: "fails" }
      child Ender { how: "stops" }
      child Ender { how: "crashes", restart: temporary }
      """

      mod = compile!(ending_source("SupHostSiblings", children))
      [%{children: [fails, stops, temporary]} = declaration] = SupervisorHost.declarations(mod)

      # In this order, which the supervisor has no hold on: its agents run side by side.
      capture_log(fn ->
        for {child, ended} <- [{fails, 1}, {stops, 2}, {temporary, 3}] do
          {:ok, _pid} = SupervisorHost.start_child("Main", child)
          wait_until(fn -> length(ends()) == ended end)
        end
      end)

      assert SupervisorHost.gave_up(declaration) =~
               "The last error was in 'Ender': the card service is closed"
    end

    test "agents that something outside has killed: the message says where to look" do
      source =
        ending_source(
          "SupHostKilled",
          ~s|child Ender { how: "waits" }|,
          "max_restarts: 1 per 60s"
        )

      mod = compile!(source)
      {:ok, server} = Skein.Runtime.Server.start_link(modules: [mod], port: 0)

      for n <- 1..2 do
        wait_until(fn -> length(child_started_events()) == n end)
        [%{instance_id: id} | _] = child_started_events()
        agent = :"Elixir.Skein.Agent.SupHostKilled.Ender"
        {:ok, pid, _} = Skein.Runtime.AgentSupervisor.find(agent, id)
        Process.exit(pid, :kill)
      end

      assert_receive {:EXIT, ^server, {:shutdown, {:supervisor_gave_up, message}}}, 5_000

      assert message ==
               "Supervisor 'Main' gave up: it had to restart its agents more than once in " <>
                 "60 seconds. The log says how they ended"
    end

    test "an agent that cannot start keeps the service from starting, and the error says why" do
      mod = compile!(ending_source("SupHostNoStart", ~s|child Ender { how: "no start" }|))

      capture_log(fn ->
        assert {:error, {:shutdown, {:supervisor_failed, message}}} =
                 Skein.Runtime.Server.start_link(modules: [mod], port: 0)

        assert message ==
                 "Supervisor 'Main' could not start 'Ender': the card service is closed"
      end)
    end

    test "Skein.Runtime.Server boots declared supervisors for mounted modules" do
      mod = compile!(pool_source("SupHostServer"))

      {:ok, server} = Skein.Runtime.Server.start_link(modules: [mod], port: 0)

      # The supervisor's agent child started under the server
      wait_until(fn -> child_started_events() != [] end)
      assert [event] = child_started_events()
      assert event.supervisor == "Pool"
      assert event.child == "Worker"

      Skein.Runtime.Server.stop(server)
    end
  end
end
