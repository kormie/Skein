defmodule Skein.Analyzer.Project do
  @moduledoc """
  Compares the files of a project.

  They run as one program: one VM has their modules, one table has their tools, one store
  has their records, and one server answers for their routes. So two files that are both
  right can still disagree, and one of them would win without a word. The later file gets
  the error:

  - E0011: two modules with one name, two agents with one name that each have a file of
    their own, two tools with one name, and an HTTP handler that never runs, because one in
    an earlier file answers all its requests
  - E0043: a store table that holds other records in an earlier file

  One error does not depend on the order: E0020, for a `tool.call` whose input does not have
  the fields of a tool in another file. The caller gets it.

  What two files can both have is no error. All handlers of a queue, a topic or a time
  run, and the functions, types and agents of a module belong to it alone.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Capabilities
  alias Skein.Analyzer.Effects
  alias Skein.Analyzer.Names
  alias Skein.AST
  alias Skein.Error

  @typedoc "The path of a file, and the module or the agent in it"
  @type file :: {String.t(), AST.Module.t() | AST.Agent.t()}

  @doc """
  Finds what the files disagree about, in this order: modules and agents, tools, store
  tables, routes, inputs of tools. `files` are in the order in which they are loaded. They
  only have to be parsed, so there can be any mistake in them.

  `served` are the paths of the files whose routes one server answers for.
  """
  @spec check([file()], [String.t()]) :: [Error.t()]
  def check(files, served) do
    same_name = clashes(files, &[&1], &same_name?/2, &declared_twice/2)

    # All that is in such a file may be there twice, and one error is enough.
    refused = Enum.map(same_name, & &1.location.file)
    files = Enum.reject(files, fn {path, _program} -> path in refused end)
    served = Enum.filter(files, fn {path, _program} -> path in served end)

    same_name ++
      clashes(files, &tools/1, &same_name?/2, &declared_twice/2) ++
      clashes(files, &tables/1, &(&1.table == &2.table), &two_record_types/2) ++
      clashes(served, &http_handlers/1, &Names.answers_all?/2, &never_runs/2) ++
      wrong_inputs(files)
  end

  # Finds for each part of a file the first one in an earlier file that it clashes with.
  # `report` makes the error, or nil if the two are fine together after all.
  defp clashes(files, parts, clash?, report) do
    all = for {path, program} <- files, part <- parts.(program), do: {path, part}

    for {{path, part}, index} <- Enum.with_index(all),
        first =
          all
          |> Enum.take(index)
          |> Enum.find(fn {other, first} -> other != path and clash?.(first, part) end),
        error = report.(first, {path, part}),
        do: error
  end

  # ------------------------------------------------------------------
  # Modules, agents and tools
  # ------------------------------------------------------------------

  defp tools(program), do: declared(program, AST.ToolDecl)

  defp same_name?(%kind{name: name}, %kind{name: name}), do: true
  defp same_name?(_one, _other), do: false

  defp declared_twice(first, {path, part}) do
    {kind, or_else} =
      case part do
        %AST.Module{} ->
          {"module", ", or move everything into one of them and delete the other file"}

        %AST.Agent{} ->
          {"agent", ", or delete one of the two files"}

        %AST.ToolDecl{} ->
          {"tool", ". A good name starts with the module, as in 'Shop.Refund'"}
      end

    %Error{
      code: "E0011",
      severity: :error,
      message:
        "Duplicate definition: #{kind} '#{part.name}' is in #{place(first)} and again in " <>
          shown(path),
      location: Analyzer.location_from_meta(part.meta, path),
      fix_hint: "Rename one of the two #{kind}s" <> or_else
    }
  end

  # The errors of a file that are there only if the tools of the others are known
  defp wrong_inputs(files) do
    for {path, program} <- files,
        others = tools_of_others(files, path),
        calls_one_of?(program, others),
        error <- errors(program, tools: others) -- errors(program, []),
        do: error
  end

  # For a name that is there twice, the first tool counts.
  defp tools_of_others(files, path) do
    for {other, program} <- Enum.reverse(files), other != path, reduce: %{} do
      tools -> Map.merge(tools, Analyzer.tools(program))
    end
  end

  defp calls_one_of?(program, tools) do
    Enum.any?(Effects.effects(program), fn effect ->
      effect.name == "tool.call" and
        is_map_key(tools, effect.args |> List.first() |> Analyzer.extract_tool_name_from_expr())
    end)
  end

  defp errors(program, opts) do
    case Analyzer.analyze(program, opts) do
      {:error, diagnostics} -> Enum.filter(diagnostics, &(&1.severity == :error))
      _right -> []
    end
  end

  # ------------------------------------------------------------------
  # HTTP handlers
  # ------------------------------------------------------------------

  defp http_handlers(program),
    do: for(%AST.Handler{source: "http"} = handler <- declared(program, AST.Handler), do: handler)

  defp never_runs({_first_path, first_handler} = first, {path, handler}) do
    hint =
      if Names.answers_all?(handler, first_handler),
        do: "Delete one of the two handlers, or give it another path",
        else: "Give this handler another path, or put both in one file, this one first"

    %Error{
      code: "E0011",
      severity: :error,
      message:
        "Duplicate definition: '#{Names.request(handler)}' in #{shown(path)} never runs, " <>
          "because '#{Names.request(first_handler)}' in #{place(first)} answers its requests",
      location: Analyzer.location_from_meta(handler.meta, path),
      fix_hint: hint
    }
  end

  # ------------------------------------------------------------------
  # Store tables
  # ------------------------------------------------------------------

  # The tables of a file with their record types. Two types for one table in one file are
  # an error of their own, and the first one counts.
  defp tables(program) do
    types =
      for kind <- [AST.TypeDecl, AST.EnumDecl],
          declaration <- declared(program, kind),
          into: %{},
          do: {declaration.name, declaration}

    for {table, type, meta} <- Enum.uniq_by(Capabilities.store_tables(program), &elem(&1, 0)),
        %AST.TypeDecl{} = record <- [types[type]],
        do: %{table: table, record: record, types: types, meta: meta}
  end

  defp two_record_types({_first_path, first} = in_first, {path, table}) do
    case different_fields(first, table) do
      [] ->
        nil

      fields ->
        %Error{
          code: "E0043",
          severity: :error,
          message:
            "Store table \"#{table.table}\" is declared with two record types, " <>
              "'#{first.record.name}' in #{place(in_first)} and '#{table.record.name}' in " <>
              "#{shown(path)}. These fields are not the same in both: #{Enum.join(fields, ", ")}",
          location: Analyzer.location_from_meta(table.meta, path),
          fix_hint:
            "Declare the record type in the same way in both files, or give one of the tables " <>
              "another name"
        }
    end
  end

  defp different_fields(one, other) do
    [one_fields, other_fields] =
      for %{record: record} <- [one, other], do: Map.new(record.fields, &{&1.name, &1})

    for name <- one_fields |> Map.merge(other_fields) |> Map.keys() |> Enum.sort(),
        {one_field, other_field} = pair = {one_fields[name], other_fields[name]},
        key?(one_field) != key?(other_field) or not same?([pair], {one.types, other.types}, []),
        do: name
  end

  # Only for the record itself. The types in it can be the records of tables of their own.
  defp key?(nil), do: false

  defp key?(%AST.Field{annotations: annotations}),
    do: Enum.any?(annotations, &(&1.name == "primary"))

  # Do the same values fit both parts of each pair? The names of types do not count,
  # because no module sees the types of another one. A type can contain itself, so a pair
  # that has been looked at (`seen`) is not opened again.
  defp same?([], _types, _seen), do: true

  defp same?([{one, other} = pair | rest], {one_types, other_types} = types, seen) do
    {one_form, one_parts} = open(one, one_types)
    {other_form, other_parts} = open(other, other_types)

    cond do
      pair in seen -> same?(rest, types, seen)
      one_form != other_form -> false
      true -> same?(Enum.zip(one_parts, other_parts) ++ rest, types, [pair | seen])
    end
  end

  # What this says itself, and the parts in it that have to be compared too.
  defp open(%AST.TypeRef{name: name, params: params}, types) do
    case types do
      %{^name => declaration} -> open(declaration, types)
      _ -> {{name, length(params)}, params}
    end
  end

  defp open(%AST.TypeDecl{fields: fields}, _types),
    do: {{:type, length(fields)}, Enum.sort_by(fields, & &1.name)}

  defp open(%AST.EnumDecl{variants: variants}, _types),
    do: {{:enum, length(variants)}, Enum.sort_by(variants, & &1.name)}

  # The data of a variant has an order in the compiled program
  defp open(%AST.Variant{name: name, fields: fields}, _types),
    do: {{name, length(fields)}, fields}

  defp open(%AST.Field{name: name, type: type} = field, _types),
    do: {{name, limits(field)}, [type]}

  # A field that only one of the two has
  defp open(nil, _types), do: {nil, []}

  # What the annotations of a field say about its values. The others have no effect on a
  # record.
  defp limits(%AST.Field{annotations: annotations}) do
    for %AST.Annotation{name: name, value: value} <- annotations,
        name in ~w(min max one_of),
        into: %{},
        do: {name, written(value)}
  end

  # The value of an annotation without its place in the file. Nothing has checked it yet, so
  # this does not ask the generator of the schemas. What cannot be a limit is nil.
  defp written(%AST.ListLit{elements: elements}),
    do: elements |> Enum.map(&written/1) |> Enum.sort()

  defp written(%AST.StringLit{segments: segments}), do: Keyword.get_values(segments, :literal)
  defp written(%AST.UnaryOp{op: :negate, operand: operand}), do: {:minus, written(operand)}
  defp written(%number{value: value}) when number in [AST.IntLit, AST.FloatLit], do: value
  defp written(_), do: nil

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp declared(%AST.Module{declarations: declarations}, kind),
    do: Enum.filter(declarations, &is_struct(&1, kind))

  # Only an agent, with nothing that another file could have too
  defp declared(%AST.Agent{}, _kind), do: []

  defp place({path, %{meta: %{line: line}}}), do: "#{shown(path)}:#{line}"

  defp shown(path), do: Path.relative_to_cwd(path)
end
