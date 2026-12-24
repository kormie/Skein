defmodule Skein.Analyzer.SupervisorChecks do
  @moduledoc """
  Checks the restart limit and the children of a `supervisor`.

  - `max_restarts` has two positive numbers (E0041).
  - A child is an agent of the same module (E0047), and one that can be started
    (E0046).
  - Its options are the arguments of a start: every parameter of `on start`, once,
    and nothing else but `restart` (E0026), each with a value of the right type
    (E0020).
  - The values are written out (E0020). A supervisor starts its agents before
    anything else of the program runs, so nothing could work a value out.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.AgentChecks
  alias Skein.AST
  alias Skein.Error

  @starts_alone "The HTTP server and the handlers of a module start without a supervisor"

  # The limit of OTP, and of a supervisor without `max_restarts`: 3 restarts in 5 seconds.
  @default_count 3
  @default_period 5

  @doc "Checks the two numbers of `max_restarts`."
  @spec check_max_restarts(AST.Supervisor.t(), map()) :: [Error.t()]
  def check_max_restarts(%AST.Supervisor{max_restarts: nil}, _env), do: []

  def check_max_restarts(%AST.Supervisor{max_restarts: {count, period}}, _env)
      when count > 0 and period > 0,
      do: []

  def check_max_restarts(%AST.Supervisor{max_restarts: {count, period}} = supervisor, env) do
    span = supervisor.max_restarts_span

    [
      %Error{
        code: "E0041",
        severity: :error,
        message:
          "'max_restarts: #{count} per #{period}s' of supervisor '#{supervisor.name}' is no " <>
            "limit: both numbers must be greater than 0",
        location: Analyzer.location_from_meta(span.start, env.file),
        fix_hint:
          "'max_restarts: 3 per 60s' allows at most 3 restarts in 60 seconds. For an agent " <>
            "that must not be started again, use 'restart: temporary'",
        fix_code: "#{positive(count, @default_count)} per #{positive(period, @default_period)}s",
        span: span,
        edit_kind: :replace,
        fix_changes: :code
      }
    ]
  end

  defp positive(0, default), do: default
  defp positive(number, _default), do: abs(number)

  @doc "Checks each child, and what the program gives it to start with."
  @spec check_children(AST.Supervisor.t(), map()) :: [Error.t()]
  def check_children(%AST.Supervisor{name: supervisor, children: children}, env),
    do: Enum.flat_map(children, &check_child(&1, supervisor, env))

  defp check_child(%AST.Child{target: target, meta: meta} = child, supervisor, env) do
    case env.agents do
      %{^target => {_module, agent}} ->
        start = %AST.Call{agent: %{action: :start}, args: [], meta: meta}

        with [] <- AgentChecks.check_agent_call(start, agent, env),
             do: check_options(child, AgentChecks.start_params(agent), env)

      _none ->
        [unknown_agent_error(child, supervisor, env)]
    end
  end

  @doc "The first agent of the module that can be a child without any options, or nil."
  @spec agent_without_options(map()) :: String.t() | nil
  def agent_without_options(env) do
    Enum.find(agent_names(env), fn name ->
      {_module, agent} = Map.fetch!(env.agents, name)
      Enum.any?(agent.handlers, &(&1.kind == :start)) and AgentChecks.start_params(agent) == []
    end)
  end

  # In the order of the source.
  defp agent_names(%{agents: agents}) do
    agents
    |> Enum.sort_by(fn {_name, {_module, %AST.Agent{meta: meta}}} -> {meta.line, meta.col} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp unknown_agent_error(%AST.Child{target: target, meta: meta}, supervisor, env) do
    names = agent_names(env)
    suggestion = Analyzer.suggest_name(target, names)

    # A name that is only similar can be a wrong guess, so the list is always there.
    guess = if suggestion, do: "Did you mean '#{suggestion}'? ", else: ""

    hint =
      if names == [],
        do: "Declare 'agent #{target} { ... }' in this module",
        else: "#{guess}The agents of this module are: #{Enum.join(names, ", ")}"

    %Error{
      code: "E0047",
      severity: :error,
      message:
        "Supervisor '#{supervisor}' cannot start '#{target}': a child is an agent, and this " <>
          "module declares no agent '#{target}'",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: "#{hint}. #{@starts_alone}",
      fix_code: suggestion && "child #{suggestion}",
      fix_changes: if(suggestion, do: :code)
    }
  end

  # ------------------------------------------------------------------
  # Options
  # ------------------------------------------------------------------

  defp check_options(%AST.Child{target: target, options: options, meta: meta}, params, env) do
    names = Enum.map(params, & &1.name)
    {known, unknown} = Enum.split_with(options, &(&1.name in names))
    once = Enum.uniq_by(known, & &1.name)
    missing = if unknown == [], do: names -- Enum.map(once, & &1.name), else: []

    Enum.map(unknown, &unknown_option_error(&1, target, names, env)) ++
      Enum.map(known -- once, &repeated_option_error(&1, target, env)) ++
      missing_options_error(missing, target, meta, env) ++
      Enum.flat_map(once, fn option ->
        param = Enum.find(params, &(&1.name == option.name))
        check_value(option, param, target, env)
      end)
  end

  defp unknown_option_error(%AST.NamedArg{name: name, meta: meta}, target, params, env) do
    suggestion = Analyzer.suggest_name(name, params ++ ["restart"])

    hint =
      if params == [],
        do: "The only option is restart, because 'on start' of '#{target}' has no parameters",
        else:
          "The options are the parameters of 'on start', and restart: " <>
            Enum.join(params ++ ["restart"], ", ")

    error = option_error("E0026", "Child '#{target}' has no option '#{name}'", hint, meta, env)
    fix_code = suggestion && "#{suggestion}:"
    %{error | fix_code: fix_code, fix_changes: if(suggestion, do: :code)}
  end

  defp repeated_option_error(%AST.NamedArg{name: name, meta: meta}, target, env) do
    message = "Option '#{name}' is given twice for child '#{target}'"
    option_error("E0026", message, "Keep one of the two", meta, env)
  end

  defp missing_options_error([], _target, _meta, _env), do: []

  defp missing_options_error(missing, target, meta, env) do
    hint =
      if "restart" in missing,
        do:
          "In a child, 'restart' is the restart policy. Rename the parameter 'restart' of " <>
            "'on start' in '#{target}'",
        else: "Add to the braces of the child: " <> Enum.map_join(missing, ", ", &"#{&1}: ...")

    message =
      "Child '#{target}' needs #{Enum.map_join(missing, ", ", &"'#{&1}'")}, because 'on start' " <>
        "has #{if match?([_], missing), do: "that parameter", else: "those parameters"}"

    [option_error("E0026", message, hint, meta, env)]
  end

  defp check_value(%AST.NamedArg{name: name, value: value, meta: meta}, param, target, env) do
    option = "Option '#{name}' of child '#{target}'"

    if written_out?(value) do
      expected = Analyzer.resolve_type(param.type, env.types)
      {actual, errors} = Analyzer.infer_type(value, env)

      if errors == [] and not Analyzer.types_compatible?(actual, expected) do
        message =
          "#{option} must be #{Analyzer.format_type(expected)}, but this is " <>
            Analyzer.format_type(actual)

        hint = "It is the value for the parameter '#{name}' of 'on start'"
        [option_error("E0020", message, hint, meta, env)]
      else
        errors
      end
    else
      message = "#{option} must be written out as a value, such as 5, \"text\" or [1, 2]"

      hint =
        "The agent starts before anything else runs, so there is nothing to compute with. " <>
          "Compute the value in 'on start' of '#{target}'"

      [option_error("E0020", message, hint, meta, env)]
    end
  end

  defp option_error(code, message, hint, meta, env) do
    %Error{
      code: code,
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: hint
    }
  end

  defp written_out?(value), do: value |> AST.walk() |> Enum.all?(&part_of_value?/1)

  defp part_of_value?(%type{})
       when type in [
              AST.IntLit,
              AST.FloatLit,
              AST.BoolLit,
              AST.ListLit,
              AST.MapLit,
              AST.RecordLit
            ],
       do: true

  defp part_of_value?(%AST.StringLit{segments: segments}),
    do: Enum.all?(segments, &match?({:literal, _text}, &1))

  defp part_of_value?(%AST.UnaryOp{op: op}), do: op == :negate

  # A variant or a function of the standard library: `Priority.High`, `Some("x")`,
  # `Duration.minutes(5)`. All that is not a value has a name in lower case.
  defp part_of_value?(%AST.Identifier{name: <<first, _::binary>>}), do: first in ?A..?Z
  defp part_of_value?(%AST.FieldAccess{}), do: true
  defp part_of_value?(%AST.Call{agent: agent}), do: agent == nil
  defp part_of_value?(_node), do: false
end
