defmodule Skein.Analyzer.Scenarios do
  @moduledoc """
  What a scenario declares, held against what its code does.

  A scenario has capabilities for two kinds of code. Those written directly in it
  are for the calls it makes itself, in `given`, in `expect` and in the functions
  they use. Those inside `capability tool.use(T) { ... }`, the envelope of the tool,
  are for the calls that `T` makes. `Skein.Runtime.CapabilityStack` keeps the two
  apart in the same way when the scenario runs.

  E0028: something is not declared. Every tool that a scenario calls has an
  envelope, and the envelope declares each host and model that the tool uses, each
  tool that it calls, and `uuid` and `instant`. The effects that a scenario has
  itself need no declaration, because a test has a safe default for them.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Capabilities
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.Error

  # What an envelope must declare. Stores, memory and the event log are local to a
  # test, so nothing has to stand in for them.
  @declared_for_tools ["http.out", "model", "uuid", "instant", "tool.use"]

  # A call in the program that needs a capability. `target` is what it goes to: a
  # host, a model, a tool, a table and so on.
  @typep call :: %{
           kind: String.t(),
           target: {:written, String.t()} | :unknown,
           via: [String.t()]
         }

  # A scenario or an envelope: who runs in it, what they call, and what it declares.
  # A tool of another module calls we do not know what.
  @typep level :: %{
           users: [{tool :: String.t() | nil, [call()] | :unknown}],
           declared: [AST.Capability.t()],
           meta: AST.meta(),
           inside: [String.t()]
         }

  @doc "Checks every scenario among the declarations of a module."
  @spec check([struct()], map()) :: [Error.t()]
  def check(declarations, env) do
    context = %{
      functions: for(%AST.Fn{} = function <- declarations, into: %{}, do: named(function)),
      tools: for(%AST.ToolDecl{} = tool <- declarations, into: %{}, do: named(tool)),
      env: env
    }

    for %AST.Scenario{} = scenario <- declarations,
        error <- check_level(level(scenario, context), context),
        do: error
  end

  defp named(%AST.Fn{name: name, body: body}), do: {name, body}
  defp named(%AST.ToolDecl{name: name, implement: body}), do: {name, body}

  @spec level(AST.Scenario.t(), map()) :: level()
  defp level(%AST.Scenario{} = scenario, context) do
    %{
      users: [{nil, calls(%{scenario | capabilities: []}, context)}],
      declared: scenario.capabilities || [],
      meta: scenario.meta,
      inside: []
    }
  end

  @spec check_level(level(), map()) :: [Error.t()]
  defp check_level(level, context) do
    undeclared_errors(level, context) ++
      for %AST.Capability{kind: "tool.use"} = capability <- level.declared,
          error <- check_level(envelope(capability, level, context), context),
          do: error
  end

  # One envelope can be for several tools, `tool.use(A, B)`.
  defp envelope(capability, level, context) do
    tools = AST.capability_targets(capability)

    %{
      users: for(tool <- tools, do: {tool, tool_calls(tool, context)}),
      declared: capability.nested || [],
      meta: capability.meta,
      inside: tools ++ level.inside
    }
  end

  # ------------------------------------------------------------------
  # Calls
  # ------------------------------------------------------------------

  defp tool_calls(tool, context) do
    case context.tools do
      %{^tool => %{} = body} -> calls(body, context)
      _ -> :unknown
    end
  end

  @spec calls(struct(), map()) :: [call()]
  defp calls(code, context) do
    for {effect, via} <- Effects.reached_through(code, context.functions),
        # Only a tool that is called runs
        effect.name not in ["tool.list", "tool.schema"],
        do: %{kind: effect.capability, target: target(effect), via: via}
  end

  defp target(%{name: "tool.call", args: [tool | _]}) do
    case Analyzer.extract_tool_name_from_expr(tool) do
      nil -> :unknown
      name -> {:written, name}
    end
  end

  defp target(%{table: table}) when is_binary(table), do: {:written, table}

  defp target(effect) do
    case Effects.written_target(effect) do
      {:written, target} -> {:written, target}
      _ -> :unknown
    end
  end

  # Whether a capability is for this call. A call with a target that only the running
  # program knows may be for any capability of its kind.
  defp for_call?(%AST.Capability{kind: kind} = capability, %{kind: kind, target: target}) do
    case {AST.capability_targets(capability), target} do
      # An envelope is for the tools it names
      {[], _target} -> kind != "tool.use"
      {_targets, :unknown} -> true
      {targets, {:written, called}} -> Enum.any?(targets, &Effects.same_target?(kind, called, &1))
    end
  end

  defp for_call?(_capability, _call), do: false

  # ------------------------------------------------------------------
  # E0028: called, but not declared
  # ------------------------------------------------------------------

  defp undeclared_errors(level, context) do
    for {tool, calls} when is_list(calls) <- level.users,
        call <- Enum.uniq_by(calls, &{&1.kind, comparable(&1)}),
        must_be_declared?(tool, call, level),
        not Enum.any?(level.declared, &for_call?(&1, call)),
        do: undeclared_error(tool, call, level, context.env)
  end

  defp comparable(%{kind: "http.out", target: {:written, host}}), do: String.downcase(host)
  defp comparable(%{target: target}), do: target

  # There is no name to declare when only the running program knows the tool. It then
  # fails if the tool has no envelope.
  defp must_be_declared?(_tool, %{kind: "tool.use", target: :unknown}, _level), do: false

  # A tool that calls itself keeps the envelope it has.
  defp must_be_declared?(_tool, %{kind: "tool.use", target: {:written, called}}, level),
    do: called not in level.inside

  defp must_be_declared?(nil, _call, _level), do: false
  defp must_be_declared?(_tool, %{kind: kind}, _level), do: kind in @declared_for_tools

  defp undeclared_error(nil, %{target: {:written, called}} = call, level, env) do
    %Error{
      code: "E0028",
      severity: :error,
      message:
        "Scenario calls tool '#{called}' but declares no 'capability tool.use(#{called})' " <>
          "envelope" <> Effects.via(call.via),
      location: Analyzer.location_from_meta(level.meta, env.file),
      fix_hint: "Declare a tool envelope and control the effects '#{called}' exercises",
      fix_code: "capability tool.use(#{called}) {\n  -- the effects that this tool uses\n}",
      fix_changes: :rules
    }
  end

  defp undeclared_error(tool, call, level, env) do
    declaration = declaration(call, env)

    %Error{
      code: "E0028",
      severity: :error,
      message:
        "Scenario envelope for tool '#{tool}' is missing '#{declaration}', which the tool " <>
          "uses" <> Effects.via(call.via),
      location: Analyzer.location_from_meta(level.meta, env.file),
      fix_hint: "Add the missing capability inside the 'tool.use(#{tool})' envelope",
      fix_code: declaration,
      fix_changes: :rules
    }
  end

  defp declaration(%{kind: "tool.use", target: {:written, tool}}, _env),
    do: "capability tool.use(#{tool})"

  # As the module declares it. A model is declared with its provider, which the call
  # does not show.
  defp declaration(%{kind: kind, target: {:written, target}} = call, env) do
    declared =
      Enum.find(env.capabilities, &(for_call?(&1, call) and length(AST.capability_targets(&1)) == 1))

    names = if declared, do: Enum.map(declared.params, &AST.capability_param_to_string/1)
    Capabilities.declaration(kind, names || target)
  end

  defp declaration(%{kind: "http.out"}, _env), do: ~s|capability http.out("host")|
  defp declaration(%{kind: "model"}, _env), do: ~s|capability model("provider", "model")|
  defp declaration(%{kind: kind}, _env), do: "capability #{kind}"
end
