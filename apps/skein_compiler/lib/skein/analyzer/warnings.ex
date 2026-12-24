defmodule Skein.Analyzer.Warnings do
  @moduledoc """
  Finds what a program declares and does not use, and arms of a match that no value
  reaches.

  - W0001: a `let`, a value in `given`, or the result of a `json`, that nothing uses.
  - W0002: a capability that no effect and no handler needs.
  - W0009: an arm that never runs, because an arm above it takes all its values.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Assertions
  alias Skein.Analyzer.Capabilities
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.CodeGen.Variant
  alias Skein.Error

  # ------------------------------------------------------------------
  # W0009: Arms that never run
  # ------------------------------------------------------------------

  @doc """
  W0009: warn on the arm of a match below one that takes everything it could take. An arm
  that only several others cover together, such as `_` below `true` and `false`, gets no
  warning.
  """
  @spec check_unreachable_arms([struct()], map()) :: [Error.t()]
  def check_unreachable_arms(declarations, env) do
    for declaration <- declarations,
        %AST.Match{arms: arms} <- AST.walk(declaration),
        {arm, index} <- Enum.with_index(arms),
        above = Enum.find(Enum.take(arms, index), &takes_all?(&1, arm)) do
      %Error{
        code: "W0009",
        severity: :warning,
        message:
          "This arm never runs, because the arm on line #{above.meta.line} takes all its values",
        location: Analyzer.location_from_meta(arm.meta, env.file),
        fix_hint: unreachable_arm_hint(above, arm)
      }
    end
  end

  # A condition may fail, and then the value goes on to the arms below
  defp takes_all?(%AST.MatchArm{guard: nil, pattern: above}, %AST.MatchArm{pattern: pattern}),
    do: covers?(shape(above), shape(pattern))

  defp takes_all?(_above, _arm), do: false

  # Does every value of the second shape have the first one too?
  defp covers?(:_, _shape), do: true

  defp covers?({variant, args}, {variant, other_args}) when length(args) == length(other_args),
    do: args |> Enum.zip(other_args) |> Enum.all?(fn {arg, other} -> covers?(arg, other) end)

  defp covers?(shape, other), do: shape == other

  # A pattern as the compiled program has it: `:_` for one that fits every value, the atom
  # of a variant, a pair for a variant with data, or the literal.
  defp shape(%AST.Wildcard{}), do: :_
  defp shape(%AST.Identifier{name: <<first, _::binary>>}) when first not in ?A..?Z, do: :_
  defp shape(%AST.Identifier{name: name}), do: Variant.atom(name)

  defp shape(%AST.Call{target: %AST.Identifier{name: name}, args: args}),
    do: {Variant.atom(name), Enum.map(args, &shape/1)}

  defp shape(%AST.StringLit{segments: segments}), do: segments
  defp shape(%{value: value}), do: value

  defp unreachable_arm_hint(%AST.MatchArm{pattern: pattern, meta: %{line: line}} = above, arm) do
    what_to_do =
      if takes_all?(%{arm | guard: nil}, above),
        do: "Delete one of the two arms",
        else: "Delete this arm, or move it above the one on line #{line}"

    case pattern do
      %AST.Identifier{name: <<first, _::binary>> = name} when first in ?a..?z ->
        what_to_do <>
          ". The pattern '#{name}' is a new name for any value. To compare with a '#{name}' " <>
          "from outside the match, write a guard: 'other if other == #{name} -> ...'"

      _ ->
        what_to_do
    end
  end

  # ------------------------------------------------------------------
  # W0001: Unused binding detection
  # ------------------------------------------------------------------

  @unused_hint "Remove this binding or prefix with _ to indicate it is intentionally unused"
  @unused_json_hint "Nothing looks at this result, and it is an Err if the JSON does not fit the " <>
                      "type. Put a '?' after the call to stop there, or match on"

  @doc """
  W0001: warn on `let` bindings that are never referenced (unless prefixed
  with `_`), in functions, handlers and tests, on a `json` in a function or a handler
  that has a line to itself, and on values in `given` that are not used either and have
  no effect of their own, or are a Result.
  """
  @spec check_unused_bindings_in_declarations([struct()], map()) :: [Error.t()]
  def check_unused_bindings_in_declarations(declarations, env) do
    functions = for %AST.Fn{name: name, body: body} <- declarations, into: %{}, do: {name, body}

    Enum.flat_map(declarations, fn
      %AST.Scenario{} = scenario ->
        unused_given(scenario, functions, env) ++ unused_bindings(scenario.expect_body, scenario)

      %struct{body: body} = declaration
      when struct in [AST.Fn, AST.Handler, AST.Test, AST.Golden] ->
        unused_bindings(body, declaration)

      _ ->
        []
    end)
  end

  # `given` can also fill a store before the test, and that value has no use. But if it is
  # a Result, the test should know when that failed.
  defp unused_given(%AST.Scenario{given_vars: given} = scenario, functions, env) do
    used = for %AST.Identifier{name: name} <- AST.walk(%{scenario | capabilities: []}), do: name

    for {name, value} <- given,
        name not in used and not String.starts_with?(name, "_"),
        warning = unused_given(name, value, functions, env),
        do: warning
  end

  defp unused_given(name, value, functions, env) do
    warning = unused("binding '#{name}'", value.meta, env.file)

    cond do
      Effects.reached_through(value, functions) == [] ->
        %{warning | fix_hint: @unused_hint, fix_code: "_#{name}", fix_changes: :code}

      match?({{:result, _ok, _err}, _errors}, Analyzer.infer_type(value, env)) ->
        Assertions.add_bang(
          %{
            warning
            | message: "Nothing looks at the Result in '#{name}', which may be an Err",
              fix_hint: "Write '!' after the value, and an Err fails the test"
          },
          value,
          env
        )

      true ->
        nil
    end
  end

  defp unused_bindings(body, %kind{meta: fn_meta}) do
    file = Map.get(fn_meta, :file, "unknown")
    let_bindings = collect_let_bindings(body)
    referenced = collect_referenced_identifiers(body)

    # A name with a `_` in front is not used on purpose.
    unused =
      for %AST.Let{name: name} = binding <- let_bindings,
          name not in referenced and not String.starts_with?(name, "_"),
          do: unused_binding(binding, file)

    # In a test that is an E0053, like any other Result that nothing looks at.
    if kind in [AST.Fn, AST.Handler], do: unused ++ unused_json(body, file), else: unused
  end

  defp unused_binding(%AST.Let{name: name, value: value, meta: meta} = binding, file) do
    warning = unused("binding '#{name}'", meta, file)

    if json_call(value) do
      # No edit: `_name` would hide that nothing checks the JSON
      %{
        warning
        | fix_hint: "#{@unused_json_hint} '#{name}'",
          fix_code: "match #{name} { Ok(value) -> ... Err(reasons) -> ... }",
          fix_changes: :code
      }
    else
      span = Analyzer.span_from_meta(binding.name_meta, name)

      %{
        warning
        | fix_hint: @unused_hint,
          fix_code: "_#{name}",
          fix_changes: :code,
          span: span,
          edit_kind: if(span, do: :replace)
      }
    end
  end

  # `req.json[T]()` on a line of its own looks as if it checks the body. Only the last
  # expression of a block gives its value to something.
  defp unused_json(body, file) do
    for %AST.Block{expressions: expressions} <- AST.walk(body),
        expression <- Enum.drop(expressions, -1),
        %AST.Call{target: %{subject: %{name: name}}, meta: meta} <- [json_call(expression)],
        do: %{
          unused("result of '#{name}.json'", meta, file)
          | fix_hint: "#{@unused_json_hint} it"
        }
  end

  defp unused(what, meta, file) do
    %Error{
      code: "W0001",
      severity: :warning,
      message: "Unused #{what}",
      location: Analyzer.location_from_meta(meta, file)
    }
  end

  # The call of `json` that the value comes from, if its result is still a Result
  defp json_call(
         %AST.Call{
           target: %AST.FieldAccess{subject: %AST.Identifier{}, field: "json"},
           type_param: %AST.TypeRef{}
         } = call
       ),
       do: call

  defp json_call(%AST.Pipe{right: right}), do: json_call(right)
  defp json_call(%AST.Block{expressions: expressions}), do: json_call(List.last(expressions))
  defp json_call(%AST.Match{arms: arms}), do: Enum.find_value(arms, &json_call(&1.body))
  defp json_call(_value), do: nil

  defp collect_let_bindings(%AST.Block{expressions: exprs}) do
    Enum.flat_map(exprs, &collect_let_bindings/1)
  end

  defp collect_let_bindings(%AST.Let{value: value} = binding) do
    [binding | collect_let_bindings(value)]
  end

  defp collect_let_bindings(%AST.Match{arms: arms}) do
    Enum.flat_map(arms, fn %AST.MatchArm{body: body} ->
      collect_let_bindings(body)
    end)
  end

  defp collect_let_bindings(_), do: []

  defp collect_referenced_identifiers(%AST.Block{expressions: exprs}) do
    Enum.flat_map(exprs, &collect_referenced_identifiers/1)
  end

  defp collect_referenced_identifiers(%AST.Identifier{name: name}) do
    [name]
  end

  defp collect_referenced_identifiers(%AST.Let{value: value}) do
    collect_referenced_identifiers(value)
  end

  defp collect_referenced_identifiers(%AST.Call{target: target, args: args}) do
    collect_referenced_identifiers(target) ++
      Enum.flat_map(args, &collect_referenced_identifiers/1)
  end

  defp collect_referenced_identifiers(%AST.Assert{expr: expr}) do
    collect_referenced_identifiers(expr)
  end

  defp collect_referenced_identifiers(%AST.Idempotent{key: key}) do
    collect_referenced_identifiers(key)
  end

  defp collect_referenced_identifiers(%AST.Emit{fields: fields}) do
    Enum.flat_map(fields, fn {_key, value} -> collect_referenced_identifiers(value) end)
  end

  defp collect_referenced_identifiers(%AST.Suspend{reason: reason}) do
    collect_referenced_identifiers(reason)
  end

  defp collect_referenced_identifiers(%AST.BinaryOp{left: left, right: right}) do
    collect_referenced_identifiers(left) ++ collect_referenced_identifiers(right)
  end

  defp collect_referenced_identifiers(%AST.UnaryOp{operand: operand}) do
    collect_referenced_identifiers(operand)
  end

  defp collect_referenced_identifiers(%AST.Match{subject: subject, arms: arms}) do
    collect_referenced_identifiers(subject) ++
      Enum.flat_map(arms, fn %AST.MatchArm{guard: guard, body: body} ->
        guard_refs = if guard, do: collect_referenced_identifiers(guard), else: []
        guard_refs ++ collect_referenced_identifiers(body)
      end)
  end

  defp collect_referenced_identifiers(%AST.Pipe{left: left, right: right}) do
    collect_referenced_identifiers(left) ++ collect_referenced_identifiers(right)
  end

  defp collect_referenced_identifiers(%AST.FieldAccess{subject: subject}) do
    collect_referenced_identifiers(subject)
  end

  defp collect_referenced_identifiers(%AST.ListLit{elements: elements}) do
    Enum.flat_map(elements, &collect_referenced_identifiers/1)
  end

  defp collect_referenced_identifiers(%AST.MapLit{entries: entries}) do
    Enum.flat_map(entries, fn {_key, value} -> collect_referenced_identifiers(value) end)
  end

  defp collect_referenced_identifiers(%AST.RecordLit{fields: fields}) do
    Enum.flat_map(fields, fn {_key, value} -> collect_referenced_identifiers(value) end)
  end

  defp collect_referenced_identifiers(%AST.StringLit{segments: segments}) do
    Enum.flat_map(segments, fn
      {:interpolation, expr} -> collect_referenced_identifiers(expr)
      _ -> []
    end)
  end

  defp collect_referenced_identifiers(_), do: []

  # ------------------------------------------------------------------
  # W0002: Unused capability detection
  # ------------------------------------------------------------------

  @doc """
  W0002: warn on declared capabilities never exercised by an effect call or
  handler.
  """
  @spec check_unused_capabilities([struct()], map()) :: [Error.t()]
  def check_unused_capabilities(declarations, env) do
    used_capabilities = collect_used_capabilities(declarations)

    env.capabilities
    |> Enum.flat_map(fn %AST.Capability{kind: kind, meta: meta, span: span} ->
      # A kind Skein does not have is an error (E0044), not an unused capability
      if kind in used_capabilities or not Capabilities.known_kind?(kind) do
        []
      else
        [
          %Error{
            code: "W0002",
            severity: :warning,
            message: "Unused capability '#{kind}' — declared but never exercised",
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint: "Remove this capability declaration if it is no longer needed",
            fix_code: "",
            span: span,
            edit_kind: if(span, do: removal(span, env)),
            fix_changes: :rules
          }
        ]
      end
    end)
  end

  # A declaration that has its lines to itself goes with them. Of one that shares
  # its line only its own text goes, which an edit can do on a single line.
  defp removal(span, env) do
    cond do
      Analyzer.alone_on_its_lines?(span, env) -> :delete_line
      span.start.line == span.end.line -> :replace
      true -> nil
    end
  end

  # The capability kinds the declarations need: one per effect call anywhere in
  # them, and one per handler for its source.
  defp collect_used_capabilities(declarations) do
    effect_kinds =
      for declaration <- declarations,
          effect <- Effects.effects(declaration),
          do: effect.capability

    handler_kinds =
      for %AST.Handler{source: source} <- declarations,
          do: Analyzer.handler_required_capability(source)

    MapSet.new(effect_kinds ++ handler_kinds)
  end
end
