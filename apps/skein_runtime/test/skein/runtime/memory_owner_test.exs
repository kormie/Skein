defmodule Skein.Runtime.MemoryOwnerTest do
  @moduledoc """
  Whose memory a piece of code reads and writes. An agent has a memory of its own, and so
  does the work that it gives to a task or a timer. All other code shares one, and a tool is
  other code, whoever calls it.

  The program here goes along a route: each step starts the next one as the route says, and
  leaves notes in the memory that it finds itself with.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Runtime.{AgentSupervisor, EventStore, Handler, Memory, Store, Timer, Tool}

  @program """
  module Memo {
    capability http.in
    capability memory.kv("memo")
    capability store.table("routes", Route)
    capability process.spawn
    capability timer
    capability tool.use(Memo.Go)

    type Route {
      id: String @primary
      step: Int
      left: List[String]
    }

    handler http POST "/go/:route" (req) -> {
      let left = String.split(req.params.route, "-")
      store.routes.put(Route { id: "route", step: 0, left: left })!
      go()
      respond.json(200, {})
    }

    fn go() -> Bool {
      let route = store.routes.get("route")!
      let step = route.step
      store.routes.put(Route { id: "route", step: step + 1, left: List.drop(route.left, 1) })!

      memory.put("step-${step}", true)!
      let found = match memory.get("last") {
        Ok(before) -> before
        Err(_) -> -1
      }
      memory.put("found-${step}", found)!
      memory.put("last", step)!
      memory.put("list-${step}", memory.list(""))!

      match List.first(route.left) {
        Some("tool") -> Result.is_ok(tool.call(Memo.Go, {}))
        Some("task") -> Result.is_ok(process.spawn("go", &go))
        Some("timer") -> Result.is_ok(timer.after(0, "go", &go))
        Some("interval") -> Result.is_ok(memory.put("ref", timer.interval(20, "go", &once)!))
        Some("agent") -> Result.is_ok(Walker.start())
        _ -> true
      }

      -- After a tool, an agent is itself again.
      Result.is_ok(memory.put("after-${step}", true))
    }

    fn once() -> Bool {
      match memory.get("ref") {
        Ok(ref) -> {
          timer.cancel(ref)!
          memory.delete("ref")!
          go()
        }
        Err(_) -> false
      }
    }

    tool Memo.Go {
      description: "Goes on"
      input { }
      output { done: Bool }
      implement { Ok({ done: go() }) }
    }

    agent Walker {
      enum Phase { Walk -> [] }
      on start() -> { transition(Phase.Walk) }
      on phase(Phase.Walk) -> {
        go()
        stop()
      }
    }
  }
  """

  # The owner of what is not from an agent.
  @shared {nil, nil}

  setup_all do
    {:module, mod} = Skein.Compiler.compile_string(@program)
    %{mod: mod}
  end

  setup %{mod: mod} do
    Tool.register_module(mod)

    on_exit(fn ->
      Timer.reset_all()
      AgentSupervisor.stop_all()
    end)
  end

  # Goes along the route, and says for each step whose memory it had, which step was there
  # last, and the notes of which steps the memory listed.
  defp walk(mod, route) do
    Memory.clear_all()
    Store.clear_all()
    EventStore.clear()
    {:ok, 200, _, _} = Handler.dispatch(mod, :post, "/go/#{Enum.join(route, "-")}", %{}, "")

    steps = 0..length(route)
    notes = finished(length(route) + 1)

    owners =
      for step <- steps do
        # All that a step writes is in one memory.
        assert [owner] = Enum.uniq(for {{owner, _note, ^step}, _value} <- notes, do: owner)
        owner
      end

    names = owners |> Enum.reject(&(&1 == @shared)) |> Enum.uniq() |> Enum.with_index(1)
    names = Map.new([{@shared, :shared} | names])

    for {owner, step} <- Enum.zip(owners, steps) do
      %{
        owner: names[owner],
        found: notes[{owner, "found", step}],
        list: notes[{owner, "list", step}] |> Enum.filter(&(&1 =~ "step-")) |> Enum.sort()
      }
    end
  end

  # The notes of all steps, when all of them are there.
  defp finished(steps, tries \\ 400) do
    notes =
      for {{"memo", owner, key}, value} <- :ets.tab2list(:skein_memory),
          [_, note, step] <- [Regex.run(~r/^(step|found|list|after)-(\d+)$/, key)],
          into: %{},
          do: {{owner, note, String.to_integer(step)}, value}

    cond do
      Enum.count(notes, &match?({{_, "after", _}, _}, &1)) == steps ->
        notes

      tries > 0 ->
        Process.sleep(5)
        finished(steps, tries - 1)

      true ->
        flunk("not all of the #{steps} steps ran: #{inspect(notes)}")
    end
  end

  defp owners(mod, route), do: for(%{owner: owner} <- walk(mod, route), do: owner)

  # The first step is always the handler. 1 and 2 are the first and the second agent.
  for {route, owners} <- [
        {~w(tool), [:shared, :shared]},
        {~w(task), [:shared, :shared]},
        {~w(timer), [:shared, :shared]},
        {~w(interval), [:shared, :shared]},
        {~w(agent), [:shared, 1]},
        {~w(agent tool), [:shared, 1, :shared]},
        {~w(agent task), [:shared, 1, 1]},
        {~w(agent timer), [:shared, 1, 1]},
        {~w(agent interval), [:shared, 1, 1]},
        {~w(agent agent), [:shared, 1, 2]},
        {~w(tool agent), [:shared, :shared, 1]},
        {~w(task agent), [:shared, :shared, 1]},
        {~w(timer agent), [:shared, :shared, 1]},
        {~w(agent tool agent), [:shared, 1, :shared, 2]},
        {~w(agent tool task), [:shared, 1, :shared, :shared]},
        {~w(agent tool timer), [:shared, 1, :shared, :shared]},
        {~w(agent task agent), [:shared, 1, 1, 2]},
        {~w(agent task tool), [:shared, 1, 1, :shared]},
        {~w(agent timer task), [:shared, 1, 1, 1]}
      ] do
    test "a handler, then #{Enum.join(route, ", then ")}: #{inspect(owners)}", %{mod: mod} do
      assert owners(mod, unquote(route)) == unquote(owners)
    end
  end

  property "each step finds what its own memory has, and nothing else", %{mod: mod} do
    check all(
            route <-
              list_of(member_of(~w(tool task timer interval agent)), min_length: 1, max_length: 6),
            max_runs: 60
          ) do
      owners = expected_owners(route)

      expected =
        for {owner, step} <- Enum.with_index(owners) do
          mine = for {^owner, other} <- Enum.with_index(owners), other <= step, do: other

          %{
            owner: owner,
            found: mine |> Enum.drop(-1) |> List.last(-1),
            list: mine |> Enum.map(&"step-#{&1}") |> Enum.sort()
          }
        end

      assert walk(mod, route) == expected
    end
  end

  defp expected_owners(route) do
    {owners, _agents} =
      Enum.map_reduce(["handler" | route], {:shared, 0}, fn
        how, {_owner, agents} when how in ["handler", "tool"] -> {:shared, {:shared, agents}}
        "agent", {_owner, agents} -> {agents + 1, {agents + 1, agents + 1}}
        _work, {owner, agents} -> {owner, {owner, agents}}
      end)

    owners
  end

  @capabilities [%{kind: "memory.kv", params: ["memo"]}]

  # In a process of its own, because an agent has one too.
  defp in_agent(id, fun) do
    Task.await(
      Task.async(fn ->
        Process.put(:skein_agent_name, "Walker")
        Process.put(:skein_agent_instance_id, id)
        fun.()
      end)
    )
  end

  test "an agent has its own memory again after a tool that crashed" do
    Memory.clear_all()

    in_agent("1", fn ->
      assert_raise RuntimeError, fn -> Memory.outside_agents(fn -> raise "no luck" end) end
      Memory.put("memo", "note", 1, @capabilities)
    end)

    assert in_agent("1", fn -> Memory.get("memo", "note", @capabilities) end) == {:ok, 1}
    assert Memory.get("memo", "note", @capabilities) == {:error, :not_found}
  end

  test "no key gets other code into the memory of an agent, and the log says whose key it was" do
    Memory.clear_all()
    EventStore.clear()
    in_agent("1", fn -> Memory.put("memo", "note", "mine", @capabilities) end)
    assert [%{key: "Walker:1:note"}] = EventStore.query(kind: :state_change)

    assert Memory.list("memo", "", @capabilities) == []
    assert Memory.get("memo", "Walker:1:note", @capabilities) == {:error, :not_found}
    Memory.put("memo", "Walker:1:note", "not mine", @capabilities)
    Memory.delete("memo", "Walker:1:note", @capabilities)

    assert in_agent("1", fn -> Memory.get("memo", "note", @capabilities) end) == {:ok, "mine"}
  end
end
