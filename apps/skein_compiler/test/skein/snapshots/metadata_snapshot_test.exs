defmodule Skein.Snapshots.MetadataSnapshotTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Pins what every compiled module and agent says about itself: the names of the
  generated functions and the keys of the entries that they return. The runtime and
  other programs read these. The snapshot is this file, so if you meant a change,
  update the expected lists here in the same commit.
  """

  @module_source """
  module Sample {
    capability http.in
    capability memory.kv("sample")
    capability tool.use(Sample.Do)

    type Payload { id: String @primary, note: String }

    fn helper(n: Int) -> Int { n + 1 }

    handler http GET "/samples/:id" (req) -> {
      respond.json(200, { id: req.params.id })
    }

    tool Sample.Do {
      description: "doubles a number"
      input  { amount: Int }
      output { doubled: Int }
      implement { Ok({ doubled: amount * 2 }) }
    }

    test "pure" { assert helper(1) == 2 }

    scenario "effectful" {
      capability tool.use(Sample.Do) { }
      expect {
        let result = tool.call(Sample.Do, { amount: 2 })!
        assert result.doubled == 4
      }
    }

    supervisor Pool {
      child Worker { label: "w1", restart: permanent }
      strategy: one_for_one
      max_restarts: 10 per 60s
    }

    agent Worker {
      state { label: String }

      enum Phase {
        Ready -> [Done]
        Done  -> []
      }

      on start(label: String) -> { transition(Phase.Ready) }
      on phase(Phase.Ready) -> { transition(Phase.Done) }
      on phase(Phase.Done) -> { stop() }
    }
  }
  """

  setup_all do
    {:module, mod} = Skein.Compiler.compile_string(@module_source)
    %{mod: mod, agent_mod: Module.concat(["Skein", "Agent", "Sample", "Worker"])}
  end

  test "a module has these generated functions", %{mod: mod} do
    metadata_exports =
      :erlang.get_module_info(mod, :exports)
      |> Enum.filter(fn {name, _} -> name |> Atom.to_string() |> String.starts_with?("__") end)
      |> Enum.reject(fn {name, arity} ->
        # Every module on the BEAM has __info__/1. The numbered functions, one for
        # each declaration, depend on the program.
        {name, arity} == {:__info__, 1} or
          Atom.to_string(name) =~ ~r/\A__(handler|tool_impl|test)_\d+__\z/
      end)
      |> Enum.sort()

    assert metadata_exports == [
             __capabilities__: 0,
             __enums__: 0,
             __handlers__: 0,
             __supervisors__: 0,
             __tests__: 0,
             __tools__: 0
           ]
  end

  test "an agent has these generated functions", %{agent_mod: agent_module} do
    assert Code.ensure_loaded?(agent_module)

    dunders =
      :erlang.get_module_info(agent_module, :exports)
      |> Enum.filter(fn {name, _} -> name |> Atom.to_string() |> String.starts_with?("__") end)
      |> Enum.reject(fn {name, arity} -> {name, arity} == {:__info__, 1} end)
      |> Enum.sort()

    assert dunders == [
             __enums__: 0,
             __phase_handler__: 3,
             __phases__: 0,
             __start_handler__: 2,
             __state_fields__: 0
           ]

    assert function_exported?(agent_module, :start_link, 1)
  end

  test "the docs list the generated functions of an agent", %{agent_mod: agent_module} do
    generated =
      for {name, arity} <- :erlang.get_module_info(agent_module, :exports),
          name == :start_link or String.starts_with?(Atom.to_string(name), "__"),
          {name, arity} != {:__info__, 1},
          do: "#{name}/#{arity}"

    for page <- ["language/agents.md", "runtime/agents.md"] do
      text = File.read!(Path.expand("../../../../../docs/site/src/content/docs/#{page}", __DIR__))
      listed = Regex.scan(~r"^\| `(\w+/\d)` \|"m, text, capture: :all_but_first)

      assert {page, listed |> List.flatten() |> Enum.sort()} == {page, Enum.sort(generated)}
    end
  end

  test "an entry of __capabilities__/0 has these keys", %{mod: mod} do
    for entry <- mod.__capabilities__() do
      assert entry |> Map.keys() |> Enum.sort() == [:kind, :params]
      assert is_list(entry.params)
    end
  end

  test "an entry of __handlers__/0 has these keys", %{mod: mod} do
    assert [handler] = mod.__handlers__()
    assert handler |> Map.keys() |> Enum.sort() == [:handler, :method, :route, :source]
    assert handler.source == :http
    assert handler.method == :get
    assert is_atom(handler.handler)
  end

  test "an entry of __tools__/0 has these keys", %{mod: mod} do
    assert [tool] = mod.__tools__()

    assert tool |> Map.keys() |> Enum.sort() == [
             :description,
             :impl,
             :input,
             :input_schema,
             :name,
             :output,
             :output_schema
           ]

    for field <- tool.input ++ tool.output do
      assert field |> Map.keys() |> Enum.sort() == [:name, :type]
    end

    assert is_map(tool.input_schema)
    assert is_map(tool.output_schema)
  end

  test "an entry of __tests__/0 has these keys and one of these kinds", %{mod: mod} do
    tests = mod.__tests__()
    assert length(tests) == 2

    for entry <- tests do
      assert entry |> Map.keys() |> Enum.sort() == [:description, :fn, :kind]
      assert entry.kind in [:test, :scenario, :golden]
    end
  end

  test "an entry of __supervisors__/0 has these keys", %{mod: mod} do
    assert [supervisor] = mod.__supervisors__()

    assert supervisor |> Map.keys() |> Enum.sort() == [
             :children,
             :max_restarts,
             :name,
             :strategy
           ]

    assert supervisor.strategy == :one_for_one
    assert supervisor.max_restarts == {10, 60}

    for child <- supervisor.children do
      assert child |> Map.keys() |> Enum.sort() == [:agent, :args, :restart, :target]
    end
  end

  test "an entry of __phases__/0 has these keys", %{agent_mod: agent_module} do
    phases = agent_module.__phases__()
    assert length(phases) == 2

    for phase <- phases do
      assert phase |> Map.keys() |> Enum.sort() == [:name, :transitions]
      assert is_atom(phase.name)
      assert is_list(phase.transitions)
    end
  end
end
