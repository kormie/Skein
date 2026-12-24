defmodule Skein.Analyzer.ToolInputs do
  @moduledoc """
  Compares what a program hands to `tool.call` with the `input` of the tool (E0020).

  The rules are those of a record literal (spec §3.11): no field that is not declared, none
  missing but an `Option`, and the right types. The input is data that goes to another
  module, so a few more things are right:

  - A record or the output of a tool can have more fields than the tool needs.
  - A map literal does for a record, if its fields fit. The caller may not know the type.
  - A `String` does for an `Email` or a `Url`, because no function makes one of those.
  - An `Option` field takes the value, or an `Option` with it.

  A `Json`, and a value whose type is not known, goes through. The runtime checks every input again, and
  what does not fit is a `ToolError.ValidationError`.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.AgentChecks
  alias Skein.Analyzer.Library
  alias Skein.Analyzer.Requests
  alias Skein.AST
  alias Skein.Error

  @typedoc """
  A tool, with the types of the file that it is in. No other file sees those. So if the
  caller is another file (`foreign?`), a type is compared by what is in it, and a variant can
  be given by its name.
  """
  @type tool :: %{fields: [AST.Field.t()], types: map(), foreign?: boolean()}

  @doc "The tools that `declarations` has, by name."
  @spec declared([struct()], map()) :: %{String.t() => tool()}
  def declared(declarations, types) do
    for %AST.ToolDecl{name: name, input: input} <- declarations,
        into: %{},
        do: {name, %{fields: input || [], types: types, foreign?: false}}
  end

  @doc "The errors for a value of type `given` as the input of the tool `name`."
  @spec check(Analyzer.skein_type(), {String.t(), tool()}, AST.meta(), map()) :: [Error.t()]
  def check(given, {name, %{fields: declared} = tool}, meta, env) do
    ctx = %{tool: tool, env: env, seen: []}

    problems =
      cond do
        fields = fields(given, env) -> compare(fields, declared, [], ctx)
        fits?(given, {:map, :string, :dynamic}, ctx) -> []
        true -> [{:not_a_map, given}]
      end

    for problem <- problems, do: error(problem, name, tool, meta, env)
  end

  @doc """
  The fields of a value: `:written` for a map literal, where each one is there because the
  program says so, and `:other` for a value that can have more than the tool needs. nil if
  they are not known.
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
      Enum.flat_map(declared, fn %AST.Field{name: name, type: type} ->
        expected = Analyzer.resolve_type(type, ctx.tool.types)

        case {given, expected} do
          {%{^name => type}, _} -> mismatches(type, expected, path ++ [name], ctx)
          {_, {:option, _}} -> []
          _ -> [{:missing, path ++ [name]}]
        end
      end)

    unknown ++ wrong
  end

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
  defp fits?(:string, expected, _ctx) when expected in [:email, :url], do: true
  defp fits?(:string, {:enum, _name}, %{tool: %{foreign?: true}}), do: true
  defp fits?({:enum, _one}, {:enum, _other}, %{tool: %{foreign?: true}}), do: true
  # Two types that have one name
  defp fits?({:user_type, _}, {:user_type, _}, %{tool: %{foreign?: true}}), do: false
  defp fits?(given, expected, _ctx), do: Analyzer.types_compatible?(given, expected)

  # What is wrong with the parts, for two types of one kind. nil if the types as a whole say
  # it better.
  defp inside(given, {:user_type, name}, path, ctx) do
    with %AST.TypeDecl{fields: declared} <- ctx.tool.types[name],
         {kind, _} = fields when kind == :written or ctx.tool.foreign? <- fields(given, ctx.env) do
      compare(fields, declared, path, ctx)
    else
      _ -> nil
    end
  end

  defp inside({:map, _, {:fields, %{} = fields}} = literal, {:map, key, value}, path, ctx) do
    if fits?(Library.key_type(literal), key, ctx) do
      Enum.flat_map(Enum.sort(fields), fn {name, type} ->
        mismatches(type, value, path ++ [name], ctx)
      end)
    end
  end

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
  # Errors
  # ------------------------------------------------------------------

  defp error({:unknown, path, names}, tool, _declared, meta, env) do
    similar = Analyzer.similar_name(List.last(path), names)

    %{
      new("Tool '#{tool}' input has no field '#{shown(path)}'", meta, env)
      | fix_hint:
          if(similar, do: "Did you mean '#{similar}'? ", else: "") <> declares(tool, path, names)
    }
  end

  defp error({:missing, path}, tool, _declared, meta, env) do
    name = List.last(path)

    %{
      new("Missing required input field '#{shown(path)}' in the call to '#{tool}'", meta, env)
      | fix_hint: "Add '#{name}: ...' to the input",
        fix_code: "#{name}: ...",
        fix_changes: :code
    }
  end

  defp error({:type, path, given, expected}, tool, _declared, meta, env) do
    message =
      "Tool '#{tool}' input field '#{shown(path)}' expects #{Analyzer.format_type(expected)}, " <>
        "got #{Analyzer.format_type(given)}"

    usual = "Provide a #{Analyzer.format_type(expected)} for '#{shown(path)}'"
    %{new(message, meta, env) | fix_hint: Analyzer.mismatch_hint(usual, given, expected, env)}
  end

  defp error({:not_a_map, given}, tool, %{fields: fields, types: types}, meta, env) do
    fields =
      Enum.map_join(fields, ", ", fn %AST.Field{name: name, type: type} ->
        "#{name}: #{type |> Analyzer.resolve_type(types) |> Analyzer.format_type()}"
      end)

    usual = "Pass a map with these fields. An Option can be left out"

    %{
      new(
        "Tool '#{tool}' input expects { #{fields} }, got #{Analyzer.format_type(given)}",
        meta,
        env
      )
      | fix_hint: Requests.whole_value_hint(given, env) || usual
    }
  end

  defp declares(tool, _path, []), do: "'#{tool}' declares no input fields"
  defp declares(tool, [_name], names), do: "'#{tool}' declares input fields: #{listed(names)}"

  defp declares(_tool, path, names),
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
