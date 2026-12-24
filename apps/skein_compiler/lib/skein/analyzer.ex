defmodule Skein.Analyzer do
  @moduledoc """
  Checks a Skein program: names, types, capabilities, agents and tests.

  `analyze/2` gives back the errors, or the program with what the code generator
  needs to know about it. The modules under `Skein.Analyzer` hold the checks of one
  subject each, such as the phases of an agent.

  Section 7 of `docs/SKEIN_SPEC.md` lists the error codes and what they mean.
  """

  alias Skein.AST
  alias Skein.Error

  alias Skein.Analyzer.AgentChecks
  alias Skein.Analyzer.Annotations
  alias Skein.Analyzer.Arguments
  alias Skein.Analyzer.Assertions
  alias Skein.Analyzer.Capabilities
  alias Skein.Analyzer.JsonKeys
  alias Skein.Analyzer.Library
  alias Skein.Analyzer.Names
  alias Skein.Analyzer.Patterns
  alias Skein.Analyzer.Purity
  alias Skein.Analyzer.Requests
  alias Skein.Analyzer.SupervisorChecks
  alias Skein.Analyzer.Scenarios
  alias Skein.Analyzer.ToolInputs
  alias Skein.Analyzer.Warnings
  alias Skein.CodeGen.Variant

  # What `state` is in the handler of an agent: see `AgentChecks.state_record/1`.
  @agent_state {:user_type, "state"}

  # The records that the parameter of an HTTP handler is made of
  @request_types Requests.types()

  @reserved Skein.Lexer.keywords()

  @type skein_type ::
          :int
          | :float
          | :string
          | :bool
          | :uuid
          | :instant
          | :duration
          | :email
          | :url
          | {:option, skein_type}
          | {:result, skein_type, skein_type}
          | {:list, skein_type}
          | {:map, skein_type, skein_type}
          | {:set, skein_type}
          | {:user_type, String.t()}
          | {:enum, String.t()}
          | {:fn, [skein_type], skein_type}
          | :json
          | :dynamic
          | :unknown
          | {:widened, skein_type, skein_type}
          # The output of a tool: an object with the type of each field, which
          # decides how the field is written as JSON. The output of a tool in
          # another module is known only when the program runs, so there the tool
          # and the path to the value in its output stand in for the types. A
          # value with such a path checks like :dynamic.
          #
          # In {:map, _, {:fields, types}} it is what a map literal holds. Such a
          # map fits a `Map[String, V]` if each of its values is a `V`. The slot
          # of the key is :dynamic if it was taken out of a list or an Option, and
          # then its fields can be read as if it were a record. If the literal is
          # one of several, a field can have several types and be missing
          # (`Skein.Analyzer.Library.alternatives/1`).
          | {:fields,
             %{String.t() => skein_type | {:either, [skein_type | :absent]}}
             | {:tool, String.t(), [String.t()]}}
          # In {:map, key, {:values, types}} it is what a map holds that is built on
          # a map literal, with a name that only the running program knows. It has
          # values of these types.
          | {:values, [skein_type]}

  # ------------------------------------------------------------------
  # Effect tables. They all come from `Skein.EffectABI`: to change a shape, change the
  # entry there. Tests compare those entries with section 6 of the spec and with what
  # the runtime returns.
  # ------------------------------------------------------------------

  # namespace => required capability (nil = always available, e.g. trace)
  @effect_namespaces Skein.EffectABI.effect_namespaces()

  # namespace => known methods
  @effect_methods Skein.EffectABI.effect_methods()

  # Store operations: store.<table>.<method>(...)
  @store_methods Skein.EffectABI.store_methods()

  # Response constructors: respond.<name>(status, body)
  @respond_functions ["html", "json", "text"]
  @respond_params [%{name: "status", optional: false}, %{name: "body", optional: false}]

  # The return type of each effect (spec §6). It is `Result[T, E]` for nearly all of
  # them, so a missing `!`, `?` or `match` is an error here and not a crash later. A
  # part that the spec leaves open, such as what memory holds, is `:dynamic`. That may
  # cross a declared boundary, and `:unknown` (inference found no type) may not.
  # `llm.json[T]` is not in this table: its type is in the call.
  @effect_return_types Skein.EffectABI.effect_return_types()

  # The return types of store.<table>.<method> for a table without a valid declaration,
  # see `store_call_type/6`. The type of its records is not known.
  @store_return_types Skein.EffectABI.store_return_types()

  # The target of `trace.annotate(...)`
  defguardp is_annotate(target)
            when is_struct(target, AST.FieldAccess) and target.field == "annotate" and
                   is_struct(target.subject, AST.Identifier) and target.subject.name == "trace"

  # Words of other languages. Where an expression is expected they would be reported as
  # unknown variables, so each has a hint with what Skein uses instead: a form to fill in,
  # or `{:replace, text}` if that text can stand in the place of the word.
  @match_form "match condition {\n  true -> ...\n  false -> ...\n}"
  @other_words (for {words, hint, instead} <- [
                      {~w(switch case),
                       "Write 'match', and '->' in each arm: match value { pattern -> ... _ -> ... }",
                       "match value {
  pattern -> ...
  _ -> ...
}"},
                      {~w(if else elif then cond unless),
                       "Skein has no '%{word}'; conditionals are 'match' on Bool, e.g. " <>
                         "match cond { true -> ... false -> ... }", @match_form},
                      {~w(return),
                       "Remove the word: Skein has no 'return' statement; a function returns " <>
                         "the value of its last expression", nil},
                      {~w(null nil undefined),
                       "Skein has no '%{word}'. What can be missing is an Option[T]: a record " <>
                         "leaves the field out, and a match on Some and None reads it", nil},
                      {~w(for foreach while loop),
                       "Skein has no loops. List.map, List.filter and List.reduce call a fn for " <>
                         "each element, and a fn can call itself", "List.map(list, &name)"},
                      {~w(throw raise panic),
                       "Skein has no exceptions. A fn that can fail gives a Result: Ok(value) " <>
                         "or Err(reason)", "Err(reason)"},
                      {~w(try catch except rescue),
                       "Skein has no exceptions. What can fail gives a Result: match it on Ok " <>
                         "and Err, or write '?' after the call to hand on the Err",
                       "match call(...) {\n  Ok(value) -> ...\n  Err(reason) -> ...\n}"},
                      {~w(async await),
                       "Remove the word: every call waits for its result. process.spawn runs a " <>
                         "fn in the background", nil},
                      {~w(new),
                       "Remove the word, and write the fields in braces: Type { field: value }",
                       "Type { field: value }"},
                      {~w(function lambda fun),
                       "Skein has no functions without a name: declare a fn in the module and " <>
                         "pass &name", "&name"},
                      {~w(print println printf puts console),
                       "A program has no output of its own. trace.annotate(\"key\", value) puts " <>
                         "a value into the trace, which 'skein trace' shows",
                       "trace.annotate(\"key\", value)"},
                      {~w(end), "Remove the word: a block ends with '}'", {:replace, ""}},
                      {~w(and), "Write '&&'", {:replace, "&&"}},
                      {~w(or), "Write '||'", {:replace, "||"}},
                      {~w(not), "Write '!' in front of the value", {:replace, "!"}}
                    ],
                    word <- words,
                    into: %{} do
                  {word, {String.replace(hint, "%{word}", word), instead}}
                end)

  # Modules of Elixir and JavaScript, which a Skein program cannot call
  @other_modules ~w(IO Logger Console System DateTime NaiveDateTime Date JSON Jason UUID Enum
                    Stream File GenServer Kernel)

  # The functions of the standard library, with their types (spec §5)
  @stdlib_registry Library.signatures()
  @stdlib_modules Map.keys(@stdlib_registry)

  # Environment tracks types, functions, variables, and capabilities in scope
  @type env :: %{
          module_name: String.t() | nil,
          types: %{String.t() => :builtin | AST.TypeDecl.t()},
          enums: %{String.t() => AST.EnumDecl.t()},
          functions: %{String.t() => %{params: [AST.Field.t()], return_type: skein_type}},
          variables: %{String.t() => skein_type},
          capabilities: [AST.Capability.t()],
          tool_error_names: [String.t()],
          tool_inputs: %{String.t() => ToolInputs.tool()},
          tool_outputs: %{String.t() => skein_type},
          current_fn_return_type: skein_type | nil,
          file: String.t()
        }

  @builtin_types %{
    "Int" => :int,
    "Float" => :float,
    "String" => :string,
    "Bool" => :bool,
    "Uuid" => :uuid,
    "Instant" => :instant,
    "Duration" => :duration,
    "Email" => :email,
    "Url" => :url,
    # Any JSON value: object, array, string, number, bool or null.
    "Json" => :json
  }

  # Types of the effects API (spec section 6) that a program can name, in the signature
  # of a fn for example, and the error of `req.json[T]()`. `builtin_type_decls/0` has the
  # fields of that one and of the four types for stand-ins. The error enums, such as
  # HttpError, are not here: `builtin_enum_decls/0` makes real enums of them.
  @effect_type_names ~w(
    ToolInfo ToolName
    HttpRequest HttpResponse LlmRequest LlmResponse
    JsonError
  )

  # The types that take others as parameters, and what the spec calls these
  @type_parameters %{
    "Option" => ["T"],
    "Result" => ["T", "E"],
    "List" => ["T"],
    "Map" => ["K", "V"],
    "Set" => ["T"]
  }

  @builtin_type_names Map.keys(@builtin_types) ++
                        Map.keys(@type_parameters) ++ @effect_type_names

  # No type or enum of a program can have one of these names.
  @taken_type_names @builtin_type_names ++ Map.keys(Skein.EffectABI.error_enums())

  @doc """
  Checks a program. `:source_text` is its text, which the errors quote. `:tools` are the tools
  of other files (`tools/1`), if the program is part of a project.
  """
  @spec analyze(AST.Module.t() | AST.Agent.t(), keyword()) ::
          {:ok, AST.Module.t() | AST.Agent.t()} | {:error, [Error.t()]}
  def analyze(ast, opts \\ [])

  def analyze(%AST.Module{} = ast, opts) do
    # Before anything else: every capability is of a kind Skein has (E0044), and
    # names a target that a call can have (E0048). The passes below see a wrong one
    # as the one that was meant.
    {ast, declaration_errors} = Capabilities.resolve_declarations(ast)

    start_type_notes()
    env = ast |> build_initial_env() |> put_source_text(opts) |> put_tools(opts)

    # Pass 0a: Put named arguments in order. The later passes and the code generator
    # only see positional ones.
    {ast, errors} = resolve_named_args(ast, env)
    errors = declaration_errors ++ errors

    # Pass 0b: Mark the Option fields of each record literal. The code generator wraps
    # the ones that are given in Some and sets the others to None, so a record always
    # has all of its fields.
    ast = annotate_record_literals(ast, env)

    nested_agents = Enum.filter(ast.declarations, &match?(%AST.Agent{}, &1))

    # Fn-shaped views of test/scenario/golden bodies, for the passes below
    # that only look at fn and handler bodies.
    test_views = test_decl_views(ast.declarations)

    # Pass 0: Check for duplicate definitions
    errors = errors ++ check_duplicate_definitions(ast.declarations, env)
    errors = errors ++ Enum.flat_map(ast.declarations, &check_type_name(&1, env))
    errors = errors ++ Enum.flat_map(ast.declarations, &check_duplicate_variants(&1, env))
    errors = errors ++ Enum.flat_map(ast.declarations, &check_duplicate_variant_fields(&1, env))

    # An agent inside the module has a run of its own (Pass 9)
    own_declarations = Enum.reject(ast.declarations, &match?(%AST.Agent{}, &1))
    errors = errors ++ Names.check_duplicates(own_declarations, env)
    errors = errors ++ Names.check_routes(own_declarations, env)
    errors = errors ++ Names.check_triggers(own_declarations, env)
    errors = errors ++ Names.check_reserved(ast.declarations, nested_agents != [], env)

    # Pass 1: Validate type and enum declarations, and each type that is written anywhere
    errors = errors ++ validate_declarations(ast.declarations, env)
    errors = errors ++ check_written_types(own_declarations, env)

    # Pass 2: Type-check function bodies
    errors = errors ++ check_functions(ast.declarations, env)

    # Pass 2b: Type-check handler bodies
    errors = errors ++ check_handlers(ast.declarations, env)

    # Pass 2d: Type-check test, scenario and golden bodies
    errors = errors ++ check_test_inference(ast.declarations, env)

    # Pass 2e: Type-check the `implement` blocks of tools
    errors = errors ++ check_tool_implement_inference(ast.declarations, env)

    # Pass 2g: Purity. A `test` body and the stand-ins of a scenario have no effects.
    errors = errors ++ Purity.check_pure_contexts(ast.declarations, env)

    # Pass 2h: Scenario provider contracts. Every `implement` block has the parameters
    # and the return type that its capability asks for, and a body of that type.
    errors = errors ++ Purity.check_provider_contracts(ast.declarations, env)

    # Pass 2c: Two rules about `${...}` that need no types: what it names starts with a
    # lower case letter, and a string pattern has none. Type inference leaves both to
    # this walk, which goes through every body.
    errors = errors ++ check_interpolation_shapes(ast.declarations ++ test_views, env)

    # Pass 3: Capability checking — every effect call has a covering capability
    errors = errors ++ Capabilities.check_capabilities(ast.declarations, env)

    # Pass 4: Unused binding warnings
    errors = errors ++ Warnings.check_unused_bindings_in_declarations(ast.declarations, env)

    # Pass 5: Unused capability warnings (use in nested agents and tests counts)
    errors = errors ++ Warnings.check_unused_capabilities(ast.declarations, env)

    # Pass 6: Unreachable code warnings
    errors = errors ++ check_unreachable(ast.declarations)
    errors = errors ++ Warnings.check_unreachable_arms(own_declarations, env)

    # Pass 7: agent-only lifecycle calls (transition/suspend/stop/emit) outside
    # agent handlers, so codegen never sees these nodes on the module path
    errors = errors ++ AgentChecks.check_agent_only_calls(ast.declarations, env)

    # Pass 8: idempotent() outside handler check
    errors = errors ++ check_idempotent_outside_handler(ast.declarations, env)

    # Pass 9: Nested agents — run the full agent pass suite with the
    # module's types, enums, and capabilities in scope
    errors =
      errors ++
        Enum.flat_map(nested_agents, fn agent ->
          run_agent_passes(agent, build_nested_agent_env(agent, env))
        end)

    errors = settle_doubtful(errors)

    # Pass 10: What each scenario declares against what its code does. This is last,
    # because a mistake in a call is reported above, and its scenario is then right.
    rest_is_right? = not Enum.any?(errors, &(&1.severity == :error))
    errors = errors ++ Scenarios.check(ast.declarations, env, rest_is_right?)

    filter_result(errors, annotate_types(ast, take_type_notes()), env)
  end

  def analyze(%AST.Agent{} = ast, opts) do
    # Before anything else, as for a module: capabilities that say nothing
    # Skein can use (E0044, E0048)
    {ast, declaration_errors} = Capabilities.resolve_declarations(ast)

    start_type_notes()
    env = ast |> build_agent_env() |> put_source_text(opts) |> put_tools(opts)

    # Pass 0a: Resolve named arguments into positional order (desugaring).
    {ast, errors} = resolve_named_args(ast, env)

    # Pass 0b: Mark the Option fields of each record literal
    ast = annotate_record_literals(ast, env)

    errors = errors ++ run_agent_passes(ast, env) ++ check_idempotent_outside_handler([ast], env)
    errors = settle_doubtful(declaration_errors ++ errors)

    filter_result(errors, annotate_types(ast, take_type_notes()), env)
  end

  # For an agent in a file of its own, and for one inside a module. The env of the
  # second has the declarations of the module too.
  defp run_agent_passes(%AST.Agent{} = ast, env) do
    # Pass 1: Validate the state, and each type that is written anywhere in the agent
    errors = validate_agent_state(ast, env) ++ check_written_types([ast], env)

    # Pass 2: Validate phase transitions. A phase has two atoms: one as a value,
    # and one in transitions. To rename or remove a phase changes the phase graph.
    phase_atoms = [&Variant.atom/1, &Variant.phase_atom/1]
    same_phases = check_duplicate_variants(ast.phases, env, phase_atoms)
    errors = errors ++ Enum.map(same_phases, &%{&1 | fix_changes: :rules})
    errors = errors ++ check_duplicate_variant_fields(ast.phases, env)
    errors = errors ++ check_duplicate_definitions(ast.fns, env)
    errors = errors ++ Names.check_duplicates([ast], env)
    errors = errors ++ Names.check_reserved(ast.fns, true, env)
    errors = errors ++ AgentChecks.validate_phase_transitions(ast, env)

    # Pass 3: Check that all reachable phases have handlers
    errors = errors ++ AgentChecks.check_phase_handlers(ast, env)

    # Pass 4: Validate transition() calls match declared transitions
    errors = errors ++ AgentChecks.validate_transition_calls(ast, env)
    errors = errors ++ AgentChecks.check_agent_only_calls(ast.fns, env)
    errors = errors ++ AgentChecks.check_emit_positions(ast.handlers, env)

    # Pass 5: Type-check agent function bodies
    errors = errors ++ check_functions(ast.fns, env)

    # Pass 5b: Type-check handler bodies, like any other body. In scope are the
    # parameters of the handler, the state and the functions.
    errors = errors ++ check_agent_handler_inference(ast, env)

    all_decls = agent_decl_views(ast)

    # Pass 5c: The two rules about `${...}`, see Pass 2c
    errors = errors ++ check_interpolation_shapes(all_decls, env)

    # Pass 6: Unreachable code warnings
    errors = errors ++ check_unreachable(all_decls)
    errors = errors ++ Warnings.check_unreachable_arms([ast], env)

    # Pass 7: Capability checking
    errors = errors ++ Capabilities.check_capabilities(all_decls, env)

    # Pass 8: Unused capability warnings, for the agent's own declarations only. The env
    # of a nested agent has those of the module as well, and the module reports them.
    own_caps_env = %{env | capabilities: Map.get(env, :own_capabilities, env.capabilities)}
    errors = errors ++ Warnings.check_unused_capabilities(all_decls, own_caps_env)

    # Pass 9: Unused binding warnings
    errors ++ Warnings.check_unused_bindings_in_declarations(all_decls, env)
  end

  # Fn-shaped views of test/scenario/golden bodies, for reuse with the
  # declaration-driven passes (interpolation shapes, agent-only calls, ...).
  defp test_decl_views(declarations) do
    Enum.flat_map(declarations, fn
      %AST.Test{body: body, meta: meta} ->
        [%AST.Fn{name: "__test__", params: [], return_type: nil, body: body, meta: meta}]

      %AST.Scenario{expect_body: body, meta: meta} ->
        [%AST.Fn{name: "__scenario__", params: [], return_type: nil, body: body, meta: meta}]

      %AST.Golden{body: body, meta: meta} ->
        [%AST.Fn{name: "__golden__", params: [], return_type: nil, body: body, meta: meta}]

      _ ->
        []
    end)
  end

  # Fn-shaped views of an agent's fns and handler bodies, for reuse with
  # the declaration-driven passes (capabilities, unreachable code, ...).
  defp agent_decl_views(%AST.Agent{} = ast) do
    handler_decls =
      Enum.map(ast.handlers, fn h ->
        %AST.Fn{name: "__handler__", params: [], return_type: nil, body: h.body, meta: h.meta}
      end)

    ast.fns ++ handler_decls
  end

  defp put_source_text(env, opts) do
    case Keyword.get(opts, :source_text) do
      nil -> Map.put(env, :source_lines, nil)
      text -> Map.put(env, :source_lines, String.split(text, "\n"))
    end
  end

  # The tools of the program itself go first
  defp put_tools(env, opts),
    do: %{env | tool_inputs: opts |> Keyword.get(:tools, %{}) |> Map.merge(env.tool_inputs)}

  @doc "The tools that a program declares, by name, for the programs that call them."
  @spec tools(AST.Module.t() | AST.Agent.t()) :: %{String.t() => ToolInputs.tool()}
  def tools(%AST.Module{} = program) do
    for {name, tool} <- build_initial_env(program).tool_inputs,
        into: %{},
        do: {name, %{tool | foreign?: true}}
  end

  def tools(%AST.Agent{}), do: %{}

  defp enrich_error_context(%Error{location: %{line: line}} = error, source_lines)
       when is_list(source_lines) and line > 0 and line <= length(source_lines) do
    context_line = Enum.at(source_lines, line - 1)
    %{error | context: String.trim(context_line)}
  end

  defp enrich_error_context(error, _source_lines), do: error

  defp enrich_errors(errors, %{source_lines: nil}), do: errors

  defp enrich_errors(errors, %{source_lines: source_lines}) do
    Enum.map(errors, &enrich_error_context(&1, source_lines))
  end

  defp enrich_errors(errors, _env), do: errors

  # An error with the severity `:if_alone` may be there only because of another one. It
  # counts if there is no other, and then it is an error like any other. A capability
  # may seem unused (W0002) because of an error in the effect that needs it.
  defp settle_doubtful(errors) do
    {doubtful, certain} = Enum.split_with(errors, &(&1.severity == :if_alone))

    if Enum.any?(certain, &(&1.severity == :error)),
      do: Enum.reject(certain, &(&1.code == "W0002")),
      else: certain ++ Enum.map(doubtful, &%{&1 | severity: :error})
  end

  defp filter_result(errors, ast, env) do
    errors = enrich_errors(errors, env)
    hard_errors = Enum.filter(errors, &(&1.severity == :error))
    warnings = Enum.filter(errors, &(&1.severity == :warning))

    case hard_errors do
      [] when warnings == [] ->
        {:ok, ast}

      [] ->
        {:ok, ast, warnings}

      _ ->
        {:error, errors}
    end
  end

  # ------------------------------------------------------------------
  # Named argument resolution (Pass 0a)
  #
  # Calls may pass arguments by name (`f(b: 2, a: 1)`), with named
  # arguments allowed only after positional ones. This pass validates
  # named arguments against the callee's parameter names and rewrites
  # every call into positional order, so all later passes — and
  # codegen — only ever see positional arguments. Violations are E0026.
  # ------------------------------------------------------------------

  # Parameter names of the effects (spec §6). Effects without named arguments (tool.*)
  # are not in it.
  @effect_param_names Skein.EffectABI.effect_param_names()

  # Parameters that may be left out. Only the last ones can be: without one in the
  # middle, the rest would move to the wrong place.
  @effect_optional_params Skein.EffectABI.effect_optional_params()

  # The parameters of every effect, with their types. The `work` of a process or a timer is a
  # function without parameters, and `on_chunk` of llm.stream gets the text of the chunk.
  @effect_params Skein.EffectABI.effect_params()

  defp resolve_named_args(%AST.Call{} = call, env) do
    {target, target_errors} = resolve_named_args(call.target, env)
    {args, arg_errors} = resolve_named_args(call.args, env)
    call = %{call | target: target, args: args, agent: agent_action(target, env)}
    {call, call_errors} = resolve_call_named_args(call, env)
    {call, target_errors ++ arg_errors ++ call_errors}
  end

  defp resolve_named_args(%AST.NamedArg{value: value} = named, env) do
    {value, errors} = resolve_named_args(value, env)
    {%{named | value: value}, errors}
  end

  # An agent can call its own functions and those of its module. Its own go first.
  defp resolve_named_args(%AST.Agent{fns: fns} = agent, env) do
    own =
      Map.new(fns, fn %AST.Fn{name: name, params: params} ->
        {name, %{params: params, return_type: :unknown}}
      end)

    resolve_named_args_fields(agent, %{env | functions: Map.merge(env.functions, own)})
  end

  # The piped value is the first argument of the call.
  defp resolve_named_args(
         %AST.Pipe{left: left, right: %AST.Call{args: args} = call} = pipe,
         env
       ) do
    {%AST.Call{args: [left | args]} = call, errors} =
      resolve_named_args(%{call | args: [left | args]}, env)

    {%{pipe | left: left, right: %{call | args: args}}, errors}
  end

  defp resolve_named_args(%_{} = node, env) do
    resolve_named_args_fields(node, env)
  end

  defp resolve_named_args(nodes, env) when is_list(nodes) do
    Enum.map_reduce(nodes, [], fn node, errors_acc ->
      {node, errors} = resolve_named_args(node, env)
      {node, errors_acc ++ errors}
    end)
  end

  # String interpolation segments ({:interpolation, expr}) and map
  # literal entries ({key, expr}) carry expressions in their second slot.
  defp resolve_named_args({tag, value}, env) do
    {value, errors} = resolve_named_args(value, env)
    {{tag, value}, errors}
  end

  defp resolve_named_args(other, _env), do: {other, []}

  defp resolve_named_args_fields(%_{} = node, env) do
    node
    |> Map.from_struct()
    |> Enum.reduce({node, []}, fn
      {:meta, _value}, acc ->
        acc

      {key, value}, {node_acc, errors_acc} ->
        {value, errors} = resolve_named_args(value, env)
        {Map.put(node_acc, key, value), errors_acc ++ errors}
    end)
  end

  # `RefundAgent.start` and `RefundAgent.resume`, for an agent of this module.
  defp agent_action(
         %AST.FieldAccess{subject: %AST.Identifier{name: name}, field: action},
         %{agents: agents}
       )
       when is_map_key(agents, name) and action in ["start", "resume"] do
    {namespace, agent} = Map.fetch!(agents, name)
    action = String.to_existing_atom(action)
    params = agent_action_params(agent, action)

    %{
      action: action,
      name: name,
      namespace: namespace,
      params: params && Enum.map(params, & &1.name)
    }
  end

  defp agent_action(_target, _env), do: nil

  # `nil` for an agent that cannot be started: no argument is right or wrong then.
  defp agent_action_params(agent, :start) do
    if Enum.any?(agent.handlers, &(&1.kind == :start)), do: AgentChecks.start_params(agent)
  end

  defp agent_action_params(_agent, :resume) do
    for {name, type} <- [{"id", "String"}, {"phase", "Phase"}],
        do: %AST.Field{name: name, type: %AST.TypeRef{name: type, params: []}}
  end

  defp resolve_call_named_args(%AST.Call{args: args} = call, env) do
    if Enum.any?(args, &match?(%AST.NamedArg{}, &1)) do
      reorder_named_args(call, env)
    else
      {call, []}
    end
  end

  # ------------------------------------------------------------------
  # The Option fields of record literals (Pass 0b)
  #
  # Fills `some_fields` of each RecordLit, the Option fields that are given, and
  # `none_fields`, the ones that are not. A record then has the same shape as one that
  # was decoded from JSON. A type name that does not exist is left alone: Pass 2 reports
  # it.
  # ------------------------------------------------------------------

  defp annotate_record_literals(%AST.RecordLit{type_name: name, fields: fields} = lit, env) do
    fields = Enum.map(fields, fn {key, value} -> {key, annotate_record_literals(value, env)} end)
    lit = %{lit | fields: fields}

    case Map.get(env.types, name) do
      %AST.TypeDecl{fields: decl_fields} ->
        provided = MapSet.new(fields, fn {key, _} -> key end)

        optional_names =
          for %AST.Field{name: fname} = f <- decl_fields, optional_field?(f, env), do: fname

        %{
          lit
          | some_fields: Enum.filter(optional_names, &MapSet.member?(provided, &1)),
            none_fields: Enum.reject(optional_names, &MapSet.member?(provided, &1))
        }

      _ ->
        lit
    end
  end

  defp annotate_record_literals(%_{} = node, env) do
    node
    |> Map.from_struct()
    |> Enum.reduce(node, fn
      {:meta, _value}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, annotate_record_literals(value, env))
    end)
  end

  defp annotate_record_literals(nodes, env) when is_list(nodes) do
    Enum.map(nodes, &annotate_record_literals(&1, env))
  end

  # Interpolation segments and map-literal entries carry expressions in
  # their second slot.
  defp annotate_record_literals({tag, value}, env) do
    {tag, annotate_record_literals(value, env)}
  end

  defp annotate_record_literals(other, _env), do: other

  # ------------------------------------------------------------------
  # Inferred types for codegen
  #
  # Codegen has no types of its own, and needs a few: the subject of a field
  # access, and whatever is written as JSON. Inference sees them as it checks a
  # body and notes them down, and `annotate_types/2` puts them on the nodes.
  #
  # The notes are kept in the process dictionary, because returning them would
  # change what all of the inference functions return. One process runs one
  # analysis at a time, and both entry points start from an empty set.
  # ------------------------------------------------------------------

  @type_notes :skein_type_notes

  defp start_type_notes, do: Process.put(@type_notes, %{})
  defp take_type_notes, do: Process.delete(@type_notes) || %{}

  # A node is its own key: it carries its source position. If a body is checked
  # twice and the types differ, neither is certain.
  defp note_types(node, types) do
    with %{} = notes <- Process.get(@type_notes) do
      merge = &Enum.zip_with(&1, types, fn a, b -> if a == b, do: a, else: :unknown end)
      Process.put(@type_notes, Map.update(notes, node, types, merge))
    end

    :ok
  end

  defp annotate_types(%AST.FieldAccess{} = node, notes) do
    type = notes |> Map.get(node, []) |> List.first()
    %{annotate_children(node, notes) | subject_type: type}
  end

  # The piped value is the first argument of the call, in inference and codegen.
  defp annotate_types(%AST.Pipe{left: left, right: %AST.Call{args: args} = call} = pipe, notes) do
    types = Map.get(notes, %{call | args: [left | args]})
    call = %{annotate_children(call, notes) | arg_types: types}
    %{pipe | left: annotate_types(left, notes), right: call}
  end

  defp annotate_types(%AST.Call{} = node, notes),
    do: %{annotate_children(node, notes) | arg_types: Map.get(notes, node)}

  defp annotate_types(%module{} = node, notes) when module in [AST.Emit, AST.RecordLit],
    do: %{annotate_children(node, notes) | field_types: Map.get(notes, node)}

  defp annotate_types(%AST.Handler{} = node, notes) do
    type = notes |> Map.get(node, []) |> List.first()
    %{annotate_children(node, notes) | body_type: type}
  end

  defp annotate_types(%_{} = node, notes), do: annotate_children(node, notes)

  defp annotate_types(nodes, notes) when is_list(nodes),
    do: Enum.map(nodes, &annotate_types(&1, notes))

  defp annotate_types({tag, value}, notes), do: {tag, annotate_types(value, notes)}
  defp annotate_types(other, _notes), do: other

  defp annotate_children(%_{} = node, notes) do
    node
    |> Map.from_struct()
    |> Map.delete(:meta)
    |> Enum.reduce(node, fn {key, value}, acc ->
      Map.put(acc, key, annotate_types(value, notes))
    end)
  end

  defp reorder_named_args(%AST.Call{args: args, meta: meta} = call, env) do
    {positional, named_section} = Enum.split_while(args, &(not match?(%AST.NamedArg{}, &1)))

    case Enum.find(named_section, &(not match?(%AST.NamedArg{}, &1))) do
      nil ->
        case callee_param_names(call, env) do
          {:ok, callee, param_names, optional_names} ->
            apply_named_args(
              call,
              positional,
              named_section,
              callee,
              param_names,
              optional_names,
              env
            )

          :unsupported ->
            error = %Error{
              code: "E0026",
              severity: :error,
              message: "Named arguments are not supported for #{describe_callee(call.target)}",
              location: location_from_meta(meta, env.file),
              fix_hint: "Use positional arguments"
            }

            # `User(name: "Ada")` has an error about the '(' anyway
            {strip_named_args(call),
             if(match?(%AST.Identifier{}, call.target) and no_value_error(call.target, env),
               do: [],
               else: [error]
             )}
        end

      stray ->
        error = %Error{
          code: "E0026",
          severity: :error,
          message: "Positional argument after named argument",
          location: location_from_meta(Map.get(stray, :meta) || meta, env.file),
          fix_hint: "Move positional arguments before all named arguments"
        }

        {strip_named_args(call), [error]}
    end
  end

  defp apply_named_args(call, positional, named, callee, param_names, optional_names, env) do
    filled_positionally = Enum.take(param_names, length(positional))
    remaining = Enum.drop(param_names, length(positional))

    name_errors =
      duplicate_named_arg_errors(named, callee, env) ++
        Enum.flat_map(named, fn %AST.NamedArg{name: name, meta: meta} ->
          cond do
            name in remaining ->
              []

            name in filled_positionally ->
              [
                %Error{
                  code: "E0026",
                  severity: :error,
                  message:
                    "Argument '#{name}' in call to #{callee} is already provided positionally",
                  location: location_from_meta(meta, env.file),
                  fix_hint: "Remove the named argument or pass '#{name}' only positionally"
                }
              ]

            true ->
              [
                %Error{
                  code: "E0026",
                  severity: :error,
                  message: "Unknown argument '#{name}' in call to #{callee}",
                  location: location_from_meta(meta, env.file),
                  fix_hint: "Valid argument names: #{Enum.join(param_names, ", ")}"
                }
                |> with_similar(name, param_names, &"#{&1}:")
              ]
          end
        end)

    named_by_name = Map.new(named, fn %AST.NamedArg{name: name} = arg -> {name, arg} end)

    missing =
      Enum.reject(remaining, fn name ->
        Map.has_key?(named_by_name, name) or name in optional_names
      end)

    missing_errors =
      if name_errors == [] and missing != [] do
        names = Enum.map_join(missing, ", ", &"'#{&1}'")

        [
          %Error{
            code: "E0026",
            severity: :error,
            message: "Missing argument(s) #{names} in call to #{callee}",
            location: location_from_meta(call.meta, env.file),
            fix_hint: "Pass #{names} positionally or by name"
          }
        ]
      else
        []
      end

    case name_errors ++ missing_errors do
      [] ->
        # Omitted trailing optional params simply drop out of the call
        ordered_named =
          remaining
          |> Enum.filter(&Map.has_key?(named_by_name, &1))
          |> Enum.map(fn name -> Map.fetch!(named_by_name, name).value end)

        {%{call | args: positional ++ ordered_named}, []}

      errors ->
        {strip_named_args(call), errors}
    end
  end

  defp duplicate_named_arg_errors(named, callee, env) do
    named
    |> Enum.group_by(& &1.name)
    |> Enum.filter(fn {_name, args} -> length(args) > 1 end)
    |> Enum.sort_by(fn {name, _args} -> name end)
    |> Enum.map(fn {name, [_first | [dup | _]]} ->
      %Error{
        code: "E0026",
        severity: :error,
        message: "Duplicate named argument '#{name}' in call to #{callee}",
        location: location_from_meta(dup.meta, env.file),
        fix_hint: "Pass '#{name}' only once"
      }
    end)
  end

  defp callee_param_names(%AST.Call{agent: %{} = agent, args: args}, _env) do
    {:ok, "'#{agent.name}.#{agent.action}'", agent.params || given_names(args), []}
  end

  defp callee_param_names(%AST.Call{target: %AST.Identifier{name: name}}, env) do
    case Map.fetch(env.functions, name) do
      {:ok, fn_info} -> {:ok, "'#{name}'", Enum.map(fn_info.params, & &1.name), []}
      :error -> :unsupported
    end
  end

  defp callee_param_names(
         %AST.Call{
           target: %AST.FieldAccess{subject: %AST.Identifier{name: namespace}, field: method},
           args: args
         },
         env
       ) do
    case Map.fetch(@effect_param_names, {namespace, method}) do
      {:ok, names} ->
        optional = Map.get(@effect_optional_params, {namespace, method}, [])
        {:ok, "'#{namespace}.#{method}'", names, optional}

      :error ->
        if unknown_agent_call?(namespace, method, env),
          do: {:ok, "'#{namespace}.#{method}'", given_names(args), []},
          else: :unsupported
    end
  end

  defp callee_param_names(_call, _env), do: :unsupported

  # For a call that is wrong as a whole. Its error is enough, so any name will do.
  defp given_names(args), do: for(%AST.NamedArg{name: name} <- args, uniq: true, do: name)

  # ------------------------------------------------------------------
  # Typed store tables
  #
  # `capability store.table("games", Game)` says that the table "games" holds records of
  # type Game, and every store.games.<method> is checked against it. A table without a
  # valid declaration gets the types of `@store_return_types`, so that only E0012 or
  # E0043 reports it.
  # ------------------------------------------------------------------

  defp store_tables(env) do
    env.capabilities
    |> Enum.filter(&match?(%AST.Capability{kind: "store.table"}, &1))
    |> Enum.reduce(%{}, fn %AST.Capability{params: params}, acc ->
      case params do
        [%AST.StringLit{segments: [literal: table]}, %AST.Identifier{name: type_name} | _] ->
          # As in the code generator, the first one counts. A second is E0043.
          Map.put_new(acc, table, type_name)

        _ ->
          acc
      end
    end)
  end

  defp store_record_decl(table, env) do
    with {:ok, type_name} <- Map.fetch(store_tables(env), table),
         %AST.TypeDecl{} = decl <- Map.get(env.types, type_name) do
      {:ok, type_name, decl}
    else
      _ -> :untyped
    end
  end

  defp primary_key_type(%AST.TypeDecl{fields: fields}, env) do
    case Enum.find(fields, fn %AST.Field{annotations: annotations} ->
           Enum.any?(annotations || [], &match?(%AST.Annotation{name: "primary"}, &1))
         end) do
      %AST.Field{type: type} -> resolve_type(type, env.types)
      nil -> :dynamic
    end
  end

  defp store_call_type(table, method, args, args_results, meta, env) do
    case store_record_decl(table, env) do
      {:ok, type_name, decl} ->
        record_type = {:user_type, type_name}
        pk_type = primary_key_type(decl, env)

        {return_type, expected_params} =
          case method do
            "get" ->
              {{:result, record_type, {:enum, "StoreError"}}, [{"id", pk_type}]}

            "put" ->
              {{:result, record_type, {:enum, "StoreError"}}, [{"record", record_type}]}

            "delete" ->
              {{:result, pk_type, {:enum, "StoreError"}}, [{"id", pk_type}]}

            "query" ->
              {{:result, {:list, record_type}, {:enum, "StoreError"}}, [{"filters", :dynamic}]}
          end

        errors =
          case {method, args, args_results} do
            {"query", [filter], [{type, _errors}]} ->
              Arguments.filter("store.#{table}.query", {filter, type}, decl, meta, env)

            _ ->
              store_arg_errors(table, method, expected_params, args_results, meta, env)
          end

        {return_type, errors}

      :untyped ->
        # E0012 or E0043 reports the declaration, and one error is enough.
        {@store_return_types |> Map.get(method, :dynamic) |> normalize_enum_refs(env), []}
    end
  end

  defp store_arg_errors(table, method, expected_params, args_results, meta, env) do
    expected_arity = length(expected_params)
    actual_arity = length(args_results)

    if expected_arity != actual_arity do
      [
        %Error{
          code: "E0020",
          severity: :error,
          message:
            "store.#{table}.#{method} expects #{expected_arity} argument(s), got #{actual_arity}",
          location: location_from_meta(meta, env.file),
          fix_hint:
            "Signature: store.#{table}.#{method}(#{Enum.map_join(expected_params, ", ", &elem(&1, 0))})",
          fix_code: nil
        }
      ]
    else
      expected_params
      |> Enum.zip(args_results)
      |> Enum.flat_map(fn {{param_name, expected_type}, {actual_type, _}} ->
        if types_compatible?(actual_type, expected_type) do
          []
        else
          [
            %Error{
              code: "E0020",
              severity: :error,
              message:
                "Type mismatch in store.#{table}.#{method}: parameter '#{param_name}' expects " <>
                  "#{format_type(expected_type)}, got #{format_type(actual_type)}",
              location: location_from_meta(meta, env.file),
              fix_hint:
                "Pass #{a_type(expected_type)} value for '#{param_name}'"
                |> mismatch_hint(actual_type, expected_type, env),
              fix_code: nil
            }
          ]
        end
      end)
    end
  end

  defp effect_call_return_type("llm", "json", _args, type_param, env) do
    {:result, json_type(type_param, env), {:enum, "LlmError"}}
  end

  defp effect_call_return_type("tool", "call", [tool | _], _type_param, env) do
    name = extract_tool_name_from_expr(tool)

    output =
      case env.tool_outputs do
        %{^name => fields} -> fields
        _other_module when is_binary(name) -> {:fields, {:tool, name, []}}
        _no_name -> :dynamic
      end

    {:result, output, {:enum, "ToolError"}}
  end

  defp effect_call_return_type(namespace, method, _args, _type_param, env) do
    @effect_return_types
    |> Map.get({namespace, method}, :dynamic)
    |> normalize_enum_refs(env)
  end

  # The `T` of `json[T]`. Without one the value may be anything, so that E0056 is the only
  # error.
  defp json_type(nil, _env), do: :dynamic
  defp json_type(%AST.TypeRef{} = type, env), do: resolve_type(type, env.types)

  defp effect_type_errors("llm", "json", type_param, meta, env),
    do: json_type_errors("llm.json", "model, system, input", type_param, meta, env)

  defp effect_type_errors(_namespace, _method, _type_param, _meta, _env), do: []

  # `json` reads JSON as a type. If a call could leave the type out, nothing would check
  # what it gives. And JSON has no maps with every kind of key.
  defp json_type_errors(callee, args, nil, meta, env) do
    [
      %Error{
        code: "E0056",
        severity: :error,
        message: "'#{callee}' takes 1 type parameter(s), got 0",
        location: location_from_meta(meta, env.file),
        fix_hint:
          "Write #{callee}[T](#{args}), with the type that the JSON has to fit in the place " <>
            "of T. If any JSON will do, write #{callee}[Json](#{args})",
        fix_code: "#{callee}[T](#{args})",
        fix_changes: :code
      }
    ]
  end

  defp json_type_errors(callee, _args, type_param, meta, env),
    do: JsonKeys.errors(callee, json_type(type_param, env), meta, env)

  defp json_argument_errors(_name, [], _meta, _env), do: []

  defp json_argument_errors(name, args, meta, env) do
    [
      %Error{
        code: "E0020",
        severity: :error,
        message: "'#{name}.json' expects 0 argument(s), got #{length(args)}",
        location: location_from_meta(meta, env.file),
        fix_hint: "It reads the body of '#{name}', and needs nothing else",
        fix_code: "#{name}.json[T]()",
        fix_changes: :code
      }
    ]
  end

  # The effect tables write an error enum as {:user_type, "LlmError"}, and a resolved
  # type writes the same enum as {:enum, "LlmError"}. This makes them the same.
  @doc false
  def normalize_enum_refs({:user_type, name} = type, env) do
    if Map.has_key?(env.enums, name), do: {:enum, name}, else: type
  end

  def normalize_enum_refs({:result, ok, err}, env) do
    {:result, normalize_enum_refs(ok, env), normalize_enum_refs(err, env)}
  end

  def normalize_enum_refs({:list, inner}, env), do: {:list, normalize_enum_refs(inner, env)}
  def normalize_enum_refs({:option, inner}, env), do: {:option, normalize_enum_refs(inner, env)}

  def normalize_enum_refs({:map, k, v}, env) do
    {:map, normalize_enum_refs(k, env), normalize_enum_refs(v, env)}
  end

  def normalize_enum_refs({:fn, params, ret}, env) do
    {:fn, Enum.map(params, &normalize_enum_refs(&1, env)), normalize_enum_refs(ret, env)}
  end

  def normalize_enum_refs(other, _env), do: other

  # A `Json` value that was in a collection or an Option is not checked once it
  # is out. A program has no way to decode it there, so it could not be used.
  @doc false
  def taken_out(type) when type in [:json, :unknown], do: :dynamic
  def taken_out({:widened, _, _}), do: :dynamic
  # `[]`, `Set.from([])` or `List.first([])`
  def taken_out({kind, :unknown} = empty) when kind in [:list, :set, :option], do: empty
  def taken_out({:fields, _} = fields), do: fields
  # A map literal: its names can be read as fields now, see `skein_type`.
  def taken_out({:map, _key, {:fields, _} = fields}), do: {:map, :dynamic, fields}

  def taken_out(type) when is_tuple(type),
    do: type |> Tuple.to_list() |> Enum.map(&taken_out/1) |> List.to_tuple()

  def taken_out(type), do: type

  defp unknown_effect_method_error(namespace, method, meta, env) do
    known = Map.get(@effect_methods, namespace, [])

    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown effect method '#{namespace}.#{method}'",
      location: location_from_meta(meta, env.file),
      context: "'#{namespace}' has no '#{method}' method",
      fix_hint: "Available methods: #{Enum.join(known, ", ")}"
    }
    |> with_similar(method, known, &"#{namespace}.#{&1}")
  end

  defp unknown_library_function_error(module, function, meta, env) do
    known = Map.keys(@stdlib_registry[module])

    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown function '#{module}.#{function}'",
      location: location_from_meta(meta, env.file),
      fix_hint: "Available functions: #{Enum.join(known, ", ")}"
    }
    |> with_similar(function, known, &"#{module}.#{&1}")
    |> or_effect(String.downcase(module), function)
  end

  # The time and an id are effects, `instant.now()` and `uuid.new()`
  defp or_effect(error, namespace, function) do
    if function in Map.get(@effect_methods, namespace, []) do
      call = "#{namespace}.#{function}"
      %{error | fix_hint: "Did you mean '#{call}'?", fix_code: call, fix_changes: :code}
    else
      error
    end
  end

  defp unknown_store_method_error(table, method, meta, env) do
    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown store method 'store.#{table}.#{method}'",
      location: location_from_meta(meta, env.file),
      fix_hint: "Store tables support: #{Enum.join(@store_methods, ", ")}"
    }
    |> with_similar(method, @store_methods, &"store.#{table}.#{&1}(...)")
  end

  defp respond_errors(name, [status, body], [{status_type, _}, {body_type, _}], meta, env),
    do: Arguments.respond(name, {status, status_type}, {body, body_type}, meta, env)

  defp respond_errors(name, args, _args_results, meta, env),
    do: effect_call_arity_errors("respond", name, args, meta, env)

  # The number of arguments of an effect, or of `respond`
  defp effect_call_arity_errors(namespace, method, args, meta, env) do
    {kind, params} =
      if namespace == "respond",
        do: {"Function", @respond_params},
        else: {"Effect", Map.fetch!(@effect_params, {namespace, method})}

    max_arity = length(params)
    min_arity = Enum.count(params, &(not &1.optional))
    actual = length(args)

    if actual in min_arity..max_arity do
      []
    else
      expected =
        if min_arity == max_arity, do: "#{max_arity}", else: "#{min_arity} to #{max_arity}"

      names = if params != [], do: " (#{Enum.map_join(params, ", ", & &1.name)})"

      [
        %Error{
          code: "E0020",
          severity: :error,
          message:
            "#{kind} '#{namespace}.#{method}' expects #{expected} argument(s)#{names}, got #{actual}",
          location: location_from_meta(meta, env.file),
          fix_hint: "Pass #{expected} argument(s) to '#{namespace}.#{method}'",
          fix_code: call_skeleton("#{namespace}.#{method}", max_arity),
          fix_changes: :code
        }
      ]
    end
  end

  # The types of the arguments of an effect. The arity check has reported the ones that are
  # too many, and an optional one that is left out has nothing to compare.
  defp effect_call_type_errors(namespace, method, args_results, meta, env) do
    params = Map.fetch!(@effect_params, {namespace, method})

    for {%{name: param_name, type: expected}, {actual, _errors}} <- Enum.zip(params, args_results),
        not Arguments.fits?(actual, expected) do
      %Error{
        code: "E0020",
        severity: mismatch_severity(actual),
        message:
          "Type mismatch in call to '#{namespace}.#{method}': argument '#{param_name}' expects #{format_type(expected)}, got #{format_given(actual, expected)}",
        location: location_from_meta(meta, env.file),
        fix_hint:
          "Pass #{a_type(expected)} value for '#{param_name}'"
          |> mismatch_hint(actual, expected, env),
        fix_code: "#{namespace}.#{method}(#{param_name}: value)",
        fix_changes: :code
      }
    end
  end

  @tool_name_hint "The name of a tool comes first, as in tool.call(Shop.Buy, { ... })"

  @output_hint "The output of a tool is an object. Read the field that is needed, as in result.id"

  @doc false
  def output_hint, do: @output_hint

  # A function runs with the permissions of its module. So one that comes from another module
  # as a value cannot be called.
  @other_module_hint "If code of another module has to run, make it a tool there and use tool.call"

  # The input of a tool that the compiler knows. A name in its place is an error already.
  defp tool_input_errors("tool", "call", [_, %AST.ToolRef{}], _args_results, _meta, _env), do: []

  defp tool_input_errors("tool", "call", [tool, input], [_, {given, _errors}], meta, env) do
    name = extract_tool_name_from_expr(tool)

    case env.tool_inputs do
      %{^name => tool} ->
        ToolInputs.check(input, given, {name, tool}, meta, env)

      _ ->
        []
    end
  end

  defp tool_input_errors(_namespace, _method, _args, _args_results, _meta, _env), do: []

  # Type-checks every handler of an agent, with its parameters in scope.
  defp check_agent_handler_inference(%AST.Agent{handlers: handlers}, env) do
    Enum.flat_map(handlers, fn %AST.AgentHandler{params: params, body: body} ->
      param_vars =
        (params || [])
        |> Enum.map(fn %AST.Field{name: name, type: type} ->
          {name, resolve_type(type, env.types)}
        end)
        |> Map.new()

      # `state` is a record of what `on start` got. A parameter of that name is
      # the parameter.
      variables = env.variables |> Map.put("state", @agent_state) |> Map.merge(param_vars)

      handler_env = %{env | variables: variables} |> Map.put(:reads_state?, true)
      {_type, errors} = infer_type(body, handler_env)
      errors
    end)
  end

  # ------------------------------------------------------------------
  # Interpolation shape checking
  # ------------------------------------------------------------------

  # Two rules hold in every body, whatever is in scope:
  #
  #   * What `${...}` names starts with a lower case letter. "${Foo}" would compile
  #   to the atom of a variant.
  #   * A string pattern has no `${...}`. The code generator matches a pattern byte
  #   by byte, and there is no value yet when the match runs.
  #
  # Whether a name in lower case is in scope, and has a type that can be shown, is for
  # type inference to say (`interpolation_segment_errors/2`).
  defp check_interpolation_shapes(declarations, env) do
    declarations
    |> Enum.flat_map(&interpolation_shape_errors(&1, env))
  end

  defp interpolation_shape_errors(%AST.StringLit{segments: segments}, env) do
    segments
    |> Enum.flat_map(fn
      {:interpolation, expr} -> uppercase_interpolation_errors(expr, env)
      _literal -> []
    end)
  end

  defp interpolation_shape_errors(
         %AST.MatchArm{pattern: pattern, guard: guard, body: body},
         env
       ) do
    pattern_interpolation_errors(pattern, env) ++
      interpolation_shape_errors(guard, env) ++ interpolation_shape_errors(body, env)
  end

  # An agent has a run of all passes of its own, this one included.
  defp interpolation_shape_errors(%AST.Agent{}, _env), do: []

  defp interpolation_shape_errors(%_{} = node, env) do
    node
    |> Map.from_struct()
    |> Enum.flat_map(fn
      {:meta, _} -> []
      {_key, value} -> interpolation_shape_errors(value, env)
    end)
  end

  defp interpolation_shape_errors(nodes, env) when is_list(nodes),
    do: Enum.flat_map(nodes, &interpolation_shape_errors(&1, env))

  defp interpolation_shape_errors({_tag, value}, env), do: interpolation_shape_errors(value, env)
  defp interpolation_shape_errors(_other, _env), do: []

  defp uppercase_interpolation_errors(%AST.Identifier{name: name, meta: meta}, env) do
    if String.match?(name, ~r/^[A-Z]/) do
      [
        %Error{
          code: "E0010",
          severity: :error,
          message:
            "Cannot interpolate '#{name}': string interpolation accepts let bindings, parameters, and field access on them",
          location: location_from_meta(meta, env.file),
          fix_hint: "Bind the value to a lowercase name first, then interpolate that binding",
          fix_code: "let value = #{name}",
          fix_changes: :code
        }
      ]
    else
      []
    end
  end

  defp uppercase_interpolation_errors(%AST.FieldAccess{subject: subject}, env),
    do: uppercase_interpolation_errors(subject, env)

  defp uppercase_interpolation_errors(_other, _env), do: []

  # A pattern may have no `${...}` at all, in upper or lower case, so the walk above
  # leaves patterns to this check, which reports each of them once.
  defp pattern_interpolation_errors(%AST.StringLit{segments: segments, meta: meta}, env) do
    if Enum.all?(segments, &match?({:literal, _}, &1)) do
      []
    else
      [
        %Error{
          code: "E0020",
          severity: :error,
          message: "String patterns cannot contain interpolation",
          location: location_from_meta(meta, env.file),
          fix_hint:
            "Match on a binding instead, or compare against the interpolated string with == in a guard",
          fix_code: nil
        }
      ]
    end
  end

  defp pattern_interpolation_errors(%AST.Call{args: args}, env),
    do: Enum.flat_map(args, &pattern_interpolation_errors(&1, env))

  defp pattern_interpolation_errors(_other, _env), do: []

  defp describe_callee(%AST.Identifier{name: name}), do: "'#{name}'"

  defp describe_callee(%AST.FieldAccess{subject: %AST.Identifier{name: subject}, field: field}),
    do: "'#{subject}.#{field}'"

  defp describe_callee(_target), do: "this call"

  defp strip_named_args(%AST.Call{args: args} = call) do
    %{
      call
      | args:
          Enum.map(args, fn
            %AST.NamedArg{value: value} -> value
            arg -> arg
          end)
    }
  end

  # ------------------------------------------------------------------
  # Environment construction
  # ------------------------------------------------------------------

  @builtin_meta %{line: 0, col: 0, file: "<builtin>"}

  # The types that the stand-ins for http.out and model use, and the error of
  # `req.json[T]()`, as ordinary types, so that they can be built, read and turned into a
  # JSON Schema like others.
  # `HttpRequest.body` is `Json`. `HttpResponse.body` is whatever the server sent, and a
  # program may read its fields, so it is `:dynamic`. That type has no name in Skein, so
  # it gets one here that no source can spell.
  @doc false
  def builtin_type_decls do
    %{
      "HttpRequest" =>
        type_decl("HttpRequest", [
          field("method", "String"),
          field("url", "String"),
          field("headers", map_type("String", "String")),
          field("body", "Json")
        ]),
      "HttpResponse" =>
        type_decl("HttpResponse", [
          field("status", "Int"),
          field("body", "dynamic"),
          field("headers", map_type("String", "String"))
        ]),
      "LlmRequest" =>
        type_decl("LlmRequest", [
          field("model", "String"),
          field("system", "String"),
          field("prompt", "String")
        ]),
      "LlmResponse" =>
        type_decl("LlmResponse", [
          field("text", "String")
        ]),
      "JsonError" =>
        type_decl("JsonError", [
          field("message", "String"),
          field("violations", list_type("String"))
        ])
    }
  end

  # The error enums of the effects, from `Skein.EffectABI`, as ordinary enums. So
  # `Err(LlmError.RateLimit(ms))` is checked like a variant of the program's own. The
  # runtime turns its errors into the atoms and tuples that such a variant compiles to.
  @doc false
  def builtin_enum_decls do
    Map.new(Skein.EffectABI.error_enums(), fn {enum_name, variants} ->
      decl = %AST.EnumDecl{
        name: enum_name,
        variants:
          Enum.map(variants, fn %{name: variant_name, fields: fields} ->
            %AST.Variant{
              name: variant_name,
              fields: Enum.map(fields, &error_enum_field/1),
              transitions: [],
              meta: @builtin_meta
            }
          end),
        transitions: [],
        meta: @builtin_meta
      }

      {enum_name, decl}
    end)
  end

  defp error_enum_field({name, {"List", inner}}), do: field(name, list_type(inner))

  defp error_enum_field({name, type_name}) when is_binary(type_name) do
    field(name, type_name)
  end

  defp type_decl(name, fields) do
    %AST.TypeDecl{name: name, fields: fields, meta: @builtin_meta}
  end

  defp field(name, %AST.TypeRef{} = type) do
    %AST.Field{name: name, type: type, annotations: [], meta: @builtin_meta}
  end

  defp field(name, type_name) when is_binary(type_name) do
    field(name, %AST.TypeRef{name: type_name, params: [], meta: @builtin_meta})
  end

  defp list_type(item) do
    %AST.TypeRef{
      name: "List",
      params: [%AST.TypeRef{name: item, params: [], meta: @builtin_meta}],
      meta: @builtin_meta
    }
  end

  defp map_type(key, value) do
    %AST.TypeRef{
      name: "Map",
      params: [
        %AST.TypeRef{name: key, params: [], meta: @builtin_meta},
        %AST.TypeRef{name: value, params: [], meta: @builtin_meta}
      ],
      meta: @builtin_meta
    }
  end

  defp build_initial_env(%AST.Module{name: module_name, declarations: declarations, meta: meta}) do
    file = Map.get(meta, :file, "unknown")

    types =
      @builtin_type_names
      |> Map.new(fn name -> {name, :builtin} end)
      |> Map.merge(builtin_type_decls())

    types =
      Enum.reduce(declarations, types, fn
        %AST.TypeDecl{name: name} = decl, acc -> Map.put(acc, name, decl)
        _, acc -> acc
      end)

    # If the program has an enum with the name of an error enum (E0011), it goes first
    # here, so the enum itself gets no other errors.
    enums =
      declarations
      |> Enum.filter(&match?(%AST.EnumDecl{}, &1))
      |> Map.new(fn %AST.EnumDecl{name: name} = decl -> {name, decl} end)
      |> then(&Map.merge(builtin_enum_decls(), &1))

    # An enum is a type too.
    types =
      Enum.reduce(enums, types, fn {name, _}, acc -> Map.put(acc, name, :enum) end)

    functions =
      declarations
      |> Enum.filter(&match?(%AST.Fn{}, &1))
      |> Map.new(fn %AST.Fn{name: name, params: params, return_type: ret} ->
        {name, %{params: params, return_type: resolve_type(ret, types)}}
      end)

    capabilities =
      declarations
      |> Enum.filter(&match?(%AST.Capability{}, &1))

    # The errors of a tool are used as `ErrorName.from(e)`, so these names are not
    # modules.
    tool_error_names =
      declarations
      |> Enum.filter(&match?(%AST.ToolDecl{}, &1))
      |> Enum.flat_map(& &1.errors)

    # The runtime checks what a tool returns against its declared output, so
    # the caller knows the type of each field.
    tool_outputs =
      for %AST.ToolDecl{name: name, output: output} <- declarations, into: %{} do
        fields = Map.new(output || [], &{&1.name, resolve_type(&1.type, types)})
        {name, {:fields, fields}}
      end

    %{
      module_name: module_name,
      agents:
        for(%AST.Agent{name: n} = agent <- declarations, into: %{}, do: {n, {module_name, agent}}),
      types: types,
      enums: enums,
      functions: functions,
      variables: %{},
      capabilities: capabilities,
      tool_error_names: tool_error_names,
      tool_inputs: ToolInputs.declared(declarations, types, enums),
      tool_outputs: tool_outputs,
      current_fn_return_type: nil,
      file: file,
      decl_meta: meta
    }
  end

  # ------------------------------------------------------------------
  # Type resolution: AST.TypeRef -> internal type
  # ------------------------------------------------------------------

  @doc false
  @spec resolve_type(AST.TypeRef.t() | nil, map()) :: atom() | tuple()
  def resolve_type(%AST.TypeRef{name: "dynamic"}, _types), do: :dynamic

  # A type with the wrong number of parameters (E0056), here none. It fits everywhere, so
  # that nothing else is reported about it.
  def resolve_type(%AST.TypeRef{name: name, params: []}, _types)
      when is_map_key(@type_parameters, name),
      do: :dynamic

  def resolve_type(%AST.TypeRef{name: name, params: []}, types) do
    case Map.get(@builtin_types, name) do
      nil ->
        # A variant has the type {:enum, name}, so a declared enum type must be that as
        # well.
        case Map.get(types, name) do
          # An unknown type (E0024) fits everywhere too
          nil -> :dynamic
          :enum -> {:enum, name}
          _ -> {:user_type, name}
        end

      type ->
        type
    end
  end

  def resolve_type(%AST.TypeRef{name: "Option", params: [inner]}, types) do
    {:option, resolve_type(inner, types)}
  end

  def resolve_type(%AST.TypeRef{name: "Result", params: [ok, err]}, types) do
    {:result, resolve_type(ok, types), resolve_type(err, types)}
  end

  def resolve_type(%AST.TypeRef{name: "List", params: [elem]}, types) do
    {:list, resolve_type(elem, types)}
  end

  def resolve_type(%AST.TypeRef{name: "Map", params: [k, v]}, types) do
    {:map, resolve_type(k, types), resolve_type(v, types)}
  end

  def resolve_type(%AST.TypeRef{name: "Set", params: [elem]}, types) do
    {:set, resolve_type(elem, types)}
  end

  # Any other wrong number of parameters
  def resolve_type(%AST.TypeRef{}, _types), do: :dynamic

  def resolve_type(nil, _types), do: :unknown

  # ------------------------------------------------------------------
  # Pass 1: Validate declarations
  # ------------------------------------------------------------------

  defp validate_declarations(declarations, env) do
    Enum.flat_map(declarations, fn decl -> validate_declaration(decl, env) end)
  end

  defp validate_declaration(%AST.TypeDecl{fields: fields}, env),
    do: Annotations.check(fields, :type, env)

  defp validate_declaration(%AST.EnumDecl{variants: variants}, env),
    do: variants |> Enum.flat_map(& &1.fields) |> Annotations.check(:variant, env)

  defp validate_declaration(%AST.Handler{source: source, meta: meta}, env) do
    required_capability = handler_required_capability(source)

    has_capability =
      Enum.any?(env.capabilities, fn %AST.Capability{kind: kind} ->
        kind == required_capability
      end)

    if has_capability do
      []
    else
      span = capability_insertion_span(env)

      [
        %Error{
          code: "E0012",
          severity: :error,
          message:
            "Capability '#{required_capability}' required but not declared. " <>
              "#{handler_source_label(source)} handlers require this capability.",
          location: location_from_meta(meta, env.file),
          fix_hint:
            "Add a capability declaration to the module: capability #{required_capability}",
          fix_code: "capability #{required_capability}",
          span: span,
          edit_kind: if(span, do: :insert_line),
          fix_changes: :rules
        }
      ]
    end
  end

  defp validate_declaration(%AST.ToolDecl{input: input, output: output}, env),
    do: Annotations.check((input || []) ++ (output || []), :tool, env)

  defp validate_declaration(%AST.Supervisor{} = sup, env) do
    children_errors =
      case sup.children do
        [] ->
          agent = SupervisorChecks.agent_without_options(env)

          [
            %Error{
              code: "E0042",
              severity: :warning,
              message: "Supervisor '#{sup.name}' has no children",
              location: location_from_meta(sup.meta, env.file),
              fix_hint: "Add an agent of this module as a child, or remove the supervisor",
              fix_code: agent && "child #{agent}",
              fix_changes: if(agent, do: :code)
            }
          ]

        _ ->
          SupervisorChecks.check_children(sup, env)
      end

    SupervisorChecks.check_max_restarts(sup, env) ++ children_errors
  end

  defp validate_declaration(%AST.Scenario{}, _env), do: []
  defp validate_declaration(%AST.Golden{}, _env), do: []
  defp validate_declaration(%AST.Capability{}, _env), do: []
  defp validate_declaration(_, _env), do: []

  @handler_capabilities Skein.EffectABI.handler_capabilities()

  @doc false
  def handler_required_capability(source), do: Map.fetch!(@handler_capabilities, source)

  defp handler_source_label("http"), do: "HTTP"
  defp handler_source_label("queue"), do: "Queue"
  defp handler_source_label("schedule"), do: "Schedule"
  defp handler_source_label("topic"), do: "Topic"
  defp handler_source_label(source), do: source

  # Every type that is written anywhere in these nodes has a name that exists (E0024) and
  # the number of parameters that it takes (E0056).
  defp check_written_types(nodes, env) do
    for node <- nodes,
        inner <- AST.walk(node),
        error <- written_type_errors(inner, env),
        do: error
  end

  defp written_type_errors(%AST.TypeRef{name: name, params: params, meta: meta}, env) do
    letters = Map.get(@type_parameters, name, [])

    cond do
      # The program declares a `List` of its own, which is an error (E0011). Which of the
      # two is meant here is not known.
      letters != [] and env.types[name] != :builtin ->
        []

      not Map.has_key?(env.types, name) ->
        [unknown_type_error("Unknown type '#{name}'", name, length(params), meta, env)]

      length(params) != length(letters) ->
        right = if letters == [], do: name, else: "#{name}[#{Enum.join(letters, ", ")}]"

        [
          %Error{
            code: "E0056",
            severity: :error,
            message:
              "'#{name}' takes #{length(letters)} type parameter(s), got #{length(params)}",
            location: location_from_meta(meta, env.file),
            fix_hint:
              if(letters == [],
                do: "Write '#{right}' without brackets",
                else: "Write '#{right}' with a type in the place of each letter"
              ),
            fix_code: right,
            fix_changes: :code
          }
        ]

      true ->
        []
    end
  end

  # Only `req.json[T]`, `msg.json[T]` and `llm.json[T]` use a type. If there is another
  # name before `.json`, Pass 2 has said that it has no such function.
  defp written_type_errors(
         %AST.Call{type_param: %AST.TypeRef{meta: meta}, target: target},
         env
       ) do
    case target do
      %AST.FieldAccess{subject: %AST.Identifier{name: name}, field: "json"}
      when name != "respond" ->
        []

      _ ->
        [
          %Error{
            code: "E0056",
            severity: :error,
            message: "A type parameter on #{describe_callee(target)}, which takes none",
            location: location_from_meta(meta, env.file),
            fix_hint:
              "Delete the brackets and the type in them. Only 'json' of a request, of a " <>
                "message and of 'llm' takes a type"
          }
        ]
    end
  end

  defp written_type_errors(_node, _env), do: []

  # ------------------------------------------------------------------
  # Pass 2: Type-check function bodies
  # ------------------------------------------------------------------

  defp check_functions(declarations, env) do
    fns = Enum.filter(declarations, &match?(%AST.Fn{}, &1))
    Enum.flat_map(fns, &check_function(&1, env))
  end

  defp check_function(
         %AST.Fn{params: params, return_type: ret_type_ref, body: body, meta: meta},
         env
       ) do
    declared_return = resolve_type(ret_type_ref, env.types)

    vars =
      params
      |> Enum.map(fn %AST.Field{name: name, type: type} ->
        {name, resolve_type(type, env.types)}
      end)
      |> Map.new()

    fn_env = %{env | variables: vars, current_fn_return_type: declared_return}

    {actual_return, errors} = infer_type(body, fn_env)

    # A type that is right still has to be known, see the next section.
    return_errors =
      if types_compatible?(actual_return, declared_return) do
        actual_return
        |> boundary_type_errors(declared_return, meta, env)
        |> Enum.map(fn error ->
          hint = no_value_hint(body, declared_return)
          if hint, do: %{error | fix_hint: hint, fix_code: nil, fix_changes: nil}, else: error
        end)
      else
        {hint, right_type} = return_type_hint(actual_return, declared_return, env)

        [
          %Error{
            code: "E0020",
            severity: :error,
            message:
              "Function return type mismatch: expected #{format_type(declared_return)}, got #{format_type(actual_return)}",
            location: location_from_meta(meta, env.file),
            fix_hint: hint,
            fix_code: if(right_type, do: "-> #{right_type}"),
            fix_changes: if(right_type, do: :code)
          }
        ]
      end

    errors ++ return_errors
  end

  # Nothing to convert: the body has no value, or it is a response
  defp no_value_hint(%AST.Block{expressions: []}, declared),
    do: "The body is empty. Its last expression has to give #{a_type(declared)}"

  defp no_value_hint(body, _declared) do
    if response?(body),
      do: "A response has no type. Call respond in the handler, and let the fn give the data"
  end

  defp response?(%AST.Block{expressions: expressions}), do: response?(List.last(expressions))
  defp response?(%AST.Match{arms: arms}), do: Enum.any?(arms, &response?(&1.body))

  defp response?(%AST.Call{target: %AST.FieldAccess{subject: %AST.Identifier{name: name}}}),
    do: name == "respond"

  defp response?(_expression), do: false

  defp no_value_to_unwrap(%AST.UnaryOp{op: op, operand: call, meta: meta}, name, env) do
    {type, errors} = infer_type(call, env)
    {sign, code} = if op == :unwrap, do: {"!", "E0022"}, else: {"?", "E0023"}

    error = %Error{
      code: code,
      severity: :error,
      message: "Operator '#{sign}' requires a Result type, and #{name} gives no value",
      location: location_from_meta(meta, env.file),
      fix_hint: "Remove the '#{sign}': #{name} cannot fail"
    }

    {type, errors ++ [error]}
  end

  # `Err("no")` in a function that should give an Int: there is no value to take out of it
  defp return_type_hint({:result, :unknown, error}, declared, _env)
       when not (is_tuple(declared) and elem(declared, 0) == :result) do
    type = type_template({:result, declared, error})
    {"A function that gives an Err returns a Result: -> #{type}", type}
  end

  defp return_type_hint(actual, declared, env) do
    usual = "Change the return type or fix the function body"

    if lacks_ok?(actual, declared),
      do: {"The function gives a Result, so put the value in Ok(...)", nil},
      else: {return_hint(usual, actual, declared, env), type_to_declare(actual)}
  end

  # Whether a value would fit if it were in an `Ok(...)`
  defp lacks_ok?({:result, _, _}, _declared), do: false
  defp lacks_ok?(actual, {:result, value, _}), do: types_compatible?(actual, value)
  defp lacks_ok?(_actual, _declared), do: false

  defp return_hint(usual, {:result, given, _}, {:result, needed, _}, env) do
    if types_compatible?(given, needed), do: usual, else: return_hint(usual, given, needed, env)
  end

  defp return_hint(usual, {kind, given}, {kind, needed}, env) when kind in [:list, :set, :option],
    do: return_hint(usual, given, needed, env)

  defp return_hint(usual, actual, declared, env),
    do: mismatch_hint(usual, actual, declared, env)

  # A `None` does not say of which type it is, and a function has no type that a program can write
  defp type_to_declare({:option, :unknown}), do: nil

  defp type_to_declare(type),
    do: if(Arguments.fits?(type, :json), do: type_template(type))

  # ------------------------------------------------------------------
  # What may cross a declared boundary
  # ------------------------------------------------------------------

  # `:unknown` means that inference found no type, and `{:widened, a, b}` that two
  # branches have types that do not fit. Neither was checked, so a fn cannot return one:
  # a mistake in the program could be behind it. An `:unknown` further inside, as in
  # Result[_, String], is let through.
  @doc false
  def boundary_type_errors(actual, declared, meta, env) do
    # A declared type with a mistake in it (E0056) cannot be named in an error
    if nameable(declared) == declared,
      do: unverified_errors(actual, declared, meta, env),
      else: []
  end

  # A value without a type often comes from a mistake that has an error of its own
  defp unverified_errors(:unknown, declared, meta, env) do
    [
      %Error{
        code: "E0037",
        severity: :if_alone,
        message:
          "Declared return type #{format_type(declared)} cannot be verified: " <>
            "the returned value's type is unknown at this public boundary",
        location: location_from_meta(meta, env.file),
        context:
          "':unknown' is an internal inference state; it never crosses a declared boundary",
        fix_hint:
          "Convert the value to #{format_type(declared)} explicitly (parse it, or match on it and return a typed value)",
        fix_code: "match value { Ok(v) -> v Err(e) -> ... }",
        fix_changes: :code
      }
    ]
  end

  defp unverified_errors(actual, declared, meta, env) do
    case find_widened(actual) do
      nil ->
        []

      {a, b} ->
        [
          %Error{
            code: "E0037",
            severity: :error,
            message:
              "Declared return type #{format_type(declared)} cannot be verified: " <>
                "branches produced incompatible types #{format_type(a)} and #{format_type(b)}",
            location: location_from_meta(meta, env.file),
            context:
              "incompatible branch types must not silently widen through a declared boundary",
            fix_hint:
              "Make every branch produce the same type, or convert the divergent value explicitly before returning",
            fix_code: "Result.map_err(value, &convert_error)",
            fix_changes: :code
          }
        ]
    end
  end

  # Types that nobody could call wrong yet, so no other error is built on them.
  defp permissive_type?(:unknown), do: true
  defp permissive_type?(:dynamic), do: true
  defp permissive_type?({:widened, _, _}), do: true
  defp permissive_type?({:fields, _} = type), do: not Arguments.whole_output?(type)
  defp permissive_type?(_), do: false

  # First `{:widened, a, b}` marker inside an inferred type, if any.
  defp find_widened({:widened, a, b}), do: {a, b}
  defp find_widened({:list, t}), do: find_widened(t)
  defp find_widened({:set, t}), do: find_widened(t)
  defp find_widened({:option, t}), do: find_widened(t)
  defp find_widened({:result, a, b}), do: find_widened(a) || find_widened(b)
  defp find_widened({:map, k, v}), do: find_widened(k) || find_widened(v)

  defp find_widened({:fn, params, ret}),
    do: Enum.find_value(params, &find_widened/1) || find_widened(ret)

  defp find_widened(_), do: nil

  # ------------------------------------------------------------------
  # Pass 2b: Type-check handler bodies
  # ------------------------------------------------------------------

  defp check_handlers(declarations, env) do
    handlers = Enum.filter(declarations, &match?(%AST.Handler{}, &1))
    Enum.flat_map(handlers, &check_handler(&1, env))
  end

  defp check_handler(%AST.Handler{body: body} = handler, env) do
    variables = Map.merge(env.variables, Requests.variables(handler))
    handler_env = env |> Map.put(:variables, variables) |> Map.put(:handler, handler)

    {type, errors} = infer_type(body, handler_env)
    note_types(handler, [type])
    errors
  end

  # The body of a tool's `implement` block is checked like any other, with the input
  # fields in scope. It must also end in a Result, because the runtime matches on `{:ok,
  # _}` and `{:error, _}`. `infer_type/2` checks an `Ok({ ... })` in it against the
  # declared `output`. What an Err holds is not checked.
  defp check_tool_implement_inference(declarations, env) do
    declarations
    |> Enum.filter(&match?(%AST.ToolDecl{implement: impl} when not is_nil(impl), &1))
    |> Enum.flat_map(fn %AST.ToolDecl{
                          name: name,
                          input: input,
                          output: output,
                          implement: implement,
                          meta: meta
                        } = tool ->
      input_vars =
        (input || [])
        |> Enum.map(fn %AST.Field{name: param_name, type: type} ->
          {param_name, resolve_type(type, env.types)}
        end)
        |> Map.new()

      impl_env =
        env
        |> Map.put(:variables, Map.merge(env.variables, input_vars))
        |> Map.put(:tool_output, %{tool: name, fields: output || []})
        |> Map.put(:tool_input_fields, Enum.map(input || [], & &1.name))

      {body_type, errors} = infer_type(implement, impl_env)

      # What an `Ok({ ... })` in the block has wrong has been reported there
      output_errors = if errors == [], do: tool_output_errors(body_type, tool, env), else: []

      errors ++ tool_result_contract_errors(name, body_type, meta, env) ++ output_errors
    end)
  end

  # The value in the `Ok` that the block gives, if a variable or a function made it. The arms
  # of a match can give several types.
  defp tool_output_errors({:result, {:widened, a, b}, error}, tool, env) do
    [a, b]
    |> Enum.flat_map(&tool_output_errors({:result, &1, error}, tool, env))
    |> Enum.uniq()
  end

  defp tool_output_errors({:result, ok, _error}, tool, env) do
    %AST.ToolDecl{implement: %AST.Block{expressions: expressions}} = tool
    ToolInputs.check_output(List.last(expressions), ok, tool, env)
  end

  defp tool_output_errors(_no_result, _tool, _env), do: []

  defp tool_result_contract_errors(name, body_type, meta, env) do
    if types_compatible?(body_type, {:result, :unknown, :unknown}) do
      []
    else
      [
        %Error{
          code: "E0020",
          severity: :error,
          message:
            "Tool '#{name}' implement body must return Result[output, error], got #{format_type(body_type)}",
          location: location_from_meta(meta, env.file),
          context: "the runtime invokes the implement body and matches on Ok/Err",
          fix_hint: "Wrap the output shape in Ok(...), or return Err(...) for failures",
          fix_code: "Ok({ ... })",
          fix_changes: :code
        }
      ]
    end
  end

  # `Ok({ ... })` in a tool builds its output, so it is checked field by field like a
  # record: no unknown field, none missing but Options, and the right types. An
  # Option[T] field takes a bare `T`, which the runtime wraps.
  #
  # The values have been inferred with the map, so their errors are known already.
  defp tool_output_shape_errors(
         %AST.MapLit{entries: entries, meta: meta},
         tool,
         fields,
         _call_meta,
         env
       ) do
    decl_map = Map.new(fields, fn %AST.Field{name: n} = f -> {n, f} end)
    provided_names = MapSet.new(entries, fn {n, _} -> n end)

    unknown_errors =
      for {fname, _value} <- entries, not Map.has_key?(decl_map, fname) do
        %Error{
          code: "E0020",
          severity: :error,
          message: "Tool '#{tool}' output has no field '#{fname}'",
          location: location_from_meta(meta, env.file),
          fix_hint:
            "'#{tool}' declares output fields: #{decl_map |> Map.keys() |> Enum.sort() |> Enum.join(", ")}",
          fix_code: nil
        }
      end

    missing_errors =
      for {fname, %AST.Field{} = f} <- decl_map,
          not MapSet.member?(provided_names, fname),
          not optional_field?(f, env) do
        %Error{
          code: "E0020",
          severity: :error,
          message: "Missing required output field '#{fname}' in tool '#{tool}' implement result",
          location: location_from_meta(meta, env.file),
          fix_hint: "Add '#{fname}: ...' to the Ok(...) payload",
          fix_code: "#{fname}: ...",
          fix_changes: :code
        }
      end

    mismatch_errors =
      Enum.flat_map(entries, fn {fname, value} ->
        case Map.get(decl_map, fname) do
          %AST.Field{type: ftype} ->
            expected =
              case resolve_type(ftype, env.types) do
                {:option, inner} -> inner
                other -> other
              end

            {vtype, _already_reported} = infer_type(value, env)

            if types_compatible?(vtype, expected) do
              []
            else
              [
                %Error{
                  code: "E0020",
                  severity: :error,
                  message:
                    "Tool '#{tool}' output field '#{fname}' expects #{format_type(expected)}, got #{format_type(vtype)}",
                  location: location_from_meta(meta, env.file),
                  fix_hint:
                    "Provide #{a_type(expected)} for '#{fname}'"
                    |> mismatch_hint(vtype, expected, env),
                  fix_code: nil
                }
              ]
            end

          nil ->
            []
        end
      end)

    unknown_errors ++ missing_errors ++ mismatch_errors
  end

  # ------------------------------------------------------------------
  # Pass 2d: Type-check test, scenario and golden bodies
  # ------------------------------------------------------------------

  # What `given` binds is in scope in `expect`.
  defp check_test_inference(declarations, env) do
    functions = for %AST.Fn{name: name, body: body} <- declarations, into: %{}, do: {name, body}

    check_body = fn body, env ->
      {_type, errors} = infer_type(body, env)
      errors ++ Assertions.check(body, functions, env)
    end

    Enum.flat_map(declarations, fn
      %AST.Test{body: body} ->
        check_body.(body, env)

      %AST.Golden{body: body} ->
        check_body.(body, env)

      %AST.Scenario{given_vars: given_vars, expect_body: body} ->
        {vars, given_errors} =
          Enum.reduce(given_vars || [], {env.variables, []}, fn {name, value}, {vars, errs} ->
            {value_type, value_errors} = infer_type(value, %{env | variables: vars})
            {Map.put(vars, name, value_type), errs ++ value_errors}
          end)

        given_errors ++ check_body.(body, %{env | variables: vars})

      _ ->
        []
    end)
  end

  # ------------------------------------------------------------------
  # Type inference
  # ------------------------------------------------------------------

  @doc false
  def infer_type(%AST.Block{expressions: []}, _env), do: {:unknown, []}

  def infer_type(%AST.Block{expressions: exprs}, env) do
    infer_block(exprs, env, {:unknown, []})
  end

  def infer_type(%AST.IntLit{}, _env), do: {:int, []}
  def infer_type(%AST.FloatLit{}, _env), do: {:float, []}
  def infer_type(%AST.BoolLit{}, _env), do: {:bool, []}

  def infer_type(%AST.StringLit{segments: segments}, env) do
    errors =
      segments
      |> Enum.flat_map(fn
        {:interpolation, expr} -> interpolation_segment_errors(expr, env)
        {:literal, _} -> []
      end)

    {:string, errors}
  end

  def infer_type(%AST.Identifier{name: name, meta: meta} = node, env) do
    cond do
      Map.has_key?(env.variables, name) ->
        {Map.get(env.variables, name), []}

      Map.has_key?(env.functions, name) ->
        # Only `&name` makes a value of a fn. A bare name would compile to a variable
        # that does not exist.
        {:unknown,
         [
           %Error{
             code: "E0020",
             severity: :error,
             message:
               "'#{name}' is a function — use '&#{name}' to reference it, or '#{name}(...)' to call it",
             location: location_from_meta(meta, env.file),
             fix_hint: "Function values are written with '&'",
             fix_code: "&#{name}",
             fix_changes: :code
           }
         ]}

      String.match?(name, ~r/^[A-Z]/) ->
        case variant_as_value(name, env) do
          {enum_name, []} ->
            {{:enum, enum_name}, []}

          _ when is_map_key(env.enums, name) ->
            {{:enum, name}, [enum_as_value_error(name, meta, env)]}

          {enum_name, fields} ->
            {{:enum, enum_name}, [variant_needs_data_error(enum_name, name, fields, meta, env)]}

          nil ->
            if name in ["Ok", "Err"] do
              # A bare `Ok` or `Err` would compile to an atom that no code expects. A
              # call or a pattern never gets to this clause.
              {:unknown,
               [
                 %Error{
                   code: "E0020",
                   severity: :error,
                   message:
                     "'#{name}' is a Result constructor and must be called: #{name}(value)",
                   location: location_from_meta(meta, env.file),
                   fix_hint: "Wrap a value: #{name}(value)",
                   fix_code: "#{name}(value)",
                   fix_changes: :code
                 }
               ]}
            else
              {:unknown,
               [no_value_error(node, env) || unknown_constructor_error(name, meta, meta, env)]}
            end
        end

      # In a tool people try `input.<field>`. The fields are in scope by their names, so
      # the usual hint, `let input = value`, would be wrong.
      name == "input" and is_map_key(env, :tool_input_fields) ->
        {:unknown,
         [
           %Error{
             code: "E0010",
             severity: :error,
             message: "Unknown identifier 'input'",
             location: location_from_meta(meta, env.file),
             fix_hint: tool_input_hint(env)
           }
         ]}

      # A field of the state, without `state.` or in a fn, which has no state.
      name == "state" and is_map_key(env, :agent) ->
        {:unknown, [no_state_in_fn_error(name, nil, meta, env)]}

      is_map_key(env, :agent) and Enum.any?(env.agent.state, &(&1.name == name)) ->
        {:unknown, [bare_state_field_error(name, meta, env)]}

      error = other_word_error(name, meta, env) ->
        {:unknown, [error]}

      error = no_value_error(node, env) ->
        {:unknown, [error]}

      true ->
        suggestion = suggest_identifier(name, env)

        fix_hint =
          if suggestion,
            do: "Did you mean '#{suggestion}'?",
            else: "Did you mean to declare this variable?"

        fix_code = suggestion || "let #{name} = value"

        # A suggestion can replace the name as it is. The `let` is only a template.
        span =
          if suggestion && not likely_another?(suggestion, name),
            do: span_from_meta(meta, name)

        {:unknown,
         [
           %Error{
             code: "E0010",
             severity: :error,
             message: "Unknown identifier '#{name}'",
             location: location_from_meta(meta, env.file),
             fix_hint: fix_hint,
             fix_code: fix_code,
             span: span,
             edit_kind: if(span, do: :replace),
             fix_changes: :code
           }
         ]}
    end
  end

  def infer_type(%AST.BinaryOp{op: op, left: left, right: right, meta: meta}, env)
      when op in [:+, :-, :*, :/] do
    {left_type, left_errors} = infer_type(left, env)
    {right_type, right_errors} = infer_type(right, env)

    cond do
      permissive_type?(left_type) or permissive_type?(right_type) ->
        result = if :unknown in [left_type, right_type], do: :unknown, else: :dynamic
        {result, left_errors ++ right_errors}

      left_type in [:int, :float] and right_type in [:int, :float] ->
        result_type = if left_type == :float or right_type == :float, do: :float, else: :int
        {result_type, left_errors ++ right_errors}

      true ->
        # Strings are joined with interpolation. The BEAM has no `+` for them.
        string_concat? = op == :+ and (left_type == :string or right_type == :string)

        fix_hint =
          if string_concat?,
            do: "Skein has no string '+'; build strings with interpolation: \"${a}${b}\"",
            else: "Ensure both operands are Int or Float"

        {
          :unknown,
          left_errors ++
            right_errors ++
            [
              %Error{
                code: "E0020",
                severity: :error,
                message:
                  "Operator '#{op}' requires numeric operands, got #{format_type(left_type)} and #{format_type(right_type)}",
                location: location_from_meta(meta, env.file),
                fix_hint: fix_hint,
                fix_code: if(string_concat?, do: ~s("${a}${b}"), else: nil),
                fix_changes: if(string_concat?, do: :code)
              }
            ]
        }
    end
  end

  def infer_type(%AST.BinaryOp{op: op, left: left, right: right, meta: meta}, env)
      when op in [:==, :!=, :<, :>, :<=, :>=] do
    {left_type, left_errors} = infer_type(left, env)
    {right_type, right_errors} = infer_type(right, env)

    cond do
      permissive_type?(left_type) or permissive_type?(right_type) ->
        {:bool, left_errors ++ right_errors}

      # Neither side of an == is the expected one, and Json accepts everything but fits
      # nothing, so this looks both ways.
      op in [:==, :!=] and
          (types_compatible?(left_type, right_type) or
             types_compatible?(right_type, left_type)) ->
        {:bool, left_errors ++ right_errors}

      op in [:<, :>, :<=, :>=] and left_type in [:int, :float] and right_type in [:int, :float] ->
        {:bool, left_errors ++ right_errors}

      true ->
        {:bool,
         left_errors ++
           right_errors ++
           [
             %Error{
               code: "E0020",
               severity: :error,
               message:
                 "Operator '#{op}' cannot compare #{format_type(left_type)} and #{format_type(right_type)}",
               location: location_from_meta(meta, env.file),
               fix_hint: comparison_hint(op, left_type, right_type, env),
               fix_code: nil
             }
           ]}
    end
  end

  def infer_type(%AST.BinaryOp{op: op, left: left, right: right, meta: meta}, env)
      when op in [:&&, :||] do
    {left_type, left_errors} = infer_type(left, env)
    {right_type, right_errors} = infer_type(right, env)

    errors =
      cond do
        permissive_type?(left_type) or permissive_type?(right_type) ->
          []

        left_type != :bool ->
          [
            %Error{
              code: "E0020",
              severity: :error,
              message: "Operator '#{op}' requires Bool operands, got #{format_type(left_type)}",
              location: location_from_meta(meta, env.file),
              fix_hint: "Ensure both operands are Bool",
              fix_code: nil
            }
          ]

        right_type != :bool ->
          [
            %Error{
              code: "E0020",
              severity: :error,
              message: "Operator '#{op}' requires Bool operands, got #{format_type(right_type)}",
              location: location_from_meta(meta, env.file),
              fix_hint: "Ensure both operands are Bool",
              fix_code: nil
            }
          ]

        true ->
          []
      end

    {:bool, left_errors ++ right_errors ++ errors}
  end

  def infer_type(%AST.UnaryOp{op: :not, operand: operand, meta: meta}, env) do
    {operand_type, operand_errors} = infer_operand(operand, env)

    errors =
      if operand_type in [:bool, :unknown, :dynamic] do
        []
      else
        [
          %Error{
            code: "E0020",
            severity: :error,
            message: "Operator '!' requires Bool operand, got #{format_type(operand_type)}",
            location: location_from_meta(meta, env.file),
            fix_hint: "Ensure the operand is Bool",
            fix_code: nil
          }
        ]
      end

    {:bool, operand_errors ++ errors}
  end

  def infer_type(%AST.UnaryOp{op: :negate, operand: operand, meta: meta}, env) do
    {operand_type, operand_errors} = infer_operand(operand, env)

    case operand_type do
      :int ->
        {:int, operand_errors}

      :float ->
        {:float, operand_errors}

      :unknown ->
        {:unknown, operand_errors}

      :dynamic ->
        {:dynamic, operand_errors}

      other ->
        {:unknown,
         operand_errors ++
           [
             %Error{
               code: "E0020",
               severity: :error,
               message:
                 "Operator '-' (negation) requires Int or Float operand, got #{format_type(other)}",
               location: location_from_meta(meta, env.file),
               fix_hint: "Negate only Int or Float values",
               fix_code: "-0",
               fix_changes: :code
             }
           ]}
    end
  end

  # A response has no type of its own, so `!` and `?` would let it through
  def infer_type(
        %AST.UnaryOp{
          op: op,
          operand:
            %AST.Call{
              target: %AST.FieldAccess{subject: %AST.Identifier{name: "respond"}, field: name}
            } = call,
          meta: meta
        },
        env
      )
      when op in [:unwrap, :propagate] and name in @respond_functions do
    {type, errors} = infer_type(call, env)
    {sign, code} = if op == :unwrap, do: {"!", "E0022"}, else: {"?", "E0023"}

    error = %Error{
      code: code,
      severity: :error,
      message: "Operator '#{sign}' requires a Result type, and respond.#{name} gives a response",
      location: location_from_meta(meta, env.file),
      fix_hint: "Remove the '#{sign}': to make a response cannot fail"
    }

    {type, errors ++ [error]}
  end

  # `trace.annotate(...)` and `idempotent(key)` have no value and cannot fail
  def infer_type(
        %AST.UnaryOp{operand: %AST.Pipe{right: %AST.Call{target: target}}} = node,
        env
      )
      when is_annotate(target),
      do: no_value_to_unwrap(node, "trace.annotate", env)

  def infer_type(%AST.UnaryOp{operand: %AST.Call{target: target}} = node, env)
      when is_annotate(target),
      do: no_value_to_unwrap(node, "trace.annotate", env)

  def infer_type(%AST.UnaryOp{operand: %AST.Idempotent{}} = node, env),
    do: no_value_to_unwrap(node, "idempotent", env)

  def infer_type(%AST.UnaryOp{op: :unwrap, operand: operand, meta: meta}, env) do
    {operand_type, operand_errors} = infer_operand(operand, env)

    case operand_type do
      {:result, ok_type, _err_type} ->
        {ok_type, operand_errors}

      :unknown ->
        {:unknown, operand_errors}

      :dynamic ->
        {:dynamic, operand_errors}

      {:widened, _, _} ->
        {:unknown, operand_errors}

      other ->
        {:unknown,
         operand_errors ++
           [
             %Error{
               code: "E0022",
               severity: :error,
               message: "Operator '!' (unwrap) requires a Result type, got #{format_type(other)}",
               location: location_from_meta(meta, env.file),
               fix_hint: no_result_hint("!", other),
               fix_code: if(match?({:option, _}, other), do: "Option.unwrap(value, default)"),
               fix_changes: if(match?({:option, _}, other), do: :code)
             }
           ]}
    end
  end

  def infer_type(%AST.UnaryOp{op: :propagate, operand: operand, meta: meta}, env) do
    {operand_type, operand_errors} = infer_operand(operand, env)

    type_errors =
      case operand_type do
        {:result, _, _} ->
          []

        :unknown ->
          []

        :dynamic ->
          []

        {:widened, _, _} ->
          []

        other ->
          [
            %Error{
              code: "E0023",
              severity: :error,
              message:
                "Operator '?' (propagate) requires a Result type, got #{format_type(other)}",
              location: location_from_meta(meta, env.file),
              fix_hint: no_result_hint("?", other) <> choice_hint(operand),
              fix_code: if(match?({:option, _}, other), do: "Option.unwrap(value, default)"),
              fix_changes: if(match?({:option, _}, other), do: :code)
            }
          ]
      end

    # A '?' that has to go says nothing about what the function returns, and in `a ?? 1` both
    # have to go
    has_to_go? = type_errors != [] or Enum.any?(operand_errors, &(&1.code == "E0023"))

    fn_return_errors =
      case env.current_fn_return_type do
        _return_type when has_to_go? ->
          []

        {:result, _, _} ->
          []

        nil ->
          []

        :unknown ->
          []

        other_ret ->
          [
            %Error{
              code: "E0023",
              severity: :error,
              message:
                "Operator '?' used in function that returns #{format_type(other_ret)}, " <>
                  "but '?' requires the enclosing function to return a Result type",
              location: location_from_meta(meta, env.file),
              fix_hint: "Change the function return type to Result or use '!' to unwrap instead",
              fix_code: "-> Result[#{type_template(other_ret)}, String]",
              fix_changes: :code
            }
          ]
      end

    # The error that `?` passes up must fit the error type of the enclosing fn.
    err_type_errors =
      case {operand_type, env.current_fn_return_type} do
        {{:result, _, propagated_err}, {:result, _, declared_err}} ->
          if types_compatible?(propagated_err, declared_err) do
            []
          else
            [
              %Error{
                code: "E0023",
                severity: :error,
                message:
                  "Operator '?' propagates #{format_type(propagated_err)}, but the enclosing " <>
                    "function returns Result[_, #{format_type(declared_err)}]",
                location: location_from_meta(meta, env.file),
                context: "the propagated error crosses the enclosing Result's error type",
                fix_hint:
                  "Convert the error before propagating (match and re-wrap it) or change the " <>
                    "enclosing error type to #{format_type(propagated_err)}",
                fix_code: "Result.map_err(value, &convert_error)",
                fix_changes: :code
              }
            ]
          end

        _ ->
          []
      end

    ok_type =
      case operand_type do
        {:result, ok, _} -> ok
        :dynamic -> :dynamic
        _ -> :unknown
      end

    {ok_type, operand_errors ++ type_errors ++ fn_return_errors ++ err_type_errors}
  end

  def infer_type(%AST.Match{subject: subject, arms: arms, meta: meta}, env) do
    {subject_type, subject_errors} = infer_type(subject, env)

    {shapes, arm_results} =
      arms |> Enum.map(&infer_match_arm(&1, subject_type, env)) |> Enum.unzip()

    arm_types = Enum.map(arm_results, &elem(&1, 0))
    arm_errors = Enum.flat_map(arm_results, &elem(&1, 1))

    # The type of the match is what all arms have in common, and arms that have nothing
    # in common are an E0020. If only the inside differs, as in Result[String,
    # StoreError] and Result[String, HttpError], that part becomes `:widened`. This is
    # fine as long as nobody uses the value, and an E0037 if a fn returns it.
    {result_type, consistency_errors} = unify_arm_types(arm_types, meta, env)

    unguarded = for {%AST.MatchArm{guard: nil}, shape} <- Enum.zip(arms, shapes), do: shape
    guarded? = length(unguarded) < length(arms)
    missing_errors = Patterns.check_complete(unguarded, subject_type, guarded?, meta, env)

    # Behind a value without a type there may be another error, and this one goes away with
    # it, see settle_doubtful/1.
    missing_errors =
      if subject_type == :unknown,
        do: Enum.map(missing_errors, &%{&1 | severity: :if_alone}),
        else: missing_errors

    {result_type, subject_errors ++ arm_errors ++ consistency_errors ++ missing_errors}
  end

  # An assert has no value of its own, but its expression can be wrong. Only `true` passes,
  # so a value that is no Bool would always fail, whatever it is. A Json can be one.
  def infer_type(%AST.Assert{expr: expr, meta: meta}, env) do
    {type, errors} = infer_type(expr, env)

    if type == :json or Arguments.fits?(type, :bool),
      do: {:unknown, errors},
      else: {:unknown, errors ++ [assert_type_error(type, expr, meta, env)]}
  end

  # RefundAgent.start(...) and RefundAgent.resume(id, Phase.X)
  def infer_type(%AST.Call{agent: %{name: name, action: action}} = call, env) do
    %AST.Call{args: args, meta: meta} = call
    {_namespace, agent} = Map.fetch!(env.agents, name)

    # The phase of a resume is a phase of that agent, and not an expression.
    {values, phase} = if action == :resume, do: Enum.split(args, 1), else: {args, []}

    results =
      Enum.map(values, &infer_type(&1, env)) ++ Enum.map(phase, fn _ -> {:unknown, []} end)

    callee = "#{name}.#{action}"
    params = agent_action_params(agent, action)

    argument_errors =
      if params,
        do: argument_errors({"'#{callee}'", callee}, params, results, meta, env),
        else: []

    errors =
      Enum.flat_map(results, &elem(&1, 1)) ++
        AgentChecks.check_agent_call(call, agent, env) ++ argument_errors

    {{:result, :string, :string}, errors}
  end

  def infer_type(%AST.Call{target: target, args: args, meta: meta} = call, env) do
    args_results = Enum.map(args, &infer_type(&1, env))
    note_types(call, Enum.map(args_results, &elem(&1, 0)))
    args_errors = Enum.flat_map(args_results, &elem(&1, 1))
    type_param = Map.get(call, :type_param)

    case target do
      # store.<table>.<method>(...). The record type of the table is the `T` in the
      # signatures of the spec (§6.2).
      %AST.FieldAccess{
        subject: %AST.FieldAccess{subject: %AST.Identifier{name: "store"}, field: table},
        field: method
      }
      when method in @store_methods ->
        {return_type, store_errors} =
          store_call_type(table, method, args, args_results, meta, env)

        {return_type, args_errors ++ store_errors}

      %AST.Identifier{name: name} when is_map_key(env.functions, name) ->
        fn_info = Map.get(env.functions, name)

        call_errors =
          argument_errors({"Function '#{name}'", name}, fn_info.params, args_results, meta, env)

        {fn_info.return_type, args_errors ++ call_errors}

      %AST.FieldAccess{subject: %AST.Identifier{name: mod_name}, field: fn_name}
      when mod_name in @stdlib_modules ->
        mod_registry = Map.get(@stdlib_registry, mod_name)

        case Map.get(mod_registry, fn_name) do
          nil ->
            {
              :unknown,
              args_errors ++ [unknown_library_function_error(mod_name, fn_name, meta, env)]
            }

          %{params: params} ->
            expected_arity = length(params)
            actual_arity = length(args)

            arity_errors =
              if expected_arity != actual_arity do
                [
                  %Error{
                    code: "E0020",
                    severity: :error,
                    message:
                      "Function '#{mod_name}.#{fn_name}' expects #{expected_arity} argument(s), got #{actual_arity}",
                    location: location_from_meta(meta, env.file),
                    fix_hint: "Pass #{expected_arity} argument(s) to '#{mod_name}.#{fn_name}'",
                    fix_code: call_skeleton("#{mod_name}.#{fn_name}", expected_arity),
                    fix_changes: :code
                  }
                ]
              else
                []
              end

            arg_types = Enum.map(args_results, &elem(&1, 0))
            {expected_types, return_type} = Library.call(mod_name, fn_name, args, arg_types)

            fn_goes_last? =
              expected_arity == actual_arity and match?({:fn, _, _}, List.last(params)) and
                not match?({:fn, _, _}, List.last(arg_types)) and
                Enum.any?(arg_types, &match?({:fn, _, _}, &1))

            type_errors =
              if expected_arity == actual_arity do
                Enum.zip(expected_types, arg_types)
                |> Enum.flat_map(fn {expected, actual} ->
                  if not Library.fits?(actual, expected) do
                    needed = expected |> any_as_json() |> format_type()

                    [
                      %Error{
                        code: "E0020",
                        severity: mismatch_severity(actual),
                        message:
                          "Type mismatch in call to '#{mod_name}.#{fn_name}': expected #{needed}, got #{format_given(actual, expected)}",
                        location: location_from_meta(meta, env.file),
                        fix_hint:
                          if(holds_output?(expected),
                            do:
                              "It goes with the output of a tool, which is an object. Pass a map " <>
                                "with the same fields, as in { id: 1 }",
                            else: "Pass a value of type #{needed}"
                          )
                          |> mismatch_hint(actual, expected, env),
                        fix_code: nil
                      }
                    ]
                  else
                    []
                  end
                end)
              else
                []
              end

            if fn_goes_last? do
              places = Enum.map(2..length(params)//1, &"arg#{&1 - 1}, ")

              error = %Error{
                code: "E0020",
                severity: :error,
                message: "The function goes last in a call to '#{mod_name}.#{fn_name}'",
                location: location_from_meta(meta, env.file),
                fix_hint: "Write #{mod_name}.#{fn_name}(#{places}&name)"
              }

              {:unknown, args_errors ++ [error]}
            else
              {return_type, args_errors ++ arity_errors ++ type_errors}
            end
        end

      # A call on a name in upper case is a variant, `Enum.Variant(args)`, or a call to
      # another module. The functions of a module are private (spec §3.1), so that is an
      # E0016. Enums, types and tool errors of this module are not modules.
      %AST.FieldAccess{subject: %AST.Identifier{name: mod_name}, field: fn_name} ->
        cond do
          Map.has_key?(env.enums, mod_name) ->
            {type, ctor_errors} =
              check_variant_construction(mod_name, fn_name, args, args_results, meta, env)

            {type, args_errors ++ ctor_errors}

          is_map_key(env.agents, mod_name) ->
            error = %Error{
              code: "E0010",
              severity: :error,
              message:
                "Unknown call '#{mod_name}.#{fn_name}': an agent has only start and resume",
              location: location_from_meta(meta, env.file),
              fix_hint:
                "Use #{mod_name}.start(...), or #{mod_name}.resume(id, Phase.Name) for an " <>
                  "agent that is suspended",
              fix_code: nil
            }

            {:unknown, args_errors ++ [error]}

          # What is right for the arguments, such as `Phase.X`, depends on the agent.
          unknown_agent_call?(mod_name, fn_name, env) ->
            {{:result, :string, :string}, [unknown_agent_error(mod_name, fn_name, meta, env)]}

          cross_module_call_head?(mod_name, fn_name, env) ->
            {:unknown,
             args_errors ++
               [
                 no_value_error(target, env) ||
                   cross_module_call_error(mod_name, fn_name, length(args), meta, env)
               ]}

          effect_namespace?(mod_name) and effect_method?(mod_name, fn_name) ->
            {effect_call_return_type(mod_name, fn_name, args, type_param, env),
             args_errors ++
               effect_call_arity_errors(mod_name, fn_name, args, meta, env) ++
               effect_type_errors(mod_name, fn_name, type_param, meta, env) ++
               effect_call_type_errors(mod_name, fn_name, args_results, meta, env) ++
               tool_input_errors(mod_name, fn_name, args, args_results, meta, env)}

          # req.json[T]() and msg.json[T](), on what the handler got. The message can have
          # the name of an effect that has no `json`, such as `event`.
          fn_name == "json" and Requests.json?(mod_name, env) ->
            {{:result, json_type(type_param, env), {:user_type, "JsonError"}},
             args_errors ++
               json_type_errors("#{mod_name}.json", "", type_param, meta, env) ++
               json_argument_errors(mod_name, args, meta, env)}

          effect_namespace?(mod_name) ->
            {:unknown, args_errors ++ [unknown_effect_method_error(mod_name, fn_name, meta, env)]}

          # Tool error construction (ErrName.from(cause)): the runtime shape is
          # {:err_atom, cause} and there is no type for tool error variants, so
          # the value is dynamic. That is not an inference failure.
          mod_name in env.tool_error_names and fn_name == "from" and length(args) == 1 ->
            {:dynamic, args_errors}

          mod_name == "respond" and fn_name in @respond_functions ->
            {:unknown, args_errors ++ respond_errors(fn_name, args, args_results, meta, env)}

          # Codegen translates only the calls that are named above
          true ->
            {:unknown,
             args_errors ++
               [
                 unknown_head_error(target, env) ||
                   dotted_call_error(mod_name, fn_name, args, meta, env)
               ]}
        end

      %AST.Identifier{name: <<c, _::binary>> = name, meta: target_meta} when c in ?A..?Z ->
        cond do
          name in ["Ok", "Err"] ->
            arity_errors =
              if length(args) == 1 do
                []
              else
                [
                  %Error{
                    code: "E0020",
                    severity: :error,
                    message: "Constructor '#{name}' expects 1 argument, got #{length(args)}",
                    location: location_from_meta(meta, env.file),
                    fix_hint: "Wrap exactly one value: #{name}(value)",
                    fix_code: "#{name}(value)",
                    fix_changes: :code
                  }
                ]
              end

            # `Ok` says nothing about the error type and `Err` nothing about the value,
            # so the other half stays `:unknown` and fits whatever is declared. If the
            # number of arguments is wrong, that has been reported, and both halves are
            # `:unknown`.
            inferred =
              case args_results do
                [{arg_type, _}] when name == "Ok" -> {:result, arg_type, :unknown}
                [{arg_type, _}] when name == "Err" -> {:result, :unknown, arg_type}
                _ -> :unknown
              end

            # In a tool, `Ok({ ... })` is the output, and must have its shape.
            shape_errors =
              case {name, args, Map.get(env, :tool_output)} do
                {"Ok", [%AST.MapLit{} = payload], %{tool: tool, fields: fields}} ->
                  tool_output_shape_errors(payload, tool, fields, meta, env)

                _ ->
                  []
              end

            {inferred, args_errors ++ arity_errors ++ shape_errors}

          true ->
            case find_enum_variant(name, env) do
              {:ok, enum_name} ->
                {type, ctor_errors} =
                  check_variant_construction(enum_name, name, args, args_results, meta, env)

                {type, args_errors ++ ctor_errors}

              :error ->
                {:unknown,
                 args_errors ++
                   [
                     no_value_error(target, env) ||
                       unknown_constructor_error(name, meta, target_meta, env)
                   ]}
            end
        end

      # A variable can be called if it holds a function (`let g = &f`, then `g()`).
      %AST.Identifier{name: name} ->
        cond do
          Map.has_key?(env.variables, name) ->
            variable_call_result(name, Map.get(env.variables, name), args_results, meta, env)

          true ->
            {:unknown,
             args_errors ++
               [
                 other_word_error(name, target.meta, env) ||
                   unknown_function_error(name, meta, env)
               ]}
        end

      # A method that the store does not have.
      %AST.FieldAccess{
        subject: %AST.FieldAccess{subject: %AST.Identifier{name: "store"}, field: table},
        field: method
      } ->
        {:unknown, args_errors ++ [unknown_store_method_error(table, method, meta, env)]}

      _ ->
        # Anything else, such as a long chain of fields. The code generator cannot call
        # it.
        {:unknown,
         args_errors ++
           [
             unknown_head_error(target, env) || method_error(target, meta, env) ||
               %Error{
                 code: "E0020",
                 severity: :error,
                 message: "This expression cannot be called as a function",
                 location: location_from_meta(meta, env.file),
                 fix_hint:
                   "Call a declared fn, a stdlib function, an effect, or a fn-typed variable",
                 fix_code: nil
               }
           ]}
    end
  end

  # `input |> tool.call(Shop.Price)`: a pipe fills the first place, which is that of the
  # tool.
  def infer_type(
        %AST.Pipe{left: left, right: %AST.Call{target: target, args: [%AST.ToolRef{} = tool | _]}} =
          pipe,
        env
      ) do
    {_type, errors} = infer_type(left, env)
    %AST.FieldAccess{field: method} = target

    call =
      if method == "call", do: "tool.call(#{tool.name}, input)", else: "tool.schema(#{tool.name})"

    error = %Error{
      code: "E0020",
      severity: :error,
      message: "The name of the tool goes first, and a pipe puts another value there",
      location: location_from_meta(pipe.right.meta, env.file),
      fix_hint: "Write the call without the pipe: #{call}",
      fix_code: call,
      fix_changes: :code
    }

    {:dynamic, errors ++ [error]}
  end

  # Pipe expression: the piped value becomes the first argument of the
  # right-hand call (spec section 4 rule 8), so check the desugared call.
  def infer_type(%AST.Pipe{left: left, right: %AST.Call{args: args} = call}, env) do
    infer_type(%{call | args: [left | args]}, env)
  end

  # Enum variant without data: Status.Active. A variable with the name of the enum goes
  # first.
  def infer_type(
        %AST.FieldAccess{
          subject: %AST.Identifier{name: enum_name} = subject,
          field: <<c, _::binary>> = variant_name,
          meta: meta
        } = node,
        env
      )
      when c in ?A..?Z do
    cond do
      Map.has_key?(env.variables, enum_name) ->
        %AST.Identifier{name: enum_name, meta: meta}
        |> infer_type(env)
        |> infer_field_access_type(variant_name, meta, env)

      Map.has_key?(env.enums, enum_name) ->
        %AST.EnumDecl{variants: variants} = Map.fetch!(env.enums, enum_name)

        case Enum.find(variants, &(&1.name == variant_name)) do
          nil ->
            {:unknown, [unknown_variant_error(enum_name, variant_name, variants, meta, env)]}

          %AST.Variant{fields: []} ->
            {{:enum, enum_name}, []}

          %AST.Variant{fields: fields} ->
            {{:enum, enum_name},
             [variant_needs_data_error(enum_name, variant_name, fields, meta, env)]}
        end

      error = no_value_error(node, env) ->
        {:unknown, [error]}

      true ->
        case infer_type(subject, env) do
          {_type, []} = value ->
            infer_field_access_type(value, variant_name, meta, env)

          {_type, errors} ->
            if enum_name =~ ~r/^[A-Z]/ and not match?(%AST.TypeDecl{}, env.types[enum_name]),
              do: {:unknown, [unknown_enum_error(subject, variant_name, env)]},
              else: {:unknown, errors}
        end
    end
  end

  # `state.x` in a fn of an agent, which has no state
  def infer_type(
        %AST.FieldAccess{subject: %AST.Identifier{name: "state", meta: meta}, field: field},
        %{agent: _agent, variables: variables} = env
      )
      when not is_map_key(variables, "state") do
    {:unknown, [no_state_in_fn_error("state", field, meta, env)]}
  end

  # The code of a tool has each field of the input as a variable. A reserved word cannot be
  # the name of a variable, so that field, and no other, is read as `input.type`.
  def infer_type(
        %AST.FieldAccess{subject: %AST.Identifier{name: "input"}, field: field, meta: meta},
        %{tool_input_fields: _fields, variables: variables} = env
      )
      when field in @reserved and is_map_key(variables, field) and
             not is_map_key(variables, "input") do
    infer_type(%AST.Identifier{name: field, meta: meta}, env)
  end

  def infer_type(%AST.FieldAccess{subject: subject, field: field, meta: meta} = node, env) do
    if error = no_value_error(node, env) do
      {:unknown, [error]}
    else
      {subject_type, _errors} = subject_result = infer_type(subject, env)
      note_types(node, [subject_type])
      infer_field_access_type(subject_result, field, meta, env)
    end
  end

  # `&name` has the type of the fn, so a function that takes it can check the shape.
  def infer_type(%AST.FnRef{name: name, meta: meta} = node, env) do
    case Map.fetch(env.functions, name) do
      {:ok, fn_info} ->
        param_types =
          Enum.map(fn_info.params, fn %AST.Field{type: type} ->
            resolve_type(type, env.types)
          end)

        {{:fn, param_types, fn_info.return_type}, []}

      :error ->
        {:unknown,
         [
           no_value_error(node, env) ||
             %Error{
               code: "E0010",
               severity: :error,
               message:
                 "Unknown function '&#{name}' — no fn '#{name}' is declared in this module",
               location: location_from_meta(meta, env.file),
               fix_hint: fn_suggestion_hint(env)
             }
             |> with_similar(name, Map.keys(env.functions), &"&#{&1}")
         ]}
    end
  end

  def infer_type(%AST.Let{value: value}, env) do
    infer_type(value, env)
  end

  # The elements of a list have one type: what they have in common, or else that of the
  # first one. If there is none, as in `[]`, the element is `:unknown`, which fits any List.
  def infer_type(%AST.ListLit{elements: elements, meta: meta}, env) do
    results = Enum.map(elements, &infer_type(&1, env))
    element_errors = Enum.flat_map(results, &elem(&1, 1))
    element_types = Enum.map(results, &elem(&1, 0))

    # A map literal comes last, because it can become a Map[K, V], and not the other way.
    canonical =
      element_types
      |> Enum.sort_by(&Library.literal?/1)
      |> Enum.reduce(:unknown, &(Library.common(&2, &1) || &2))

    {fitting, others} =
      Enum.split_with(
        element_types,
        &(types_compatible?(&1, canonical) or Arguments.fits?(&1, canonical))
      )

    homogeneity_errors =
      for t <- others do
        %Error{
          code: "E0020",
          severity: :error,
          message:
            "List elements must share one type: expected #{format_type(canonical)}, got #{format_type(t)}",
          location: location_from_meta(meta, env.file),
          fix_hint:
            if(holds_output?(canonical),
              do: @output_hint,
              else:
                "Every element of a List[#{format_type(canonical)}] must be #{a_type(canonical)}"
            ),
          fix_code: nil
        }
      end

    # Map literals may differ from one element to the next.
    elem_type =
      Enum.reduce(fitting, canonical, fn type, acc ->
        case unify_types(acc, type) do
          :incompatible -> acc
          unified -> unified
        end
      end)

    {{:list, elem_type}, element_errors ++ homogeneity_errors}
  end

  def infer_type(%AST.MapLit{entries: entries}, env) do
    results = Enum.map(entries, fn {key, value} -> {key, infer_type(value, env)} end)
    fields = Map.new(results, fn {key, {type, _errors}} -> {key, type} end)

    {{:map, :string, {:fields, fields}},
     Enum.flat_map(results, fn {_, {_, errors}} -> errors end)}
  end

  # `transition`, `stop` and `suspend` leave the handler, so they have no value,
  # and fit wherever a value of any type is expected.
  def infer_type(%AST.Suspend{reason: reason, meta: meta}, env) do
    {type, errors} = infer_type(reason, env)

    if types_compatible?(type, :string) do
      {:unknown, errors}
    else
      error = %Error{
        code: "E0020",
        severity: :error,
        message: "The reason of a suspend must be a String, got #{format_type(type)}",
        location: location_from_meta(Map.get(reason, :meta) || meta, env.file),
        fix_hint: "Say in a String what the agent waits for",
        fix_code: "suspend(\"waiting for approval\")",
        fix_changes: :code
      }

      {:unknown, errors ++ [error]}
    end
  end

  # The fields of an event are ordinary expressions. An emit has no value itself,
  # and `AgentChecks.check_emit_positions/2` rejects one where a value is needed.
  def infer_type(%AST.Emit{event_name: event, fields: fields, meta: meta} = node, env) do
    results = Enum.map(fields, fn {_name, value} -> infer_type(value, env) end)
    note_types(node, Enum.map(results, &elem(&1, 0)))

    field_errors =
      for {{name, value}, {type, _errors}} <- Enum.zip(fields, results),
          not Arguments.fits?(type, :json) do
        %Error{
          code: "E0020",
          severity: :error,
          message:
            "Field '#{name}' of the event '#{event}' expects Json, got #{format_type(type)}",
          location: location_from_meta(Map.get(value, :meta) || meta, env.file),
          fix_hint: mismatch_hint("Pass data", type, :json, env)
        }
      end

    {:unknown, Enum.flat_map(results, &elem(&1, 1)) ++ field_errors}
  end

  # Record literal: TypeName { field: expr, ... }. An unknown field, a missing field
  # that is not an Option, and a value of the wrong type are errors.
  def infer_type(%AST.RecordLit{type_name: name, fields: fields, meta: meta} = node, env) do
    field_results = Enum.map(fields, fn {fname, value} -> {fname, infer_type(value, env)} end)
    note_types(node, Enum.map(field_results, fn {_name, {type, _errors}} -> type end))
    value_errors = Enum.flat_map(field_results, fn {_n, {_t, errs}} -> errs end)

    case Map.get(env.types, name) do
      %AST.TypeDecl{fields: decl_fields} ->
        decl_map = Map.new(decl_fields, fn %AST.Field{name: n} = f -> {n, f} end)
        provided_names = MapSet.new(field_results, fn {n, _} -> n end)

        unknown_errors =
          for {fname, _} <- field_results, not Map.has_key?(decl_map, fname) do
            %Error{
              code: "E0020",
              severity: :error,
              message: "Unknown field '#{fname}' for type '#{name}'",
              location: location_from_meta(meta, env.file),
              fix_hint:
                "'#{name}' has fields: #{decl_map |> Map.keys() |> Enum.sort() |> Enum.join(", ")}",
              fix_code: nil
            }
          end

        missing_errors =
          for {fname, %AST.Field{} = f} <- decl_map,
              not MapSet.member?(provided_names, fname),
              not optional_field?(f, env) do
            %Error{
              code: "E0020",
              severity: :error,
              message: "Missing required field '#{fname}' in '#{name}' literal",
              location: location_from_meta(meta, env.file),
              fix_hint: "Add '#{fname}: ...' to the #{name} literal",
              fix_code: "#{fname}: ...",
              fix_changes: :code
            }
          end

        mismatch_errors =
          Enum.flat_map(field_results, fn {fname, {vtype, _}} ->
            case Map.get(decl_map, fname) do
              %AST.Field{type: ftype} ->
                # An Option[T] field takes a bare `T`, as in JSON, and the code
                # generator wraps it in Some. If it took an Option as well, nobody could
                # tell whether to wrap.
                expected =
                  case resolve_type(ftype, env.types) do
                    {:option, inner} -> inner
                    other -> other
                  end

                if types_compatible?(vtype, expected) do
                  []
                else
                  [
                    %Error{
                      code: "E0020",
                      severity: :error,
                      message:
                        "Field '#{fname}' of '#{name}' expects #{format_type(expected)}, got #{format_type(vtype)}",
                      location: location_from_meta(meta, env.file),
                      fix_hint:
                        "Provide #{a_type(expected)} for '#{fname}'"
                        |> mismatch_hint(vtype, expected, env),
                      fix_code: nil
                    }
                  ]
                end

              nil ->
                []
            end
          end)

        {{:user_type, name}, value_errors ++ unknown_errors ++ missing_errors ++ mismatch_errors}

      :enum ->
        {{:enum, name},
         value_errors ++
           [
             %Error{
               code: "E0020",
               severity: :error,
               message: "Cannot construct enum '#{name}' with record syntax",
               location: location_from_meta(meta, env.file),
               fix_hint: "Use a variant, e.g. #{name}.SomeVariant",
               fix_code: nil
             }
           ]}

      _ ->
        {:unknown,
         value_errors ++
           [unknown_type_error("Unknown type '#{name}' in record literal", name, 0, meta, env)]}
    end
  end

  # Statements that hold expressions. They have no value of their own, but a
  # mistake in what they hold is a mistake like any other.
  def infer_type(%AST.Idempotent{key: key, meta: meta}, env) do
    {type, errors} = infer_type(key, env)

    {:unknown, errors ++ Arguments.key({key, type}, meta, env)}
  end

  def infer_type(_expr, _env) do
    {:unknown, []}
  end

  # To an operator, a field of a tool in another file is like any other value that is not
  # checked.
  defp infer_operand(expr, env) do
    case infer_type(expr, env) do
      {{:fields, {:tool, _, [_ | _]}}, errors} -> {:dynamic, errors}
      result -> result
    end
  end

  # `g(...)` where `g` is a variable. If it holds a function, the call is checked like
  # any other. If its type is open, it passes. Anything else cannot be called.
  defp variable_call_result(name, {:fn, param_types, ret}, args_results, meta, env) do
    args_errors = Enum.flat_map(args_results, &elem(&1, 1))
    arg_types = Enum.map(args_results, &elem(&1, 0))

    arity_errors =
      if length(param_types) == length(arg_types) do
        []
      else
        [
          %Error{
            code: "E0020",
            severity: :error,
            message:
              "'#{name}' expects #{length(param_types)} argument(s), got #{length(arg_types)}",
            location: location_from_meta(meta, env.file),
            fix_hint: "Pass #{length(param_types)} argument(s)",
            fix_code: nil
          }
        ]
      end

    type_errors =
      if length(param_types) == length(arg_types) do
        Enum.zip(param_types, arg_types)
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {{expected, actual}, index} ->
          if types_compatible?(actual, expected) do
            []
          else
            [
              %Error{
                code: "E0020",
                severity: :error,
                message:
                  "Argument #{index} to '#{name}' expects #{format_type(expected)}, got #{format_type(actual)}",
                location: location_from_meta(meta, env.file),
                fix_hint:
                  "Pass #{a_type(expected)} value"
                  |> mismatch_hint(actual, expected, env),
                fix_code: nil
              }
            ]
          end
        end)
      else
        []
      end

    {ret, args_errors ++ arity_errors ++ type_errors}
  end

  defp variable_call_result(name, var_type, args_results, meta, env) do
    args_errors = Enum.flat_map(args_results, &elem(&1, 1))

    {message, hint} =
      if permissive_type?(var_type),
        do:
          {"'#{name}' cannot be called: only a function of this module can, and the type of " <>
             "this value is not known", "Call a function by its name. " <> @other_module_hint},
        else:
          {"'#{name}' is #{with_a(var_type)}, not a function — it cannot be called",
           "Bind a function value with '&fn_name' before calling it"}

    {:unknown,
     args_errors ++
       [
         %Error{
           code: "E0020",
           severity: mismatch_severity(var_type),
           message: message,
           location: location_from_meta(meta, env.file),
           fix_hint: hint,
           fix_code: nil
         }
       ]}
  end

  # A value without a type may be there only because of another error
  defp mismatch_severity(:unknown), do: :if_alone
  defp mismatch_severity({:widened, _, _}), do: :if_alone
  defp mismatch_severity(_type), do: :error

  defp format_given(actual, expected) do
    if match?({:fn, _, _}, expected) and permissive_type?(actual),
      do: "a value whose type is not known",
      else: format_type(actual)
  end

  defp unknown_function_error(name, meta, env) do
    owners = name |> call_heads(env) |> Enum.sort()

    error = %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown function '#{name}'",
      location: location_from_meta(meta, env.file),
      fix_hint: fn_suggestion_hint(env)
    }

    if owners == [] do
      with_similar(error, name, Map.keys(env.functions), &"#{&1}(...)")
    else
      hint = "'#{name}' is a function of #{Enum.join(owners, ", ")}: write that before a dot"
      %{error | fix_hint: hint, fix_code: "#{hd(owners)}.#{name}(...)", fix_changes: :code}
    end
  end

  # Adds the name that was probably meant. The hint lists all of them, and a guess at one
  # that is not similar would only lead the reader away.
  @doc false
  def with_similar(%Error{} = error, name, candidates, form \\ & &1) do
    case similar_name(name, candidates) do
      nil -> error
      similar -> %{error | fix_code: form.(similar), fix_changes: :code}
    end
  end

  # Suggestion hint for an unresolved fn reference/call.
  defp fn_suggestion_hint(env) do
    case Map.keys(env.functions) do
      [] -> "No fns are declared in this module"
      names -> "Declared fns: #{names |> Enum.sort() |> Enum.join(", ")}"
    end
  end

  # Checks the number of the arguments of a call and the type of each. `label` is
  # the callee as the start of a sentence, and `name` as it is written in a call.
  defp argument_errors({label, name}, params, args_results, meta, env) do
    expected_arity = length(params)
    actual_arity = length(args_results)

    if expected_arity != actual_arity do
      [
        %Error{
          code: "E0020",
          severity: :error,
          message: "#{label} expects #{expected_arity} argument(s), got #{actual_arity}",
          location: location_from_meta(meta, env.file),
          fix_hint: "Pass #{expected_arity} argument(s) to '#{name}'",
          fix_code: call_skeleton(name, expected_arity),
          fix_changes: :code
        }
      ]
    else
      for {%AST.Field{name: param_name, type: param_type}, {actual, _}} <-
            Enum.zip(params, args_results),
          expected = resolve_type(param_type, env.types),
          not Arguments.fits?(actual, expected) do
        %Error{
          code: "E0020",
          severity: :error,
          message:
            "Type mismatch in call to '#{name}': parameter '#{param_name}' expects #{format_type(expected)}, got #{format_type(actual)}",
          location: location_from_meta(meta, env.file),
          fix_hint:
            "Pass #{a_type(expected)} value for '#{param_name}'"
            |> mismatch_hint(actual, expected, env),
          fix_code: "#{name}(#{param_name}: value)",
          fix_changes: :code
        }
      end
    end
  end

  # `${...}` takes the types that have one obvious form as text. The code generator has
  # a list too, for values whose type is open, and a test runs every type of this one
  # (`analyzer_interpolation_test.exs`).
  @interpolable_types [:string, :int, :float, :bool, :uuid, :instant, :email, :url]

  # The library function that reads a type from a text, such as `Int.parse`
  @parsers for {module, %{"parse" => %{return_type: {:result, type, _}}}} <- @stdlib_registry,
               into: %{},
               do: {type, "#{module}.parse"}

  # The library function that gives a value as a text, such as `Url.to_string`
  @writers for {module, %{"to_string" => %{params: [type]}}} <- @stdlib_registry,
               into: %{},
               do: {type, "#{module}.to_string"}

  # The hint for a value of another type than the one that is needed. `usual` is enough for
  # most. But a parameter of a route is a String, and a program often needs the Uuid or the
  # Int in it. The other way round, `http.get` takes a String, and not a Url.
  @doc false
  def mismatch_hint(usual, actual, expected, env) do
    whole = Requests.whole_value_hint(actual, env)

    cond do
      whole ->
        whole

      expected == {:user_type, "ToolName"} ->
        @tool_name_hint

      match?({:fn, _, _}, expected) and
          (permissive_type?(actual) or Arguments.whole_output?(actual)) ->
        "Pass a function of this module, as in &name. #{@other_module_hint}"

      expected == :string and is_map_key(@writers, actual) ->
        "#{usual}. #{@writers[actual]}(value) gives its text"

      # Every other value fits
      expected == :json ->
        "A function is not data. Call it, as in total(order), and pass what it gives"

      fits_inside?(actual, expected) ->
        "#{usual}. #{value_inside_hint(actual)}"

      match?({{:map, _, {:fields, _}}, {:user_type, _}}, {actual, expected}) ->
        "#{usual}. A record has the name of its type before the '{': " <>
          "#{format_type(expected)} { ... }"

      match?({:string, {:enum, _}}, {actual, expected}) ->
        "#{usual}. A variant is written without quotes: #{format_type(expected)}.Name"

      expected == :string and actual in @interpolable_types ->
        "#{usual}. A text can hold it: \"${value}\""

      match?({:fields, _}, actual) ->
        "#{usual}. #{@output_hint}"

      actual == :string and is_map_key(@parsers, expected) ->
        "#{usual}. #{@parsers[expected]}(text) reads one from a String, and gives a Result"

      part = mismatched_part(actual, expected) ->
        {text, actual, expected} = part
        mismatch_hint(text, actual, expected, env)

      true ->
        usual
    end
  end

  # The part of a function or a map literal that does not fit, as a hint and two types
  defp mismatched_part({:fn, takes, gives}, {:fn, gets, needs}) do
    if length(takes) != length(gets) do
      {"It is called with #{length(gets)} argument(s), and takes #{length(takes)}", nil, nil}
    else
      pairs = Enum.zip(gets, takes)

      # In the library a String and an Email go together, so that is the last thing to blame
      wrong =
        Enum.find(pairs, fn {got, taken} -> not Library.fits?(got, taken) end) ||
          if types_compatible?(gives, needs),
            do: Enum.find(pairs, fn {got, taken} -> not types_compatible?(got, taken) end)

      case wrong do
        {got, taken} ->
          {"It is called with #{typed("a value of type ", got)}, and takes #{a_type(taken)}", got,
           taken}

        nil ->
          {"It has to give #{a_type(needs)}, and gives #{a_type(gives)}", gives, needs}
      end
    end
  end

  defp mismatched_part({:map, _, {:fields, %{} = fields}}, {:map, key, value}) do
    types =
      for {name, one_of} <- Enum.sort(fields),
          type <- Library.alternatives(one_of),
          type != :absent,
          do: {name, type}

    wrong = Enum.find(types, fn {_, type} -> not value_fits?(type, value) end)

    with {name, type} <- wrong, true <- types_compatible?(:string, key) do
      {"The value of '#{name}' is #{typed("of type ", type)}, and has to be #{format_type(value)}",
       type, value}
    else
      _ -> nil
    end
  end

  defp mismatched_part(_actual, _expected), do: nil

  # The output of a tool, or a list of them. No program can write that type.
  defp holds_output?({:fields, _} = type), do: Arguments.whole_output?(type)
  defp holds_output?({_kind, type}), do: holds_output?(type)
  defp holds_output?(_type), do: false

  defp typed(_words, {:fields, _} = output), do: format_type(output)
  defp typed(words, type), do: words <> format_type(type)

  defp with_a({:fields, _}), do: "a tool output"
  defp with_a(type), do: a_type(type)

  @doc false
  def a_type(type) do
    name = format_type(type)
    if name =~ ~r/^[AEIO]/, do: "an #{name}", else: "a #{name}"
  end

  # An `Err(...)` alone has no value in it
  defp fits_inside?({:result, :unknown, _}, _expected), do: false
  defp fits_inside?({:option, type}, expected), do: types_compatible?(type, expected)
  defp fits_inside?({:result, type, _}, expected), do: types_compatible?(type, expected)
  defp fits_inside?(_type, _expected), do: false

  # How a program gets at the value in an Option or a Result
  defp value_inside_hint({:option, _}),
    do:
      "Take the value out of the Option first, with Option.unwrap(value, default) or a match " <>
        "on Some and None"

  defp value_inside_hint({:result, _, _}),
    do: "Take the value out of the Result first, with '!' or '?', or with a match on Ok and Err"

  # `a > 1 ? b : c` in braces, where `b : c` is read as the next field
  defp choice_hint(%{__struct__: node}) when node in [AST.Call, AST.UnaryOp], do: ""

  defp choice_hint(_value),
    do: ". To choose between two values, write match condition { true -> a false -> b }"

  defp no_result_hint(sign, {:option, _} = option),
    do: "'#{sign}' is for a Result, and an Option has no Err. " <> value_inside_hint(option)

  defp no_result_hint(sign, type),
    do: "Remove the '#{sign}': it is for a Result, and #{format_type(type)} is never an Err"

  # What says the same about two instants
  @order_of_instants %{
    <: "Instant.is_before(a, b)",
    >: "Instant.is_after(a, b)",
    >=: "!Instant.is_before(a, b)",
    <=: "!Instant.is_after(a, b)"
  }

  defp comparison_hint(op, left, right, env) do
    order? = is_map_key(@order_of_instants, op)

    usual =
      if order?,
        do: "'#{op}' compares only Int and Float",
        else: "Ensure operands have compatible types"

    cond do
      match?({:fields, _}, left) or match?({:fields, _}, right) -> "#{usual}. #{@output_hint}"
      order? -> order_hint(usual, op, left, right, env)
      true -> equality_hint(usual, left, right, env)
    end
  end

  defp order_hint(usual, op, left, right, env) do
    case {left, right} do
      {:instant, :instant} -> "#{usual}. For two instants write #{@order_of_instants[op]}"
      {:duration, :duration} -> "#{usual}. Duration.to_seconds(value) gives an Int"
      {:string, :string} -> "#{usual}. List.sort puts texts in order"
      {left, right} when left in [:int, :float] -> mismatch_hint(usual, right, left, env)
      {left, right} when right in [:int, :float] -> mismatch_hint(usual, left, right, env)
      _ -> usual
    end
  end

  # A text and a value of another type are equal if the value has that text.
  defp equality_hint(usual, left, right, env) do
    other = if left == :string, do: right, else: left

    if :string in [left, right] do
      with ^usual <- mismatch_hint(usual, other, :string, env),
           do: mismatch_hint(usual, :string, other, env)
    else
      # Either side can be the one that is an Option or a Result
      with ^usual <- mismatch_hint(usual, left, right, env),
           do: mismatch_hint(usual, right, left, env)
    end
  end

  defp optional_field?(%AST.Field{type: type}, env) do
    match?({:option, _}, resolve_type(type, env.types))
  end

  defp infer_field_access_type({@agent_state, errors}, field, meta, %{agent: agent} = env) do
    %AST.TypeDecl{fields: filled} = AgentChecks.state_record(agent)

    case Enum.find(filled, &(&1.name == field)) do
      %AST.Field{type: type} -> {resolve_type(type, env.types), errors}
      nil -> {:unknown, errors ++ [state_field_error(field, meta, env)]}
    end
  end

  defp infer_field_access_type({type, errors}, field, meta, env) when type in @request_types do
    case Requests.field(type, field, meta, env) do
      {:ok, type} -> {type, errors}
      {:error, error} -> {:unknown, errors ++ [error]}
    end
  end

  defp infer_field_access_type({subject_type, subject_errors}, field, meta, env) do
    case subject_type do
      :unknown ->
        {:unknown, subject_errors}

      # If the type of a value is open, so are the types of its fields.
      :dynamic ->
        {:dynamic, subject_errors}

      {:fields, {:tool, name, path}} ->
        {{:fields, {:tool, name, path ++ [field]}}, subject_errors}

      {:fields, fields} ->
        {type, errors} = known_field(fields, field, "output of the tool", meta, env)
        {type, subject_errors ++ errors}

      # A map literal that was in a list, see `taken_out/1`
      {:map, :dynamic, {:fields, fields}} ->
        {type, errors} = known_field(fields, field, "map", meta, env)
        {type, subject_errors ++ errors}

      {:user_type, type_name} ->
        case Map.get(env.types, type_name) do
          %AST.TypeDecl{fields: fields} ->
            case Enum.find(fields, &(&1.name == field)) do
              %AST.Field{type: type_ref} ->
                {resolve_type(type_ref, env.types), subject_errors}

              nil ->
                {
                  :unknown,
                  subject_errors ++
                    [
                      %Error{
                        code: "E0020",
                        severity: :error,
                        message: "Type '#{type_name}' has no field '#{field}'",
                        location: location_from_meta(meta, env.file),
                        fix_hint: "Available fields: #{Enum.map_join(fields, ", ", & &1.name)}"
                      }
                      |> with_similar(field, Enum.map(fields, & &1.name))
                    ]
                }
            end

          _ ->
            {:unknown, subject_errors}
        end

      other ->
        {
          :unknown,
          subject_errors ++
            [
              %Error{
                code: "E0020",
                severity: :error,
                message: "Cannot access field '#{field}' on type #{format_type(other)}",
                location: location_from_meta(meta, env.file),
                fix_hint: no_field_hint(other, field, env),
                fix_code: nil
              }
            ]
        }
    end
  end

  # If the value is one of several, a field that only some of them have is no error. The type
  # after an error is open, so that a fn which returns the field does not get a second one.
  defp known_field(fields, field, value, meta, env) do
    names = fields |> Map.keys() |> Enum.sort()

    case fields do
      %{^field => type} ->
        {type |> Library.field_type() |> taken_out(), []}

      _ ->
        error = %Error{
          code: "E0020",
          severity: :error,
          message: "The #{value} has no field '#{field}'",
          location: location_from_meta(meta, env.file),
          fix_hint:
            if(names == [],
              do: "It has no fields",
              else: "Available fields: #{Enum.join(names, ", ")}"
            )
        }

        {:dynamic, [with_similar(error, field, names)]}
    end
  end

  defp no_field_hint({:map, _, _}, field, _env),
    do: "A map has keys and no fields: Map.get(map, \"#{field}\") gives an Option"

  defp no_field_hint(:string, _field, %{handler: %AST.Handler{source: "http", param: param}}) do
    "A String has no fields. To use the fields of a JSON body, read it as a type first, " <>
      "with #{param}.json[T]()"
  end

  defp no_field_hint({:option, _} = type, _field, _env), do: value_inside_hint(type)
  defp no_field_hint({:result, _, _} = type, _field, _env), do: value_inside_hint(type)

  defp no_field_hint(type, field, _env) do
    if call = library_call(type, field, "value"),
      do: "#{call} gives it",
      else: "Field access is only supported on user-defined types"
  end

  # The call of the library function that takes a value of this type, for `text.length` or
  # `text.length()`, or nil. `span.seconds` is `Duration.to_seconds(span)`, because
  # `Duration.seconds` makes a Duration from an Int.
  defp library_call(type, name, value) do
    module = type |> format_type() |> String.split("[") |> hd()

    Enum.find_value([name, "to_" <> name], fn function ->
      with %{params: [param | others]} <- @stdlib_registry[module][function],
           true <- types_compatible?(type, param),
           do: "#{module}.#{function}(#{value}#{if others != [], do: ", ..."})",
           else: (_ -> nil)
    end)
  end

  # A field of `state` that cannot be read: nothing fills it, or it does not exist.
  defp state_field_error(field, meta, %{agent: agent} = env) do
    declared = Enum.map(agent.state, & &1.name)

    case Enum.find(agent.state, &(&1.name == field)) do
      %AST.Field{} = declaration ->
        params = AgentChecks.start_params(agent) ++ [declaration]
        types = Enum.map_join(params, ", ", &"#{&1.name}: #{format_declared(&1, env)}")

        %Error{
          code: "E0045",
          severity: :error,
          message:
            "State field '#{field}' never has a value: 'on start' has no parameter '#{field}'",
          location: location_from_meta(meta, env.file),
          fix_hint:
            "Add it to the parameters: on start(#{types}). " <>
              "To keep something that the agent works out later, use memory",
          fix_code: "on start(#{types})",
          fix_changes: :code
        }

      nil when declared == [] ->
        %Error{
          code: "E0020",
          severity: :error,
          message: "The state of agent '#{agent.name}' has no field '#{field}'",
          location: location_from_meta(meta, env.file),
          fix_hint: "This agent declares no state. Add state { #{field}: ... } to it",
          fix_code: nil
        }

      nil ->
        %Error{
          code: "E0020",
          severity: :error,
          message: "The state of agent '#{agent.name}' has no field '#{field}'",
          location: location_from_meta(meta, env.file),
          fix_hint: "Available fields: #{Enum.join(declared, ", ")}"
        }
        |> with_similar(field, declared)
    end
  end

  defp bare_state_field_error(name, meta, %{reads_state?: true} = env) do
    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown identifier '#{name}'",
      location: location_from_meta(meta, env.file),
      fix_hint: "'#{name}' is a field of the state: read it as state.#{name}",
      fix_code: "state.#{name}",
      fix_changes: :code,
      span: span_from_meta(meta, name)
    }
  end

  defp bare_state_field_error(name, meta, env), do: no_state_in_fn_error(name, name, meta, env)

  # `field` is the field that the fn wants, or nil if it wants the whole state.
  defp no_state_in_fn_error(name, field, meta, env) do
    {parameter, value} =
      case Enum.find(env.agent.state, &(&1.name == field)) do
        nil -> {"for the field that it needs", "that field"}
        declared -> {"'#{field}: #{format_declared(declared, env)}'", "state.#{field}"}
      end

    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown identifier '#{name}'",
      location: location_from_meta(meta, env.file),
      fix_hint:
        "Only a handler can read the state. Give this function a parameter #{parameter}, " <>
          "and pass #{value} to it",
      fix_code: nil
    }
  end

  defp format_declared(%AST.Field{type: type}, env),
    do: type |> resolve_type(env.types) |> format_type()

  # Validates Enum.Variant(args) / Variant(args) construction: the variant
  # must exist and the arguments must match its declared fields.
  defp check_variant_construction(enum_name, variant_name, args, args_results, meta, env) do
    %AST.EnumDecl{variants: variants} = Map.fetch!(env.enums, enum_name)

    case Enum.find(variants, &(&1.name == variant_name)) do
      nil ->
        {:unknown, [unknown_variant_error(enum_name, variant_name, variants, meta, env)]}

      %AST.Variant{fields: fields} ->
        expected_arity = length(fields)
        actual_arity = length(args)

        cond do
          expected_arity != actual_arity ->
            {{:enum, enum_name},
             [
               %Error{
                 code: "E0020",
                 severity: :error,
                 message:
                   "Variant '#{enum_name}.#{variant_name}' expects #{expected_arity} argument(s), got #{actual_arity}",
                 location: location_from_meta(meta, env.file),
                 fix_hint: variant_construction_hint(enum_name, variant_name, fields),
                 fix_code: variant_construction_skeleton(enum_name, variant_name, fields),
                 fix_changes: :code
               }
             ]}

          true ->
            arg_types = Enum.map(args_results, &elem(&1, 0))

            type_errors =
              Enum.zip(fields, arg_types)
              |> Enum.flat_map(fn {%AST.Field{name: field_name, type: type_ref}, actual} ->
                expected = resolve_type(type_ref, env.types)

                if actual != :unknown and not types_compatible?(actual, expected) do
                  [
                    %Error{
                      code: "E0020",
                      severity: :error,
                      message:
                        "Type mismatch in '#{enum_name}.#{variant_name}': field '#{field_name}' expects #{format_type(expected)}, got #{format_type(actual)}",
                      location: location_from_meta(meta, env.file),
                      fix_hint:
                        "Pass #{a_type(expected)} for '#{field_name}'"
                        |> mismatch_hint(actual, expected, env),
                      fix_code: variant_construction_skeleton(enum_name, variant_name, fields),
                      fix_changes: :code
                    }
                  ]
                else
                  []
                end
              end)

            {{:enum, enum_name}, type_errors}
        end
    end
  end

  # The variant that a name alone means as a value, with its fields, or nil. If several
  # enums have it, it is the one that needs no data, and then the one whose enum has the
  # same name, such as `NotFound`.
  defp variant_as_value(name, env) do
    found =
      for {enum_name, %AST.EnumDecl{variants: variants}} <- env.enums,
          %AST.Variant{name: ^name, fields: fields} <- variants,
          do: {enum_name, fields}

    Enum.min_by(found, fn {enum, fields} -> {fields != [], enum != name} end, fn -> nil end)
  end

  defp variant_needs_data_error(enum_name, variant_name, fields, meta, env) do
    %Error{
      code: "E0020",
      severity: :error,
      message:
        "Variant '#{enum_name}.#{variant_name}' has #{length(fields)} field(s) — construct it with arguments",
      location: location_from_meta(meta, env.file),
      fix_hint: variant_construction_hint(enum_name, variant_name, fields),
      fix_code: variant_construction_skeleton(enum_name, variant_name, fields),
      fix_changes: :code
    }
  end

  # `Staus.Open`: the word before the dot is no enum
  defp unknown_enum_error(%AST.Identifier{name: name, meta: meta}, variant, env) do
    theirs = Skein.EffectABI.error_enums()
    own = env.enums |> Map.keys() |> Enum.reject(&is_map_key(theirs, &1))

    # Only an enum that has the variant can be meant, and only one can be meant for sure
    having =
      for {enum, %{variants: all}} <- env.enums, Enum.any?(all, &(&1.name == variant)), do: enum

    similar = similar_name(name, having)

    sure? =
      similar != nil and not likely_another?(name, similar) and
        similar_name(name, List.delete(having, similar)) == nil

    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown enum '#{name}'",
      location: location_from_meta(meta, env.file),
      fix_hint:
        cond do
          similar -> "Did you mean '#{similar}'?"
          own == [] -> "This module declares no enum"
          true -> "The enums of this module: #{Enum.join(own, ", ")}"
        end,
      fix_code: similar,
      span: if(sure?, do: span_from_meta(meta, name)),
      edit_kind: if(sure?, do: :replace),
      fix_changes: if(similar, do: :code)
    }
  end

  defp enum_as_value_error(name, meta, env) do
    %AST.EnumDecl{variants: variants} = Map.fetch!(env.enums, name)

    values =
      Enum.map_join(variants, ", ", &variant_construction_skeleton(name, &1.name, &1.fields))

    %Error{
      code: "E0020",
      severity: :error,
      message: "'#{name}' is an enum, and not a value",
      location: location_from_meta(meta, env.file),
      fix_hint: "Name one of its variants: #{values}"
    }
  end

  defp unknown_variant_error(enum_name, variant_name, variants, meta, env) do
    variant_names = Enum.map(variants, & &1.name)

    %Error{
      code: "E0010",
      severity: :error,
      message: "Enum '#{enum_name}' has no variant '#{variant_name}'",
      location: location_from_meta(meta, env.file),
      fix_hint: "Declared variants: #{Enum.join(variant_names, ", ")}"
    }
    |> with_similar(variant_name, variant_names, &"#{enum_name}.#{&1}")
  end

  # The error for a word of another language, or nil. A guess at a name that looks like it
  # would send the reader the wrong way.
  @doc false
  def other_word_hint(word) do
    with {hint, _instead} <- @other_words[word], do: hint
  end

  defp other_word_error(word, meta, env) do
    with {hint, instead} <- @other_words[word] do
      error = %Error{
        code: "E0010",
        severity: :error,
        message: "'#{word}' is not a Skein construct",
        location: location_from_meta(meta, env.file),
        fix_hint: hint
      }

      case instead do
        nil ->
          error

        {:replace, text} ->
          edit = %{error | fix_code: text, fix_changes: :code, edit_kind: :replace}
          %{edit | span: span_from_meta(meta, word)}

        form ->
          %{error | fix_code: form, fix_changes: :code}
      end
    end
  end

  # The error for a name that stands for no value, or nil: a tool, and an effect or a
  # function of the standard library without its call.
  defp no_value_error(node, env) do
    name = written_name(node)
    [head | path] = String.split(name, ".")

    cond do
      is_map_key(env.variables, head) or is_map_key(env.functions, head) ->
        nil

      # `User(name: "Ada")`, or `User` alone
      match?(%AST.TypeDecl{}, env.types[name]) ->
        %AST.TypeDecl{fields: fields} = env.types[name]
        record = "#{name} { #{Enum.map_join(fields, ", ", &"#{&1.name}: value")} }"

        %Error{
          code: "E0020",
          severity: :error,
          message: "'#{name}' is a type, and not a value or a function",
          location: location_from_meta(node.meta, env.file),
          fix_hint: "Write a record of this type with braces: #{record}",
          fix_code: record,
          fix_changes: :code
        }

      tool_name?(name, env) ->
        %Error{
          code: "E0020",
          severity: :error,
          message: "'#{name}' is the name of a tool, and not a value",
          location: location_from_meta(node.meta, env.file),
          fix_hint:
            "Write it as the first argument of a call: tool.call(#{name}, input). A variable " <>
              "can hold the name as a text: \"#{name}\""
        }

      error = no_such_function_error(head, path, node.meta, env) ->
        error

      call = call_instead(head, path) ->
        kind =
          if is_map_key(@effect_methods, head) or head == "store",
            do: "an effect",
            else: "a built-in function"

        # In `http.get.status` only `http.get` is an effect
        name = Enum.join([head | Enum.take(path, if(head == "store", do: 2, else: 1))], ".")

        # What `respond` gives leaves only a handler
        pass_on =
          if head != "respond",
            do: ". To pass it on, call it in a fn of this module and pass that fn: &name"

        %Error{
          code: "E0020",
          severity: :error,
          message: "'#{name}' is #{kind}, and #{kind} can only be called",
          location: location_from_meta(node.meta, env.file),
          fix_hint: "Write the call with its parentheses: #{call}#{pass_on}",
          fix_code: call,
          fix_changes: :code
        }

      true ->
        nil
    end
  end

  # As it is in the program: `store.users.get`, and `http.get` for `&http.get` too
  defp written_name(%AST.FieldAccess{subject: subject, field: field}),
    do: "#{written_name(subject)}.#{field}"

  defp written_name(%{name: name}) when is_binary(name), do: name
  defp written_name(_expression), do: ""

  defp tool_name?(name, env) do
    is_map_key(env.tool_outputs, name) or
      Enum.any?(env.capabilities, fn %AST.Capability{kind: kind, params: params} ->
        kind == "tool.use" and Enum.any?(params, &(extract_tool_name_from_param(&1) == name))
      end)
  end

  # The error if a name such as `http.fetch`, `event.id` or `String.size` is that of an
  # effect or a library function which does not exist, or nil.
  defp no_such_function_error("store", [table, method | _], meta, env) do
    if method not in @store_methods, do: unknown_store_method_error(table, method, meta, env)
  end

  defp no_such_function_error("respond", [name | _], meta, env) do
    if name not in @respond_functions, do: dotted_call_error("respond", name, [], meta, env)
  end

  defp no_such_function_error(head, [name | _], meta, env)
       when is_map_key(@effect_methods, head) do
    if name not in @effect_methods[head], do: unknown_effect_method_error(head, name, meta, env)
  end

  defp no_such_function_error(head, [name | _], meta, env) when head in @stdlib_modules do
    if !@stdlib_registry[head][name], do: unknown_library_function_error(head, name, meta, env)
  end

  # `IO.puts "hello"`, without the parentheses
  defp no_such_function_error(head, [name | _], meta, env) when head in @other_modules do
    if not (is_map_key(env.enums, head) or is_map_key(env.types, head)),
      do: foreign_module_error(head, name, 1, meta, env)
  end

  defp no_such_function_error(_head, _path, _meta, _env), do: nil

  # What a program writes for an effect, or for a function of the standard library, that
  # it named and did not call. If it named only `http`, that is an example. nil for any
  # other name.
  defp call_instead("store", path) do
    [table, method | _] = path ++ Enum.drop(["table_name", "get"], length(path))
    "store.#{table}.#{method}(...)"
  end

  defp call_instead("respond", path),
    do: "respond.#{List.first(path) || "json"}(status, body)"

  defp call_instead(namespace, path) when is_map_key(@effect_methods, namespace) do
    method = List.first(path) || hd(@effect_methods[namespace])
    params = for %{optional: false, name: name} <- @effect_params[{namespace, method}], do: name

    type = if {namespace, method} == {"llm", "json"}, do: "[T]"
    "#{namespace}.#{method}#{type}(#{Enum.join(params, ", ")})"
  end

  defp call_instead(module, [function | _]) do
    if info = @stdlib_registry[module][function],
      do: call_skeleton("#{module}.#{function}", length(info.params))
  end

  defp call_instead(_module, _path), do: nil

  # People write `Some(x)` or `None` to fill an Option. Skein has no such constructors,
  # so say what to write instead, and suggest no other variant.
  @doc false
  def unknown_constructor_error("Some", meta, _name_meta, env) do
    %Error{
      code: "E0010",
      severity: :error,
      message: "'Some' is not a constructor — Skein does not build Option values with Some(...)",
      location: location_from_meta(meta, env.file),
      fix_hint:
        "A present Option takes the bare inner value (nickname: \"Ally\", not " <>
          "nickname: Some(\"Ally\")); an absent Option field is omitted. " <>
          "Some/None exist only as match patterns"
    }
  end

  def unknown_constructor_error("None", meta, _name_meta, env) do
    %Error{
      code: "E0010",
      severity: :error,
      message: "'None' is not a value — Skein has no bare None",
      location: location_from_meta(meta, env.file),
      fix_hint:
        "Omit an Option field to leave it absent; Options otherwise come from " <>
          "stdlib returns. Some/None exist only as match patterns"
    }
  end

  def unknown_constructor_error(name, meta, name_meta, env) do
    if name in env.tool_error_names do
      %Error{
        code: "E0010",
        severity: :error,
        message: "'#{name}' is an error of a tool, and no variant",
        location: location_from_meta(meta, env.file),
        fix_hint: "Give it the value that explains the error: #{name}.from(value)"
      }
    else
      no_such_constructor_error(name, meta, name_meta, env)
    end
  end

  # `meta` locates the error; `name_meta` locates the constructor name
  # itself (a Call's meta points at the lparen, its target's at the name).
  defp no_such_constructor_error(name, meta, name_meta, env) do
    candidates =
      env.enums
      |> Enum.flat_map(fn {_enum, %AST.EnumDecl{variants: variants}} ->
        Enum.map(variants, & &1.name)
      end)

    # Only a name that is close can replace this one as it is. A guess would turn an
    # unknown name into the wrong variant.
    suggestion = similar_name(name, candidates ++ ["Ok", "Err"])
    span = if suggestion, do: span_from_meta(name_meta, name)

    %Error{
      code: "E0010",
      severity: :error,
      message: "Unknown constructor '#{name}' — no declared enum has this variant",
      location: location_from_meta(meta, env.file),
      fix_hint:
        case candidates do
          [] -> "Declare an enum with this variant, or use Ok(value)/Err(reason)"
          names -> "Declared variants: #{Enum.join(Enum.uniq(names), ", ")}"
        end,
      fix_code: suggestion,
      span: span,
      edit_kind: if(span, do: :replace),
      fix_changes: if(suggestion, do: :code)
    }
  end

  defp variant_construction_hint(enum_name, variant_name, []) do
    "'#{enum_name}.#{variant_name}' takes no arguments"
  end

  defp variant_construction_hint(enum_name, variant_name, fields) do
    "Construct it as #{variant_construction_skeleton(enum_name, variant_name, fields)}"
  end

  defp variant_construction_skeleton(enum_name, variant_name, []) do
    "#{enum_name}.#{variant_name}"
  end

  defp variant_construction_skeleton(enum_name, variant_name, fields) do
    args = Enum.map_join(fields, ", ", & &1.name)
    "#{enum_name}.#{variant_name}(#{args})"
  end

  # ------------------------------------------------------------------
  # Block inference (separate from infer_type to avoid grouping warning)
  # ------------------------------------------------------------------

  defp infer_block([], _env, acc), do: acc

  defp infer_block([%AST.Let{name: name, value: value} | rest], env, {_prev_type, prev_errors}) do
    {val_type, val_errors} = infer_type(value, env)
    new_env = %{env | variables: Map.put(env.variables, name, val_type)}
    infer_block(rest, new_env, {val_type, prev_errors ++ val_errors})
  end

  defp infer_block([expr], env, {_prev_type, prev_errors}) do
    {expr_type, expr_errors} = infer_type(expr, env)
    {expr_type, prev_errors ++ expr_errors}
  end

  defp infer_block([expr | rest], env, {_prev_type, prev_errors}) do
    {_expr_type, expr_errors} = infer_type(expr, env)
    infer_block(rest, env, {:unknown, prev_errors ++ expr_errors})
  end

  # ------------------------------------------------------------------
  # Match arm inference
  # ------------------------------------------------------------------

  # The shape of the pattern, and the type of the arm with its errors
  defp infer_match_arm(%AST.MatchArm{pattern: pattern, guard: guard, body: body}, type, env) do
    {shape, bindings, pattern_errors} = Patterns.read(pattern, type, env)
    new_env = %{env | variables: Map.merge(env.variables, Map.new(bindings))}
    guard_errors = check_guard(guard, new_env)
    {body_type, body_errors} = infer_type(body, new_env)
    {shape, {body_type, pattern_errors ++ guard_errors ++ body_errors}}
  end

  # ------------------------------------------------------------------
  # Match guards
  # ------------------------------------------------------------------

  # The operators that become a single guard-safe call. `/` becomes a `case`, because
  # Int and Float divide in different ways, and a guard cannot hold one.
  @guard_safe_binary_ops [:+, :-, :*, :==, :!=, :<, :>, :<=, :>=, :&&, :||]
  @guard_safe_unary_ops [:not, :negate]

  defp assert_type_error(type, expr, meta, env) do
    error = %Error{
      code: "E0020",
      severity: :error,
      message: "'assert' needs a Bool, got #{format_type(type)}",
      location: location_from_meta(meta, env.file),
      fix_hint:
        mismatch_hint(
          "Compare it with the value that you expect: 'assert ... == ...'",
          type,
          :bool,
          env
        )
    }

    case type do
      {:result, :bool, _err_type} ->
        Assertions.add_bang(error, expr, "and 'assert' checks the Bool in the Ok", env)

      {:result, _ok_type, _err_type} ->
        %{
          error
          | fix_hint:
              "Compare it with the Result that you expect: 'assert ... == Ok(...)'. " <>
                "'assert Result.is_ok(...)' takes every Ok"
        }

      {:option, _type} ->
        %{
          error
          | fix_hint:
              "Check the value in it: 'match ... { Some(value) -> assert value == ... " <>
                "None -> assert false }'. 'assert Option.is_some(...)' takes every Some"
        }

      _ ->
        error
    end
  end

  defp check_guard(nil, _env), do: []

  defp check_guard(guard, env) do
    safety_errors = guard_safety_errors(guard, env)
    {guard_type, type_errors} = infer_operand(guard, env)

    bool_errors =
      if guard_type in [:bool, :unknown, :dynamic] do
        []
      else
        [
          %Error{
            code: "E0020",
            severity: :error,
            message: "Match guard must be Bool, got #{format_type(guard_type)}",
            location: location_from_meta(guard_meta(guard), env.file),
            fix_hint: "Use a comparison or boolean expression in the guard",
            fix_code: nil
          }
        ]
      end

    safety_errors ++ type_errors ++ bool_errors
  end

  # A guard becomes a guard of the BEAM, which cannot hold calls, effects or blocks.
  defp guard_safety_errors(%AST.IntLit{}, _env), do: []
  defp guard_safety_errors(%AST.FloatLit{}, _env), do: []
  defp guard_safety_errors(%AST.BoolLit{}, _env), do: []
  defp guard_safety_errors(%AST.Identifier{}, _env), do: []

  defp guard_safety_errors(%AST.StringLit{segments: segments, meta: meta}, env) do
    if Enum.all?(segments, &match?({:literal, _}, &1)) do
      []
    else
      [invalid_guard_error("string interpolation", meta, env)]
    end
  end

  defp guard_safety_errors(%AST.FieldAccess{subject: subject}, env) do
    guard_safety_errors(subject, env)
  end

  defp guard_safety_errors(%AST.BinaryOp{op: op, left: left, right: right}, env)
       when op in @guard_safe_binary_ops do
    guard_safety_errors(left, env) ++ guard_safety_errors(right, env)
  end

  defp guard_safety_errors(%AST.BinaryOp{op: :/, meta: meta}, env) do
    [invalid_guard_error("division", meta, env)]
  end

  defp guard_safety_errors(%AST.UnaryOp{op: op, operand: operand}, env)
       when op in @guard_safe_unary_ops do
    guard_safety_errors(operand, env)
  end

  defp guard_safety_errors(%AST.Call{meta: meta}, env) do
    [invalid_guard_error("a function or effect call", meta, env)]
  end

  defp guard_safety_errors(expr, env) do
    [invalid_guard_error(describe_guard_expr(expr), guard_meta(expr), env)]
  end

  defp invalid_guard_error(what, meta, env) do
    %Error{
      code: "E0027",
      severity: :error,
      message: "Invalid guard expression: #{what} is not allowed in a match guard",
      location: location_from_meta(meta, env.file),
      fix_hint:
        "Guards allow literals, bindings, field access, comparisons, " <>
          "boolean operators, and +/-/* arithmetic. Compute the value in a " <>
          "'let' before the match and reference the binding in the guard",
      fix_code: nil
    }
  end

  defp describe_guard_expr(%AST.UnaryOp{op: :unwrap}), do: "'!' unwrapping"
  defp describe_guard_expr(%AST.UnaryOp{op: :propagate}), do: "'?' propagation"
  defp describe_guard_expr(%AST.Match{}), do: "a match expression"
  defp describe_guard_expr(%AST.Block{}), do: "a block"

  defp describe_guard_expr(%struct{}) do
    "a #{struct |> Module.split() |> List.last()} expression"
  end

  defp describe_guard_expr(_), do: "this expression"

  defp guard_meta(%{meta: meta}) when is_map(meta), do: meta
  defp guard_meta(_), do: %{line: 0, col: 0}

  # ------------------------------------------------------------------
  # Match arm type consistency
  # ------------------------------------------------------------------

  # The type that all arms have in common, and an E0020 for arms that have none.
  defp unify_arm_types(arm_types, meta, env) do
    known_types = Enum.reject(arm_types, &(&1 == :unknown))

    case known_types do
      [] ->
        {:unknown, []}

      [first | rest] ->
        Enum.reduce(rest, {first, []}, fn t, {acc_type, errors} ->
          case unify_types(acc_type, t) do
            :incompatible ->
              {acc_type,
               errors ++
                 [
                   %Error{
                     code: "E0020",
                     severity: :error,
                     message:
                       "Match arm type mismatch: expected #{format_type(acc_type)}, got #{format_type(t)}",
                     location: location_from_meta(meta, env.file),
                     fix_hint:
                       if(lacks_ok?(acc_type, t) or lacks_ok?(t, acc_type),
                         do:
                           "One arm gives a Result. Take its value out with '!' or '?', or put the " <>
                             "value of the other arm in Ok(...)",
                         else: "Ensure all match arms return the same type"
                       ),
                     fix_code: nil
                   }
                 ]}

            unified ->
              {unified, errors}
          end
        end)
    end
  end

  # What two types have in common, or :incompatible. `:unknown` fits everything. Two
  # types of the same kind with a different inside, such as two Results, give a
  # `{:widened, a, b}` in that place: nobody may use the value, and nobody has to.
  defp unify_types(t, t), do: t
  defp unify_types(:unknown, t), do: t
  defp unify_types(t, :unknown), do: t
  defp unify_types(:dynamic, t), do: known_part(t)
  defp unify_types(t, :dynamic), do: known_part(t)

  defp unify_types({:fields, %{} = a}, {:fields, %{} = b}),
    do: {:fields, Library.merge_fields(a, b)}

  defp unify_types({:fields, _} = a, {:map, _, {:fields, _} = b}), do: unify_types(a, b)
  defp unify_types({:map, _, {:fields, _} = a}, {:fields, _} = b), do: unify_types(a, b)
  defp unify_types({:fields, {:tool, _, _}}, {:fields, _}), do: :dynamic
  defp unify_types({:fields, _}, {:fields, {:tool, _, _}}), do: :dynamic

  defp unify_types({:fields, _} = output, t), do: unify_with_output(t, output)
  defp unify_types(t, {:fields, _} = output), do: unify_with_output(t, output)
  defp unify_types({:widened, _, _} = widened, _), do: widened
  defp unify_types(_, {:widened, _, _} = widened), do: widened
  defp unify_types({:list, a}, {:list, b}), do: {:list, unify_or_unknown(a, b)}
  defp unify_types({:set, a}, {:set, b}), do: {:set, unify_or_unknown(a, b)}
  defp unify_types({:option, a}, {:option, b}), do: {:option, unify_or_unknown(a, b)}

  defp unify_types({:result, a1, b1}, {:result, a2, b2}),
    do: {:result, unify_or_unknown(a1, a2), unify_or_unknown(b1, b2)}

  # A map literal can become a Map[K, V], and two of them stay one
  defp unify_types({:map, _, _} = a, {:map, _, _} = b) do
    as_literal = if Library.literal?(a) or Library.literal?(b), do: Library.common(a, b)

    as_literal ||
      {:map, unify_or_unknown(Library.key_type(a), Library.key_type(b)),
       unify_or_unknown(Library.value_type(a), Library.value_type(b))}
  end

  defp unify_types(_, _), do: :incompatible

  defp unify_with_output(type, output) do
    if Arguments.whole_output?(output) and not types_compatible?(output, type),
      do: :incompatible,
      else: known_part(type)
  end

  # What is known about a value that is a `type`, or came from outside and can be anything.
  # To take it for a `type` is right, because the running program checks data where it
  # counts. But it does not check where a function comes from.
  defp known_part(type), do: if(Arguments.fits?(type, :json), do: type, else: :dynamic)

  defp unify_or_unknown(a, b) do
    case unify_types(a, b) do
      :incompatible -> {:widened, a, b}
      unified -> unified
    end
  end

  # ------------------------------------------------------------------
  # Interpolation checking
  # ------------------------------------------------------------------

  # A name in upper case is not checked here: `check_interpolation_shapes/2` has
  # reported it.
  defp interpolation_segment_errors(%AST.Identifier{name: <<c, _::binary>>}, _env)
       when c in ?A..?Z,
       do: []

  defp interpolation_segment_errors(
         %AST.FieldAccess{subject: %AST.Identifier{name: <<c, _::binary>>}},
         _env
       )
       when c in ?A..?Z,
       do: []

  defp interpolation_segment_errors(expr, env) do
    {segment_type, segment_errors} = infer_type(expr, env)

    type_errors =
      cond do
        segment_type in @interpolable_types ->
          []

        permissive_type?(segment_type) ->
          []

        true ->
          [
            %Error{
              code: "E0020",
              severity: :error,
              message:
                "Cannot interpolate #{interpolated(segment_type)} — ${...} renders String, Int, Float, Bool, Uuid, Instant, Email, and Url",
              location: location_from_meta(Map.get(expr, :meta), env.file),
              fix_hint: interpolation_fix_hint(segment_type),
              fix_code: nil
            }
          ]
      end

    segment_errors ++ type_errors
  end

  defp interpolated({:fields, _} = output), do: format_type(output)
  defp interpolated(type), do: "#{a_type(type)} value"

  defp interpolation_fix_hint({:option, _}),
    do: "Match on the Option (Some/None) and interpolate the inner value"

  defp interpolation_fix_hint({:result, _, _}),
    do: "Unwrap with ! or ? (or match on Ok/Err) before interpolating"

  defp interpolation_fix_hint(:duration),
    do: "A Duration's runtime value is a bare number — use Duration.to_string(value)"

  defp interpolation_fix_hint({:fields, _}),
    do: "The output of a tool is an object. Show the field that is needed, as in ${result.id}"

  defp interpolation_fix_hint(_) do
    "Convert the value to a scalar first, or match on it and interpolate a field"
  end

  # ------------------------------------------------------------------
  # Type compatibility
  # ------------------------------------------------------------------

  # types_compatible?(actual, expected): may a value of the type `actual` go where
  # `expected` is declared? `:unknown` and `{:widened, _, _}` fit everywhere, so that
  # one mistake is not reported many times, but `boundary_type_errors/4` stops them
  # where a fn returns. `:dynamic` marks what the spec leaves open, such as a value from
  # memory (§6), and may go anywhere.
  @doc false
  def types_compatible?(:unknown, _), do: true
  def types_compatible?(_, :unknown), do: true
  def types_compatible?(:dynamic, _), do: true
  def types_compatible?(_, :dynamic), do: true
  def types_compatible?({:widened, _, _}, _), do: true
  def types_compatible?(_, {:widened, _, _}), do: true
  # A letter of a signature that nothing says the type of, see `Skein.Analyzer.Library`
  def types_compatible?({:var, _}, _), do: true
  def types_compatible?(_, {:var, _}), do: true
  # No declared type is the output of a tool, so one that comes second is another value
  def types_compatible?({:fields, _} = output, type), do: Arguments.fits?(output, type)
  def types_compatible?(type, {:fields, _} = output), do: Arguments.fits?(output, type)
  # Every value but a function has a JSON form, so any other type fits Json. The other way
  # round needs a decode (req.json[T] or llm.json[T]).
  def types_compatible?(type, :json), do: Arguments.fits?(type, :json)
  def types_compatible?(a, a), do: true

  def types_compatible?({:list, a}, {:list, b}), do: types_compatible?(a, b)
  def types_compatible?({:set, a}, {:set, b}), do: types_compatible?(a, b)
  def types_compatible?({:option, a}, {:option, b}), do: types_compatible?(a, b)

  def types_compatible?({:result, a1, a2}, {:result, b1, b2}),
    do: types_compatible?(a1, b1) and types_compatible?(a2, b2)

  # Functions. A parameter is compared the other way round, because the caller gives and
  # the function takes. The number of parameters must be the same: the runtime passes
  # them by position.
  def types_compatible?({:fn, actual_params, actual_ret}, {:fn, expected_params, expected_ret}) do
    length(actual_params) == length(expected_params) and
      Enum.zip(actual_params, expected_params)
      |> Enum.all?(fn {actual_param, expected_param} ->
        types_compatible?(expected_param, actual_param)
      end) and
      types_compatible?(actual_ret, expected_ret)
  end

  # The values of a map literal can have several types. Each of them has to fit. A `String`,
  # an `Email` and a `Url` are texts, and go together there.
  def types_compatible?({:map, _, _} = map, {:map, _, _} = expected) do
    value = Library.value_type(expected)
    fits? = if Library.literal?(map), do: &value_fits?/2, else: &types_compatible?/2

    types_compatible?(Library.key_type(map), Library.key_type(expected)) and
      Enum.all?(Library.value_types(map), &fits?.(&1, value))
  end

  # Everything else fits only itself, which the clause for `a, a` has settled. A
  # record is nominal, so a map is not one, and two types with the same fields are
  # different.
  def types_compatible?(_, _), do: false

  defp value_fits?(type, value),
    do:
      types_compatible?(type, value) or
        types_compatible?(Library.texts(type), Library.texts(value))

  # Two declared types that must be the same. One that has an error of its own
  # (`:dynamic`) may be any.
  @doc false
  def same_type?(a, b), do: types_compatible?(a, b) and types_compatible?(b, a)

  defp effect_namespace?(namespace), do: Map.has_key?(@effect_namespaces, namespace)

  defp effect_method?(namespace, method) do
    case Map.get(@effect_methods, namespace) do
      nil -> false
      methods -> method in methods
    end
  end

  # ------------------------------------------------------------------
  # Names of tools, for the checks in Skein.Analyzer.Capabilities
  # ------------------------------------------------------------------

  # The name of a tool in a `tool.call`, which can be a string too.
  @doc false
  def extract_tool_name_from_expr(%AST.ToolRef{name: name}), do: name
  def extract_tool_name_from_expr(%AST.StringLit{segments: [{:literal, name}]}), do: name
  def extract_tool_name_from_expr(_), do: nil

  # The name of a tool in a `capability tool.use`, which can be a string too.
  @doc false
  def extract_tool_name_from_param(%AST.ToolRef{name: name}), do: name
  def extract_tool_name_from_param(%AST.StringLit{segments: [{:literal, name}]}), do: name
  def extract_tool_name_from_param(_), do: nil

  # ------------------------------------------------------------------
  # Agent environment
  # ------------------------------------------------------------------

  defp build_agent_env(
         %AST.Agent{
           name: agent_name,
           capabilities: capabilities,
           phases: phases,
           fns: fns,
           meta: meta
         } = agent
       ) do
    file = Map.get(meta, :file, "unknown")

    types =
      @builtin_type_names
      |> Map.new(fn name -> {name, :builtin} end)
      |> Map.merge(builtin_type_decls())

    enums =
      if phases do
        Map.put(builtin_enum_decls(), "Phase", phases)
      else
        builtin_enum_decls()
      end

    types =
      Enum.reduce(enums, types, fn {name, _}, acc -> Map.put(acc, name, :enum) end)

    functions =
      fns
      |> Enum.filter(&match?(%AST.Fn{}, &1))
      |> Map.new(fn %AST.Fn{name: name, params: params, return_type: ret} ->
        {name, %{params: params, return_type: resolve_type(ret, types)}}
      end)

    %{
      module_name: agent_name,
      agent: agent,
      agents: %{agent_name => {nil, agent}},
      types: types,
      enums: enums,
      functions: functions,
      variables: %{},
      capabilities: capabilities,
      tool_error_names: [],
      tool_inputs: %{},
      tool_outputs: %{},
      current_fn_return_type: nil,
      file: file,
      decl_meta: meta
    }
  end

  # The env of an agent inside a module: its own, with the types, enums, capabilities
  # and tool errors of the module. A name that both have is the agent's.
  defp build_nested_agent_env(%AST.Agent{} = agent, module_env) do
    agent_env = build_agent_env(agent)

    # The same capability in the module and in the agent is one permission, not two.
    merged_capabilities =
      Enum.uniq_by(
        agent_env.capabilities ++ module_env.capabilities,
        &capability_dedup_key/1
      )

    %{
      agent_env
      | types: Map.merge(module_env.types, agent_env.types),
        enums: Map.merge(module_env.enums, agent_env.enums),
        # The compiled agent has the functions of the module too, so its code can call
        # them. If both have a function, the agent's wins.
        functions: Map.merge(module_env.functions, agent_env.functions),
        agents: module_env.agents,
        capabilities: merged_capabilities,
        tool_error_names: module_env.tool_error_names,
        tool_inputs: module_env.tool_inputs,
        tool_outputs: module_env.tool_outputs,
        file: module_env.file
    }
    |> Map.put(:own_capabilities, agent_env.capabilities)
    |> Map.put(:source_lines, Map.get(module_env, :source_lines))
  end

  defp capability_dedup_key(%AST.Capability{kind: kind, params: params}) do
    {kind, Enum.map(params, &capability_param_fingerprint/1)}
  end

  # The names only: the nodes also hold their positions, which are always different.
  defp capability_param_fingerprint(%AST.StringLit{segments: segments}) do
    {:string,
     Enum.map(segments, fn
       {:literal, text} -> {:literal, text}
       {:interpolation, expr} -> {:interpolation, capability_param_fingerprint(expr)}
     end)}
  end

  defp capability_param_fingerprint(%AST.Identifier{name: name}), do: {:ident, name}
  defp capability_param_fingerprint(%AST.ToolRef{name: name}), do: {:tool, name}

  defp capability_param_fingerprint(%AST.FieldAccess{subject: subject, field: field}),
    do: {:field, capability_param_fingerprint(subject), field}

  defp capability_param_fingerprint(other), do: other

  # ------------------------------------------------------------------
  # Agent state validation
  # ------------------------------------------------------------------

  defp validate_agent_state(%AST.Agent{state: state_fields} = agent, env) do
    params = Map.new(AgentChecks.start_params(agent), &{&1.name, &1})

    Enum.flat_map(state_fields, fn %AST.Field{name: name} = field ->
      state_annotation_errors(field, env) ++
        state_type_errors(field, Map.get(params, name), env)
    end)
  end

  # An annotation goes into the JSON Schema of a type, an enum or a tool, or says how a
  # table stores a type. The state has neither, so there it would do nothing.
  defp state_annotation_errors(%AST.Field{annotations: annotations}, env) do
    for %AST.Annotation{name: name, meta: meta} <- annotations do
      %Error{
        code: "E0025",
        severity: :error,
        message: "'@#{name}' has no effect on a field of 'state'",
        location: location_from_meta(meta, env.file),
        fix_hint:
          "Delete it. Annotations are for the fields of a type, the input and output of a " <>
            "tool, and the data of a variant"
      }
    end
  end

  # `on start` puts its parameter in the state as it is.
  defp state_type_errors(_field, nil, _env), do: []

  defp state_type_errors(%AST.Field{name: name, type: type, meta: meta} = field, param, env) do
    if same_type?(resolve_type(type, env.types), resolve_type(param.type, env.types)) do
      []
    else
      declared = format_declared(field, env)
      given = format_declared(param, env)

      [
        %Error{
          code: "E0020",
          severity: :error,
          message: "State field '#{name}' is #{declared}, but 'on start' gets #{given} for it",
          location: location_from_meta(meta, env.file),
          fix_hint: "Give the field and the parameter the same type, or different names",
          fix_code: "#{name}: #{given}",
          fix_changes: :code
        }
      ]
    end
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp find_enum_variant(name, env) do
    result =
      Enum.find(env.enums, fn {_enum_name, %AST.EnumDecl{variants: variants}} ->
        Enum.any?(variants, &(&1.name == name))
      end)

    case result do
      {enum_name, _} -> {:ok, enum_name}
      nil -> :error
    end
  end

  @doc false
  def format_type(:json), do: "Json"
  def format_type(:int), do: "Int"
  def format_type(:float), do: "Float"
  def format_type(:string), do: "String"
  def format_type(:bool), do: "Bool"
  def format_type(:uuid), do: "Uuid"
  def format_type(:instant), do: "Instant"
  def format_type(:duration), do: "Duration"
  def format_type(:email), do: "Email"
  def format_type(:url), do: "Url"
  def format_type({:option, :unknown}), do: "None"
  def format_type({:option, inner}), do: "Option[#{format_type(inner)}]"
  def format_type({:result, ok, err}), do: "Result[#{format_type(ok)}, #{format_type(err)}]"
  def format_type({:list, elem}), do: "List[#{format_type(elem)}]"

  def format_type({:map, _, {kind, _}} = literal) when kind in [:fields, :values],
    do: literal |> without_names() |> format_type()

  def format_type({:map, k, v}), do: "Map[#{format_type(k)}, #{format_type(v)}]"
  def format_type({:set, elem}), do: "Set[#{format_type(elem)}]"
  def format_type({:user_type, name}), do: name
  def format_type({:enum, name}), do: name
  def format_type({:var, letter}), do: letter

  def format_type({:fn, params, ret}),
    do: "fn(#{Enum.map_join(params, ", ", &format_type/1)}) -> #{format_type(ret)}"

  def format_type(:unknown), do: "<unknown>"
  def format_type({:fields, {:tool, _name, [_ | _]}}), do: "<dynamic>"
  def format_type({:fields, _}), do: "the output of a tool"
  def format_type(:dynamic), do: "<dynamic>"
  def format_type({:widened, a, b}), do: "#{format_type(a)} | #{format_type(b)}"
  def format_type(other), do: inspect(other)

  # A map literal as a program can write its type. What `{}` holds is not known, and as a type
  # that is Json.
  defp without_names({:map, key, {kind, _}} = literal) do
    value = Library.value_type(literal)

    {:map, if(kind == :fields, do: :string, else: key),
     if(value == :unknown, do: :json, else: value)}
  end

  # The type that an argument needs, with Json where any value will do
  defp any_as_json(type) when type in [:dynamic, :unknown], do: :json

  defp any_as_json({:map, key, value}), do: {:map, any_as_json(key), any_as_json(value)}
  defp any_as_json(type), do: type

  # A type as a fix can write it. What is not known, or not one type, has no name.
  defp type_template(type), do: type |> nameable() |> format_type()

  defp nameable(type) when type in [:unknown, :dynamic], do: {:user_type, "Type"}

  defp nameable({:fields, _} = type),
    do: if(Arguments.whole_output?(type), do: :json, else: {:user_type, "Type"})

  defp nameable({:widened, _, _}), do: {:user_type, "Type"}

  defp nameable({:map, _, {kind, _}} = literal) when kind in [:fields, :values],
    do: literal |> without_names() |> nameable()

  defp nameable({head, inner}), do: {head, nameable(inner)}
  defp nameable({head, first, second}), do: {head, nameable(first), nameable(second)}
  defp nameable(type), do: type

  @doc false
  def location_from_meta(%{line: line, col: col, file: file}, _default_file) do
    %{file: file, line: line, col: col}
  end

  def location_from_meta(%{line: line, col: col}, default_file) do
    %{file: default_file, line: line, col: col}
  end

  def location_from_meta(_, default_file) do
    %{file: default_file, line: 0, col: 0}
  end

  # The span of `text`, if meta is where it starts. That is so for identifiers and type
  # names. The meta of a call is at its `(`.
  @doc false
  def span_from_meta(%{line: line, col: col}, text)
      when is_integer(line) and line > 0 and is_integer(col) and col > 0 do
    Error.span(line, col, String.length(text))
  end

  def span_from_meta(_, _), do: nil

  # Where `text` is written, for a node whose meta is at its start or, for a dotted
  # name, at its last part. nil if the source has something else there.
  @doc false
  def span_of_text(%{line: line, col: col}, text, env) do
    last_part = text |> String.split(".") |> List.last() |> String.length()

    Enum.find_value([col, col - String.length(text) + last_part], fn start ->
      if start > 0 and
           String.slice(source_line(env, line, ""), start - 1, String.length(text)) == text,
         do: Error.span(line, start, String.length(text))
    end)
  end

  # Insertion point for a new `capability` line: directly under the last
  # declaration the module/agent already has (matching its indentation),
  # or as the first body line after the opening declaration. nil when that line
  # goes on with something else, which would then be cut in two.
  @doc false
  def capability_insertion_span(env) do
    own_capabilities = Map.get(env, :own_capabilities, env.capabilities)
    spans = for %AST.Capability{span: %{} = span} <- own_capabilities, do: span

    case {Enum.max_by(spans, &{&1.end.line, &1.end.col}, fn -> nil end), env[:decl_meta]} do
      {%{start: start, end: stop}, _} ->
        if ends_line?(stop, env), do: Error.point(stop.line + 1, start.col)

      {nil, %{line: line, col: col}} when is_integer(line) and is_integer(col) and line > 0 ->
        if source_line(env, line, "module M {") =~ ~r/^[^{]*\{\s*(--.*)?$/,
          do: Error.point(line + 1, col + 2)

      _ ->
        nil
    end
  end

  # Nothing but a comment comes after this position on its line.
  defp ends_line?(%{line: line, col: col}, env),
    do: env |> source_line(line, "") |> String.slice((col - 1)..-1//1) =~ ~r/^\s*(--.*)?$/

  @doc false
  def alone_on_its_lines?(%{start: start, end: stop}, env) do
    ends_line?(stop, env) and
      env |> source_line(start.line, "") |> String.slice(0, start.col - 1) |> String.trim() == ""
  end

  # Without the source text, assume the usual layout.
  defp source_line(env, line, usual) do
    case env[:source_lines] do
      nil -> usual
      lines -> Enum.at(lines, line - 1, "")
    end
  end

  # What other languages call these types
  @other_types %{"Str" => "String", "Boolean" => "Bool", "Integer" => "Int", "Double" => "Float"}

  # A type with `arity` parameters that does not exist. With another type in its place the
  # program often compiles, so only a sure slip gets an edit: `Book` can be a `Bool`, or a
  # type that is not declared yet.
  defp unknown_type_error(message, name, arity, meta, env) do
    type = capitalized(name)

    known =
      for {known, _} <- env.types, length(@type_parameters[known] || []) == arity, do: known

    # `OrderId` is not a slip for `Order`, and `Error` not for `LlmError`
    similar = similar_name(type, Enum.reject(known, &(longer_by(&1, type) > 1)))

    meant =
      cond do
        @other_types[type] in known -> @other_types[type]
        similar && slip?(type, similar) -> similar
        true -> nil
      end

    error = %Error{
      code: "E0024",
      severity: :error,
      message: message,
      location: location_from_meta(meta, env.file)
    }

    if meant do
      span = span_from_meta(meta, name)
      edit = %{error | fix_hint: "Did you mean '#{meant}'?", fix_code: meant, fix_changes: :code}
      %{edit | span: span, edit_kind: if(span, do: :replace)}
    else
      %{error | fix_hint: undeclared_type_hint(type, name, arity, similar)}
    end
  end

  defp undeclared_type_hint(type, name, arity, similar) do
    guess = if similar, do: "Did you mean '#{similar}'? ", else: ""
    capital = if type != name, do: "The name of a type starts with a capital letter. ", else: ""
    ours = @builtin_types |> Map.keys() |> Enum.join(", ")
    with_brackets = "List[T], Set[T], Map[K, V], Option[T] and Result[T, E]"

    if arity == 0,
      do:
        "#{guess}#{capital}For a type of your own, declare it with its fields: type #{type} " <>
          "{ field: Type }. The types of the language are #{ours}, #{with_brackets}",
      else: "#{guess}Only #{with_brackets} have types in brackets behind them"
  end

  defp capitalized(<<first, rest::binary>>) when first in ?a..?z, do: <<first - 32, rest::binary>>
  defp capitalized(name), do: name

  # The same letters, or one that is wrong, missing or too many in a name that is not short.
  # But `Orders` and `Order2` are names of their own beside `Order`.
  defp slip?(name, meant) do
    letters = &(&1 |> String.downcase() |> String.to_charlist() |> Enum.sort())
    start = :binary.longest_common_prefix([name, meant])
    rest = :binary.longest_common_suffix([name, meant])

    letters.(name) == letters.(meant) or
      (String.length(name) > 4 and start + rest >= max(byte_size(name), byte_size(meant)) - 1 and
         not String.starts_with?(name, meant) and meant != name <> "s")
  end

  # How many letters one name has before or after the other, and 0 if it is another name
  defp longer_by(one, other) do
    [short, long] = Enum.sort_by([one, other], &String.length/1)
    if String.contains?(long, short), do: String.length(long) - String.length(short), else: 0
  end

  # ------------------------------------------------------------------
  # E0011: Duplicate definition detection
  # ------------------------------------------------------------------

  # A type and an enum cannot share a name. An agent or a tool can have the name of a
  # type, because a program uses them in other places. So can a supervisor, which nothing
  # in a program refers to. But the event log does, so two supervisors cannot share one.
  defp check_duplicate_definitions(declarations, env) do
    named =
      Enum.flat_map(declarations, fn
        %AST.Fn{name: name, meta: meta} -> [{:fn, name, meta}]
        %AST.TypeDecl{name: name, meta: meta} -> [{:type, name, meta}]
        %AST.EnumDecl{name: name, meta: meta} -> [{:enum, name, meta}]
        %AST.Supervisor{name: name, meta: meta} -> [{:supervisor, name, meta}]
        %AST.Agent{name: name, meta: meta} -> [{:agent, name, meta}]
        %AST.ToolDecl{name: name, meta: meta} -> [{:tool, name, meta}]
        _ -> []
      end)

    named
    |> Enum.group_by(fn {kind, name, _meta} ->
      {if(kind in [:supervisor, :agent, :tool], do: kind), name}
    end)
    |> Enum.flat_map(fn {{_kind, name}, entries} ->
      if length(entries) > 1 do
        entries
        |> Enum.drop(1)
        |> Enum.map(fn {kind, _name, meta} ->
          %Error{
            code: "E0011",
            severity: :error,
            message: "Duplicate definition: #{kind} '#{name}' is already defined in this scope",
            location: location_from_meta(meta, env.file),
            fix_hint: "Rename this #{kind} or remove the duplicate definition",
            fix_code: nil
          }
        end)
      else
        []
      end
    end)
  end

  # The name of a type of the language stays its name. If a program could have its own
  # `Duration`, that declaration would do nothing, and the errors of its own `HttpError`
  # would be taken for those of `http`.
  defp check_type_name(%struct{name: name, meta: meta}, env)
       when struct in [AST.TypeDecl, AST.EnumDecl] and name in @taken_type_names do
    kind = if struct == AST.EnumDecl, do: "enum", else: "type"
    message = "#{kind} '#{name}' has the name of a type of the language"
    [duplicate_error(message, "Choose another name", meta, env)]
  end

  defp check_type_name(_declaration, _env), do: []

  # Variants are atoms in the compiled program. If two of them were the same
  # atom, a match could not tell them apart, and neither could the code that
  # writes a variant as JSON. `atoms` are the functions that make those atoms.
  defp check_duplicate_variants(declaration, env, atoms \\ [&Variant.atom/1])

  defp check_duplicate_variants(%AST.EnumDecl{name: enum, variants: variants}, env, atoms) do
    variants
    |> Enum.with_index()
    |> Enum.flat_map(fn {%AST.Variant{name: name, meta: meta}, index} ->
      before = Enum.take(variants, index)

      clash =
        Enum.find_value(atoms, fn atom ->
          earlier = Enum.find(before, &(atom.(&1.name) == atom.(name)))
          earlier && {earlier.name, atom.(name)}
        end)

      case clash do
        nil ->
          []

        {^name, _atom} ->
          [
            duplicate_error(
              "variant '#{name}' is already defined in enum '#{enum}'",
              "Rename one of the two variants, or remove it",
              meta,
              env
            )
          ]

        {earlier, atom} ->
          [
            duplicate_error(
              "variants '#{earlier}' and '#{name}' of enum '#{enum}' are both '#{atom}' " <>
                "in the compiled program",
              "Rename one of the two variants, or remove it",
              meta,
              env
            )
          ]
      end
    end)
  end

  defp check_duplicate_variants(_declaration, _env, _atoms), do: []

  # As JSON the data of a variant is an object, which has room for one field of
  # each name.
  defp check_duplicate_variant_fields(%AST.EnumDecl{name: enum, variants: variants}, env) do
    for %AST.Variant{name: variant, fields: fields} <- variants,
        %AST.Field{name: name, meta: meta} <- fields -- Enum.uniq_by(fields, & &1.name) do
      duplicate_error(
        "field '#{name}' is already defined in variant '#{enum}.#{variant}'",
        "Rename one of the two fields, or remove it",
        meta,
        env
      )
    end
  end

  defp check_duplicate_variant_fields(_declaration, _env), do: []

  defp duplicate_error(message, fix_hint, meta, env) do
    %Error{
      code: "E0011",
      severity: :error,
      message: "Duplicate definition: " <> message,
      location: location_from_meta(meta, env.file),
      fix_hint: fix_hint,
      fix_code: nil
    }
  end

  # ------------------------------------------------------------------
  # W0003: Unreachable code after stop(), transition() or suspend()
  # ------------------------------------------------------------------

  defp check_unreachable(declarations) do
    for %AST.Fn{meta: meta} = declaration <- declarations,
        %AST.Block{expressions: expressions} <- AST.walk(declaration),
        {exit, next} <- unreachable(expressions) do
      %Error{
        code: "W0003",
        severity: :warning,
        message: "Unreachable code after #{exit}",
        location: location_from_meta(extract_meta(next), Map.get(meta, :file, "unknown")),
        fix_hint: "Remove this code: #{exit} leaves the handler, so nothing after it runs",
        fix_code: "",
        fix_changes: :code
      }
    end
  end

  # The first thing in a block that is never reached, and what is in the way.
  defp unreachable([expression, next | rest]) do
    case leaves(expression) do
      nil -> unreachable([next | rest])
      exit -> [{exit, next}]
    end
  end

  defp unreachable(_last), do: []

  # What leaves the handler for certain when this node is evaluated, or nil.
  defp leaves(%AST.Transition{}), do: "transition()"
  defp leaves(%AST.Stop{}), do: "stop()"
  defp leaves(%AST.Suspend{}), do: "suspend()"

  defp leaves(%AST.Match{subject: subject, arms: arms}) do
    leaves(subject) ||
      if(arms != [] and Enum.all?(arms, &leaves(&1.body)), do: "a match that leaves in every arm")
  end

  # The left side may decide the answer, and then the right side does not run.
  defp leaves(%AST.BinaryOp{op: op, left: left}) when op in [:&&, :||], do: leaves(left)

  defp leaves(node), do: node |> AST.children() |> Enum.find_value(&leaves/1)

  defp extract_meta(%{meta: meta}), do: meta
  defp extract_meta(_), do: %{line: 0, col: 0}

  # ------------------------------------------------------------------
  # E0035: idempotent() outside handler
  # ------------------------------------------------------------------

  # Only a handler of a module can be skipped, or free its key when it fails. An agent in
  # the module is one of the declarations.
  defp check_idempotent_outside_handler(declarations, env) do
    for declaration <- declarations,
        not is_struct(declaration, AST.Handler),
        %AST.Idempotent{meta: meta} <- AST.walk(declaration) do
      handler = handler_for_idempotent(declaration)
      hint = if handler, do: "If #{handler}, put it there. If not, delete it", else: "Delete it"

      %Error{
        code: "E0035",
        severity: :error,
        message: "idempotent() can only be used in a handler: http, queue, topic or schedule",
        location: location_from_meta(meta, env.file),
        fix_hint: hint <> ". Only a handler can be skipped because it has run before",
        fix_code: if(handler, do: "handler queue \"queue-name\" (msg) -> { idempotent(msg.id) }"),
        fix_changes: if(handler, do: :code)
      }
    end
  end

  # The handler that it may have been meant for. There is none for a test or a supervisor.
  defp handler_for_idempotent(%AST.Fn{}), do: "a handler calls this function"
  defp handler_for_idempotent(%AST.ToolDecl{}), do: "a handler calls this tool"
  defp handler_for_idempotent(%AST.Agent{}), do: "a handler starts this agent"
  defp handler_for_idempotent(_test_or_supervisor), do: nil

  # ------------------------------------------------------------------
  # Suggestions
  # ------------------------------------------------------------------

  # A call with a placeholder for each argument, as a template for a fix.
  defp call_skeleton(name, 0), do: "#{name}()"

  defp call_skeleton(name, arity) when arity > 0 do
    args = Enum.map_join(1..arity, ", ", &"arg#{&1}")
    "#{name}(#{args})"
  end

  # `Foo` in `Foo.bar(...)` is another module if it is not in the standard library and
  # not a type, an enum (`Status.Banned("spam")`) or a tool error
  # (`SearchError.from(e)`) of this module.
  defp cross_module_call_head?(mod_name, fn_name, env) do
    String.match?(mod_name, ~r/^[A-Z]/) and
      mod_name not in @stdlib_modules and
      not Map.has_key?(env.types, mod_name) and
      mod_name not in env.tool_error_names and
      (mod_name == env.module_name or is_nil(similar_name(mod_name, call_heads(fn_name, env))))
  end

  # `Name.start(...)` or `Name.resume(...)`, and `Name` is nothing in this module.
  defp unknown_agent_call?(name, action, env) do
    action in ["start", "resume"] and name != env.module_name and
      cross_module_call_head?(name, action, env) and not is_map_key(env.enums, name)
  end

  defp cross_module_call_error(mod_name, fn_name, arity, meta, env) do
    if mod_name == env.module_name do
      %Error{
        code: "E0016",
        severity: :error,
        message:
          "Module-qualified call '#{mod_name}.#{fn_name}' inside module '#{mod_name}': functions are called unqualified",
        location: location_from_meta(meta, env.file),
        fix_hint:
          "Call '#{fn_name}' directly without the module prefix; qualified calls are reserved for stdlib modules",
        fix_code: call_skeleton(fn_name, arity),
        fix_changes: :code
      }
    else
      foreign_module_error(mod_name, fn_name, arity, meta, env) ||
        private_function_error(mod_name, fn_name, meta, env)
    end
  end

  # A call to a module of Elixir or JavaScript, if the program has no tool or error like it
  defp foreign_module_error(mod_name, fn_name, arity, meta, env) do
    allowed =
      for %AST.Capability{kind: "tool.use", params: params} <- env.capabilities,
          param <- params,
          do: extract_tool_name_from_param(param)

    tools = Map.keys(env.tool_outputs) ++ Enum.filter(allowed, &is_binary/1)

    if mod_name in @other_modules and fn_name != "from" and
         not Enum.any?(tools, &String.starts_with?(&1, mod_name <> ".")) do
      %Error{
        code: "E0016",
        severity: :error,
        message: "Skein has no '#{mod_name}.#{fn_name}'",
        location: location_from_meta(meta, env.file),
        fix_hint: foreign_call_hint(mod_name, fn_name, arity)
      }
    end
  end

  # `Enum.max(list)` is not Int.max, which compares two numbers
  defp foreign_call_hint(module, function, arity) when module in ["Enum", "Stream"] do
    cond do
      {function, arity} == {"count", 1} -> "In the standard library there is List.length"
      @stdlib_registry["List"][function] -> "In the standard library there is List.#{function}"
      true -> "List has the functions for lists, such as List.map and List.reduce"
    end
  end

  defp foreign_call_hint(module, function, _arity), do: foreign_call_hint(module, function)

  defp foreign_call_hint(module, function)
       when module in ["Logger", "Console"] or
              (module == "IO" and function in ["puts", "inspect", "write"]),
       do: other_word_hint("print")

  defp foreign_call_hint(module, _function) when module in ["JSON", "Jason"],
    do:
      "A request is read with req.json[T](), and an answer of a model with llm.json[T](...). " <>
        "respond.json writes JSON"

  defp foreign_call_hint("System", function)
       when function in ["get_env", "fetch_env", "fetch_env!", "getenv"],
       do: "A program cannot read the environment"

  defp foreign_call_hint(_module, function)
       when function in ~w(now utc_now today utc_today system_time monotonic_time os_time),
       do: "The time is an effect: instant.now()"

  defp foreign_call_hint("UUID", function) when function not in ["parse", "to_string"],
    do: "A new id is an effect: uuid.new()"

  defp foreign_call_hint(_module, function) do
    case library_functions(function) do
      [] ->
        "A program cannot call Elixir, Erlang or JavaScript code"

      ours ->
        "In the standard library there is #{Enum.join(ours, ", ")}"
    end
  end

  # `Int.max` and `Float.max` for `max`
  defp library_functions(name),
    do: for({module, %{^name => _}} <- @stdlib_registry, do: "#{module}.#{name}")

  defp private_function_error(mod_name, fn_name, meta, env) do
    # What looks like a module may be an error of a tool, or the library of another
    # language, as in `Math.max`
    ours = library_functions(fn_name)

    other =
      cond do
        fn_name == "from" -> ". An error of a tool has its name in the 'errors' of that tool"
        ours != [] -> ". In the standard library there is #{Enum.join(ours, ", ")}"
        true -> ""
      end

    %Error{
      code: "E0016",
      severity: :error,
      message:
        "Cross-module function call '#{mod_name}.#{fn_name}': functions are module-private",
      location: location_from_meta(meta, env.file),
      fix_hint:
        "Functions are module-private; expose a tool in '#{mod_name}' and call it with " <>
          "tool.call#{other}",
      fix_code: tool_call_instead(mod_name, fn_name),
      fix_changes: :rules
    }
  end

  defp unknown_agent_error(name, action, meta, env) do
    error = %Error{
      code: "E0016",
      severity: :error,
      message:
        "No agent '#{name}' is declared in this module, so there is no '#{name}.#{action}'",
      location: location_from_meta(meta, env.file),
      fix_hint:
        "An agent can be started and resumed only in the module that declares it. " <>
          "If '#{name}' has a file of its own, put it and this code in one module. " <>
          "If another module declares it, call a tool of that module which calls " <>
          "'#{name}.#{action}'"
    }

    case similar_name(name, Map.keys(env.agents)) do
      nil ->
        error

      agent ->
        fix_code = "#{agent}.#{action}"
        %{error | fix_hint: "Did you mean '#{agent}'?", fix_code: fix_code, fix_changes: :code}
    end
  end

  defp tool_call_instead(mod_name, fn_name) do
    tool_name = "#{mod_name}.#{camelize_fn_name(fn_name)}"
    "capability tool.use(#{tool_name})\n\nlet result = tool.call(#{tool_name}, { ... })"
  end

  # What a call can name before its dot, with the functions of each.
  defp call_heads(env) do
    for({module, functions} <- @stdlib_registry, do: {module, Map.keys(functions)})
    |> Enum.into(@effect_methods)
    |> Map.merge(%{
      "respond" => @respond_functions,
      "store" => Enum.map(@store_methods, &"table_name.#{&1}")
    })
    |> Map.merge(
      Map.new(env.enums, fn {name, enum} -> {name, Enum.map(enum.variants, & &1.name)} end)
    )
    |> Map.merge(Map.new(env.tool_error_names, &{&1, ["from"]}))
  end

  defp call_heads(fn_name, env),
    do: for({head, functions} <- call_heads(env), fn_name in functions, do: head)

  # The error for a call whose first name is unknown, like repond.json(...) or
  # stor.users.get(...). nil when that name is known.
  defp unknown_head_error(%AST.FieldAccess{subject: subject, field: fn_name}, env) do
    with %AST.Identifier{name: name, meta: meta} <- first_name(subject),
         heads = Map.keys(env.variables) ++ Map.keys(call_heads(env)),
         false <- name in heads or is_map_key(env.functions, name) or is_map_key(env.types, name),
         nil <- other_word_error(name, meta, env) do
      owners = call_heads(fn_name, env)

      suggestion =
        if is_map_key(store_tables(env), name),
          do: "store.#{name}",
          else: similar_name(name, owners) || similar_name(name, heads)

      span = if suggestion, do: span_from_meta(meta, name)

      %Error{
        code: "E0010",
        severity: :error,
        message: "Unknown identifier '#{name}'",
        location: location_from_meta(meta, env.file),
        fix_hint:
          cond do
            name == "input" and is_map_key(env, :tool_input_fields) ->
              tool_input_hint(env)

            suggestion ->
              "Did you mean '#{suggestion}'?"

            owners != [] ->
              "'#{fn_name}' is a function of #{Enum.join(owners, ", ")}"

            true ->
              "Before the dot goes an effect (http), a standard library module (String) or respond"
          end,
        fix_code: suggestion,
        span: span,
        edit_kind: if(span, do: :replace),
        fix_changes: if(suggestion, do: :code)
      }
    else
      %Error{} = error -> error
      _known -> nil
    end
  end

  defp unknown_head_error(_target, _env), do: nil

  defp tool_input_hint(env) do
    names = Enum.map_join(env.tool_input_fields, ", ", &readable_input/1)

    "Tool implement bodies receive the input fields directly in scope (#{names}) — " <>
      if Enum.any?(env.tool_input_fields, &(&1 in @reserved)),
        do: "use these names",
        else: "use the field name itself, not input.<field>"
  end

  defp readable_input(name) when name in @reserved, do: "input.#{name}"
  defp readable_input(name), do: name

  defp first_name(%AST.FieldAccess{subject: subject}), do: first_name(subject)
  defp first_name(subject), do: subject

  # `order.tags.length()`: a library function takes the value as an argument
  defp method_error(%AST.FieldAccess{subject: subject, field: name}, meta, env) do
    {type, _errors} = infer_type(subject, env)

    if call = library_call(type, name, written(subject) || "value") do
      %Error{
        code: "E0020",
        severity: :error,
        message: "'#{name}' cannot be called here: a value has no functions of its own",
        location: location_from_meta(meta, env.file),
        fix_hint: "Write #{call}"
      }
    end
  end

  defp method_error(_target, _meta, _env), do: nil

  defp written(%AST.Identifier{name: name}), do: name

  defp written(%AST.FieldAccess{subject: subject, field: field}),
    do: if(before = written(subject), do: "#{before}.#{field}")

  defp written(_expression), do: nil

  # The error for `head.name(...)` when `head` is known but has no such
  # function.
  defp dotted_call_error(head, name, args, meta, env) do
    functions = Map.get(call_heads(env), head, [])
    library_call = library_call(Map.get(env.variables, head), name, head)

    {code, message, hint, fix_code} =
      cond do
        # Only a tool error gets here with a function that it has
        name in functions ->
          {"E0020", "'#{head}.#{name}' expects 1 argument, got #{length(args)}",
           "Pass the value that explains the error", "#{head}.#{name}(cause)"}

        functions != [] ->
          # A call of the store lacks its table, whatever the method is
          meant =
            Enum.find(functions, &String.ends_with?(&1, "." <> name)) ||
              if(head == "store" or match?([_only], functions), do: hd(functions)) ||
              similar_name(name, functions)

          {"E0010", "Unknown function '#{head}.#{name}'",
           "Available functions: #{Enum.join(functions, ", ")}", meant && "#{head}.#{meant}"}

        # `text.length()`: a library function takes the value as an argument
        library_call ->
          {"E0020", "'#{head}.#{name}' cannot be called", "Write #{library_call}", library_call}

        # The parameter of the handler gets here only if something else has its name now
        name == "json" and match?(%{handler: %AST.Handler{param: ^head}}, env) ->
          {"E0020", "'#{head}.json' cannot be called",
           "'#{head}' is another value here, and not what the handler got. " <>
             "Give that value another name", nil}

        name == "json" and env.variables[head] == {:user_type, "HttpResponse"} ->
          {"E0020", "'#{head}.json' cannot be called",
           "The body of a response is read already, so its field 'id' is #{head}.body.id", nil}

        name == "json" and
            match?({:result, {:user_type, "HttpResponse"}, _}, env.variables[head]) ->
          {"E0020", "'#{head}.json' cannot be called",
           "Take the response out of the Result first, with '!' or '?' after the call that gives " <>
             "'#{head}'. Its body is read already, so its field 'id' is then #{head}.body.id",
           nil}

        name == "json" ->
          {"E0020", "'#{head}.json' cannot be called",
           "A request body is read with req.json[T]()", nil}

        true ->
          {"E0020", "'#{head}.#{name}' cannot be called",
           "Only an effect, a standard library module and respond have functions. " <>
             "A field is read without parentheses", nil}
      end

    %Error{
      code: code,
      severity: :error,
      message: message,
      location: location_from_meta(meta, env.file),
      fix_hint: hint,
      fix_code: fix_code,
      fix_changes: if(fix_code, do: :code)
    }
  end

  # The candidate that `name` looks like a slip for. A fix that is applied
  # without asking rests on this, so it has to be close: `App` is not `Map`.
  @doc false
  def similar_name(name, candidates) do
    letters = &(&1 |> String.downcase() |> String.to_charlist() |> Enum.sort())

    likeness = fn candidate ->
      cond do
        String.downcase(candidate) == String.downcase(name) -> 1.0
        # `Vpi` for `Vip`, which are far apart for a comparison by place
        letters.(candidate) == letters.(name) -> 0.95
        true -> String.jaro_distance(candidate, name)
      end
    end

    candidates |> Enum.filter(&(likeness.(&1) > 0.83)) |> Enum.max_by(likeness, fn -> nil end)
  end

  # `id` and `ids`, or `total1` and `total2`, are likely two things and no slip. A tool that
  # changes one into the other by itself can change what the program means.
  defp likely_another?(name, name), do: false

  defp likely_another?(one, other) do
    bare = &(&1 |> String.replace(~r/\d/, "") |> String.trim_trailing("s"))
    bare.(one) == bare.(other)
  end

  # "fetch_data" -> "FetchData"
  defp camelize_fn_name(fn_name) do
    fn_name
    |> String.split("_")
    |> Enum.map_join(&String.capitalize/1)
  end

  # A name with a '_' in front says that nothing uses it
  defp suggest_identifier(name, env) do
    names = Map.keys(env.variables) ++ Map.keys(env.functions)
    similar_name(name, Enum.reject(names, &String.starts_with?(&1, "_")))
  end
end
