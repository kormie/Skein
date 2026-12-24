defmodule Skein.Analyzer.Warnings do
  @moduledoc """
  Finds what a program declares and does not use, and matches that may miss a value.

  - W0001: a `let`, or a value in `given`, that nothing uses.
  - W0002: a capability that no effect and no handler needs.
  - W0004: a match in which a variant only has arms for some values of its data.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Capabilities
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.Error

  @doc """
  W0004: an arm such as `Charged(100)` covers one value of a variant only. Warns
  unless another arm covers the rest: any other value stops the program. Only called
  when no arm covers everything.
  """
  @spec value_level_warnings(String.t(), [AST.MatchArm.t()], map()) :: [Error.t()]
  def value_level_warnings(enum_name, arms, env) do
    arms
    |> Enum.filter(&match?(%AST.MatchArm{pattern: %AST.Call{target: %AST.Identifier{}}}, &1))
    |> Enum.group_by(fn %AST.MatchArm{
                          pattern: %AST.Call{target: %AST.Identifier{name: name}}
                        } ->
      Analyzer.strip_enum_prefix(name, enum_name)
    end)
    |> Enum.sort_by(fn {variant, _arms} -> variant end)
    |> Enum.flat_map(fn {variant, variant_arms} ->
      generally_covered =
        Enum.any?(variant_arms, fn %AST.MatchArm{pattern: %AST.Call{args: args}} ->
          Enum.all?(args, &binding_pattern?/1)
        end)

      literal_arm =
        Enum.find(variant_arms, fn %AST.MatchArm{pattern: %AST.Call{args: args}} ->
          Enum.any?(args, &(not binding_pattern?(&1)))
        end)

      if generally_covered or literal_arm == nil do
        []
      else
        %AST.MatchArm{
          pattern: %AST.Call{target: %AST.Identifier{name: pattern_name}, meta: pattern_meta}
        } = literal_arm

        [
          %Error{
            code: "W0004",
            severity: :warning,
            message:
              "Match on #{enum_name} covers only specific values of #{variant}: " <>
                "other #{variant}(...) values raise case_clause at runtime",
            location: Analyzer.location_from_meta(pattern_meta, env.file),
            fix_hint:
              "Add a '#{pattern_name}(...)' arm with variable bindings or a wildcard '_' arm",
            fix_code: "_ -> value",
            fix_changes: :code
          }
        ]
      end
    end)
  end

  defp binding_pattern?(%AST.Identifier{}), do: true
  defp binding_pattern?(%AST.Wildcard{}), do: true
  defp binding_pattern?(_), do: false
  # ------------------------------------------------------------------
  # W0001: Unused binding detection
  # ------------------------------------------------------------------

  @unused_hint "Remove this binding or prefix with _ to indicate it is intentionally unused"

  @doc """
  W0001: warn on `let` bindings that are never referenced (unless prefixed
  with `_`), in functions, handlers and tests, and on values in `given` that are
  not used either and have no effect of their own.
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

  # `given` can also fill a store before the test, and that value has no use.
  defp unused_given(%AST.Scenario{given_vars: given} = scenario, functions, env) do
    used = for %AST.Identifier{name: name} <- AST.walk(%{scenario | capabilities: []}), do: name

    for {name, value} <- given,
        name not in used and not String.starts_with?(name, "_"),
        Effects.reached_through(value, functions) == [],
        do: %Error{
          code: "W0001",
          severity: :warning,
          message: "Unused binding '#{name}'",
          location: Analyzer.location_from_meta(value.meta, env.file),
          fix_hint: @unused_hint,
          fix_code: "_#{name}",
          fix_changes: :code
        }
  end

  defp unused_bindings(body, %{meta: fn_meta}) do
    let_bindings = collect_let_bindings(body)
    referenced = collect_referenced_identifiers(body)

    # A name with a `_` in front is not used on purpose.
    for %AST.Let{name: name} = binding <- let_bindings,
        name not in referenced and not String.starts_with?(name, "_"),
        do: unused_binding(binding, Map.get(fn_meta, :file, "unknown"))
  end

  defp unused_binding(%AST.Let{name: name, value: value, meta: meta} = binding, file) do
    warning = %Error{
      code: "W0001",
      severity: :warning,
      message: "Unused binding '#{name}'",
      location: Analyzer.location_from_meta(meta, file)
    }

    if json_result?(value) do
      # No edit: `_name` would hide that nothing checks the JSON
      %{
        warning
        | fix_hint:
            "Nothing looks at this result, and it is an Err if the JSON does not fit the " <>
              "type. Put a '?' after the call to stop there, or match on '#{name}'",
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

  # `req.json[T]()`, `msg.json[T]()` or `llm.json[T](...)`, without a `?` or `!`
  defp json_result?(%AST.Call{
         target: %AST.FieldAccess{field: "json"},
         type_param: %AST.TypeRef{}
       }),
       do: true

  defp json_result?(_value), do: false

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
