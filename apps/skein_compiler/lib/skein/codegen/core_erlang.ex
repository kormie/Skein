defmodule Skein.CodeGen.CoreErlang do
  @moduledoc """
  Code generator: Skein AST -> Core Erlang -> BEAM bytecode.

  Uses the `:cerl` module to build Core Erlang AST nodes programmatically,
  then calls `:compile.forms/2` to produce `.beam` bytecode.

  ## Variable Naming

  Skein uses snake_case identifiers. Core Erlang requires capitalized variable
  names. We convert by capitalizing the first letter and each letter after an
  underscore, then removing underscores: `my_var` -> `MyVar`.

  ## String Interpolation

  String interpolation compiles to `erlang:iolist_to_binary/1` over a list
  of binary segments.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error
  alias Skein.CodeGen.SchemaGen
  alias Skein.CodeGen.Variant

  # Marker thrown by `expr?` on Err and caught at the enclosing user-body
  # boundary (#290). Namespaced so no user value can collide with it.
  @propagate_tag :"$skein_propagate"

  # Known effect namespaces and their runtime modules — derived from the
  # authoritative effect-ABI registry (C1/#296). Namespaces with dedicated
  # codegen handlers below (memory/llm/tool) are absent by construction.
  @effect_runtime_modules Skein.EffectABI.generic_runtime_modules()

  # Scoped capability labels (spec §3.2): for these namespaces the declared
  # capability parameter names a scope label (pool/group/stream) that is
  # threaded into every generated runtime call as the first argument,
  # mirroring the memory.kv namespace threading. Registry-derived (C1/#296).
  @scoped_effect_capability_kinds Skein.EffectABI.scoped_label_capability_kinds()

  # Standard library module mapping: Skein module name -> Elixir runtime module
  @stdlib_modules %{
    "String" => :"Elixir.Skein.Runtime.Stdlib.String",
    "Int" => :"Elixir.Skein.Runtime.Stdlib.Int",
    "Float" => :"Elixir.Skein.Runtime.Stdlib.Float",
    "List" => :"Elixir.Skein.Runtime.Stdlib.List",
    "Map" => :"Elixir.Skein.Runtime.Stdlib.Map",
    "Set" => :"Elixir.Skein.Runtime.Stdlib.Set",
    "Option" => :"Elixir.Skein.Runtime.Stdlib.Option",
    "Result" => :"Elixir.Skein.Runtime.Stdlib.Result",
    "Uuid" => :"Elixir.Skein.Runtime.Stdlib.Uuid",
    "Instant" => :"Elixir.Skein.Runtime.Stdlib.Instant",
    "Duration" => :"Elixir.Skein.Runtime.Stdlib.Duration"
  }

  @stdlib_module_names Map.keys(@stdlib_modules)

  @spec generate(AST.Module.t() | AST.Agent.t()) ::
          {:ok, [{module(), binary()}]} | {:error, [Error.t()]}
  def generate(%AST.Agent{} = ast) do
    reset_var_counter()

    case generate_agent(ast) do
      {:ok, named_binary} -> {:ok, [named_binary]}
      {:error, _} = error -> error
    end
  end

  def generate(%AST.Module{} = ast) do
    reset_var_counter()
    module_atom = String.to_atom("Elixir.Skein.User.#{ast.name}")

    # Extract capabilities for embedding in the module
    capabilities =
      ast.declarations
      |> Enum.filter(&match?(%AST.Capability{}, &1))

    # Every type in scope, for deriving JSON Schemas.
    type_decls = type_decls(ast.declarations)

    # Collect function declarations
    fns =
      ast.declarations
      |> Enum.filter(&match?(%AST.Fn{}, &1))

    # Build function name -> arity map for local call resolution
    fn_arities =
      fns
      |> Map.new(fn f -> {f.name, length(f.params)} end)

    # Collect handler declarations
    handlers =
      ast.declarations
      |> Enum.filter(&match?(%AST.Handler{}, &1))
      |> Enum.with_index()

    # Collect tool declarations. Each tool keeps its index so implement
    # entry points (__tool_impl_N__/1) line up with __tools__/0 metadata.
    tools =
      ast.declarations
      |> Enum.filter(&match?(%AST.ToolDecl{}, &1))
      |> Enum.with_index()

    # Collect supervisor declarations
    supervisors =
      ast.declarations
      |> Enum.filter(&match?(%AST.Supervisor{}, &1))

    # Collect test declarations (test, scenario, golden)
    tests =
      ast.declarations
      |> Enum.filter(fn
        %AST.Test{} -> true
        %AST.Scenario{} -> true
        %AST.Golden{} -> true
        _ -> false
      end)
      |> Enum.with_index()

    # Build exports and function definitions for regular functions
    fn_exports =
      Enum.map(fns, fn f -> :cerl.c_fname(String.to_atom(f.name), length(f.params)) end)

    fn_defs =
      Enum.map(fns, fn f ->
        fname = :cerl.c_fname(String.to_atom(f.name), length(f.params))
        fun = generate_fn(f, capabilities, fn_arities, type_decls)
        {fname, fun}
      end)

    # Build handler exports and definitions
    handler_exports =
      Enum.map(handlers, fn {_handler, index} ->
        :cerl.c_fname(handler_fn_name(index), 1)
      end)

    handler_defs =
      Enum.map(handlers, fn {handler, index} ->
        fname = :cerl.c_fname(handler_fn_name(index), 1)
        fun = generate_handler_fn(handler, capabilities, fn_arities, type_decls)
        {fname, fun}
      end)

    # Build tool implement entry points (__tool_impl_N__/1) for tools
    # declaring an implement block
    implemented_tools =
      Enum.filter(tools, fn {tool, _index} -> tool.implement != nil end)

    tool_impl_exports =
      Enum.map(implemented_tools, fn {_tool, index} ->
        :cerl.c_fname(tool_impl_fn_name(index), 1)
      end)

    tool_impl_defs =
      Enum.map(implemented_tools, fn {tool, index} ->
        fname = :cerl.c_fname(tool_impl_fn_name(index), 1)
        fun = generate_tool_impl_fn(tool, capabilities, fn_arities, type_decls)
        {fname, fun}
      end)

    # Build test exports and definitions
    test_exports =
      Enum.map(tests, fn {_test, index} ->
        :cerl.c_fname(test_fn_name(index), 0)
      end)

    test_defs =
      Enum.map(tests, fn {test_decl, index} ->
        fname = :cerl.c_fname(test_fn_name(index), 0)
        fun = generate_test_fn(test_decl, capabilities, fn_arities, type_decls)
        {fname, fun}
      end)

    # Add __info__/1 for Elixir module compatibility
    info_fname = :cerl.c_fname(:__info__, 1)
    info_fun = generate_info_fn(module_atom, fns)

    # Add __capabilities__/0 for runtime capability access
    caps_fname = :cerl.c_fname(:__capabilities__, 0)
    caps_fun = generate_capabilities_fn(capabilities)

    # Add __handlers__/0 for handler metadata
    handlers_fname = :cerl.c_fname(:__handlers__, 0)
    handlers_fun = generate_handlers_meta_fn(handlers)

    # Add __tools__/0 for tool metadata
    tools_fname = :cerl.c_fname(:__tools__, 0)
    tools_fun = generate_tools_meta_fn(tools, type_decls)

    # Add __enums__/0, which the runtime uses to write a variant as JSON when
    # its type is not known
    enums_fname = :cerl.c_fname(:__enums__, 0)

    enums_fun =
      generate_enums_fn(ast.declarations |> declared_types() |> Map.values(), type_decls)

    # Add __tests__/0 for test metadata
    tests_fname = :cerl.c_fname(:__tests__, 0)
    tests_fun = generate_tests_meta_fn(tests)

    # Add __supervisors__/0 for supervisor metadata
    supervisors_fname = :cerl.c_fname(:__supervisors__, 0)
    supervisors_fun = generate_supervisors_meta_fn(supervisors)

    all_exports =
      [
        info_fname,
        caps_fname,
        handlers_fname,
        tools_fname,
        enums_fname,
        tests_fname,
        supervisors_fname
        | fn_exports
      ] ++
        handler_exports ++ tool_impl_exports ++ test_exports

    all_defs =
      [
        {info_fname, info_fun},
        {caps_fname, caps_fun},
        {handlers_fname, handlers_fun},
        {tools_fname, tools_fun},
        {enums_fname, enums_fun},
        {tests_fname, tests_fun},
        {supervisors_fname, supervisors_fun}
        | fn_defs
      ] ++ handler_defs ++ tool_impl_defs ++ test_defs

    mod =
      :cerl.c_module(
        :cerl.c_atom(module_atom),
        all_exports,
        [],
        all_defs
      )

    with {:ok, beam_binary} <- compile_core_forms(mod, ast.meta),
         {:ok, agent_modules} <- generate_nested_agents(ast, capabilities, type_decls) do
      {:ok, [{module_atom, beam_binary} | agent_modules]}
    end
  end

  # Every type that a schema can refer to, by name. A user declaration shadows a
  # builtin one.
  defp type_decls(declarations) do
    Analyzer.builtin_type_decls()
    |> Map.merge(Analyzer.builtin_enum_decls())
    |> Map.merge(declared_types(declarations))
  end

  # The types that the module itself brings. A tool error is an enum of its own:
  # `StripeError.from(cause)` builds its one variant.
  defp declared_types(declarations) do
    declared =
      for %module{name: name} = decl <- declarations,
          module in [AST.TypeDecl, AST.EnumDecl],
          into: %{},
          do: {name, decl}

    tool_errors =
      for %AST.ToolDecl{errors: errors} <- declarations, name <- errors || [], into: %{} do
        {name, tool_error_decl(name)}
      end

    Map.merge(tool_errors, declared)
  end

  defp tool_error_decl(name) do
    cause = %AST.Field{
      name: "cause",
      type: %AST.TypeRef{name: "Json", params: [], meta: %{}},
      annotations: [],
      meta: %{}
    }

    variant = %AST.Variant{name: name, fields: [cause], transitions: [], meta: %{}}
    %AST.EnumDecl{name: name, variants: [variant], transitions: [], meta: %{}}
  end

  # Agents nested inside a module compile to their own BEAM modules,
  # namespaced under the parent (Skein.Agent.<Module>.<Agent>). They see
  # the module's type declarations (for llm.json[T] schema resolution)
  # and its capabilities in addition to their own.
  defp generate_nested_agents(
         %AST.Module{name: module_name, declarations: declarations},
         module_capabilities,
         type_decls
       ) do
    # Module-level fns are inherited into each nested agent so an agent
    # phase handler (or helper fn) can call them as local functions
    # (skein-testing #8). They were previously invisible to the agent's
    # codegen, so the call lowered to an unbound variable and crashed
    # core_lint.
    module_fns = Enum.filter(declarations, &match?(%AST.Fn{}, &1))

    declarations
    |> Enum.filter(&match?(%AST.Agent{}, &1))
    |> Enum.reduce_while({:ok, []}, fn agent, {:ok, acc} ->
      reset_var_counter()

      opts = [
        namespace: module_name,
        capabilities: agent.capabilities ++ module_capabilities,
        type_decls: type_decls,
        inherited_fns: module_fns
      ]

      case generate_agent(agent, opts) do
        {:ok, named_binary} -> {:cont, {:ok, acc ++ [named_binary]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp compile_core_forms(mod, meta) do
    case :compile.forms(mod, [:from_core, :binary, :return_errors]) do
      {:ok, _, beam_binary} ->
        {:ok, beam_binary}

      {:ok, _, beam_binary, _warnings} ->
        {:ok, beam_binary}

      {:error, errors, _warnings} ->
        {:error,
         [
           %Error{
             code: "E0001",
             severity: :error,
             message: "Core Erlang compilation failed: #{inspect(errors)}",
             location: %{file: meta.file, line: 1, col: 1}
           }
         ]}
    end
  end

  # ------------------------------------------------------------------
  # Agent generation
  # ------------------------------------------------------------------

  defp generate_agent(%AST.Agent{} = ast, opts \\ []) do
    module_atom =
      case Keyword.get(opts, :namespace) do
        nil -> String.to_atom("Elixir.Skein.Agent.#{ast.name}")
        namespace -> String.to_atom("Elixir.Skein.Agent.#{namespace}.#{ast.name}")
      end

    # Nested agents see the enclosing module's capabilities and type
    # declarations in addition to their own.
    capabilities = Keyword.get(opts, :capabilities, ast.capabilities)
    type_decls = Keyword.get_lazy(opts, :type_decls, fn -> type_decls([]) end)

    # `Phase` is an enum of the agent, and may be written as JSON like any other.
    phases = List.wrap(ast.phases)
    type_decls = Map.merge(type_decls, Map.new(phases, &{&1.name, &1}))

    # The enclosing module's fns are inherited as local functions of the
    # agent module so phase handlers and helper fns can call them. The
    # agent's own fns win on a name clash.
    agent_fn_names = MapSet.new(ast.fns, & &1.name)

    inherited_fns =
      opts
      |> Keyword.get(:inherited_fns, [])
      |> Enum.reject(&MapSet.member?(agent_fn_names, &1.name))

    agent_fns = ast.fns ++ inherited_fns

    # Build function name -> arity map for local call resolution
    fn_arities =
      agent_fns
      |> Map.new(fn f -> {f.name, length(f.params)} end)

    # Find the start handler
    start_handler =
      Enum.find(ast.handlers, fn h -> h.kind == :start end)

    # Find phase handlers
    phase_handlers =
      Enum.filter(ast.handlers, fn h -> h.kind == :phase end)

    # Generate __info__/1
    info_fname = :cerl.c_fname(:__info__, 1)
    info_fun = generate_agent_info_fn(module_atom, agent_fns)

    # Generate __phases__/0 — returns phase metadata
    phases_fname = :cerl.c_fname(:__phases__, 0)
    phases_fun = generate_phases_fn(ast.phases)

    # Generate __enums__/0. The enclosing module has the other enums in its own.
    enums_fname = :cerl.c_fname(:__enums__, 0)
    enums_fun = generate_enums_fn(phases, type_decls)

    # Generate start_link/1 — calls Skein.Runtime.Agent.start_link
    start_link_fname = :cerl.c_fname(:start_link, 1)
    start_link_fun = generate_start_link_fn(module_atom)

    # Generate __start_handler__/2 — the on start(...) handler
    start_handler_fname = :cerl.c_fname(:__start_handler__, 2)

    start_handler_fun =
      generate_start_handler_fn(start_handler, capabilities, fn_arities, ast.state, type_decls)

    # Generate __phase_handler__/3 — dispatches to phase-specific handlers
    phase_handler_fname = :cerl.c_fname(:__phase_handler__, 3)

    phase_handler_fun =
      generate_phase_handler_fn(phase_handlers, capabilities, fn_arities, type_decls)

    # Generate user functions (the agent's own plus inherited module fns)
    fn_exports =
      Enum.map(agent_fns, fn f -> :cerl.c_fname(String.to_atom(f.name), length(f.params)) end)

    fn_defs =
      Enum.map(agent_fns, fn f ->
        fname = :cerl.c_fname(String.to_atom(f.name), length(f.params))
        fun = generate_fn(f, capabilities, fn_arities, type_decls)
        {fname, fun}
      end)

    all_exports =
      [
        info_fname,
        phases_fname,
        enums_fname,
        start_link_fname,
        start_handler_fname,
        phase_handler_fname | fn_exports
      ]

    all_defs =
      [
        {info_fname, info_fun},
        {phases_fname, phases_fun},
        {enums_fname, enums_fun},
        {start_link_fname, start_link_fun},
        {start_handler_fname, start_handler_fun},
        {phase_handler_fname, phase_handler_fun}
      ] ++ fn_defs

    mod =
      :cerl.c_module(
        :cerl.c_atom(module_atom),
        all_exports,
        [],
        all_defs
      )

    case compile_core_forms(mod, ast.meta) do
      {:ok, beam_binary} -> {:ok, {module_atom, beam_binary}}
      {:error, _} = error -> error
    end
  end

  defp generate_agent_info_fn(module_atom, fns) do
    arg = :cerl.c_var(:Info)

    functions_list =
      fns
      |> Enum.map(fn f ->
        :cerl.c_tuple([
          :cerl.c_atom(String.to_atom(f.name)),
          :cerl.c_int(length(f.params))
        ])
      end)
      |> :cerl.make_list()

    module_clause =
      :cerl.c_clause(
        [:cerl.c_atom(:module)],
        :cerl.c_atom(module_atom)
      )

    functions_clause =
      :cerl.c_clause(
        [:cerl.c_atom(:functions)],
        functions_list
      )

    catch_all =
      :cerl.c_clause(
        [:cerl.c_var(:_Other)],
        :cerl.c_atom(:undefined)
      )

    body = :cerl.c_case(arg, [module_clause, functions_clause, catch_all])
    :cerl.c_fun([arg], body)
  end

  defp generate_phases_fn(nil) do
    :cerl.c_fun([], :cerl.make_list([]))
  end

  defp generate_phases_fn(%AST.EnumDecl{variants: variants}) do
    phases_list =
      variants
      |> Enum.map(fn %AST.Variant{name: name, transitions: transitions} ->
        name_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:name),
            :cerl.c_atom(Variant.phase_atom(name))
          )

        targets =
          transitions
          |> Enum.map(&:cerl.c_atom(Variant.phase_atom(&1)))
          |> :cerl.make_list()

        transitions_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:transitions),
            targets
          )

        :cerl.c_map([name_pair, transitions_pair])
      end)
      |> :cerl.make_list()

    :cerl.c_fun([], phases_list)
  end

  defp generate_start_link_fn(module_atom) do
    args_var = :cerl.c_var(:Args)

    body =
      :cerl.c_call(
        :cerl.c_atom(:"Elixir.Skein.Runtime.Agent"),
        :cerl.c_atom(:start_link),
        [:cerl.c_atom(module_atom), args_var]
      )

    :cerl.c_fun([args_var], body)
  end

  defp generate_start_handler_fn(nil, _capabilities, _fn_arities, _state_fields, _type_decls) do
    # No start handler defined — just return keep
    args_var = :cerl.c_var(:_Args)
    state_var = :cerl.c_var(:_State)
    body = :cerl.c_tuple([:cerl.c_atom(:keep), :cerl.c_map([]), :cerl.make_list([])])
    :cerl.c_fun([args_var, state_var], body)
  end

  defp generate_start_handler_fn(
         %AST.AgentHandler{params: params, body: body},
         capabilities,
         fn_arities,
         state_fields,
         type_decls
       ) do
    args_var = :cerl.c_var(:ArgsMap)
    state_var = :cerl.c_var(:StateMap)

    # Build scope: extract params from the args map
    # Each param is accessed as map_get(param_name, args_map)
    scope =
      %{}
      |> Map.put(:__capabilities__, capabilities)
      |> Map.put(:__fn_arities__, fn_arities)
      |> Map.put(:__type_decls__, type_decls)
      |> Map.put(:__agent_context__, true)
      |> Map.put(:__state_var__, :StateMap)
      |> Map.put(:__state_fields__, Enum.map(state_fields, & &1.name))

    # Bind params from the args map using let bindings
    {body_with_bindings, final_scope} =
      Enum.reduce(params, {nil, scope}, fn %AST.Field{name: name}, {_prev, sc} ->
        vname = var_name(name)
        new_sc = Map.put(sc, name, vname)
        {nil, new_sc}
      end)

    _ = body_with_bindings

    # Generate the body, wrapping param extractions as let bindings
    inner_body = wrap_propagate(body, generate_agent_body(body, final_scope))

    # Wrap with let bindings to extract params from the args map
    wrapped =
      Enum.reduce(Enum.reverse(params), inner_body, fn %AST.Field{name: name}, acc ->
        vname = var_name(name)

        extract =
          :cerl.c_call(
            :cerl.c_atom(:erlang),
            :cerl.c_atom(:map_get),
            [:cerl.c_atom(String.to_atom(name)), args_var]
          )

        :cerl.c_let([:cerl.c_var(vname)], extract, acc)
      end)

    :cerl.c_fun([args_var, state_var], wrapped)
  end

  defp generate_phase_handler_fn(phase_handlers, capabilities, fn_arities, type_decls) do
    phase_var = :cerl.c_var(:Phase)
    state_var = :cerl.c_var(:StateMap)
    events_var = :cerl.c_var(:Events)

    # Build a case statement that dispatches on the phase atom
    clauses =
      Enum.map(phase_handlers, fn %AST.AgentHandler{phase: phase_name, body: body} ->
        scope =
          %{}
          |> Map.put(:__capabilities__, capabilities)
          |> Map.put(:__fn_arities__, fn_arities)
          |> Map.put(:__type_decls__, type_decls)
          |> Map.put(:__agent_context__, true)
          |> Map.put(:__state_var__, :StateMap)
          |> Map.put(:__events_var__, :Events)
          |> Map.put(:__state_fields__, [])

        phase_body = wrap_propagate(body, generate_agent_body(body, scope))

        :cerl.c_clause(
          [:cerl.c_atom(Variant.phase_atom(phase_name))],
          phase_body
        )
      end)

    # Add a catch-all clause
    catch_all =
      :cerl.c_clause(
        [:cerl.c_var(:_Other)],
        :cerl.c_tuple([:cerl.c_atom(:keep), :cerl.c_map([]), :cerl.make_list([])])
      )

    body = :cerl.c_case(phase_var, clauses ++ [catch_all])
    :cerl.c_fun([phase_var, state_var, events_var], body)
  end

  # Generate agent body — wraps expressions so that transition/stop/emit
  # produce the right return tuples
  defp generate_agent_body(%AST.Block{expressions: []}, _scope) do
    :cerl.c_tuple([:cerl.c_atom(:keep), :cerl.c_map([]), :cerl.make_list([])])
  end

  defp generate_agent_body(%AST.Block{expressions: exprs}, scope) do
    generate_agent_sequence(exprs, scope)
  end

  defp generate_agent_body(expr, scope) do
    generate_agent_expr(expr, scope)
  end

  # Agent-specific expression generation
  defp generate_agent_expr(%AST.Transition{phase: phase_name}, _scope) do
    :cerl.c_tuple([
      :cerl.c_atom(:transition),
      :cerl.c_atom(Variant.phase_atom(phase_name)),
      :cerl.c_map([]),
      :cerl.make_list([])
    ])
  end

  defp generate_agent_expr(%AST.Stop{}, _scope) do
    :cerl.c_tuple([
      :cerl.c_atom(:stop),
      :cerl.c_map([]),
      :cerl.make_list([])
    ])
  end

  defp generate_agent_expr(%AST.Suspend{reason: reason}, scope) do
    :cerl.c_tuple([
      :cerl.c_atom(:suspend),
      generate_expr(reason, scope),
      :cerl.c_map([]),
      :cerl.make_list([])
    ])
  end

  defp generate_agent_expr(%AST.Emit{} = emit, scope) do
    # Return {:keep, state, [event]} — emit doesn't change state or phase
    :cerl.c_tuple([
      :cerl.c_atom(:keep),
      :cerl.c_map([]),
      :cerl.make_list([generate_event(emit, scope)])
    ])
  end

  defp generate_agent_expr(%AST.Match{subject: subject, arms: arms}, scope) do
    generate_match(generate_expr(subject, scope), arms, scope, &generate_agent_expr/2)
  end

  defp generate_agent_expr(%AST.Block{} = block, scope) do
    generate_agent_body(block, scope)
  end

  # `ready && transition(...)`: when the right side is not reached, the agent
  # stays where it is.
  defp generate_agent_expr(%AST.BinaryOp{op: op, left: left, right: right}, scope)
       when op in [:&&, :||] do
    stay = generate_agent_body(%AST.Block{expressions: []}, scope)

    generate_short_circuit(
      op,
      generate_expr(left, scope),
      stay,
      generate_agent_expr(right, scope)
    )
  end

  # Field access on "state" — access state map
  defp generate_agent_expr(
         %AST.FieldAccess{subject: %AST.Identifier{name: "state"}, field: field},
         scope
       ) do
    state_var_name = Map.get(scope, :__state_var__, :StateMap)

    :cerl.c_call(
      :cerl.c_atom(:erlang),
      :cerl.c_atom(:map_get),
      [:cerl.c_atom(String.to_atom(field)), :cerl.c_var(state_var_name)]
    )
  end

  # Fall through to normal expression generation for other expressions
  defp generate_agent_expr(expr, scope) do
    generate_expr(expr, scope)
  end

  defp generate_agent_sequence(exprs, scope) do
    generate_agent_sequence(exprs, scope, [])
  end

  # Terminal expression: merge accumulated events into the return tuple
  defp generate_agent_sequence([expr], scope, acc_event_vars) do
    result = generate_agent_expr(expr, scope)
    merge_events_into_result(result, acc_event_vars)
  end

  defp generate_agent_sequence([%AST.Let{name: name, value: value} | rest], scope, acc) do
    vname = var_name(name)
    new_scope = Map.put(scope, name, vname)
    value_expr = generate_expr(value, scope)
    body = generate_agent_sequence(rest, new_scope, acc)
    :cerl.c_let([:cerl.c_var(vname)], value_expr, body)
  end

  defp generate_agent_sequence([%AST.Emit{} = emit | rest], scope, acc) do
    event_map = generate_event(emit, scope)
    event_var = :cerl.c_var(gen_var())
    body = generate_agent_sequence(rest, scope, acc ++ [event_var])
    :cerl.c_let([event_var], event_map, body)
  end

  defp generate_agent_sequence([expr | rest], scope, acc) do
    val = generate_expr(expr, scope)
    body = generate_agent_sequence(rest, scope, acc)
    discard_var = :cerl.c_var(gen_var())
    :cerl.c_let([discard_var], val, body)
  end

  # The payload is written to the event log, so it is built in JSON form.
  defp generate_event(%AST.Emit{event_name: name, fields: fields, field_types: types}, scope) do
    types = types || Enum.map(fields, fn _ -> :unknown end)

    field_pairs =
      Enum.zip_with(fields, types, fn {field_name, value}, type ->
        json = generate_json(generate_expr(value, scope), type, :encode_for_log, scope)
        :cerl.c_map_pair(:cerl.c_atom(String.to_atom(field_name)), json)
      end)

    :cerl.c_map([:cerl.c_map_pair(:cerl.c_atom(:event), :cerl.abstract(name)) | field_pairs])
  end

  # If there are accumulated events, wrap the result to prepend them to its events list.
  # Result tuples are {action, ..., events_list} — we prepend acc events to that list.
  defp merge_events_into_result(result, []) do
    result
  end

  defp merge_events_into_result(result, acc_event_vars) do
    # Bind the result to a var, extract the events list, prepend accumulated events
    result_var = :cerl.c_var(gen_var())

    # Build: erlang:'++' ([e1, e2, ...], element(tuple_size(result), result))
    acc_list = :cerl.make_list(acc_event_vars)

    # The events list is always the last element of the result tuple.
    # Extract tuple size by case matching the known shapes:
    # {action, state, events} or {action, phase, state, events} or {action, reason, state, events}
    # We'll use a helper: call erlang:append_element equivalent
    # Simpler: extract last element, prepend, rebuild.

    # Actually, the simplest approach: use erlang:setelement to replace the last element
    # with the merged list. But we need to know the tuple size.
    # All agent return tuples have events as last element.
    # Use: erlang:tuple_size/1 to get size, erlang:element/2 to get events, rebuild with setelement.

    size_var = :cerl.c_var(gen_var())
    events_var = :cerl.c_var(gen_var())
    merged_var = :cerl.c_var(gen_var())

    tuple_size_call =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:tuple_size), [result_var])

    get_events =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:element), [size_var, result_var])

    merge_call =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:++), [acc_list, events_var])

    set_events =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:setelement), [
        size_var,
        result_var,
        merged_var
      ])

    # let Result = <result> in
    # let Size = tuple_size(Result) in
    # let Events = element(Size, Result) in
    # let Merged = acc ++ Events in
    # setelement(Size, Result, Merged)
    :cerl.c_let(
      [result_var],
      result,
      :cerl.c_let(
        [size_var],
        tuple_size_call,
        :cerl.c_let([events_var], get_events, :cerl.c_let([merged_var], merge_call, set_events))
      )
    )
  end

  # erlang comparison function names for Skein comparison operators
  defp comparison_erlang_op(:==), do: :==
  defp comparison_erlang_op(:!=), do: :"/="
  defp comparison_erlang_op(:<), do: :<
  defp comparison_erlang_op(:>), do: :>
  defp comparison_erlang_op(:<=), do: :"=<"
  defp comparison_erlang_op(:>=), do: :>=

  # Builds erlang:error(%Skein.Runtime.AssertionError{...}) with the
  # operand VARS spliced in at runtime and the static context as literals.
  defp raise_assertion_error(op, left_expr, right_expr, expr_ast, meta) do
    error_map =
      :cerl.c_map([
        :cerl.c_map_pair(
          :cerl.c_atom(:__struct__),
          :cerl.c_atom(Skein.Runtime.AssertionError)
        ),
        :cerl.c_map_pair(:cerl.c_atom(:__exception__), :cerl.c_atom(true)),
        :cerl.c_map_pair(:cerl.c_atom(:op), :cerl.c_atom(op)),
        :cerl.c_map_pair(:cerl.c_atom(:left), left_expr),
        :cerl.c_map_pair(:cerl.c_atom(:right), right_expr),
        :cerl.c_map_pair(:cerl.c_atom(:expr), :cerl.abstract(render_source(expr_ast))),
        :cerl.c_map_pair(:cerl.c_atom(:file), :cerl.abstract(Map.get(meta, :file))),
        :cerl.c_map_pair(:cerl.c_atom(:line), :cerl.abstract(Map.get(meta, :line)))
      ])

    :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:error), [error_map])
  end

  # Best-effort source rendering of an assert expression for failure
  # messages. Display-only — falls back to a placeholder for shapes it
  # doesn't know.
  defp render_source(%AST.BinaryOp{op: op, left: left, right: right}) do
    "#{render_source(left)} #{op} #{render_source(right)}"
  end

  defp render_source(%AST.Call{target: target, args: args}) do
    "#{render_source(target)}(#{Enum.map_join(args, ", ", &render_source/1)})"
  end

  defp render_source(%AST.FieldAccess{subject: subject, field: field}) do
    "#{render_source(subject)}.#{field}"
  end

  defp render_source(%AST.Identifier{name: name}), do: name
  defp render_source(%AST.IntLit{value: value}), do: Integer.to_string(value)
  defp render_source(%AST.FloatLit{value: value}), do: Float.to_string(value)
  defp render_source(%AST.BoolLit{value: value}), do: to_string(value)

  defp render_source(%AST.StringLit{segments: segments}) do
    inner =
      Enum.map_join(segments, "", fn
        {:literal, text} -> text
        {:interpolation, expr} -> "${#{render_source(expr)}}"
        _ -> ""
      end)

    ~s("#{inner}")
  end

  defp render_source(%AST.UnaryOp{op: :unwrap, operand: operand}),
    do: "#{render_source(operand)}!"

  defp render_source(%AST.UnaryOp{op: :propagate, operand: operand}),
    do: "#{render_source(operand)}?"

  defp render_source(%AST.UnaryOp{op: _, operand: operand}), do: "-#{render_source(operand)}"

  defp render_source(%AST.ListLit{elements: elements}) do
    "[#{Enum.map_join(elements, ", ", &render_source/1)}]"
  end

  defp render_source(_other), do: "expression"

  # ------------------------------------------------------------------
  # Function generation
  # ------------------------------------------------------------------

  # ------------------------------------------------------------------
  # `?` early-return boundary (#290)
  # ------------------------------------------------------------------

  # Wraps a generated user body in the try/catch that gives `expr?` its
  # early-return semantics: a @propagate_tag throw from anywhere inside the
  # body exits it immediately. `mode` decides what the boundary does with the
  # propagated Err tuple:
  #   :return — the body evaluates to the Err (fns, handlers, tool implements,
  #             agent handlers, scenario providers)
  #   :raise  — re-raise as an error so the test runner reports a FAILED test
  #             (test/scenario/golden bodies return :ok on success and only
  #             fail by raising — a returned Err would be a silent pass)
  # Anything else that was thrown/raised inside the body is re-raised
  # unchanged. Bodies without a `?` are left untouched.
  defp wrap_propagate(ast_body, body_expr, mode \\ :return) do
    if contains_propagate?(ast_body) do
      val_var = :cerl.c_var(gen_var())
      class_var = :cerl.c_var(gen_var())
      reason_var = :cerl.c_var(gen_var())
      stack_var = :cerl.c_var(gen_var())
      err_var = :cerl.c_var(gen_var())

      on_err =
        case mode do
          :return ->
            err_var

          :raise ->
            :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:error), [
              :cerl.c_tuple([:cerl.c_atom(:unhandled_propagated_err), err_var])
            ])
        end

      handler =
        :cerl.c_case(
          :cerl.c_tuple([class_var, reason_var]),
          [
            :cerl.c_clause(
              [
                :cerl.c_tuple([
                  :cerl.c_atom(:throw),
                  :cerl.c_tuple([:cerl.c_atom(@propagate_tag), err_var])
                ])
              ],
              on_err
            ),
            :cerl.c_clause(
              [:cerl.c_var(gen_var())],
              # `raw_raise`, not `erlang:raise/3`: the third `try` variable is
              # the VM's raw stack trace, which `erlang:raise/3` rejects by
              # RETURNING `badarg`. That made a failed assertion a pass.
              :cerl.c_primop(:cerl.c_atom(:raw_raise), [class_var, reason_var, stack_var])
            )
          ]
        )

      :cerl.c_try(body_expr, [val_var], val_var, [class_var, reason_var, stack_var], handler)
    else
      body_expr
    end
  end

  defp contains_propagate?(%AST.UnaryOp{op: :propagate}), do: true

  defp contains_propagate?(%_{} = node) do
    node |> Map.from_struct() |> Map.values() |> Enum.any?(&contains_propagate?/1)
  end

  defp contains_propagate?(list) when is_list(list), do: Enum.any?(list, &contains_propagate?/1)

  defp contains_propagate?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&contains_propagate?/1)
  end

  defp contains_propagate?(%{} = map) do
    map |> Map.values() |> Enum.any?(&contains_propagate?/1)
  end

  defp contains_propagate?(_other), do: false

  defp generate_fn(%AST.Fn{params: params, body: body}, capabilities, fn_arities, type_decls) do
    # Create variable bindings for params
    param_vars = Enum.map(params, fn %AST.Field{name: name} -> :cerl.c_var(var_name(name)) end)

    # Build initial scope from params
    scope =
      params
      |> Enum.map(fn %AST.Field{name: name} -> {name, var_name(name)} end)
      |> Map.new()
      |> Map.put(:__capabilities__, capabilities)
      |> Map.put(:__fn_arities__, fn_arities)
      |> Map.put(:__type_decls__, type_decls)

    body_expr = wrap_propagate(body, generate_expr(body, scope))
    :cerl.c_fun(param_vars, body_expr)
  end

  # ------------------------------------------------------------------
  # Handler generation
  # ------------------------------------------------------------------

  defp handler_fn_name(index) do
    String.to_atom("__handler_#{index}__")
  end

  defp generate_handler_fn(
         %AST.Handler{param: param, body: body} = handler,
         capabilities,
         fn_arities,
         type_decls
       ) do
    # Handler takes a single argument (request/message map)
    # For schedule handlers with no param, use a discard variable
    {req_var, scope} =
      case param do
        nil ->
          var = :cerl.c_var(:_ScheduleCtx)

          scope =
            %{}
            |> Map.put(:__capabilities__, capabilities)
            |> Map.put(:__fn_arities__, fn_arities)
            |> Map.put(:__type_decls__, type_decls)

          {var, scope}

        _ ->
          var = :cerl.c_var(var_name(param))

          scope =
            %{param => var_name(param)}
            |> Map.put(:__capabilities__, capabilities)
            |> Map.put(:__fn_arities__, fn_arities)
            |> Map.put(:__type_decls__, type_decls)
            |> Map.put(:__handler_req_param__, param)

          {var, scope}
      end

    value_expr = generate_expr(body, scope)

    # The body of an HTTP handler may end in a value rather than in `respond.*`.
    value_expr =
      if handler.source == "http",
        do: generate_response(value_expr, handler.body_type, scope),
        else: value_expr

    :cerl.c_fun([req_var], wrap_propagate(body, value_expr))
  end

  defp generate_response(value_expr, type, scope) do
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Handler"),
      :cerl.c_atom(:response),
      [value_expr, schema_literal(type, scope)]
    )
  end

  # Generate __handlers__/0 function that returns handler metadata
  defp generate_handlers_meta_fn(handlers) do
    handlers_list =
      handlers
      |> Enum.map(fn {%AST.Handler{source: source, method: method, route: route}, index} ->
        source_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:source),
            :cerl.c_atom(String.to_atom(source))
          )

        method_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:method),
            if(method, do: :cerl.c_atom(String.to_atom(method)), else: :cerl.c_atom(nil))
          )

        route_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:route),
            :cerl.abstract(route)
          )

        fn_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:handler),
            :cerl.c_atom(handler_fn_name(index))
          )

        :cerl.c_map([source_pair, method_pair, route_pair, fn_pair])
      end)
      |> :cerl.make_list()

    :cerl.c_fun([], handlers_list)
  end

  # Generate __capabilities__/0 function that returns capability metadata as a list of maps
  defp generate_capabilities_fn(capabilities) do
    caps_list =
      capabilities
      |> Enum.map(fn %AST.Capability{kind: kind, params: params} ->
        param_strings = Enum.map(params, &AST.capability_param_to_string/1)

        # Build a map: %{kind: kind, params: [param_strings]}
        kind_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:kind),
            :cerl.abstract(kind)
          )

        params_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:params),
            :cerl.abstract(param_strings)
          )

        :cerl.c_map([kind_pair, params_pair])
      end)
      |> :cerl.make_list()

    :cerl.c_fun([], caps_list)
  end

  # Extracts the scope label from the first declared capability of a scoped
  # kind (spec §3.2). Parameterless declarations leave the label nil
  # (unscoped — runtime checks presence only). The analyzer's E0017 check
  # guarantees at most one declaration per kind per module/agent scope.
  defp declared_scope_label(capabilities, kind) do
    capabilities
    |> Enum.find(fn %AST.Capability{kind: k} -> k == kind end)
    |> case do
      %AST.Capability{params: [param | _]} -> AST.capability_param_to_string(param)
      _ -> nil
    end
  end

  # The effect arguments that leave the program as JSON: which one, and the
  # function of `Skein.Runtime.JsonSchema` that writes it. HTTP has an error of
  # its own for a body that cannot be written. A log entry never fails.
  @json_args %{
    {"http", "post"} => {1, :encode_body},
    {"http", "put"} => {1, :encode_body},
    {"http", "patch"} => {1, :encode_body},
    {"llm", "chat"} => {2, :encode},
    {"llm", "json"} => {2, :encode},
    {"llm", "stream"} => {2, :encode},
    {"event", "log"} => {1, :encode_for_log},
    {"trace", "annotate"} => {1, :encode_for_log}
  }

  defp generate_effect_args(%AST.Call{target: target} = call, args, scope) do
    %AST.FieldAccess{subject: %AST.Identifier{name: namespace}, field: method} = target
    {json_index, encoder} = Map.get(@json_args, {namespace, method}, {nil, nil})

    args
    |> Enum.with_index()
    |> Enum.map(fn {arg, index} ->
      expr = generate_expr(arg, scope)

      if index == json_index,
        do: generate_json(expr, arg_type(call, index), encoder, scope),
        else: expr
    end)
  end

  # Puts a value in JSON form when the program runs. Only the compiler knows the
  # written names of enum variants, so it passes along the schema of the type it
  # inferred.
  defp generate_json(value_expr, type, encoder, scope) do
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.JsonSchema"),
      :cerl.c_atom(encoder),
      [value_expr, schema_literal(type, scope)]
    )
  end

  defp schema_literal(type, scope) do
    type_decls = Map.get(scope, :__type_decls__, %{})
    type |> SchemaGen.inferred_to_schema(schema_env(type_decls)) |> :cerl.abstract()
  end

  defp generate_enums_fn(decls, type_decls) do
    enums = Enum.filter(decls, &match?(%AST.EnumDecl{}, &1))
    schemas = SchemaGen.enum_schemas(enums, schema_env(type_decls))
    :cerl.c_fun([], :cerl.abstract(schemas))
  end

  defp arg_type(%AST.Call{arg_types: types}, index), do: Enum.at(types || [], index, :unknown)

  # Generate __tools__/0 function that returns tool metadata with JSON Schema.
  # Takes {tool, index} pairs; tools with an implement block carry the name
  # of their compiled __tool_impl_N__/1 entry point under :impl (nil otherwise).
  defp generate_tools_meta_fn(tools, type_decls) do
    env = schema_env(type_decls)

    tools_list =
      tools
      |> Enum.map(fn {%AST.ToolDecl{name: name, description: desc, input: input, output: output} =
                        tool, index} ->
        name_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:name),
            :cerl.abstract(name)
          )

        impl_atom = if tool.implement, do: tool_impl_fn_name(index), else: nil

        impl_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:impl),
            :cerl.abstract(impl_atom)
          )

        desc_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:description),
            :cerl.abstract(desc)
          )

        # Basic field metadata (backward compatible)
        input_fields =
          (input || [])
          |> Enum.map(fn %AST.Field{name: field_name, type: type} ->
            :cerl.c_map([
              :cerl.c_map_pair(:cerl.c_atom(:name), :cerl.abstract(field_name)),
              :cerl.c_map_pair(:cerl.c_atom(:type), :cerl.abstract(type_ref_to_string(type)))
            ])
          end)
          |> :cerl.make_list()

        input_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:input),
            input_fields
          )

        # JSON Schema for input fields
        input_schema = SchemaGen.fields_to_schema(input || [], env)

        input_schema_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:input_schema),
            :cerl.abstract(input_schema)
          )

        # JSON Schema for output fields
        output_schema = SchemaGen.fields_to_schema(output || [], env)

        output_schema_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:output_schema),
            :cerl.abstract(output_schema)
          )

        output_fields =
          (output || [])
          |> Enum.map(fn %AST.Field{name: field_name, type: type} ->
            :cerl.c_map([
              :cerl.c_map_pair(:cerl.c_atom(:name), :cerl.abstract(field_name)),
              :cerl.c_map_pair(:cerl.c_atom(:type), :cerl.abstract(type_ref_to_string(type)))
            ])
          end)
          |> :cerl.make_list()

        output_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:output),
            output_fields
          )

        :cerl.c_map([
          name_pair,
          desc_pair,
          input_pair,
          input_schema_pair,
          output_pair,
          output_schema_pair,
          impl_pair
        ])
      end)
      |> :cerl.make_list()

    :cerl.c_fun([], tools_list)
  end

  defp tool_impl_fn_name(index), do: String.to_atom("__tool_impl_#{index}__")

  # Generate a tool's implement block as a 1-arity function taking the
  # input map. Each declared input field is bound from the map (atom keys, like
  # a record: the runtime converts the input first) before the body runs, so the
  # implement body references inputs as plain identifiers.
  defp generate_tool_impl_fn(
         %AST.ToolDecl{input: input, implement: body},
         capabilities,
         fn_arities,
         type_decls
       ) do
    input_var = :cerl.c_var(:ToolInput)
    fields = input || []

    scope =
      fields
      |> Map.new(fn %AST.Field{name: name} -> {name, var_name(name)} end)
      |> Map.put(:__capabilities__, capabilities)
      |> Map.put(:__fn_arities__, fn_arities)
      |> Map.put(:__type_decls__, type_decls)

    inner_body = wrap_propagate(body, generate_expr(body, scope))

    wrapped =
      Enum.reduce(Enum.reverse(fields), inner_body, fn %AST.Field{name: name}, acc ->
        extract =
          :cerl.c_call(
            :cerl.c_atom(:erlang),
            :cerl.c_atom(:map_get),
            [:cerl.c_atom(String.to_atom(name)), input_var]
          )

        :cerl.c_let([:cerl.c_var(var_name(name))], extract, acc)
      end)

    :cerl.c_fun([input_var], wrapped)
  end

  # Generate __tests__/0 function that returns test metadata
  defp generate_tests_meta_fn(tests) do
    tests_list =
      tests
      |> Enum.map(fn {test_decl, index} ->
        desc = test_description(test_decl)
        kind = test_kind(test_decl)

        desc_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:description),
            :cerl.abstract(desc)
          )

        fn_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:fn),
            :cerl.c_atom(test_fn_name(index))
          )

        kind_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:kind),
            :cerl.c_atom(kind)
          )

        :cerl.c_map([desc_pair, fn_pair, kind_pair])
      end)
      |> :cerl.make_list()

    :cerl.c_fun([], tests_list)
  end

  # Generate __supervisors__/0 function that returns supervisor metadata
  defp generate_supervisors_meta_fn(supervisors) do
    sups_list =
      supervisors
      |> Enum.map(fn %AST.Supervisor{
                       name: name,
                       children: children,
                       strategy: strategy,
                       max_restarts: max_restarts
                     } ->
        name_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:name),
            :cerl.abstract(name)
          )

        strategy_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:strategy),
            :cerl.c_atom(strategy || :one_for_one)
          )

        max_restarts_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:max_restarts),
            case max_restarts do
              {count, period} -> :cerl.c_tuple([:cerl.c_int(count), :cerl.c_int(period)])
              nil -> :cerl.c_atom(nil)
            end
          )

        children_list =
          children
          |> Enum.map(fn %AST.Child{target: target, args: args, options: options} ->
            target_pair =
              :cerl.c_map_pair(:cerl.c_atom(:target), :cerl.abstract(target))

            args_pair =
              :cerl.c_map_pair(:cerl.c_atom(:args), :cerl.abstract(args || []))

            opts_pairs =
              (options || %{})
              |> Enum.map(fn {k, v} ->
                :cerl.c_map_pair(:cerl.c_atom(String.to_atom(k)), :cerl.abstract(v))
              end)

            options_pair =
              :cerl.c_map_pair(
                :cerl.c_atom(:options),
                :cerl.c_map(opts_pairs)
              )

            :cerl.c_map([target_pair, args_pair, options_pair])
          end)
          |> :cerl.make_list()

        children_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:children),
            children_list
          )

        :cerl.c_map([name_pair, strategy_pair, max_restarts_pair, children_pair])
      end)
      |> :cerl.make_list()

    :cerl.c_fun([], sups_list)
  end

  defp test_description(%AST.Test{description: d}), do: d
  defp test_description(%AST.Scenario{description: d}), do: d
  defp test_description(%AST.Golden{description: d}), do: d

  defp test_kind(%AST.Test{}), do: :test
  defp test_kind(%AST.Scenario{}), do: :scenario
  defp test_kind(%AST.Golden{}), do: :golden

  defp test_fn_name(index) do
    String.to_atom("__test_#{index}__")
  end

  # Generate a __test_N__/0 function for a test declaration
  defp generate_test_fn(%AST.Test{body: body}, capabilities, fn_arities, type_decls) do
    scope =
      %{}
      |> Map.put(:__capabilities__, capabilities)
      |> Map.put(:__fn_arities__, fn_arities)
      |> Map.put(:__type_decls__, type_decls)

    body_expr = wrap_propagate(body, generate_expr(body, scope), :raise)

    # Wrap: run body, then return :ok (body raises on assertion failure)
    discard_var = :cerl.c_var(gen_var())
    wrapped = :cerl.c_let([discard_var], body_expr, :cerl.c_atom(:ok))
    :cerl.c_fun([], wrapped)
  end

  # Generate a __test_N__/0 function for a scenario declaration
  # Scenario tests bind given vars, then execute expect body assertions
  defp generate_test_fn(
         %AST.Scenario{
           capabilities: envelope_caps,
           given_vars: given_vars,
           expect_body: expect_body
         },
         capabilities,
         fn_arities,
         type_decls
       ) do
    base_scope =
      %{}
      |> Map.put(:__capabilities__, capabilities)
      |> Map.put(:__fn_arities__, fn_arities)
      |> Map.put(:__type_decls__, type_decls)

    # Each given binding is in scope for the ones after it and for expect
    {lets, scope_with_given} =
      Enum.map_reduce(given_vars, base_scope, fn {name, value}, scope ->
        variable = var_name(name)
        {{variable, generate_expr(value, scope)}, Map.put(scope, name, variable)}
      end)

    body_expr = generate_expr(expect_body, scope_with_given)

    lets_and_body =
      List.foldr(lets, body_expr, fn {variable, value}, body ->
        :cerl.c_let([:cerl.c_var(variable)], value, body)
      end)

    # A `?` Err anywhere in the expect body OR a given binding fails the
    # scenario — the wrapper encloses the given lets too, so a propagate
    # throw from a given value cannot escape uncaught.
    wrapped = wrap_propagate([given_vars, expect_body], lets_and_body, :raise)

    # Discard the expect-body result, return :ok.
    discard_var = :cerl.c_var(gen_var())
    body = :cerl.c_let([discard_var], wrapped, :cerl.c_atom(:ok))

    # Register the scenario capability envelopes (#282) BEFORE the body runs, so
    # tool.call pushes them and effects resolve against their `implement`
    # providers. Always registers (an empty map when there are no envelopes) so
    # one scenario's envelopes never leak into the next.
    register = scenario_envelope_registration(envelope_caps || [], base_scope)
    reg_discard = :cerl.c_var(gen_var())
    final = :cerl.c_let([reg_discard], register, body)

    :cerl.c_fun([], final)
  end

  # Generate a __test_N__/0 function for a golden declaration
  # Golden tests load a trace file, make it available, then run assertions
  defp generate_test_fn(
         %AST.Golden{trace_file: trace_file, body: body},
         capabilities,
         fn_arities,
         type_decls
       ) do
    scope =
      %{}
      |> Map.put(:__capabilities__, capabilities)
      |> Map.put(:__fn_arities__, fn_arities)
      |> Map.put(:__type_decls__, type_decls)

    # Load the trace file at test execution time
    # Call: Skein.Runtime.Replay.load_trace(trace_file)
    trace_var = :cerl.c_var(gen_var())

    load_trace =
      :cerl.c_call(
        :cerl.c_atom(:"Elixir.Skein.Runtime.Replay"),
        :cerl.c_atom(:load_trace),
        [:cerl.abstract(trace_file)]
      )

    body_expr = wrap_propagate(body, generate_expr(body, scope), :raise)

    # Run the body INSIDE a replay context so its effect calls intercept the
    # loaded trace instead of hitting live services (Wave 1 golden replay
    # activation): Replay.with_replay(Trace, fn -> Body; :ok end).
    body_discard = :cerl.c_var(gen_var())
    body_fun = :cerl.c_fun([], :cerl.c_let([body_discard], body_expr, :cerl.c_atom(:ok)))

    with_replay =
      :cerl.c_call(
        :cerl.c_atom(:"Elixir.Skein.Runtime.Replay"),
        :cerl.c_atom(:with_replay),
        [trace_var, body_fun]
      )

    # Wrap: load trace, run body under replay, return :ok
    discard_var = :cerl.c_var(gen_var())

    inner = :cerl.c_let([discard_var], with_replay, :cerl.c_atom(:ok))
    wrapped = :cerl.c_let([trace_var], load_trace, inner)
    :cerl.c_fun([], wrapped)
  end

  # Build `Skein.Runtime.CapabilityStack.register_envelopes(%{tool => envelope})`
  # from a scenario's tool.use envelopes (#282).
  defp scenario_envelope_registration(capabilities, base_scope) do
    pairs =
      capabilities
      |> Enum.filter(&match?(%AST.Capability{kind: "tool.use"}, &1))
      |> Enum.map(fn cap ->
        :cerl.c_map_pair(
          :cerl.abstract(tool_use_cap_name(cap)),
          build_tool_envelope(cap, base_scope)
        )
      end)

    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.CapabilityStack"),
      :cerl.c_atom(:register_envelopes),
      [:cerl.c_map(pairs)]
    )
  end

  # A runtime envelope map: %{tool: name, providers: %{kind => fun}, nested: %{tool => envelope}}.
  defp build_tool_envelope(%AST.Capability{nested: nested} = cap, base_scope) do
    nested = nested || []

    provider_pairs =
      nested
      |> Enum.filter(fn c -> c.kind != "tool.use" and c.implement != nil end)
      |> Enum.map(fn c ->
        :cerl.c_map_pair(:cerl.abstract(c.kind), build_provider_closure(c.implement, base_scope))
      end)

    nested_pairs =
      nested
      |> Enum.filter(fn c -> c.kind == "tool.use" end)
      |> Enum.map(fn c ->
        :cerl.c_map_pair(:cerl.abstract(tool_use_cap_name(c)), build_tool_envelope(c, base_scope))
      end)

    :cerl.c_map([
      :cerl.c_map_pair(:cerl.c_atom(:tool), :cerl.abstract(tool_use_cap_name(cap))),
      :cerl.c_map_pair(:cerl.c_atom(:providers), :cerl.c_map(provider_pairs)),
      :cerl.c_map_pair(:cerl.c_atom(:nested), :cerl.c_map(nested_pairs))
    ])
  end

  # An `implement(params) -> T { body }` provider compiles to a closure over its
  # params; the runtime invokes it (0-arity for uuid/instant, 1-arity for
  # http.out/model) when resolving the effect.
  defp build_provider_closure(%AST.CapabilityImplement{params: params, body: body}, base_scope) do
    param_vars = Enum.map(params, fn %AST.Field{name: name} -> :cerl.c_var(var_name(name)) end)

    scope =
      params
      |> Enum.map(fn %AST.Field{name: name} -> {name, var_name(name)} end)
      |> Map.new()
      |> then(&Map.merge(base_scope, &1))

    :cerl.c_fun(param_vars, wrap_propagate(body, generate_expr(body, scope)))
  end

  # An analyzer-accepted program must never reach these paths (#293 / B4) —
  # reaching one is a compiler bug, and a loud, located crash beats an
  # unbound Core variable failing core_lint far from the cause.
  defp codegen_invariant_error(description, node) do
    meta = Map.get(node, :meta) || %{}

    %RuntimeError{
      message:
        "Skein codegen invariant violation: #{description} " <>
          "(#{Map.get(meta, :file, "?")}:#{Map.get(meta, :line, "?")}). " <>
          "The analyzer accepted a program codegen cannot lower — please report this compiler bug."
    }
  end

  defp tool_use_cap_name(%AST.Capability{params: params}) do
    case params do
      [%AST.ToolRef{name: name} | _] -> name
      [%AST.StringLit{segments: [{:literal, name}]} | _] -> name
      _ -> nil
    end
  end

  defp type_ref_to_string(%AST.TypeRef{name: name, params: []}) do
    name
  end

  defp type_ref_to_string(%AST.TypeRef{name: name, params: params}) do
    param_strs = Enum.map(params, &type_ref_to_string/1)
    "#{name}[#{Enum.join(param_strs, ", ")}]"
  end

  # Generate a minimal __info__/1 function for Elixir interop
  defp generate_info_fn(module_atom, fns) do
    arg = :cerl.c_var(:Info)

    functions_list =
      fns
      |> Enum.map(fn f ->
        :cerl.c_tuple([
          :cerl.c_atom(String.to_atom(f.name)),
          :cerl.c_int(length(f.params))
        ])
      end)
      |> :cerl.make_list()

    module_clause =
      :cerl.c_clause(
        [:cerl.c_atom(:module)],
        :cerl.c_atom(module_atom)
      )

    functions_clause =
      :cerl.c_clause(
        [:cerl.c_atom(:functions)],
        functions_list
      )

    catch_all =
      :cerl.c_clause(
        [:cerl.c_var(:_Other)],
        :cerl.c_atom(:undefined)
      )

    body = :cerl.c_case(arg, [module_clause, functions_clause, catch_all])
    :cerl.c_fun([arg], body)
  end

  # ------------------------------------------------------------------
  # Expression generation
  # ------------------------------------------------------------------

  # Block: sequence of expressions using nested let bindings
  defp generate_expr(%AST.Block{expressions: []}, _scope) do
    :cerl.c_atom(:ok)
  end

  defp generate_expr(%AST.Block{expressions: [expr]}, scope) do
    generate_expr(expr, scope)
  end

  defp generate_expr(%AST.Block{expressions: exprs}, scope) do
    generate_sequence(exprs, scope)
  end

  # Let binding
  defp generate_expr(%AST.Let{name: _name, value: value}, scope) do
    # The Let node generates a value; the sequencing in generate_sequence
    # handles binding it with c_let
    generate_expr(value, scope)
  end

  # Match expression
  defp generate_expr(%AST.Match{subject: subject, arms: arms}, scope) do
    generate_match(generate_expr(subject, scope), arms, scope, &generate_expr/2)
  end

  # Binary operations
  # Division: use runtime dispatch to pick integer div vs float /
  defp generate_expr(%AST.BinaryOp{op: :/, left: left, right: right}, scope) do
    left_expr = generate_expr(left, scope)
    right_expr = generate_expr(right, scope)

    left_var = :cerl.c_var(gen_var())
    right_var = :cerl.c_var(gen_var())

    # is_float(L) orelse is_float(R)
    left_is_float =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:is_float), [left_var])

    right_is_float =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:is_float), [right_var])

    either_float =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:or), [left_is_float, right_is_float])

    float_div =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:/), [left_var, right_var])

    int_div =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:div), [left_var, right_var])

    # case (is_float(L) or is_float(R)) of true -> L / R ; false -> div(L, R)
    case_expr =
      :cerl.c_case(either_float, [
        :cerl.c_clause([:cerl.c_atom(true)], float_div),
        :cerl.c_clause([:cerl.c_atom(false)], int_div)
      ])

    # let L = left_expr in let R = right_expr in case ...
    :cerl.c_let([right_var], right_expr, case_expr)
    |> then(fn inner -> :cerl.c_let([left_var], left_expr, inner) end)
  end

  # The right side is evaluated only when the left side leaves the answer open.
  # `erlang:and/2` and `erlang:or/2` then check that it is a Bool too.
  defp generate_expr(%AST.BinaryOp{op: op, left: left, right: right}, scope)
       when op in [:&&, :||] do
    decided = :cerl.c_atom(op == :||)
    open = :cerl.c_atom(op == :&&)
    right_expr = generate_operator_call(erlang_op(op), [open, generate_expr(right, scope)])
    generate_short_circuit(op, generate_expr(left, scope), decided, right_expr)
  end

  defp generate_expr(%AST.BinaryOp{op: op, left: left, right: right}, scope) do
    generate_operator_call(erlang_op(op), [
      generate_expr(left, scope),
      generate_expr(right, scope)
    ])
  end

  # Unary operations
  defp generate_expr(%AST.UnaryOp{op: :not, operand: operand}, scope) do
    generate_operator_call(:not, [generate_expr(operand, scope)])
  end

  defp generate_expr(%AST.UnaryOp{op: :negate, operand: operand}, scope) do
    :cerl.c_call(
      :cerl.c_atom(:erlang),
      :cerl.c_atom(:-),
      [generate_expr(operand, scope)]
    )
  end

  defp generate_expr(%AST.UnaryOp{op: :unwrap, operand: operand}, scope) do
    # Unwrap Result: pattern match, crash on error
    result_var = :cerl.c_var(gen_var())
    result_expr = generate_expr(operand, scope)

    ok_var = :cerl.c_var(gen_var())

    ok_clause =
      :cerl.c_clause(
        [:cerl.c_tuple([:cerl.c_atom(:ok), ok_var])],
        ok_var
      )

    err_var = :cerl.c_var(gen_var())

    err_clause =
      :cerl.c_clause(
        [:cerl.c_tuple([:cerl.c_atom(:error), err_var])],
        :cerl.c_call(
          :cerl.c_atom(:erlang),
          :cerl.c_atom(:error),
          [err_var]
        )
      )

    :cerl.c_let(
      [result_var],
      result_expr,
      :cerl.c_case(result_var, [ok_clause, err_clause, no_match_clause()])
    )
  end

  defp generate_expr(%AST.UnaryOp{op: :propagate, operand: operand}, scope) do
    # Propagate Result (#290): on Ok the value flows on; on Err the whole
    # ENCLOSING body exits immediately, returning the Err tuple. The Err
    # branch throws the @propagate_tag marker, caught by the try wrapper
    # every user-body boundary installs (wrap_propagate/2) — previously the
    # Err tuple was merely the value of this local case and execution
    # continued with `{:error, e}` bound where a success value was expected.
    result_var = :cerl.c_var(gen_var())
    result_expr = generate_expr(operand, scope)

    ok_var = :cerl.c_var(gen_var())

    ok_clause =
      :cerl.c_clause(
        [:cerl.c_tuple([:cerl.c_atom(:ok), ok_var])],
        ok_var
      )

    err_var = :cerl.c_var(gen_var())

    err_clause =
      :cerl.c_clause(
        [:cerl.c_tuple([:cerl.c_atom(:error), err_var])],
        :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:throw), [
          :cerl.c_tuple([
            :cerl.c_atom(@propagate_tag),
            :cerl.c_tuple([:cerl.c_atom(:error), err_var])
          ])
        ])
      )

    :cerl.c_let(
      [result_var],
      result_expr,
      :cerl.c_case(result_var, [ok_clause, err_clause, no_match_clause()])
    )
  end

  # Pipe expression: left |> right
  # The piped value becomes the first argument of the right-hand call, so
  # the desugared Call hits the regular stdlib/local/effect call clauses.
  defp generate_expr(%AST.Pipe{left: left, right: %AST.Call{args: args} = call}, scope) do
    generate_expr(%{call | args: [left | args]}, scope)
  end

  defp generate_expr(%AST.Pipe{left: left, right: right}, scope) do
    # The right side is a function reference; apply it
    left_expr = generate_expr(left, scope)
    right_expr = generate_expr(right, scope)
    :cerl.c_apply(right_expr, [left_expr])
  end

  # Standard library call: Module.function(args) where Module is a stdlib module
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: mod_name},
             field: fn_name
           },
           args: args
         },
         scope
       )
       when mod_name in @stdlib_module_names do
    runtime_module = Map.fetch!(@stdlib_modules, mod_name)
    method_atom = String.to_atom(fn_name)
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    :cerl.c_call(
      :cerl.c_atom(runtime_module),
      :cerl.c_atom(method_atom),
      args_exprs
    )
  end

  # idempotent(key) — generates call to Skein.Runtime.Idempotent.check!(key)
  defp generate_expr(%AST.Idempotent{key: key}, scope) do
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Idempotent"),
      :cerl.c_atom(:check!),
      [generate_expr(key, scope)]
    )
  end

  # respond.json(status, body) — generates a response tuple
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "respond"},
             field: "json"
           },
           args: args
         } = call,
         scope
       ) do
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    case args_exprs do
      [status_expr, body_expr] ->
        # Return {:respond_json, status, body}, with the body in JSON form
        :cerl.c_tuple([
          :cerl.c_atom(:respond_json),
          status_expr,
          generate_json(body_expr, arg_type(call, 1), :encode, scope)
        ])

      _ ->
        # Fallback: return the args as a tuple
        :cerl.c_tuple([:cerl.c_atom(:respond_json) | args_exprs])
    end
  end

  # respond.text(status, body) — generates a text response tuple
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "respond"},
             field: "text"
           },
           args: args
         },
         scope
       ) do
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    case args_exprs do
      [status_expr, body_expr] ->
        :cerl.c_tuple([
          :cerl.c_atom(:respond_text),
          status_expr,
          body_expr
        ])

      _ ->
        :cerl.c_tuple([:cerl.c_atom(:respond_text) | args_exprs])
    end
  end

  # respond.html(status, body) — generates an HTML response tuple
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "respond"},
             field: "html"
           },
           args: args
         },
         scope
       ) do
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    case args_exprs do
      [status_expr, body_expr] ->
        :cerl.c_tuple([
          :cerl.c_atom(:respond_html),
          status_expr,
          body_expr
        ])

      _ ->
        :cerl.c_tuple([:cerl.c_atom(:respond_html) | args_exprs])
    end
  end

  # Store effect: store.<table>.<method>(...)
  # Pattern: Call(FieldAccess(FieldAccess(Identifier("store"), table), method), args)
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.FieldAccess{
               subject: %AST.Identifier{name: "store"},
               field: table_name
             },
             field: method
           },
           args: args
         },
         scope
       )
       when method in ["get", "put", "delete", "query"] do
    method_atom = String.to_atom(method)
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # Typed tables (C5/#255): `put` carries the table's derived JSON Schema
    # so the runtime schema-checks every write (defense in depth behind the
    # analyzer's record typing; also guards dynamic data that reached the
    # record through Json seams) — and the record type's @primary field
    # name (#340), so rows are keyed by the declared primary rather than a
    # hard-coded `id`.
    extra_args =
      case method do
        "put" ->
          [
            :cerl.abstract(store_table_schema(table_name, scope)),
            :cerl.abstract(store_table_primary(table_name, scope))
          ]

        _ ->
          []
      end

    # Call: Skein.Runtime.Store.method(table_name, args..., [schema, primary,] capabilities)
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Store"),
      :cerl.c_atom(method_atom),
      [:cerl.abstract(table_name) | args_exprs] ++ extra_args ++ [caps_expr]
    )
  end

  # Memory effect: memory.put(key, value), memory.get(key), etc.
  # Injects namespace from capabilities as the first argument.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "memory"},
             field: method
           },
           args: args
         } = call,
         scope
       )
       when method in ["put", "get", "delete", "list"] do
    method_atom = String.to_atom(method)
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # The program gets the value itself back from memory. The event log records
    # the change as JSON, so `put` passes both.
    {args_exprs, bind} =
      case {method, args_exprs} do
        {"put", [key_expr, value_expr]} ->
          value_var = :cerl.c_var(gen_var())
          json = generate_json(value_var, arg_type(call, 1), :encode_for_log, scope)
          {[key_expr, value_var, json], &:cerl.c_let([value_var], value_expr, &1)}

        _ ->
          {args_exprs, &Function.identity/1}
      end

    # Extract namespace from the first memory.kv capability
    namespace =
      capabilities
      |> Enum.find(fn %AST.Capability{kind: kind} -> kind == "memory.kv" end)
      |> case do
        %AST.Capability{params: [%AST.StringLit{segments: [{:literal, ns}]} | _]} -> ns
        _ -> "default"
      end

    # Call: Skein.Runtime.Memory.method(namespace, args..., capabilities)
    bind.(
      :cerl.c_call(
        :cerl.c_atom(:"Elixir.Skein.Runtime.Memory"),
        :cerl.c_atom(method_atom),
        [:cerl.abstract(namespace) | args_exprs] ++ [caps_expr]
      )
    )
  end

  # Request body parsing: req.json[T] — parses and validates JSON body against type schema
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: subject_name},
             field: "json"
           },
           args: [],
           type_param: %AST.TypeRef{} = type_param
         },
         scope
       )
       when is_binary(subject_name) do
    handler_param = Map.get(scope, :__handler_req_param__)

    if handler_param == subject_name do
      # This is req.json[T] — generate call to Skein.Runtime.Request.json(req, schema)
      req_var = :cerl.c_var(Map.get(scope, subject_name))

      schema_expr = :cerl.abstract(json_schema_for(type_param, scope))

      :cerl.c_call(
        :cerl.c_atom(:"Elixir.Skein.Runtime.Request"),
        :cerl.c_atom(:json),
        [req_var, schema_expr]
      )
    else
      # Not the handler request param — fall through to generic field access
      subject_expr = generate_expr(%AST.Identifier{name: subject_name, meta: %{}}, scope)

      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:map_get), [
        :cerl.c_atom(:json),
        subject_expr
      ])
    end
  end

  # LLM effect: llm.json[T](model, system, input) — with type-parameterized schema
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "llm"},
             field: "json"
           },
           args: args,
           type_param: type_param
         } = call,
         scope
       ) do
    args_exprs = generate_effect_args(call, args, scope)

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # Generate schema from type parameter if present, otherwise empty map
    schema =
      case type_param do
        %AST.TypeRef{} ->
          json_schema_for(type_param, scope)

        _ ->
          %{}
      end

    schema_expr = :cerl.abstract(schema)

    # Call: Skein.Runtime.Llm.json(model, system, input, schema, capabilities)
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Llm"),
      :cerl.c_atom(:json),
      args_exprs ++ [schema_expr, caps_expr]
    )
  end

  # LLM effect: llm.chat(model, system, input) — standard pattern
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "llm"},
             field: "chat"
           },
           args: args
         } = call,
         scope
       ) do
    args_exprs = generate_effect_args(call, args, scope)

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # Call: Skein.Runtime.Llm.chat(model, system, input, capabilities)
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Llm"),
      :cerl.c_atom(:chat),
      args_exprs ++ [caps_expr]
    )
  end

  # LLM effect: llm.stream(model, system, input[, on_chunk]) — the optional
  # fourth argument fills the runtime callback slot; without it a no-op
  # callback keeps the stream/5 arity.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "llm"},
             field: "stream"
           },
           args: args
         } = call,
         scope
       ) do
    args_exprs = generate_effect_args(call, args, scope)

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    callback_exprs =
      if length(args) >= 4 do
        []
      else
        # Build a no-op callback: fun (Chunk) -> ok
        chunk_var = :cerl.c_var(:_StreamChunk)
        [:cerl.c_fun([chunk_var], :cerl.c_atom(:ok))]
      end

    # Call: Skein.Runtime.Llm.stream(model, system, input, on_chunk, capabilities)
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Llm"),
      :cerl.c_atom(:stream),
      args_exprs ++ callback_exprs ++ [caps_expr]
    )
  end

  # LLM effect: llm.embed(model, input) — returns embedding vector
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "llm"},
             field: "embed"
           },
           args: args
         },
         scope
       ) do
    args_exprs = Enum.map(args, &generate_expr(&1, scope))

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # Call: Skein.Runtime.Llm.embed(model, input, capabilities)
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Llm"),
      :cerl.c_atom(:embed),
      args_exprs ++ [caps_expr]
    )
  end

  # Tool effect: tool.call(name, args), tool.list(), tool.schema(name)
  # For tool.call and tool.schema, the first arg may be an identifier-based
  # tool reference (e.g., MyTool or Stripe.CreateRefund) that must be lowered
  # to a runtime string. tool.list() has no tool name arg.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: "tool"},
             field: method
           },
           args: args
         },
         scope
       )
       when method in ["call", "list", "schema"] do
    method_atom = String.to_atom(method)

    args_exprs =
      case {method, args} do
        {m, [first_arg | rest_args]} when m in ["call", "schema"] ->
          # Lower tool identifier references to string literals for the runtime
          first_expr = lower_tool_ref_arg(first_arg, scope)
          rest_exprs = Enum.map(rest_args, &generate_expr(&1, scope))
          [first_expr | rest_exprs]

        _ ->
          Enum.map(args, &generate_expr(&1, scope))
      end

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # Call: Skein.Runtime.Tool.method(args..., capabilities)
    :cerl.c_call(
      :cerl.c_atom(:"Elixir.Skein.Runtime.Tool"),
      :cerl.c_atom(method_atom),
      args_exprs ++ [caps_expr]
    )
  end

  # Scoped effect call: process.spawn(...), timer.after(...), event.log(...).
  # The declared capability label (pool/group/stream) is threaded into the
  # runtime call as the first argument (spec §3.2). The first capability of
  # the kind wins; nested agents list their own capabilities before the
  # module's, so an agent-level label overrides the module's.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: namespace},
             field: method
           },
           args: args
         } = call,
         scope
       )
       when is_map_key(@scoped_effect_capability_kinds, namespace) do
    runtime_module = Map.fetch!(@effect_runtime_modules, namespace)
    method_atom = String.to_atom(method)
    args_exprs = generate_effect_args(call, args, scope)

    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    label =
      declared_scope_label(capabilities, Map.fetch!(@scoped_effect_capability_kinds, namespace))

    # Call: RuntimeModule.method(label, args..., capabilities)
    :cerl.c_call(
      :cerl.c_atom(runtime_module),
      :cerl.c_atom(method_atom),
      [:cerl.abstract(label) | args_exprs] ++ [caps_expr]
    )
  end

  # Effect call: http.get(...), http.post(...), etc.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: namespace},
             field: method
           },
           args: args
         } = call,
         scope
       )
       when is_map_key(@effect_runtime_modules, namespace) do
    runtime_module = Map.fetch!(@effect_runtime_modules, namespace)
    method_atom = String.to_atom(method)
    args_exprs = generate_effect_args(call, args, scope)

    # Build capabilities literal from scope
    capabilities = Map.get(scope, :__capabilities__, [])
    caps_expr = generate_capabilities_literal(capabilities)

    # Call: RuntimeModule.method(args..., capabilities)
    :cerl.c_call(
      :cerl.c_atom(runtime_module),
      :cerl.c_atom(method_atom),
      args_exprs ++ [caps_expr]
    )
  end

  # Assert expression: `assert expr` — raises a structured
  # Skein.Runtime.AssertionError on falsy (issue #105). Comparison asserts
  # bind both operands so the failure reports expected vs actual; every
  # assert carries the rendered expression and its source location.
  @comparison_ops [:==, :!=, :<, :>, :<=, :>=]

  defp generate_expr(
         %AST.Assert{
           expr: %AST.BinaryOp{op: op, left: left, right: right} = expr,
           meta: meta
         },
         scope
       )
       when op in @comparison_ops do
    left_var = :cerl.c_var(gen_var())
    right_var = :cerl.c_var(gen_var())
    result_var = :cerl.c_var(gen_var())

    compare =
      :cerl.c_call(
        :cerl.c_atom(:erlang),
        :cerl.c_atom(comparison_erlang_op(op)),
        [left_var, right_var]
      )

    ok_clause = :cerl.c_clause([:cerl.c_atom(true)], :cerl.c_atom(:ok))

    fail_clause =
      :cerl.c_clause(
        [:cerl.c_var(:_AssertVal)],
        raise_assertion_error(op, left_var, right_var, expr, meta)
      )

    :cerl.c_let(
      [left_var],
      generate_expr(left, scope),
      :cerl.c_let(
        [right_var],
        generate_expr(right, scope),
        :cerl.c_let(
          [result_var],
          compare,
          :cerl.c_case(result_var, [ok_clause, fail_clause])
        )
      )
    )
  end

  defp generate_expr(%AST.Assert{expr: expr, meta: meta}, scope) do
    expr_val = generate_expr(expr, scope)
    result_var = :cerl.c_var(gen_var())

    ok_clause = :cerl.c_clause([:cerl.c_atom(true)], :cerl.c_atom(:ok))

    fail_clause =
      :cerl.c_clause(
        [:cerl.c_var(:_AssertVal)],
        raise_assertion_error(nil, :cerl.c_atom(nil), :cerl.c_atom(nil), expr, meta)
      )

    :cerl.c_let(
      [result_var],
      expr_val,
      :cerl.c_case(result_var, [ok_clause, fail_clause])
    )
  end

  # Result/enum variant construction in expression position: Ok(x), Err(e),
  # ChargeSucceeded(id, amount). Mirrors generate_pattern's variant handling
  # so constructed values match their patterns: {:variant_atom, Arg1, ...}.
  # Skein function names are lowercase, so an uppercase call target is
  # always a variant constructor.
  defp generate_expr(%AST.Call{target: %AST.Identifier{name: name}, args: args}, scope)
       when binary_part(name, 0, 1) >= "A" and binary_part(name, 0, 1) <= "Z" do
    case Enum.map(args, &generate_expr(&1, scope)) do
      # Zero-field variants are bare atoms, matching the pattern side
      [] -> :cerl.c_atom(Variant.atom(name))
      args_exprs -> :cerl.c_tuple([:cerl.c_atom(Variant.atom(name)) | args_exprs])
    end
  end

  # Error conversion: ErrName.from(cause) wraps a cause in a declared error
  # variant, e.g. SearchError.from(e) -> {:search_error, E}. This is the
  # spec section 8.4 pattern for implement-block error handling.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: error_name},
             field: "from"
           },
           args: [arg]
         },
         scope
       )
       when binary_part(error_name, 0, 1) >= "A" and binary_part(error_name, 0, 1) <= "Z" do
    :cerl.c_tuple([
      :cerl.c_atom(Variant.atom(error_name)),
      generate_expr(arg, scope)
    ])
  end

  # Dotted enum variant construction: Event.Charge(amount) -> {:charge, Amount}.
  # Stdlib modules (String.upcase, Result.ok, ...) and effect namespaces are
  # matched by earlier clauses, so an Upper.Upper(...) call here is always a
  # variant constructor.
  defp generate_expr(
         %AST.Call{
           target: %AST.FieldAccess{
             subject: %AST.Identifier{name: enum_name},
             field: variant_name
           },
           args: args
         },
         scope
       )
       when binary_part(enum_name, 0, 1) >= "A" and binary_part(enum_name, 0, 1) <= "Z" and
              binary_part(variant_name, 0, 1) >= "A" and binary_part(variant_name, 0, 1) <= "Z" do
    case Enum.map(args, &generate_expr(&1, scope)) do
      # Zero-field variants are bare atoms, matching the pattern side
      [] -> :cerl.c_atom(Variant.atom(variant_name))
      args_exprs -> :cerl.c_tuple([:cerl.c_atom(Variant.atom(variant_name)) | args_exprs])
    end
  end

  # Function call
  defp generate_expr(%AST.Call{target: %AST.Identifier{name: name}, args: args}, scope) do
    args_exprs = Enum.map(args, &generate_expr(&1, scope))
    fn_arities = Map.get(scope, :__fn_arities__, %{})

    case Map.get(fn_arities, name) do
      nil ->
        target_expr = generate_expr(%AST.Identifier{name: name, meta: %{}}, scope)
        generate_call(target_expr, args_exprs)

      _arity ->
        # Known local function: use c_fname for proper Core Erlang local call
        fname = :cerl.c_fname(String.to_atom(name), length(args_exprs))
        :cerl.c_apply(fname, args_exprs)
    end
  end

  defp generate_expr(%AST.Call{target: target, args: args}, scope) do
    target_expr = generate_expr(target, scope)
    args_exprs = Enum.map(args, &generate_expr(&1, scope))
    generate_call(target_expr, args_exprs)
  end

  # Agent state access in nested expression positions (let values, call
  # args, match subjects). The top-level case is handled by
  # generate_agent_expr; this clause covers everything routed through plain
  # generate_expr. A user binding named "state" takes precedence.
  defp generate_expr(
         %AST.FieldAccess{subject: %AST.Identifier{name: "state"}, field: field},
         %{__state_var__: state_var} = scope
       )
       when not is_map_key(scope, "state") do
    :cerl.c_call(
      :cerl.c_atom(:erlang),
      :cerl.c_atom(:map_get),
      [:cerl.c_atom(String.to_atom(field)), :cerl.c_var(state_var)]
    )
  end

  # The whole state of an agent
  defp generate_expr(%AST.Identifier{name: "state"}, %{__state_var__: state_var} = scope)
       when not is_map_key(scope, "state") do
    :cerl.c_var(state_var)
  end

  # Zero-field enum variant reference: Status.Active -> :active. Stdlib
  # and effect namespaces only have lowercase fields, so Upper.Upper here
  # is always a variant reference (the analyzer has already validated it).
  defp generate_expr(
         %AST.FieldAccess{subject: %AST.Identifier{name: enum_name}, field: variant_name},
         _scope
       )
       when binary_part(enum_name, 0, 1) >= "A" and binary_part(enum_name, 0, 1) <= "Z" and
              binary_part(variant_name, 0, 1) >= "A" and binary_part(variant_name, 0, 1) <= "Z" do
    :cerl.c_atom(Variant.atom(variant_name))
  end

  # Unreachable for analyzer-accepted programs: a bare Module.field
  # value that is not an enum variant (handled above) is a structured analyzer
  # error, never an unbound Core variable.
  defp generate_expr(
         %AST.FieldAccess{subject: %AST.Identifier{name: <<c, _::binary>> = name}, field: field} =
           node,
         _scope
       )
       when c in ?A..?Z do
    raise codegen_invariant_error("'#{name}.#{field}' is not a value", node)
  end

  # Field access. A declared record has the field, under its atom. Anything else
  # may be data that came in as JSON, or may not have the field.
  defp generate_expr(%AST.FieldAccess{subject: subject, field: field} = node, scope) do
    name = :cerl.c_atom(String.to_atom(field))
    subject_expr = generate_expr(subject, scope)

    if declared_field?(node, scope) do
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:map_get), [name, subject_expr])
    else
      :cerl.c_call(
        :cerl.c_atom(:"Elixir.Skein.Runtime.Dynamic"),
        :cerl.c_atom(:field),
        [subject_expr, name]
      )
    end
  end

  # Literals
  defp generate_expr(%AST.IntLit{value: value}, _scope) do
    :cerl.c_int(value)
  end

  defp generate_expr(%AST.FloatLit{value: value}, _scope) do
    :cerl.c_float(value)
  end

  defp generate_expr(%AST.BoolLit{value: value}, _scope) do
    :cerl.c_atom(value)
  end

  defp generate_expr(%AST.StringLit{segments: []}, _scope) do
    :cerl.abstract("")
  end

  defp generate_expr(%AST.StringLit{segments: [{:literal, text}]}, _scope) do
    :cerl.abstract(text)
  end

  defp generate_expr(%AST.StringLit{segments: segments}, scope) do
    # String with interpolation: build iolist and call erlang:iolist_to_binary/1.
    # Interpolation segments are ordinary AST nodes (Identifier/FieldAccess),
    # so the regular expression generator handles them — including agent
    # state access via the __state_var__ scope.
    parts =
      Enum.map(segments, fn
        {:literal, text} ->
          :cerl.abstract(text)

        {:interpolation, expr} ->
          interpolation_to_binary(generate_expr(expr, scope))
      end)

    iolist = :cerl.make_list(parts)

    :cerl.c_call(
      :cerl.c_atom(:erlang),
      :cerl.c_atom(:iolist_to_binary),
      [iolist]
    )
  end

  # List literal
  defp generate_expr(%AST.ListLit{elements: elements}, scope) do
    elements
    |> Enum.map(&generate_expr(&1, scope))
    |> :cerl.make_list()
  end

  # A map literal is a `Map[String, T]`, so its keys are strings, like those of
  # every other map in a program. Atom keys are for records, whose fields are
  # known when the program is compiled.
  defp generate_expr(%AST.MapLit{entries: entries}, scope) do
    entries
    |> Enum.map(fn {key, value} ->
      :cerl.c_map_pair(:cerl.abstract(key), generate_expr(value, scope))
    end)
    |> :cerl.c_map()
  end

  # Record literal: same atom-keyed map representation as user-type values, so
  # field access (map_get) reads it back. The type name is analyzer-only.
  # Constructed records are TOTAL (#294): the analyzer's Option-field plan
  # (some_fields/none_fields) makes present Option fields `{:some, v}` and
  # injects `:none` for absent ones — the identical representation JSON
  # decode, the store read path, and tool outputs produce.
  # The body of an `HttpResponse` is what a server would have sent, so it is put
  # in JSON form here, where the type of the value is known.
  defp generate_expr(
         %AST.RecordLit{fields: fields, some_fields: some_fields, none_fields: none_fields} = lit,
         scope
       ) do
    some_fields = some_fields || []
    json_fields = json_fields(lit, scope)
    types = lit.field_types || Enum.map(fields, fn _ -> :unknown end)

    pairs =
      Enum.zip_with(fields, types, fn {key, value}, type ->
        value_expr = generate_expr(value, scope)

        value_expr =
          cond do
            key in some_fields -> :cerl.c_tuple([:cerl.c_atom(:some), value_expr])
            key in json_fields -> generate_json(value_expr, type, :encode, scope)
            true -> value_expr
          end

        :cerl.c_map_pair(:cerl.c_atom(String.to_atom(key)), value_expr)
      end)

    none_pairs =
      Enum.map(none_fields || [], fn key ->
        :cerl.c_map_pair(:cerl.c_atom(String.to_atom(key)), :cerl.c_atom(:none))
      end)

    :cerl.c_map(pairs ++ none_pairs)
  end

  # Identifier
  defp generate_expr(%AST.Identifier{name: name}, scope)
       when binary_part(name, 0, 1) >= "A" and binary_part(name, 0, 1) <= "Z" do
    case Map.get(scope, name) do
      # Bindings are lowercase by grammar, so an unbound uppercase
      # identifier is a zero-field variant reference (analyzer-validated)
      nil -> :cerl.c_atom(Variant.atom(name))
      var -> :cerl.c_var(var)
    end
  end

  defp generate_expr(%AST.Identifier{name: name} = node, scope) do
    case Map.get(scope, name) do
      nil ->
        # Unreachable for analyzer-accepted programs (#293 / B4): every
        # unresolved identifier is a structured analyzer error. Emitting a
        # variable here would be an unbound Core var that fails BEAM
        # compilation far from the cause — fail loudly at the source instead.
        raise codegen_invariant_error("identifier '#{name}' is not bound in scope", node)

      var ->
        :cerl.c_var(var)
    end
  end

  # FnRef — generate a proper function reference (lambda wrapper around local function)
  defp generate_expr(%AST.FnRef{name: name}, scope) do
    fn_arities = Map.get(scope, :__fn_arities__, %{})

    case Map.get(fn_arities, name) do
      nil ->
        # Unreachable for analyzer-accepted programs (#293 / B4): an
        # unresolved `&fn` reference is a structured E0010.
        raise codegen_invariant_error(
                "function reference '&#{name}' has no local fn",
                %AST.FnRef{name: name}
              )

      arity ->
        # Known local function — wrap in a lambda so it's a passable function value
        args =
          for i <- 0..max(arity - 1, 0)//1,
              arity > 0,
              do: :cerl.c_var(String.to_atom("_FnRef_#{i}"))

        fname = :cerl.c_fname(String.to_atom(name), arity)
        :cerl.c_fun(args, :cerl.c_apply(fname, args))
    end
  end

  # ------------------------------------------------------------------
  # Tool reference lowering helpers
  # ------------------------------------------------------------------

  # Lower a tool reference argument to a runtime string.
  # ToolRef nodes (produced by the parser) carry the full dotted name directly.
  defp lower_tool_ref_arg(%AST.ToolRef{name: name}, _scope) do
    :cerl.abstract(name)
  end

  defp lower_tool_ref_arg(expr, scope), do: generate_expr(expr, scope)

  # ------------------------------------------------------------------
  # Match arm generation
  # ------------------------------------------------------------------

  # `generate_body` is generate_expr/2, or generate_agent_expr/2 in the body of
  # an agent handler.
  defp generate_match(subject_expr, arms, scope, generate_body) do
    case Enum.split_while(arms, &clause_guard?(&1.guard, scope)) do
      {arms, []} ->
        clauses = Enum.map(arms, &generate_match_arm(&1, scope, generate_body))
        :cerl.c_case(subject_expr, ensure_catch_all(clauses, arms))

      # This arm tests its guard as the first thing in its body. If the pattern
      # or the guard fails, the match goes on with the arms after it.
      {before, [%AST.MatchArm{pattern: pattern, guard: guard, body: body} | rest]} ->
        subject_var = :cerl.c_var(gen_var())
        rest_var = :cerl.c_var(gen_var())
        try_rest = :cerl.c_apply(rest_var, [])

        {pat, arm_scope} = generate_pattern(pattern, scope)

        guarded_body =
          :cerl.c_case(generate_expr(guard, arm_scope), [
            :cerl.c_clause([:cerl.c_atom(true)], generate_body.(body, arm_scope)),
            :cerl.c_clause([:cerl.c_var(gen_var())], try_rest)
          ])

        clauses =
          Enum.map(before, &generate_match_arm(&1, scope, generate_body)) ++
            [
              :cerl.c_clause([pat], guarded_body),
              :cerl.c_clause([:cerl.c_var(gen_var())], try_rest)
            ]

        rest_fun = :cerl.c_fun([], generate_match(subject_var, rest, scope, generate_body))

        :cerl.c_let(
          [subject_var],
          subject_expr,
          :cerl.c_let([rest_var], rest_fun, :cerl.c_case(subject_var, clauses))
        )
    end
  end

  defp generate_match_arm(%AST.MatchArm{} = arm, scope, generate_body) do
    {pat, arm_scope} = generate_pattern(arm.pattern, scope)
    body_expr = generate_body.(arm.body, arm_scope)

    case arm.guard do
      nil -> :cerl.c_clause([pat], body_expr)
      guard -> :cerl.c_clause([pat], generate_expr(guard, arm_scope), body_expr)
    end
  end

  # The BEAM allows only a few built-in calls in the guard of a clause. The
  # analyzer keeps Skein guards to expressions that lower to those, with one
  # exception: a field of a value whose type is not known is looked up by a
  # function of the runtime.
  defp clause_guard?(nil, _scope), do: true

  defp clause_guard?(%AST.FieldAccess{subject: subject} = node, scope),
    do: declared_field?(node, scope) and clause_guard?(subject, scope)

  defp clause_guard?(%AST.BinaryOp{left: left, right: right}, scope),
    do: clause_guard?(left, scope) and clause_guard?(right, scope)

  defp clause_guard?(%AST.UnaryOp{operand: operand}, scope), do: clause_guard?(operand, scope)
  defp clause_guard?(_leaf, _scope), do: true

  # A field that is certain to be there: of a declared record, or of the state
  # of an agent. An enum variant looks like a field access too.
  defp declared_field?(%AST.FieldAccess{subject_type: {:user_type, _}}, _scope), do: true

  defp declared_field?(%AST.FieldAccess{subject: %AST.Identifier{name: "state"}}, scope),
    do: is_map_key(scope, :__state_var__) and not is_map_key(scope, "state")

  defp declared_field?(
         %AST.FieldAccess{subject: %AST.Identifier{name: <<c, _::binary>>}},
         _scope
       ),
       do: c in ?A..?Z

  defp declared_field?(_node, _scope), do: false

  defp ensure_catch_all(clauses, arms) do
    exhaustive? =
      Enum.any?(arms, fn %AST.MatchArm{pattern: pattern, guard: guard} ->
        is_nil(guard) and catch_all_pattern?(pattern)
      end)

    if exhaustive?, do: clauses, else: clauses ++ [no_match_clause()]
  end

  # The last clause of a case whose other clauses can all fail. Without it the
  # OTP compiler has no way out of the case, and rejects the module or crashes.
  # It raises the usual error of a match that covers nothing (case_clause).
  defp no_match_clause do
    value = :cerl.c_var(gen_var())

    raise_case_clause =
      :cerl.c_call(
        :cerl.c_atom(:erlang),
        :cerl.c_atom(:error),
        [:cerl.c_tuple([:cerl.c_atom(:case_clause), value])]
      )

    :cerl.c_clause([value], raise_case_clause)
  end

  defp catch_all_pattern?(%AST.Wildcard{}), do: true

  defp catch_all_pattern?(%AST.Identifier{name: name}) do
    first_char = String.at(name, 0)
    first_char != String.upcase(first_char) or first_char == "_"
  end

  defp catch_all_pattern?(_), do: false

  defp generate_pattern(%AST.BoolLit{value: value}, scope) do
    {:cerl.c_atom(value), scope}
  end

  defp generate_pattern(%AST.IntLit{value: value}, scope) do
    {:cerl.c_int(value), scope}
  end

  # String literals in pattern position must be Core Erlang binary patterns
  # (one 8-bit segment per byte) — a plain binary c_literal in a clause
  # pattern crashes the BEAM compiler's core_to_ssa pass.
  defp generate_pattern(%AST.StringLit{segments: []}, scope) do
    {:cerl.c_binary([]), scope}
  end

  defp generate_pattern(%AST.StringLit{segments: [{:literal, text}]}, scope) do
    segments =
      for <<byte <- text>> do
        :cerl.c_bitstr(
          :cerl.c_int(byte),
          :cerl.c_int(8),
          :cerl.c_int(1),
          :cerl.c_atom(:integer),
          :cerl.abstract([:unsigned, :big])
        )
      end

    {:cerl.c_binary(segments), scope}
  end

  defp generate_pattern(%AST.Identifier{name: name}, scope) do
    first_char = String.at(name, 0)

    if first_char == String.upcase(first_char) and first_char != "_" do
      # Uppercase identifier in pattern position: enum variant atom match
      # "Active" -> :active, "ChargeSucceeded" -> :charge_succeeded
      atom = Variant.atom(name)
      {:cerl.c_atom(atom), scope}
    else
      # Lowercase identifier: variable binding
      vname = var_name(name)
      {:cerl.c_var(vname), Map.put(scope, name, vname)}
    end
  end

  defp generate_pattern(%AST.Wildcard{}, scope) do
    {:cerl.c_var(gen_var()), scope}
  end

  # Enum variant pattern: Variant(arg1, arg2, ...) or Enum.Variant(arg1, arg2, ...)
  # Compiles to a tuple pattern: {:variant_name, Arg1, Arg2, ...}
  defp generate_pattern(%AST.Call{target: %AST.Identifier{name: name}, args: args}, scope) do
    variant_atom = Variant.atom(name)

    {arg_patterns, final_scope} =
      Enum.reduce(args, {[], scope}, fn arg, {pats, sc} ->
        {pat, new_sc} = generate_pattern(arg, sc)
        {[pat | pats], new_sc}
      end)

    tuple_elements = [:cerl.c_atom(variant_atom) | Enum.reverse(arg_patterns)]
    {:cerl.c_tuple(tuple_elements), final_scope}
  end

  # ------------------------------------------------------------------
  # Interpolation
  # ------------------------------------------------------------------

  # Interpolated expressions reach codegen without a static type (scope maps
  # names to Core Erlang vars only), so the to-string coercion dispatches on
  # the runtime type: binaries pass through; Int/Float/Bool render their
  # canonical text forms (Float via :short, matching Stdlib Float.to_string/1).
  defp interpolation_to_binary(value_expr) do
    var = :cerl.c_var(gen_var())

    type_check = fn predicate ->
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(predicate), [var])
    end

    as_int =
      :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(:integer_to_binary), [var])

    as_float =
      :cerl.c_call(
        :cerl.c_atom(:erlang),
        :cerl.c_atom(:float_to_binary),
        [var, :cerl.abstract([:short])]
      )

    as_atom =
      :cerl.c_call(
        :cerl.c_atom(:erlang),
        :cerl.c_atom(:atom_to_binary),
        [var, :cerl.c_atom(:utf8)]
      )

    unsupported =
      :cerl.c_call(
        :cerl.c_atom(:erlang),
        :cerl.c_atom(:error),
        [:cerl.c_tuple([:cerl.c_atom(:unsupported_interpolation), var])]
      )

    coerced =
      [
        {:is_binary, var},
        {:is_integer, as_int},
        {:is_float, as_float},
        {:is_atom, as_atom}
      ]
      |> List.foldr(unsupported, fn {predicate, result}, fallback ->
        :cerl.c_case(type_check.(predicate), [
          :cerl.c_clause([:cerl.c_atom(true)], result),
          :cerl.c_clause([:cerl.c_atom(false)], fallback)
        ])
      end)

    :cerl.c_let([var], value_expr, coerced)
  end

  # ------------------------------------------------------------------
  # Capabilities literal for passing to runtime
  # ------------------------------------------------------------------

  defp generate_capabilities_literal(capabilities) do
    caps_list =
      Enum.map(capabilities, fn %AST.Capability{kind: kind, params: params} ->
        param_strings = Enum.map(params, &AST.capability_param_to_string/1)

        kind_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:kind),
            :cerl.abstract(kind)
          )

        params_pair =
          :cerl.c_map_pair(
            :cerl.c_atom(:params),
            :cerl.abstract(param_strings)
          )

        :cerl.c_map([kind_pair, params_pair])
      end)

    :cerl.make_list(caps_list)
  end

  # ------------------------------------------------------------------
  # JSON Schema resolution for json[T]
  # ------------------------------------------------------------------

  # The JSON Schema for a typed store table (C5/#255): resolve the
  # capability's record-type param against the module's type declarations.
  # nil when unresolvable — the analyzer (E0043) rejects such programs, so
  # this is unreachable for accepted code; nil makes the runtime skip
  # validation rather than crash if it ever regresses.
  defp store_table_schema(table_name, scope) do
    capabilities = Map.get(scope, :__capabilities__, [])
    type_decls = Map.get(scope, :__type_decls__, %{})

    with %AST.Capability{params: [_, %AST.Identifier{name: type_name} | _]} <-
           Enum.find(capabilities, fn
             %AST.Capability{
               kind: "store.table",
               params: [%AST.StringLit{segments: [literal: ^table_name]} | _]
             } ->
               true

             _ ->
               false
           end),
         %AST.TypeDecl{} <- Map.get(type_decls, type_name) do
      json_schema_for(%AST.TypeRef{name: type_name, params: [], meta: %{}}, scope)
    else
      _ -> nil
    end
  end

  # The record type's @primary field name for a typed table (#340). The
  # analyzer (E0043) guarantees exactly one; "id" is the safe fallback if
  # this ever regresses (matching put/3-4's direct-caller default).
  defp store_table_primary(table_name, scope) do
    capabilities = Map.get(scope, :__capabilities__, [])
    type_decls = Map.get(scope, :__type_decls__, %{})

    with %AST.Capability{params: [_, %AST.Identifier{name: type_name} | _]} <-
           Enum.find(capabilities, fn
             %AST.Capability{
               kind: "store.table",
               params: [%AST.StringLit{segments: [literal: ^table_name]} | _]
             } ->
               true

             _ ->
               false
           end),
         %AST.TypeDecl{fields: fields} <- Map.get(type_decls, type_name),
         %AST.Field{name: primary_name} <-
           Enum.find(fields, fn %AST.Field{annotations: annotations} ->
             Enum.any?(annotations || [], &(&1.name == "primary"))
           end) do
      primary_name
    else
      _ -> "id"
    end
  end

  # Build the JSON Schema for a `json[T]` type parameter. The full
  # declaration map is threaded as the resolution env so SchemaGen can
  # inline nested record/enum-typed fields (rather than emitting a bare
  # `{"type": "object"}`); this is what lets the runtime coerce nested
  # objects to atom keys recursively for both req.json[T] and llm.json[T].
  defp json_schema_for(%AST.TypeRef{} = type_ref, scope) do
    SchemaGen.type_to_schema(type_ref, schema_env(Map.get(scope, :__type_decls__, %{})))
  end

  # The fields of a builtin record that hold whatever a server sent. No type in a
  # program can be declared as "dynamic".
  defp json_fields(%AST.RecordLit{type_name: name}, scope) do
    case scope |> Map.get(:__type_decls__, %{}) |> Map.get(name) do
      %AST.TypeDecl{fields: fields} -> for %{type: %{name: "dynamic"}} = f <- fields, do: f.name
      _ -> []
    end
  end

  # Convert the collected declarations into the tagged env shape SchemaGen
  # expects (`%{name => {:type, decl} | {:enum, decl}}`).
  defp schema_env(type_decls) do
    Map.new(type_decls, fn
      {name, %AST.TypeDecl{} = decl} -> {name, {:type, decl}}
      {name, %AST.EnumDecl{} = decl} -> {name, {:enum, decl}}
    end)
  end

  # ------------------------------------------------------------------
  # Call resolution
  # ------------------------------------------------------------------

  # Resolve a call: if the target looks like a module function, use c_call
  defp generate_call(target_expr, args) do
    # For local function calls (within the same module), use c_apply
    :cerl.c_apply(target_expr, args)
  end

  # ------------------------------------------------------------------
  # Sequence (list of expressions with let-bindings)
  # ------------------------------------------------------------------

  defp generate_sequence([expr], scope) do
    generate_expr(expr, scope)
  end

  defp generate_sequence([%AST.Let{name: name, value: value} | rest], scope) do
    vname = var_name(name)
    new_scope = Map.put(scope, name, vname)
    value_expr = generate_expr(value, scope)
    body = generate_sequence(rest, new_scope)
    :cerl.c_let([:cerl.c_var(vname)], value_expr, body)
  end

  defp generate_sequence([expr | rest], scope) do
    # Non-binding expression in a sequence: evaluate for side effects
    val = generate_expr(expr, scope)
    body = generate_sequence(rest, scope)
    discard_var = :cerl.c_var(gen_var())
    :cerl.c_let([discard_var], val, body)
  end

  # ------------------------------------------------------------------
  # Variable naming: snake_case -> CamelCase
  # ------------------------------------------------------------------

  defp var_name(name) when is_binary(name) do
    name
    |> String.split("_")
    |> Enum.map(&String.capitalize/1)
    |> Enum.join()
    |> String.to_atom()
  end

  # Generate a unique variable name to avoid conflicts.
  #
  # The counter lives in the process dictionary because threading it through
  # every generate_* function would touch dozens of signatures. It is reset
  # at each generate/1 entry point so state never leaks between compilations
  # and generated names stay deterministic per module. Uniqueness only needs
  # to hold within a single compilation, and a process runs one compilation
  # at a time.
  defp gen_var do
    counter = Process.get(:skein_var_counter, 0)
    Process.put(:skein_var_counter, counter + 1)
    String.to_atom("_skein_#{counter}")
  end

  defp reset_var_counter do
    Process.put(:skein_var_counter, 0)
    :ok
  end

  # ------------------------------------------------------------------
  # Operator mapping
  # ------------------------------------------------------------------

  # `decided` is the result when the left side alone gives the answer, and
  # `right` the result when it does not. A left side that is not a Bool, which is
  # possible only for a value whose type is not known, is an error.
  defp generate_short_circuit(op, left, decided, right) do
    {when_true, when_false} = if op == :&&, do: {right, decided}, else: {decided, right}
    not_bool = :cerl.c_var(gen_var())
    error = generate_operator_call(erlang_op(op), [not_bool, :cerl.c_atom(op == :&&)])

    :cerl.c_case(left, [
      :cerl.c_clause([:cerl.c_atom(true)], when_true),
      :cerl.c_clause([:cerl.c_atom(false)], when_false),
      :cerl.c_clause([not_bool], error)
    ])
  end

  # An operand is bound to a variable first. The Erlang compiler expects that the
  # arguments of a built-in operator are plain values: it knows that a comparison
  # cannot fail and removes the `try` around one, and that `try` is what stops an
  # early return by a `?` in an operand.
  defp generate_operator_call(operator, operands) do
    vars = Enum.map(operands, fn _ -> :cerl.c_var(gen_var()) end)
    call = :cerl.c_call(:cerl.c_atom(:erlang), :cerl.c_atom(operator), vars)

    vars
    |> Enum.zip(operands)
    |> Enum.reverse()
    |> Enum.reduce(call, fn {var, operand}, body -> :cerl.c_let([var], operand, body) end)
  end

  defp erlang_op(:+), do: :+
  defp erlang_op(:-), do: :-
  defp erlang_op(:*), do: :*
  defp erlang_op(:/), do: :div
  defp erlang_op(:==), do: :==
  defp erlang_op(:!=), do: :"/="
  defp erlang_op(:<), do: :<
  defp erlang_op(:>), do: :>
  defp erlang_op(:<=), do: :"=<"
  defp erlang_op(:>=), do: :>=
  defp erlang_op(:&&), do: :and
  defp erlang_op(:||), do: :or
end
