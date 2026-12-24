defmodule Skein.Analyzer.Scenarios do
  @moduledoc """
  What a scenario declares, held against what its code does.

  A scenario has capabilities for two kinds of code. Those written directly in it
  are for the calls it makes itself, in `given`, in `expect`, in the functions they
  use and in the agents they start. Those inside `capability tool.use(T) { ... }`,
  the envelope of the tool, are for the calls that `T` makes.
  `Skein.Runtime.CapabilityStack` keeps the two apart in the same way when the
  scenario runs.

  E0028: something is not declared. Every tool that a scenario calls has an
  envelope, and the envelope declares each host and model that the tool uses, each
  tool that it calls, and `uuid` and `instant`. The effects that a scenario has
  itself need no declaration, because a test has a safe default for them. Only a
  scenario with a stand-in for one host or model declares the others that it calls:
  the runtime refuses those, so that a default does not pass for a stand-in.

  E0052: something is declared but can have no effect. No call is for it, another
  one answers the same calls, or it is in a place where nothing reads it. The
  scenario would then test something else than its text says.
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
           name: String.t(),
           kind: String.t(),
           target: {:written, String.t()} | :unknown,
           via: [String.t()]
         }

  # Whose calls they are: those of a tool, or those that the scenario makes itself.
  # A tool of another module calls we do not know what.
  @typep user :: {tool :: String.t() | nil, [call()] | :unknown}

  # A scenario or an envelope: who runs in it, what it declares, and for each user the
  # tools that are running around it, whoever calls it.
  @typep level :: %{
           users: [user()],
           declared: [AST.Capability.t()],
           meta: AST.meta(),
           around: %{(String.t() | nil) => [String.t() | nil]}
         }

  # One declaration for one target. `capability http.out("a", "b")` is two of them.
  # The target is nil if the declaration is for every target or its kind has none.
  @typep part :: %{
           capability: AST.Capability.t(),
           kind: String.t(),
           target: String.t() | nil,
           node: AST.expr() | nil
         }

  @doc """
  Checks every scenario among the declarations of a module.

  `rest_is_right?` is false when the module has other errors. E0052 then waits until
  they are gone. A call with a mistake in its name is not seen here, and it would be
  the wrong advice to remove the stand-in that was written for it.
  """
  @spec check([struct()], map(), boolean()) :: [Error.t()]
  def check(declarations, env, rest_is_right?) do
    context = %{
      functions:
        for(
          %kind{} = code when kind in [AST.Fn, AST.Agent] <- declarations,
          into: %{},
          do: named(code)
        ),
      tools: for(%AST.ToolDecl{} = tool <- declarations, into: %{}, do: named(tool)),
      env: env
    }

    for %AST.Scenario{} = scenario <- declarations,
        error <- check_scenario(scenario, rest_is_right?, context),
        do: error
  end

  defp named(%AST.Fn{name: name, body: body}), do: {name, body}
  defp named(%AST.Agent{name: name} = agent), do: {{:agent, name}, agent}
  defp named(%AST.ToolDecl{name: name, implement: body}), do: {name, body}

  defp check_scenario(scenario, rest_is_right?, context) do
    level = %{
      users: [{nil, calls(%{scenario | capabilities: []}, context)}],
      declared: scenario.capabilities || [],
      meta: scenario.meta,
      around: %{nil => []}
    }

    context = Map.put(context, :everyone, everyone(level.users, context))
    {undeclared, idle} = check_level(level, context)

    undeclared_errors =
      for missing <- undeclared,
          not Enum.any?(idle, &explains?(&1, missing)),
          do: undeclared_error(missing, context.env)

    idle_errors = if rest_is_right?, do: Enum.map(idle, &idle_error(&1, context)), else: []
    errors = idle_errors ++ undeclared_errors

    Enum.sort_by(errors, &{&1.location.line, &1.location.col})
  end

  # What a level and the envelopes in it lack, and what they have in vain. An
  # envelope that is in vain itself is not looked into.
  defp check_level(level, context) do
    {counting, idle} = level |> parts() |> judge(level, context)

    inside =
      for %AST.Capability{kind: "tool.use"} = capability <- level.declared,
          tools = for(part <- counting, part.capability == capability, do: part.target),
          tools != [],
          do: capability |> envelope(tools, level, context) |> check_level(context)

    {undeclared, idle_inside} = Enum.unzip(inside)

    {undeclared(level, counting, context.env) ++ Enum.concat(undeclared),
     idle ++ misplaced(level) ++ Enum.concat(idle_inside)}
  end

  # One envelope can be for several tools, `tool.use(A, B)`.
  defp envelope(capability, tools, level, context) do
    %{
      users: for(tool <- tools, do: {tool, tool_calls(tool, context)}),
      declared: capability.nested || [],
      meta: capability.meta,
      around: Map.new(tools, &{&1, around(&1, level)})
    }
  end

  # The tools that are running whenever this one is called at this level. If several
  # can call it, it is not certain that a given one of them is.
  defp around(tool, level) do
    level.users
    |> Enum.filter(fn {_caller, calls} ->
      calls == :unknown or
        Enum.any?(calls, &(&1.kind == "tool.use" and &1.target in [:unknown, {:written, tool}]))
    end)
    |> Enum.map(fn {caller, _calls} -> [caller | level.around[caller]] end)
    |> Enum.reduce(fn some, others -> Enum.filter(others, &(&1 in some)) end)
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
        do: %{name: effect.name, kind: effect.capability, target: target(effect), via: via}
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

  # The scenario, and every tool that runs in it, with the calls that each makes.
  defp everyone(users, context) do
    called =
      for {_tool, calls} when is_list(calls) <- users,
          %{kind: "tool.use", target: {:written, tool}} <- calls,
          not List.keymember?(users, tool, 0),
          uniq: true,
          do: {tool, tool_calls(tool, context)}

    if called == [], do: users, else: everyone(users ++ called, context)
  end

  # ------------------------------------------------------------------
  # Which declaration is for which call
  # ------------------------------------------------------------------

  @spec parts(level()) :: [part()]
  defp parts(level), do: Enum.flat_map(level.declared, &parts_of/1)

  defp parts_of(%AST.Capability{kind: kind} = capability) do
    part = %{capability: capability, kind: kind, target: nil, node: nil}

    case AST.capability_target_params(capability) do
      [] -> [part]
      params -> for param <- params, do: %{part | target: text(param), node: param}
    end
  end

  defp text(param), do: AST.capability_param_to_string(param)

  # Whether a declaration is for this call. A call with a target that only the
  # running program knows may be for any declaration of its kind.
  defp for_call?(%{kind: kind} = part, %{kind: kind} = call) do
    case {part.target, call.target} do
      # An envelope is for the tool it names
      {nil, _target} -> kind != "tool.use"
      {_target, :unknown} -> true
      {target, {:written, called}} -> Effects.same_target?(kind, called, target)
    end
  end

  defp for_call?(_part, _call), do: false

  # The same, and certain before the program runs.
  defp surely_for_call?(part, call),
    do: for_call?(part, call) and (part.target == nil or call.target != :unknown)

  defp calls_for(part, level) do
    if Enum.any?(level.users, &match?({_tool, :unknown}, &1)),
      do: :unknown,
      else: for({_tool, calls} <- level.users, call <- calls, for_call?(part, call), do: call)
  end

  # ------------------------------------------------------------------
  # E0028: called, but not declared
  # ------------------------------------------------------------------

  defp undeclared(level, counting, env) do
    parts = parts(level)
    stood_in_for = for %{kind: kind, capability: %{implement: %{}}} <- counting, do: kind

    for {tool, calls} when is_list(calls) <- level.users,
        calls = Enum.filter(calls, &must_be_declared?(tool, &1, level, stood_in_for)),
        call <- Enum.uniq_by(calls, &{&1.kind, comparable(&1)}),
        not Enum.any?(parts, &for_call?(&1, call)),
        not refused_by_module?(call, env),
        do: %{tool: tool, call: call, level: level}
  end

  # Then E0013 or E0014 says so, and the target may be a typing mistake.
  defp refused_by_module?(call, env) do
    declared =
      env.capabilities |> Enum.filter(&(&1.kind == call.kind)) |> Enum.flat_map(&parts_of/1)

    declared != [] and not Enum.any?(declared, &(&1.target == nil or for_call?(&1, call)))
  end

  defp comparable(%{kind: "http.out", target: {:written, host}}), do: String.downcase(host)
  defp comparable(%{target: target}), do: target

  # There is no name to declare when only the running program knows the tool. It then
  # fails if the tool has no envelope.
  defp must_be_declared?(_tool, %{kind: "tool.use", target: :unknown}, _level, _), do: false

  # A tool that calls itself, also through another one, keeps the envelope it has.
  defp must_be_declared?(tool, %{kind: "tool.use", target: {:written, called}}, level, _),
    do: called not in [tool | level.around[tool]]

  # No stand-in is asked for an embedding, so none is missed
  defp must_be_declared?(nil, %{name: "llm.embed"}, _level, _), do: false
  defp must_be_declared?(nil, %{kind: kind}, _level, stood_in_for), do: kind in stood_in_for
  defp must_be_declared?(_tool, %{kind: kind}, _level, _), do: kind in @declared_for_tools

  defp undeclared_error(
         %{tool: nil, call: %{kind: "tool.use", target: {:written, called}} = call} = missing,
         env
       ) do
    %Error{
      code: "E0028",
      severity: :error,
      message:
        "Scenario calls tool '#{called}' but declares no 'capability tool.use(#{called})' " <>
          "envelope" <> Effects.via(call.via),
      location: Analyzer.location_from_meta(missing.level.meta, env.file),
      fix_hint: "Declare a tool envelope and control the effects '#{called}' exercises",
      fix_code: "capability tool.use(#{called}) {\n  -- the effects that this tool uses\n}",
      fix_changes: :rules
    }
  end

  defp undeclared_error(%{tool: nil, call: %{kind: kind} = call, level: level}, env) do
    {:written, called} = call.target
    word = word(kind)

    without =
      if kind == "model",
        do: "for the built-in test model",
        else: "to let it through with 'skein test --allow-live #{kind}:#{called}'"

    stand_ins =
      for %{kind: ^kind, capability: %{implement: %{}}, target: target} <- parts(level),
          do: "'#{target}'"

    %Error{
      code: "E0028",
      severity: :error,
      message:
        "Scenario calls #{word} '#{called}', but its stand-in is only for " <>
          Enum.join(stand_ins, " and ") <> Effects.via(call.via),
      location: Analyzer.location_from_meta(level.meta, env.file),
      fix_hint:
        "Declare this #{word} in the scenario too, with an 'implement' block, or without " <>
          "one #{without}",
      fix_code: declaration(call, env),
      fix_changes: :rules
    }
  end

  defp undeclared_error(%{tool: tool, call: call} = missing, env) do
    declaration = declaration(call, env)

    %Error{
      code: "E0028",
      severity: :error,
      message:
        "Scenario envelope for tool '#{tool}' is missing '#{declaration}', which the tool " <>
          "uses" <> Effects.via(call.via),
      location: Analyzer.location_from_meta(missing.level.meta, env.file),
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
      Enum.find(env.capabilities, fn capability ->
        parts = parts_of(capability)
        match?([%{target: name}] when name != nil, parts) and for_call?(hd(parts), call)
      end)

    names = if declared, do: Enum.map(declared.params, &text/1)
    Capabilities.declaration(kind, names || target)
  end

  defp declaration(%{kind: "http.out"}, _env), do: ~s|capability http.out("host")|
  defp declaration(%{kind: "model"}, _env), do: ~s|capability model("provider", "model")|
  defp declaration(%{kind: kind}, _env), do: "capability #{kind}"

  # ------------------------------------------------------------------
  # E0052: declared, but in vain
  # ------------------------------------------------------------------

  # Tells the parts that count from those that cannot, each with the reason.
  defp judge(parts, level, context) do
    {counting, idle, _earlier} =
      Enum.reduce(parts, {[], [], []}, fn part, {counting, idle, earlier} ->
        case reason(part, Enum.reverse(earlier), level, context) do
          nil ->
            {[part | counting], idle, [part | earlier]}

          reason ->
            {counting, [%{part: part, reason: reason, level: level} | idle], [part | earlier]}
        end
      end)

    {Enum.reverse(counting), Enum.reverse(idle)}
  end

  defp reason(%{kind: "tool.use", target: nil}, _earlier, _level, _context), do: :names_no_tool

  defp reason(part, earlier, level, context) do
    calls = calls_for(part, level)

    cond do
      other = Enum.find(earlier, &same_calls?(&1, part)) -> {:second, other}
      calls == [] -> {:not_called, calls_elsewhere(part, level, context)}
      only_embeds?(part, calls) -> :embeddings
      true -> nil
    end
  end

  # One for every target answers the calls of all the others of its kind.
  defp same_calls?(%{kind: kind} = part, %{kind: kind} = other) do
    part.target == nil or other.target == nil or
      Effects.same_target?(kind, part.target, other.target)
  end

  defp same_calls?(_part, _other), do: false

  # The runtime asks a stand-in for text. An embedding has a safe default in a test.
  defp only_embeds?(%{kind: "model", capability: %{implement: %{}}}, calls) when is_list(calls),
    do: Enum.all?(calls, &(&1.name == "llm.embed"))

  defp only_embeds?(_part, _calls), do: false

  # Who else in the scenario makes the call: `{:ok, tool}`, or `{:ok, nil}` for the
  # scenario itself.
  defp calls_elsewhere(part, level, context) do
    others = for {tool, calls} when is_list(calls) <- context.everyone, do: {tool, calls}
    others = Enum.reject(others, fn {tool, _calls} -> List.keymember?(level.users, tool, 0) end)
    # A tool is the likely one: its author wrote the stand-in, but outside the envelope
    others = Enum.sort_by(others, fn {tool, _calls} -> tool == nil end)

    Enum.find_value(others, :nobody, fn {tool, calls} ->
      if Enum.any?(calls, &surely_for_call?(part, &1)), do: {:ok, tool}
    end)
  end

  # Only the envelope of a tool holds other capabilities.
  defp misplaced(level) do
    for %AST.Capability{kind: kind} = capability when kind != "tool.use" <- level.declared,
        nested <- capability.nested || [],
        do: %{part: hd(parts_of(nested)), reason: {:inside, capability}, level: level}
  end

  # Whether a declaration that is in vain is the one that is missing here: it has the
  # wrong target, or it is in the wrong place. One mistake is then one error.
  defp explains?(%{part: part, reason: {:not_called, {:ok, tool}}}, missing) do
    (missing.tool == tool and surely_for_call?(part, missing.call)) or
      (missing.call.kind == "tool.use" and missing.call.target == {:written, tool})
  end

  defp explains?(%{part: part, level: level, reason: reason}, missing)
       when reason in [:names_no_tool, {:not_called, :nobody}],
       do: missing.level == level and missing.call.kind == part.kind

  defp explains?(_idle, _missing), do: false

  defp idle_error(%{part: part, reason: reason, level: level} = idle, context) do
    {message, hint} = in_words(idle)
    meta = if part.node, do: part.node.meta, else: part.capability.meta
    {fix_code, span, edit_kind} = right_target(part, reason, level, context.env)

    %Error{
      code: "E0052",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, context.env.file),
      fix_hint: hint,
      fix_code: fix_code,
      span: span,
      edit_kind: edit_kind,
      # For that reason only the 'implement' block has to go, and that is code
      fix_changes: if(reason != :embeddings, do: :rules)
    }
  end

  defp in_words(%{part: part, reason: :names_no_tool, level: level}) do
    tool = part |> missing_targets(level) |> List.first("T")

    {"This 'capability tool.use' names no tool, so it has no effect",
     "Write whose envelope it is: capability tool.use(#{tool}) { ... }"}
  end

  defp in_words(%{part: part, reason: {:second, other}}) do
    hint =
      if part.kind == "tool.use",
        do: "Write one envelope for the tool",
        else: "Keep one of the two" <> own_target(part.kind)

    {"#{subject(part)} has no effect: the one on line #{other.capability.meta.line} is for the same calls",
     hint}
  end

  defp in_words(%{part: part, reason: :embeddings}) do
    {"#{subject(part)} has no effect: only 'llm.embed' uses this model, and it does not ask a stand-in",
     "Remove the 'implement' block. In a test, 'llm.embed' answers with a fixed vector for each text"}
  end

  defp in_words(%{part: part, reason: {:inside, outer}}) do
    {"'capability #{part.kind}' has no effect inside 'capability #{outer.kind}'",
     "Only 'capability tool.use(T) { ... }' holds other capabilities. " <>
       "Write this one next to 'capability #{outer.kind}'"}
  end

  defp in_words(%{part: part, reason: {:not_called, maker}, level: level}) do
    hint =
      case {maker, missing_targets(part, level)} do
        {{:ok, nil}, _missing} ->
          "The scenario makes that call itself. Move this out of the envelope, " <>
            "directly into the scenario"

        {{:ok, tool}, _missing} ->
          "Tool '#{tool}' makes that call. Move this into 'capability tool.use(#{tool}) { ... }'"

        {:nobody, []} ->
          "Remove it, or add the call that it was written for"

        {:nobody, missing} ->
          "Write the #{word(part.kind)} that is called: #{Enum.map_join(missing, ", ", &"'#{&1}'")}"
      end

    {"#{subject(part)} has no effect: #{users(level)} #{no_call(part)}", hint}
  end

  defp subject(%{kind: "tool.use", target: tool}), do: "The envelope of tool '#{tool}'"
  defp subject(%{capability: %{implement: %{}}} = part), do: "The stand-in for #{what(part)}"
  defp subject(%{target: nil} = part), do: "'capability #{part.kind}'"

  defp subject(%{kind: "model", capability: %{params: params}}),
    do: "'#{Capabilities.declaration("model", Enum.map(params, &text/1))}'"

  defp subject(part), do: "'#{Capabilities.declaration(part.kind, part.target)}'"

  defp what(%{target: nil, kind: kind}), do: "'#{kind}'"
  defp what(%{target: target, kind: kind}), do: "#{word(kind)} '#{target}'"

  defp users(%{users: [{nil, _calls}]}), do: "the scenario makes"
  defp users(%{users: [{tool, _calls}]}), do: "tool '#{tool}' makes"

  defp users(%{users: users}),
    do: "tools #{Enum.map_join(users, " and ", fn {tool, _calls} -> "'#{tool}'" end)} make"

  defp no_call(%{target: target, kind: kind} = part) do
    if target && word(kind), do: "no call to #{what(part)}", else: "no '#{kind}' call"
  end

  defp word("tool.use"), do: "tool"
  defp word("store.table"), do: "table"
  defp word(kind), do: Effects.target_word(kind)

  defp own_target(kind) do
    if word = word(kind), do: ", or give each its own #{word}", else: ""
  end

  # The targets that a level calls and has no declaration for.
  defp missing_targets(part, level) do
    parts = parts(level)

    for {_tool, calls} when is_list(calls) <- level.users,
        calls = Enum.filter(calls, &(&1.kind == part.kind)),
        %{target: {:written, target}} = call <- Enum.uniq_by(calls, &comparable/1),
        not Enum.any?(parts, &for_call?(&1, call)),
        uniq: true,
        do: target
  end

  # The edit that writes the target that was meant, when only one can be.
  defp right_target(part, reason, level, env)
       when reason in [:names_no_tool, {:not_called, :nobody}] do
    case {missing_targets(part, level), part} do
      {[target], %{node: nil, kind: "tool.use"}} ->
        {"(#{target})", part.capability.kind_span, :insert_after}

      {[target], %{node: %{} = node}} ->
        span = Analyzer.span_of_text(node.meta, in_source(part.kind, part.target), env)
        {in_source(part.kind, target), span, if(span, do: :replace)}

      _ ->
        {nil, nil, nil}
    end
  end

  defp right_target(_part, _reason, _level, _env), do: {nil, nil, nil}

  defp in_source("tool.use", tool), do: tool
  defp in_source(_kind, target), do: Capabilities.quoted(target)
end
