defmodule Skein.Analyzer.Capabilities do
  @moduledoc """
  The compile-time half of the permission check (Pass 3).

  Every effect call in a module, wherever it is written, needs a declaration
  that covers it:

  - E0012: no declaration of the kind the call needs
  - E0014: the tool named in the call is not one of those declared

  It also rejects declarations that are wrong in themselves: E0015 (two tools
  with one short name), E0017 (two labels for one scoped kind) and E0043 (a
  `store.table` without a usable record type).

  Shared helpers (tool-name extraction, error-location plumbing) stay in
  `Skein.Analyzer` and are reached through its `@doc false` seams.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.Error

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
  # pass. A scenario's `implement` providers may not call any effect (E0029),
  # so asking for a capability there would be the wrong advice.
  defp checked_here(%AST.Agent{}), do: []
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

  defp check_effect(effect, env), do: check_kind_declared(effect, env)

  defp check_kind_declared(%{namespace: namespace, capability: capability, meta: meta}, env) do
    if declarations_of(capability, env) != [] do
      []
    else
      span = Analyzer.capability_insertion_span(env)

      [
        %Error{
          code: "E0012",
          severity: :error,
          message:
            "Capability '#{capability}' required but not declared. " <>
              "Effect calls to '#{namespace}' require this capability.",
          location: Analyzer.location_from_meta(meta, env.file),
          fix_hint: "Add a capability declaration to the module: capability #{capability}",
          fix_code: "capability #{capability}",
          span: span,
          edit_kind: if(span, do: :insert_line)
        }
      ]
    end
  end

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
      span = Analyzer.capability_insertion_span(env)

      [
        %Error{
          code: "E0012",
          severity: :error,
          message:
            "Capability 'store.table(\"#{table_name}\")' required but not declared. " <>
              "Store operations on '#{table_name}' require this capability.",
          location: Analyzer.location_from_meta(meta, env.file),
          fix_hint:
            "Add a capability declaration to the module: capability store.table(\"#{table_name}\")",
          fix_code: "capability store.table(\"#{table_name}\")",
          span: span,
          edit_kind: if(span, do: :insert_line)
        }
      ]
    end
  end

  # Get the short (unqualified) name of a tool, e.g. "CreateRefund" from "Stripe.CreateRefund"
  defp tool_short_name(name) do
    case String.split(name, ".") do
      [short] -> short
      parts -> List.last(parts)
    end
  end

  # Collect all declared tool names from tool.use capabilities in env
  defp collect_declared_tool_names(env) do
    "tool.use"
    |> declarations_of(env)
    |> Enum.flat_map(fn %AST.Capability{params: params} ->
      params
      |> Enum.map(&Analyzer.extract_tool_name_from_param/1)
      |> Enum.reject(&is_nil/1)
    end)
  end

  # Check that a tool.call/tool.schema references a tool declared in capability tool.use params
  defp check_tool_capability(tool_name, meta, env) do
    declared_names = collect_declared_tool_names(env)

    span = Analyzer.capability_insertion_span(env)

    cond do
      # As for every other kind, a declaration that names nothing allows any
      Enum.any?(declarations_of("tool.use", env), &(&1.params == [])) ->
        []

      declared_names == [] ->
        # No tool.use capability at all — produce E0012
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
            edit_kind: if(span, do: :insert_line)
          }
        ]

      tool_name in declared_names ->
        # Exact match found
        []

      true ->
        # Has tool.use but this specific tool is not listed — E0014
        [
          %Error{
            code: "E0014",
            severity: :error,
            message:
              "Tool '#{tool_name}' is not declared in any capability tool.use. " <>
                "Declared tools: #{Enum.join(declared_names, ", ")}.",
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint:
              "Add '#{tool_name}' to your capability declaration: capability tool.use(#{tool_name})",
            fix_code: "capability tool.use(#{tool_name})",
            span: span,
            edit_kind: if(span, do: :insert_line)
          }
        ]
    end
  end

  # Check that no two tool.use params produce the same short name
  defp check_duplicate_tool_short_names(env) do
    declared_names = collect_declared_tool_names(env)

    # Group by short name and find duplicates
    declared_names
    |> Enum.group_by(&tool_short_name/1)
    |> Enum.flat_map(fn {short_name, full_names} ->
      if length(full_names) > 1 do
        # Find a capability meta to attach the error to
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
            fix_code: nil
          }
        ]
      else
        []
      end
    end)
  end

  # Scoped (single-label) capability kinds: the parameter names a scope
  # label — a memory namespace, event stream, process pool, or timer group
  # — that the compiler threads into every generated runtime call (spec
  # §3.2). Two declarations of the same kind in one scope would make that
  # label ambiguous, so each module or agent may declare at most one.
  @scoped_capability_kinds ["memory.kv", "event.log", "process.spawn", "timer"]

  # Typed store tables (C5/#255, E0043): every `capability store.table(...)`
  # must name BOTH the table and its record type — a declared `type` with
  # exactly one `@primary` field (the get/delete key). Checked per scope's
  # own declarations (nested agents check their own).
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
                  nil,
                  meta,
                  env
                )
              ]
            end

          _ ->
            [
              store_table_error(
                "Record type '#{type_name}' for store table \"#{table}\" is not a declared type",
                "Declare the record type this table stores",
                "type #{type_name} { id: Uuid @primary }",
                meta,
                env
              )
            ]
        end

      [%AST.StringLit{segments: [literal: table]} | _] ->
        [
          store_table_error(
            "capability store.table(\"#{table}\") must also name the table's record type (store tables are typed)",
            "Add the record type: capability store.table(\"#{table}\", RecordType)",
            "capability store.table(\"#{table}\", RecordType)",
            meta,
            env
          )
        ]

      _ ->
        [
          store_table_error(
            "capability store.table requires a table name string and a record type",
            "Declare as: capability store.table(\"table_name\", RecordType)",
            "capability store.table(\"table_name\", RecordType)",
            meta,
            env
          )
        ]
    end
  end

  defp store_table_error(message, fix_hint, fix_code, meta, env) do
    %Error{
      code: "E0043",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: fix_hint,
      fix_code: fix_code
    }
  end

  defp check_duplicate_scoped_capabilities(env) do
    # A nested agent's env merges the enclosing module's capabilities;
    # only the scope's own declarations count toward the duplicate rule
    # (the agent's label overrides the module's for calls inside it).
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
            fix_code: nil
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
