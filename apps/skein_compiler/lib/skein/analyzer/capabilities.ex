defmodule Skein.Analyzer.Capabilities do
  @moduledoc """
  The compile-time half of the permission check (Pass 3).

  Every effect call in a module, wherever it is written, needs a declaration
  that covers it:

  - E0012: no declaration of the kind the call needs
  - E0013: the declarations of that kind do not cover the target written in the
    call (a host, model, topic or queue)
  - E0014: the same for a tool name
  - E0044: a declaration of a kind that does not exist, and E0048: one limited
    to a target that no call can ever name, or with a parameter that is not a
    fixed text or is one too many (all are checked before all other passes, see
    `resolve_declarations/1`)

  It also rejects declarations that are wrong in themselves: E0015 (two tools
  with one short name), E0017 (two labels for one scoped kind) and E0043 (a
  `store.table` without a usable record type, or a table with two of them).

  The target rules are the runtime's (`Skein.Runtime.Capability` and the check
  in each effect module). A call the runtime would let through is never
  rejected here, and a target only the running program knows is left to it.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.EffectABI
  alias Skein.Error

  @kinds EffectABI.capability_kinds()

  # namespace => the kind its calls need, for people who declare `llm` or
  # `store` after the calls they want to make.
  @namespace_kinds EffectABI.effect_namespaces()
                   |> Map.reject(fn {_namespace, kind} -> is_nil(kind) end)
                   |> Map.put("store", "store.table")

  # ------------------------------------------------------------------
  # Declarations that say nothing Skein can use
  # ------------------------------------------------------------------

  @doc """
  Every capability declaration in the program is of a kind that exists (E0044)
  and limited to something a call can name (E0048), in the module, in its agents
  and in scenario envelopes. A store table has the same record type everywhere
  (E0043).

  Returns the errors, and the program with each mistake replaced by what its error
  suggests. The other checks work on that program, so one mistake is one error.
  Otherwise they would also report the capability as missing and offer to add a
  second declaration, which can allow far more than the first. A target for which
  there is no suggestion counts as any target, for the same reason.
  """
  @spec resolve_declarations(program) :: {program, [Error.t()]}
        when program: AST.Module.t() | AST.Agent.t()
  def resolve_declarations(program) do
    kind_errors =
      for declaration <- declarations_in(program),
          not known_kind?(declaration.kind),
          do: unknown_kind_error(declaration)

    program = as_intended(program, &intended_kind/1)

    number_errors =
      for declaration <- declarations_in(program),
          error = too_many_parameters_error(declaration),
          do: error

    program = as_intended(program, &with_used_parameters/1)

    parameter_errors =
      for declaration <- declarations_in(program),
          parameter <- declaration.params,
          error = parameter_error(declaration, parameter),
          do: error

    {as_intended(program, &intended_targets/1),
     kind_errors ++
       number_errors ++ parameter_errors ++ second_record_type_errors(program)}
  end

  defp declarations_in(program),
    do: for(%AST.Capability{} = declaration <- AST.walk(program), do: declaration)

  # Changes every capability of the program with this function.
  defp as_intended(%AST.Module{declarations: declarations} = module, change),
    do: %{module | declarations: Enum.map(declarations, &as_intended(&1, change))}

  defp as_intended(%AST.Capability{nested: nested} = capability, change),
    do: change.(%{capability | nested: Enum.map(nested || [], &as_intended(&1, change))})

  # An agent or a scenario
  defp as_intended(%{capabilities: capabilities} = declaration, change),
    do: %{declaration | capabilities: Enum.map(capabilities, &as_intended(&1, change))}

  # Any other declaration has no capabilities of its own
  defp as_intended(declaration, _change), do: declaration

  # ------------------------------------------------------------------
  # Capability kinds
  # ------------------------------------------------------------------

  defp intended_kind(%AST.Capability{kind: kind, params: params} = capability) do
    case if(known_kind?(kind), do: kind, else: suggest_kind(kind)) do
      nil -> capability
      # The parser reads parameters as tool names only after a correct `tool.use`
      "tool.use" -> %{capability | kind: "tool.use", params: Enum.map(params, &AST.to_tool_ref/1)}
      intended -> %{capability | kind: intended}
    end
  end

  @doc "Whether Skein has a capability of this kind."
  @spec known_kind?(String.t()) :: boolean()
  def known_kind?(kind), do: kind in @kinds

  defp suggest_kind(kind) do
    [head | _] = String.split(kind, ".")

    @namespace_kinds[kind] || similar_kind(kind) || @namespace_kinds[head]
  end

  defp similar_kind(kind) do
    closest = Enum.max_by(@kinds, &String.jaro_distance(&1, kind))
    if String.jaro_distance(kind, closest) > 0.75, do: closest
  end

  defp unknown_kind_error(%AST.Capability{kind: kind} = declaration) do
    suggestion = suggest_kind(kind)
    span = if suggestion, do: declaration.kind_span

    {message, fix_hint} =
      if suggestion do
        {"Unknown capability '#{kind}'. Did you mean '#{suggestion}'?",
         "Write '#{suggestion}', or another of: #{Enum.join(@kinds, ", ")}"}
      else
        {"Unknown capability '#{kind}'", "The capabilities are: #{Enum.join(@kinds, ", ")}"}
      end

    %Error{
      code: "E0044",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(declaration.meta, "unknown"),
      fix_hint: fix_hint,
      fix_code: suggestion,
      span: span,
      edit_kind: if(span, do: :replace),
      fix_changes: :rules
    }
  end

  # ------------------------------------------------------------------
  # How many parameters a declaration can have
  # ------------------------------------------------------------------

  @one_label {1,
              "All calls of a module or an agent use one label, so keep the one that they " <>
                "should use. An agent in the module can declare another one for itself"}

  # kind => the most parameters that it can use, and what to do about one more. The other
  # kinds take any number: each parameter is one more target that is allowed, or a note for
  # the reader, such as the path of `http.in`.
  @most_parameters %{
    "uuid" => {0, "Write it alone: capability uuid"},
    "instant" => {0, "Write it alone: capability instant"},
    "memory.kv" => @one_label,
    "event.log" => @one_label,
    "process.spawn" => @one_label,
    "timer" => @one_label,
    "model" => {2, "Write one declaration for each model: the provider, then the model"},
    "store.table" =>
      {2, "Write one declaration for each table: its name, then the type of its records"}
  }

  # nil if the declaration uses all its parameters.
  defp too_many_parameters_error(%AST.Capability{kind: kind, params: params} = declaration) do
    with {most, fix_hint} <- @most_parameters[kind],
         [first_unused | _] <- Enum.drop(params, most) do
      # Only without parameters is it clear what is left
      fix_code = if most == 0, do: "capability #{kind}"

      %Error{
        code: "E0048",
        severity: :error,
        message:
          "Capability '#{kind}' takes " <>
            Enum.at(["no parameter", "at most one parameter", "at most two parameters"], most) <>
            ", got #{length(params)}",
        location: Analyzer.location_from_meta(first_unused.meta, "unknown"),
        fix_hint: fix_hint,
        fix_code: fix_code,
        span: if(fix_code, do: declaration.span),
        edit_kind: if(fix_code, do: :replace),
        fix_changes: :rules
      }
    else
      _ -> nil
    end
  end

  defp with_used_parameters(%AST.Capability{kind: kind, params: params} = declaration) do
    case @most_parameters[kind] do
      {most, _fix_hint} -> %{declaration | params: Enum.take(params, most)}
      nil -> declaration
    end
  end

  # ------------------------------------------------------------------
  # What a declaration is limited to
  # ------------------------------------------------------------------

  # The parameters that name a target. The first of two for a model is its provider.
  defp limited_to(%AST.Capability{kind: "model", params: [_provider, model | _]}), do: [model]

  defp limited_to(%AST.Capability{kind: kind, params: params}),
    do: if(Effects.target_word(kind), do: params, else: [])

  defp parameter_error(%AST.Capability{kind: kind} = declaration, parameter) do
    if parameter in limited_to(declaration),
      do: target_error(kind, parameter),
      else: name_error(kind, parameter)
  end

  # The parameters that are not a target: a tool, a label such as the namespace of
  # `memory.kv`, or a note such as the path of `http.in`. Without a fixed text, nothing
  # would be left of them in the compiled program. nil for a good one, and for those of
  # `store.table`, which get E0043.
  defp name_error("store.table", _parameter), do: nil

  defp name_error("tool.use", parameter) do
    if Analyzer.extract_tool_name_from_param(parameter) == nil do
      %Error{
        code: "E0048",
        severity: :error,
        message: "The parameter of capability 'tool.use' has to be the name of a tool",
        location: Analyzer.location_from_meta(parameter.meta, "unknown"),
        fix_hint: "Write the name as it is, without quotes: capability tool.use(Shop.Price)",
        fix_changes: :rules
      }
    end
  end

  defp name_error(kind, parameter) do
    text = fixed_text(parameter)

    # The runtime refuses every call to a namespace without a name
    if known_kind?(kind) and (is_nil(text) or {kind, text} == {"memory.kv", ""}) do
      %Error{
        code: "E0048",
        severity: :error,
        message:
          "A parameter of capability '#{kind}' has to be a fixed text" <>
            if(text, do: " that is not empty", else: ""),
        location: Analyzer.location_from_meta(parameter.meta, "unknown"),
        fix_hint: "Write the text between quotes, without '${...}', or leave the parameter out",
        fix_changes: :rules
      }
    end
  end

  # nil for a target that some call can name.
  defp target_error(kind, target) do
    word = Effects.target_word(kind)
    text = fixed_text(target)
    host = host_in(text)

    {message, hint} =
      cond do
        is_nil(text) ->
          {"Capability '#{kind}' does not give the #{word} as a fixed text, so it allows no call",
           "Write the #{word} between quotes: #{declaration(kind, word)}"}

        kind != "http.out" or host?(text) ->
          {nil, nil}

        host ->
          {not_a_host(text), ~s|Write the host alone, "#{host}": it covers every path and port|}

        text =~ "*" ->
          {not_a_host(text), "There are no patterns: declare each host by its whole name"}

        text =~ ~r/[^\x00-\x7F]/ ->
          {not_a_host(text),
           "Write an international name in its xn-- form, like \"xn--bcher-kva.example\""}

        true ->
          {not_a_host(text), ~s|Write the name of a host, like "api.example.com"|}
      end

    # Replaces the text with its quotes, which is as long as it looks when nothing
    # in it is escaped.
    span =
      if host && not (text =~ ~r/["\\$[:cntrl:]]/),
        do: Analyzer.span_from_meta(target.meta, ~s|"#{text}"|)

    if message do
      %Error{
        code: "E0048",
        severity: :error,
        message: message,
        location: Analyzer.location_from_meta(target.meta, "unknown"),
        fix_hint: hint,
        fix_code: if(host, do: ~s|"#{host}"|),
        span: span,
        edit_kind: if(span, do: :replace),
        fix_changes: :rules
      }
    end
  end

  defp not_a_host(text), do: "'#{text}' is not a host, so this capability allows no call"

  defp fixed_text(%AST.StringLit{segments: []}), do: ""
  defp fixed_text(%AST.StringLit{segments: [{:literal, text}]}), do: text
  defp fixed_text(_not_known_until_run_time), do: nil

  # A call goes to the host that its URL names, so this is what a URL can have there.
  # An IPv6 address has nothing after it, such as `%eth0`.
  defp host?(text) do
    text =~ ~r/\A[a-z0-9_-]+(\.[a-z0-9_-]+)*\.?\z/i or
      (not (text =~ "%") and
         match?({:ok, _}, text |> String.to_charlist() |> :inet.parse_ipv6strict_address()))
  end

  # The host that was meant: the text itself, or the host of a URL, also of one that
  # lacks its start. nil when that is not clear.
  defp host_in(nil), do: nil

  defp host_in(text) do
    text = String.trim(text)
    if host?(text), do: text, else: host_in_url(text)
  end

  defp host_in_url(text) do
    url = URI.parse(if text =~ "//", do: text, else: "https://" <> text)

    # Without its brackets, an IPv6 address would be cut at the first colon
    if url.host && url.authority =~ ~r/\A(.*@)?(\[.*\]|[^:]*)(:\d*)?\z/ && host?(url.host) &&
         url.host not in ["http", "https"],
       do: url.host
  end

  defp intended_targets(%AST.Capability{kind: kind, params: params} = capability) do
    intended =
      for target <- limited_to(capability),
          do: if(kind == "http.out", do: host_in(fixed_text(target)), else: fixed_text(target))

    cond do
      nil in intended or (kind == "tool.use" and Enum.any?(params, &name_error(kind, &1))) ->
        %{capability | params: []}

      kind != "http.out" ->
        capability

      true ->
        %{
          capability
          | params: Enum.zip_with(params, intended, &%{&1 | segments: [{:literal, &2}]})
        }
    end
  end

  @doc """
  The store tables that a module and its agents declare, each as `{name, type, meta}`.
  """
  @spec store_tables(AST.Module.t() | AST.Agent.t()) :: [{String.t(), String.t(), map()}]
  def store_tables(program) do
    for %AST.Capability{
          kind: "store.table",
          params: [%AST.StringLit{segments: [literal: table]}, %AST.Identifier{name: type}],
          meta: meta
        } <- declarations_in(program),
        do: {table, type, meta}
  end

  # A table holds records of one type. All agents of a program share its tables, so the
  # declarations of a module and of all its agents are compared.
  # `Skein.Analyzer.Project` compares those of the files of a project.
  defp second_record_type_errors(program) do
    tables = store_tables(program)

    for {table, type, meta} <- tables,
        {^table, first_type, first_meta} = List.keyfind(tables, table, 0),
        type != first_type do
      %Error{
        code: "E0043",
        severity: :error,
        message:
          "Store table \"#{table}\" is declared with two record types, '#{first_type}' on " <>
            "line #{first_meta.line} and '#{type}' here",
        location: Analyzer.location_from_meta(meta, "unknown"),
        fix_hint:
          "Write the same type in both declarations, or give one of the tables another name",
        fix_changes: :rules
      }
    end
  end

  # ------------------------------------------------------------------
  # Pass 3: Capability checking
  # ------------------------------------------------------------------

  @doc """
  Pass 3: verify every effect call in the declarations against the declared
  capabilities, plus the declaration checks (E0012-E0015/E0017/E0043).
  """
  @spec check_capabilities([struct()], map()) :: [Error.t()]
  def check_capabilities(declarations, env) do
    check_duplicate_tool_short_names(env) ++
      check_duplicate_scoped_capabilities(env) ++
      check_store_table_declarations(env) ++
      check_effect_calls(declarations, env)
  end

  defp check_effect_calls(declarations, env) do
    for declaration <- declarations,
        code <- checked_here(declaration),
        effect <- Effects.effects(code),
        error <- check_effect(effect, env),
        do: error
  end

  # All of a declaration is checked, except for the parts another pass owns.
  # A nested agent has capabilities of its own and gets its own run of this
  # pass. A scenario's `implement` providers (E0029) and the options of a
  # supervisor's children (E0020) may not call any effect, so asking for a
  # capability there would be the wrong advice.
  defp checked_here(%AST.Agent{}), do: []
  defp checked_here(%AST.Supervisor{}), do: []
  defp checked_here(%AST.Scenario{} = scenario), do: [%{scenario | capabilities: []}]
  defp checked_here(declaration), do: [declaration]

  # No capability required (e.g. trace)
  defp check_effect(%{capability: nil}, _env), do: []

  defp check_effect(%{capability: "store.table", table: table, meta: meta}, env),
    do: check_store_capability(table, meta, env)

  defp check_effect(%{name: name, args: [first | _]} = effect, env)
       when name in ["tool.call", "tool.schema"] do
    case Analyzer.extract_tool_name_from_expr(first) do
      nil -> check_kind_declared(effect, env)
      tool_name -> check_tool_capability(tool_name, effect.meta, env)
    end
  end

  defp check_effect(effect, env) do
    with [] <- impossible_host_errors(effect, env),
         [] <- check_kind_declared(effect, env),
         do: check_target(effect, env)
  end

  defp check_kind_declared(%{capability: capability} = effect, env) do
    if declarations_of(capability, env) != [] do
      []
    else
      {declaration, to_fill_in} = needed_declaration(effect)
      span = if to_fill_in, do: nil, else: Analyzer.capability_insertion_span(env)

      [
        %Error{
          code: "E0012",
          severity: :error,
          message:
            "Capability '#{capability}' required but not declared. " <>
              "Effect calls to '#{effect.namespace}' require this capability.",
          location: Analyzer.location_from_meta(effect.meta, env.file),
          fix_hint: add_declaration_hint(declaration, to_fill_in),
          fix_code: declaration,
          span: span,
          edit_kind: if(span, do: :insert_line),
          fix_changes: :rules
        }
      ]
    end
  end

  # The declaration a call needs and nothing wider, with what a person still has
  # to fill in, if anything. A kind that limits its target allows every target in
  # its short form (`capability http.out`), so that form is never the answer: if
  # the call does not show its target, only a person knows what to allow.
  defp needed_declaration(%{capability: "tool.use"}),
    do: {"capability tool.use(ToolName)", "the tool"}

  defp needed_declaration(%{capability: capability} = effect) do
    case {Effects.target_word(capability), Effects.written_target(effect)} do
      {nil, _target} -> {"capability #{capability}", nil}
      {_word, {:written, target}} -> {declaration(capability, target), nil}
      {word, _not_shown} -> {declaration(capability, word), "the #{word}"}
    end
  end

  defp add_declaration_hint(declaration, nil),
    do: "Add a capability declaration to the module: #{declaration}"

  defp add_declaration_hint(declaration, to_fill_in),
    do: "Add a capability declaration to the module, with #{to_fill_in} filled in: #{declaration}"

  # ------------------------------------------------------------------
  # Targets: which host, model, topic or queue
  # ------------------------------------------------------------------

  defp check_target(%{capability: capability} = effect, env) do
    case {allowed_targets(capability, env), Effects.written_target(effect)} do
      {:any, _target} -> []
      {_allowed, :unknown} -> []
      {allowed, {:written, target}} -> undeclared_target_errors(effect, target, allowed, env)
    end
  end

  defp undeclared_target_errors(%{capability: capability} = effect, target, allowed, env) do
    if Enum.any?(allowed, &Effects.same_target?(capability, target, &1)) do
      []
    else
      declaration = declaration(capability, target)
      span = Analyzer.capability_insertion_span(env)

      [
        %Error{
          code: "E0013",
          severity: :error,
          message:
            "'#{effect.name}' may not use #{Effects.target_word(capability)} '#{target}': " <>
              "no '#{capability}' capability declares it. Declared: #{list_targets(allowed)}.",
          location: target_location(effect, env),
          fix_hint: declared_or_declare(Effects.target_word(capability), declaration),
          fix_code: declaration,
          span: span,
          edit_kind: if(span, do: :insert_line),
          fix_changes: :rules
        }
      ]
    end
  end

  # No declaration can name the host of this URL (E0048), and the runtime refuses it. So
  # the mistake is in the URL, and not in what the program declares.
  defp impossible_host_errors(%{capability: "http.out"} = effect, env) do
    case Effects.written_target(effect) do
      :no_host ->
        [
          impossible_host_error(
            effect,
            "has no host",
            "Write the whole URL, starting with https:// and the host",
            env
          )
        ]

      {:written, host} ->
        if host?(host),
          do: [],
          else: [
            impossible_host_error(
              effect,
              "has the host '#{host}', which cannot be requested",
              "A host has the letters a to z, digits, '-', '_' and dots. Write an international " <>
                "name in its xn-- form, like \"xn--bcher-kva.example\", and no % escapes",
              env
            )
          ]

      :unknown ->
        []
    end
  end

  defp impossible_host_errors(_effect, _env), do: []

  defp impossible_host_error(effect, what, hint, env) do
    %Error{
      code: "E0013",
      severity: :error,
      message:
        "'#{effect.name}' is called with a URL that #{what}, so no 'http.out' capability can " <>
          "allow it",
      location: target_location(effect, env),
      fix_hint: hint
    }
  end

  defp target_location(%{args: [%{meta: meta} | _]}, env),
    do: Analyzer.location_from_meta(meta, env.file)

  defp list_targets(allowed), do: Enum.map_join(allowed, ", ", &"'#{&1}'")

  # Leads with the repair of the code. The declaration is for a target that was
  # meant all along.
  defp declared_or_declare(word, declaration) do
    "Use a declared #{word}, or, if this one is meant to be allowed, declare it: #{declaration}"
  end

  @doc "The declaration of a capability of this kind for a target, or for several names."
  @spec declaration(String.t(), String.t() | [String.t()]) :: String.t()
  def declaration(capability, names) do
    "capability #{capability}(#{names |> List.wrap() |> Enum.map_join(", ", &quoted/1)})"
  end

  @doc "A text as it is written in Skein source, with its quotes."
  @spec quoted(String.t()) :: String.t()
  def quoted(text), do: ~s|"#{String.replace(text, ["\\", "\"", "$"], &("\\" <> &1))}"|

  # What the declarations of a kind allow, read the way the runtime reads them:
  # one with no parameters allows any target, and `model` names its model last.
  defp allowed_targets(capability, env) do
    params =
      for declaration <- declarations_of(capability, env),
          do: Enum.map(declaration.params, &AST.capability_param_to_string/1)

    cond do
      [] in params -> :any
      capability == "model" -> Enum.map(params, &allowed_model/1)
      true -> List.flatten(params)
    end
  end

  defp allowed_model([model]), do: model
  defp allowed_model([_provider, model | _]), do: model

  defp declarations_of(capability, env),
    do: Enum.filter(env.capabilities, &(&1.kind == capability))

  # ------------------------------------------------------------------
  # Store capability checking
  # ------------------------------------------------------------------

  defp check_store_capability(table_name, meta, env) do
    has_capability =
      Enum.any?(declarations_of("store.table", env), fn %AST.Capability{params: params} ->
        Enum.any?(params, fn
          %AST.StringLit{segments: [{:literal, name}]} -> name == table_name
          _ -> false
        end)
      end)

    if has_capability do
      []
    else
      # The call names the table, but only a person knows what it stores.
      declaration = "capability store.table(\"#{table_name}\", RecordType)"

      [
        %Error{
          code: "E0012",
          severity: :error,
          message:
            "Capability 'store.table(\"#{table_name}\")' required but not declared. " <>
              "Store operations on '#{table_name}' require this capability.",
          location: Analyzer.location_from_meta(meta, env.file),
          fix_hint: add_declaration_hint(declaration, "the type of its records"),
          fix_code: declaration,
          fix_changes: :rules
        }
      ]
    end
  end

  defp tool_short_name(name) do
    case String.split(name, ".") do
      [short] -> short
      parts -> List.last(parts)
    end
  end

  defp collect_declared_tool_names(env) do
    "tool.use"
    |> declarations_of(env)
    |> Enum.flat_map(fn %AST.Capability{params: params} ->
      params
      |> Enum.map(&Analyzer.extract_tool_name_from_param/1)
      |> Enum.reject(&is_nil/1)
    end)
  end

  defp check_tool_capability(tool_name, meta, env) do
    declared_names = collect_declared_tool_names(env)

    span = Analyzer.capability_insertion_span(env)

    cond do
      # As for every other kind, a declaration that names nothing allows any
      Enum.any?(declarations_of("tool.use", env), &(&1.params == [])) ->
        []

      declared_names == [] ->
        [
          %Error{
            code: "E0012",
            severity: :error,
            message:
              "Capability 'tool.use' required but not declared. " <>
                "Effect calls to 'tool' require this capability.",
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint:
              "Add a capability declaration to the module: capability tool.use(#{tool_name})",
            fix_code: "capability tool.use(#{tool_name})",
            span: span,
            edit_kind: if(span, do: :insert_line),
            fix_changes: :rules
          }
        ]

      tool_name in declared_names ->
        []

      true ->
        [
          %Error{
            code: "E0014",
            severity: :error,
            message:
              "Tool '#{tool_name}' is not declared in any capability tool.use. " <>
                "Declared tools: #{Enum.join(declared_names, ", ")}.",
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint: declared_or_declare("tool", "capability tool.use(#{tool_name})"),
            fix_code: "capability tool.use(#{tool_name})",
            span: span,
            edit_kind: if(span, do: :insert_line),
            fix_changes: :rules
          }
        ]
    end
  end

  defp check_duplicate_tool_short_names(env) do
    declared_names = collect_declared_tool_names(env)

    declared_names
    |> Enum.group_by(&tool_short_name/1)
    |> Enum.flat_map(fn {short_name, full_names} ->
      if length(full_names) > 1 do
        cap_meta =
          env.capabilities
          |> Enum.filter(&match?(%AST.Capability{kind: "tool.use"}, &1))
          |> List.first()
          |> then(fn
            %AST.Capability{meta: meta} -> meta
            _ -> %{line: 1, col: 1, file: env.file}
          end)

        [
          %Error{
            code: "E0015",
            severity: :error,
            message:
              "Duplicate short tool name '#{short_name}'. " <>
                "The following tools share the same short name: #{Enum.join(full_names, ", ")}. " <>
                "Tool names must be unique within a module.",
            location: Analyzer.location_from_meta(cap_meta, env.file),
            fix_hint: "Rename one of the tools to avoid the naming conflict",
            fix_changes: :rules
          }
        ]
      else
        []
      end
    end)
  end

  # Kinds whose parameter is a label: a memory namespace, an event stream, a process
  # pool or a timer group. The code generator puts the label into every call (spec
  # §3.2), so there can only be one in a module or an agent.
  @scoped_capability_kinds ["memory.kv", "event.log", "process.spawn", "timer"]

  # Typed store tables (E0043): a `capability store.table(...)` names the table and a
  # type with exactly one `@primary` field, which is the key. A nested agent checks its
  # own.
  defp check_store_table_declarations(env) do
    env
    |> Map.get(:own_capabilities, env.capabilities)
    |> Enum.filter(&match?(%AST.Capability{kind: "store.table"}, &1))
    |> Enum.flat_map(&store_table_declaration_errors(&1, env))
  end

  defp store_table_declaration_errors(%AST.Capability{params: params, meta: meta}, env) do
    case params do
      [%AST.StringLit{segments: [literal: table]}, %AST.Identifier{name: type_name}] ->
        case Map.get(env.types, type_name) do
          %AST.TypeDecl{} = decl ->
            primary_count =
              Enum.count(decl.fields, fn %AST.Field{annotations: annotations} ->
                Enum.any?(annotations || [], &match?(%AST.Annotation{name: "primary"}, &1))
              end)

            if primary_count == 1 do
              []
            else
              [
                store_table_error(
                  "Record type '#{type_name}' for store table \"#{table}\" must have exactly one @primary field, found #{primary_count}",
                  "Annotate the primary-key field: id: Uuid @primary",
                  meta,
                  env
                )
              ]
            end

          nil ->
            error =
              store_table_error(
                "Record type '#{type_name}' for store table \"#{table}\" is not a declared type",
                "Declare the record type this table stores",
                meta,
                env
              )

            fix_code = "type #{type_name} { id: Uuid @primary }"
            [%{error | fix_code: fix_code, fix_changes: :code}]

          # The name is taken by an enum or by the language, so do not propose to declare it
          _ ->
            error =
              store_table_error(
                "'#{type_name}' is not a record type, so store table \"#{table}\" cannot keep it",
                "Name a type that the program declares, with one '@primary' field",
                meta,
                env
              )

            [%{error | fix_changes: :rules}]
        end

      [%AST.StringLit{segments: [literal: table]} | _] ->
        declaration = "capability store.table(\"#{table}\", RecordType)"

        error =
          store_table_error(
            "capability store.table(\"#{table}\") must also name the table's record type (store tables are typed)",
            "Add the record type: #{declaration}",
            meta,
            env
          )

        [%{error | fix_code: declaration, fix_changes: :rules}]

      _ ->
        declaration = "capability store.table(\"table_name\", RecordType)"

        error =
          store_table_error(
            "capability store.table requires a table name string and a record type",
            "Declare as: #{declaration}",
            meta,
            env
          )

        [%{error | fix_code: declaration, fix_changes: :rules}]
    end
  end

  defp store_table_error(message, fix_hint, meta, env) do
    %Error{
      code: "E0043",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: fix_hint
    }
  end

  defp check_duplicate_scoped_capabilities(env) do
    # The env of a nested agent has the capabilities of the module too, and a label of
    # the agent takes the place of the module's. So only the agent's own count here.
    env
    |> Map.get(:own_capabilities, env.capabilities)
    |> Enum.filter(fn %AST.Capability{kind: kind} -> kind in @scoped_capability_kinds end)
    |> Enum.group_by(fn %AST.Capability{kind: kind} -> kind end)
    |> Enum.flat_map(fn
      {_kind, [_single]} ->
        []

      {kind, [first | rest]} ->
        first_label = scoped_capability_label(first)

        Enum.map(rest, fn cap ->
          %Error{
            code: "E0017",
            severity: :error,
            message:
              "Duplicate '#{kind}' capability: #{scoped_capability_label(cap)}. " <>
                "This module already declares #{kind}(#{inspect(first_label)}) — " <>
                "the parameter names the scope label for every #{kind} call, " <>
                "so at most one #{kind} capability is allowed per module or agent.",
            location: Analyzer.location_from_meta(cap.meta, env.file),
            fix_hint:
              "Remove this declaration or merge its uses into " <>
                "#{kind}(#{inspect(first_label)})",
            fix_changes: :rules
          }
        end)
    end)
  end

  defp scoped_capability_label(%AST.Capability{params: []}), do: ""

  defp scoped_capability_label(%AST.Capability{params: [param | _]}) do
    case param do
      %AST.StringLit{segments: [{:literal, text}]} -> text
      %AST.StringLit{segments: []} -> ""
      %AST.Identifier{name: name} -> name
      _ -> ""
    end
  end
end
