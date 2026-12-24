defmodule Skein.Analyzer.ToolInputs do
  @moduledoc """
  Compares what a program hands to `tool.call` with the `input` of the tool, and what an
  `implement` block gives with its `output` (E0020).

  The rules are those of a record literal (spec §3.11): no field that is not declared, none
  missing but an `Option`, and the right types. The input is data that goes to another
  module, so a few more things are right:

  - A record or the output of a tool can have more fields than the tool needs.
  - A map literal does for a record, if its fields fit. The caller may not know the type.
  - A `String` does for an `Email` or a `Url`, and the other way round. They are texts.
  - An `Option` field takes the value, or an `Option` with it.

  A `Json`, a `Map[String, V]` whose names only the running program knows, and a value whose
  type is not known go through. The runtime checks every input and output again, and what does
  not fit is a `ToolError.ValidationError`.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.AgentChecks
  alias Skein.Analyzer.Arguments
  alias Skein.Analyzer.Library
  alias Skein.Analyzer.Requests
  alias Skein.AST
  alias Skein.Error

  @typedoc """
  The `input` or the `output` of a tool, with the types and enums of the file that it is in. No
  other file sees those. So if the caller is another file (`foreign?`), a type is compared by
  what is in it, and a variant can be given by its name.
  """
  @type tool :: %{
          side: String.t(),
          fields: [AST.Field.t()],
          types: map(),
          enums: map(),
          foreign?: boolean()
        }

  @doc "The inputs of the tools that `declarations` has, by name."
  @spec declared([struct()], map(), map()) :: %{String.t() => tool()}
  def declared(declarations, types, enums) do
    for %AST.ToolDecl{name: name, input: input} <- declarations,
        into: %{},
        do: {name, side("input", input, types, enums)}
  end

  @doc "The errors for `value`, which has the type `given`, as the output of a tool."
  @spec check_output(AST.expr(), Analyzer.skein_type(), AST.ToolDecl.t(), map()) :: [Error.t()]
  def check_output(value, given, %AST.ToolDecl{name: name, output: output, meta: meta}, env),
    do: check(value, given, {name, side("output", output, env.types, env.enums)}, meta, env)

  defp side(side, fields, types, enums),
    do: %{side: side, fields: fields || [], types: types, enums: enums, foreign?: false}

  @doc "The errors for `input`, which has the type `given`, as one side of the tool `name`."
  @spec check(AST.expr(), Analyzer.skein_type(), {String.t(), tool()}, AST.meta(), map()) ::
          [Error.t()]
  def check(input, given, {name, %{fields: declared} = tool}, meta, env) do
    meta = Map.get(input, :meta) || meta
    ctx = %{tool: tool, env: env, input: input, seen: []}

    problems =
      cond do
        fields = fields(given, env) -> compare(fields, declared, [], ctx)
        names_unknown?(given) -> []
        true -> [{:not_a_map, given}]
      end

    for problem <- Enum.uniq(problems), do: error(problem, name, tool, meta, env)
  end

  @doc """
  The fields of a value: `:written` for a map literal, where each one is there because the
  program says so, and `:other` for a value that can have more than the tool needs. nil if
  they are not known. See `Skein.Analyzer.Library.alternatives/1` for what a field can be.
  """
  @spec fields(Analyzer.skein_type(), map()) ::
          {:written | :other, %{String.t() => Analyzer.skein_type()}} | nil
  def fields({:map, _, {:fields, %{} = fields}}, _env), do: {:written, fields}
  def fields({:fields, %{} = fields}, _env), do: {:other, fields}

  def fields({:user_type, "state"}, %{agent: agent} = env),
    do: {:other, declared_fields(AgentChecks.state_record(agent), env.types)}

  def fields({:user_type, name} = type, env) do
    case env.types do
      %{^name => %AST.TypeDecl{} = record} ->
        {:other, declared_fields(record, env.types)}

      _ ->
        if parameters = Requests.parameter_types(type, env), do: {:other, parameters}
    end
  end

  def fields(_type, _env), do: nil

  defp declared_fields(%AST.TypeDecl{fields: fields}, types),
    do: Map.new(fields, &{&1.name, Analyzer.resolve_type(&1.type, types)})

  defp compare({kind, given}, declared, path, ctx) do
    names = Enum.map(declared, & &1.name)

    unknown =
      for {name, _type} <- Enum.sort(given),
          kind == :written and name not in names,
          do: {:unknown, path ++ [name], names}

    wrong =
      for %AST.Field{name: name, type: type} <- declared,
          expected = Analyzer.resolve_type(type, ctx.tool.types),
          type <- given |> Map.get(name, :absent) |> Library.alternatives(),
          problem <- in_field(type, expected, path ++ [name], is_map_key(given, name), ctx),
          do: problem

    unknown ++ wrong
  end

  # A Json, a Map[String, V], the output of a tool in another file or a value of any type. Only
  # the running program knows its fields.
  defp names_unknown?(given) do
    given == :json or Arguments.whole_output?(given) or
      Library.fits?(given, {:map, :string, :dynamic})
  end

  defp in_field(:absent, {:option, _}, _path, _sometimes?, _ctx), do: []
  defp in_field(:absent, _expected, path, sometimes?, _ctx), do: [{:missing, path, sometimes?}]

  defp in_field(type, expected, path, _sometimes?, ctx),
    do: mismatches(type, expected, path, ctx)

  # What is wrong with a value of type `given` where the tool has `expected`
  defp mismatches({:option, given}, {:option, expected}, path, ctx),
    do: mismatches(given, expected, path, ctx)

  defp mismatches(given, {:option, expected}, path, ctx),
    do: mismatches(given, expected, path, ctx)

  # A type can contain itself, so two types that are being compared are not opened again
  defp mismatches(given, expected, path, ctx) do
    if {given, expected} in ctx.seen or fits?(given, expected, ctx) do
      []
    else
      ctx = %{ctx | seen: [{given, expected} | ctx.seen]}
      inside(given, expected, path, ctx) || [{:type, path, given, expected}]
    end
  end

  defp fits?(:json, _expected, _ctx), do: true

  # Two files can have different types with one name, also in a list. So those are opened.
  defp fits?(given, expected, %{tool: %{foreign?: true}})
       when is_tuple(given) and is_tuple(expected) and elem(given, 0) == elem(expected, 0),
       do: false

  defp fits?(given, expected, _ctx), do: Library.fits?(given, expected)

  # What is wrong with the parts, for two types of one kind. nil if the types as a whole say
  # it better.
  defp inside(given, {:user_type, name}, path, ctx) do
    fields = fields(given, ctx.env)

    case ctx.tool.types[name] do
      %AST.TypeDecl{fields: declared} when fields != nil ->
        if elem(fields, 0) == :written or ctx.tool.foreign?,
          do: compare(fields, declared, path, ctx)

      %AST.TypeDecl{} ->
        if names_unknown?(given), do: []

      _ ->
        nil
    end
  end

  defp inside(given, {:enum, name}, path, %{tool: %{foreign?: true}} = ctx) do
    enum = ctx.tool.enums[name]

    case wrong_variants(given, enum, written(ctx.input, path), ctx) do
      [] -> []
      wrong -> [{:enum, path, given, enum, wrong}]
    end
  end

  defp inside({:map, _, {:fields, %{} = fields}} = literal, {:map, key, value}, path, ctx) do
    if fits?(Library.key_type(literal), key, ctx) do
      for {name, one_of} <- Enum.sort(fields),
          type <- Library.alternatives(one_of),
          type != :absent,
          problem <- mismatches(type, value, path ++ [name], ctx),
          do: problem
    end
  end

  defp inside({:map, given, {:values, types}}, {:map, key, value}, path, ctx),
    do: in_parts([{given, key} | Enum.map(types, &{&1, value})], path, ctx)

  defp inside({kind, given}, {kind, expected}, path, ctx) when kind in [:list, :set],
    do: in_parts([{given, expected}], path, ctx)

  defp inside({kind, a, b}, {kind, x, y}, path, ctx) when kind in [:map, :result],
    do: in_parts([{a, x}, {b, y}], path, ctx)

  defp inside(_given, _expected, _path, _ctx), do: nil

  # "List[Int]" and "List[String]" is better than "Int" and "String"
  defp in_parts(parts, path, ctx) do
    problems =
      Enum.flat_map(parts, fn {given, expected} -> mismatches(given, expected, path, ctx) end)

    if not Enum.any?(problems, &match?({:type, ^path, _, _}, &1)), do: problems
  end

  # ------------------------------------------------------------------
  # Enums of another file
  # ------------------------------------------------------------------

  # What a value can be that is no variant of `enum`: names, or `:type` for all of its type.
  # In JSON a variant is its name if no variant of the enum has data, so then a String does.
  defp wrong_variants(:string, enum, written, _ctx) do
    names = Enum.map(enum.variants, & &1.name)

    if Enum.any?(enum.variants, &(&1.fields != [])),
      do: [:type],
      else:
        for(%AST.StringLit{segments: [{:literal, text}]} <- written, text not in names, do: text)
  end

  defp wrong_variants({:enum, name}, enum, written, ctx) do
    # One that is written out is only that variant, and not every other one of its enum
    names = Enum.map(written, &variant/1)

    for %AST.Variant{name: name, fields: fields} <- ctx.env.enums[name].variants,
        nil in names or name in names,
        not Enum.any?(enum.variants, &(&1.name == name and same_data?(fields, &1.fields, ctx))),
        do: name
  end

  defp wrong_variants(_type, _enum, _written, _ctx), do: [:type]

  # The data has an order in the compiled program, and no names
  defp same_data?(given, expected, ctx) do
    ctx = %{ctx | input: nil}

    length(given) == length(expected) and
      Enum.all?(Enum.zip(given, expected), fn {one, other} ->
        given = Analyzer.resolve_type(one.type, ctx.env.types)
        mismatches(given, Analyzer.resolve_type(other.type, ctx.tool.types), [], ctx) == []
      end)
  end

  # The expressions that are written out at a path of the input. nil stands for one that
  # is not.
  defp written(%AST.ListLit{elements: elements}, path),
    do: Enum.flat_map(elements, &written(&1, path))

  defp written(%AST.MapLit{entries: fields}, [name | path]), do: written_field(fields, name, path)

  defp written(%AST.RecordLit{fields: fields}, [name | path]),
    do: written_field(fields, name, path)

  defp written(expr, []), do: [expr]
  defp written(_expr, _path), do: [nil]

  defp written_field(fields, name, path),
    do: fields |> Map.new() |> Map.get(name) |> written(path)

  # `Low`, `Level.Low`, `Card("1")` or `Kind.Card("1")`
  defp variant(%AST.Call{target: target}), do: variant(target)
  defp variant(%AST.Identifier{name: <<c, _::binary>> = name}) when c in ?A..?Z, do: name

  defp variant(%AST.FieldAccess{subject: %AST.Identifier{}, field: <<c, _::binary>> = name})
       when c in ?A..?Z,
       do: name

  defp variant(_expr), do: nil

  # ------------------------------------------------------------------
  # Errors
  # ------------------------------------------------------------------

  defp error({:unknown, path, names}, tool, %{side: side}, meta, env) do
    similar = Analyzer.similar_name(List.last(path), names)

    %{
      new("Tool '#{tool}' #{side} has no field '#{shown(path)}'", meta, env)
      | fix_hint:
          if(similar, do: "Did you mean '#{similar}'? ", else: "") <>
            declares(tool, side, path, names)
    }
  end

  defp error({:missing, path, sometimes?}, tool, %{side: side}, meta, env) do
    name = List.last(path)
    where = if side == "input", do: "the call to '#{tool}'", else: "the result of '#{tool}'"

    %{
      new("Missing required #{side} field '#{shown(path)}' in #{where}", meta, env)
      | fix_hint:
          if(sometimes?,
            do: "One of the values that can get here has no '#{name}'. Add '#{name}: ...' to it",
            else: "Add '#{name}: ...' to the #{side}"
          ),
        fix_code: "#{name}: ...",
        fix_changes: :code
    }
  end

  defp error({:enum, path, given, enum, wrong}, tool, declared, meta, env) do
    names = Enum.map(enum.variants, & &1.name)

    {got, hint} =
      case {given, wrong} do
        {_, [:type | _]} ->
          {Analyzer.format_type(given), variant_hint(enum)}

        {:string, [text | _]} ->
          similar = Analyzer.similar_name(text, names)

          {inspect(text),
           if(similar, do: "Did you mean \"#{similar}\"?", else: variant_hint(enum))}

        {{:enum, name}, _} ->
          {shown_enum(env.enums[name], env.types),
           "Every variant has to be one of these, with the same data. This is not so for " <>
             "#{Enum.join(wrong, ", ")}. #{variant_hint(enum)}"}
      end

    message =
      "Tool '#{tool}' input field '#{shown(path)}' expects " <>
        "#{shown_enum(enum, declared.types)}, got #{got}"

    %{new(message, meta, env) | fix_hint: hint}
  end

  defp error({:type, path, given, expected}, tool, declared, meta, env) do
    message =
      "Tool '#{tool}' #{declared.side} field '#{shown(path)}' expects #{Analyzer.format_type(expected)}, " <>
        "got #{Analyzer.format_type(given)}"

    usual =
      with {:user_type, name} <- expected,
           %AST.TypeDecl{fields: fields} <- declared.types[name] do
        "A map with these fields will do: { #{listed_fields(fields, declared.types)} }"
      else
        _ -> "Provide #{Analyzer.a_type(expected)} for '#{shown(path)}'"
      end

    %{new(message, meta, env) | fix_hint: Analyzer.mismatch_hint(usual, given, expected, env)}
  end

  defp error({:not_a_map, given}, tool, %{side: side} = declared, meta, env) do
    fields = listed_fields(declared.fields, declared.types)
    verb = if side == "input", do: "Pass", else: "Return"
    usual = "#{verb} a map with these fields. An Option can be left out"

    %{
      new(
        "Tool '#{tool}' #{side} expects { #{fields} }, got #{Analyzer.format_type(given)}",
        meta,
        env
      )
      | fix_hint: Requests.whole_value_hint(given, env) || usual
    }
  end

  # Another file cannot name the enum, so this says how a program gets one of its variants
  defp variant_hint(enum) do
    if Enum.any?(enum.variants, &(&1.fields != [])),
      do: "Declare an enum with these variants in this file too, and give one of them",
      else: "Give the name of a variant as a String, such as \"#{hd(enum.variants).name}\""
  end

  defp shown_enum(%AST.EnumDecl{name: name, variants: variants}, types) do
    shown =
      Enum.map_join(variants, " ", fn
        %AST.Variant{name: name, fields: []} -> name
        %AST.Variant{name: name, fields: fields} -> "#{name}(#{listed_fields(fields, types)})"
      end)

    "#{name} { #{shown} }"
  end

  defp listed_fields(fields, types) do
    Enum.map_join(fields, ", ", fn %AST.Field{name: name, type: type} ->
      "#{name}: #{type |> Analyzer.resolve_type(types) |> Analyzer.format_type()}"
    end)
  end

  defp declares(tool, side, _path, []), do: "'#{tool}' declares no #{side} fields"

  defp declares(tool, side, [_name], names),
    do: "'#{tool}' declares #{side} fields: #{listed(names)}"

  defp declares(_tool, _side, path, names),
    do: "'#{path |> Enum.drop(-1) |> shown()}' has fields: #{listed(names)}"

  defp listed(names), do: names |> Enum.sort() |> Enum.join(", ")
  defp shown(path), do: Enum.join(path, ".")

  defp new(message, meta, env) do
    %Error{
      code: "E0020",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, env.file)
    }
  end
end
