defmodule Skein.Analyzer.Annotations do
  @moduledoc """
  Checks the annotations on the fields of a type and of a tool, and on the data of a
  variant (E0025, spec section 4.2).

  A value that an annotation cannot use is an error, and so are two annotations of one
  field that do not agree. So the code generator can take every value as it is
  (`Skein.CodeGen.SchemaGen.annotation_value/1`).
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.CodeGen.SchemaGen
  alias Skein.CodeGen.TextFormat
  alias Skein.Error

  @names ~w(min max one_of default primary unique description)

  # These are for a store table, and have no value.
  @store_names ~w(primary unique)

  # What a value of each type is, and one as JSON has it, for a hint
  @forms %{
    int: {"a whole number", "1"},
    float: {"a number", "0.5"},
    string: {"a text", ~s("text")},
    texts: {"a list of at least one text, and of no text twice", ~s(["a", "b"])},
    bool: {"true or false", "true"},
    json: {"any JSON", "1"},
    uuid: {"a uuid", ~s("6ba7b810-9dad-41d1-80b4-00c04fd430c8")},
    instant: {"a date and a time with a time zone", ~s("2026-01-31T09:00:00Z")},
    duration: {"a length of time in whole seconds, without months or years", ~s("PT30S")},
    email: {"an email address", ~s("ada@example.com")},
    url: {"a full URL", ~s("https://example.com")}
  }

  @doc "Checks the annotations of fields. `owner` is what the fields belong to."
  @spec check([AST.Field.t()], :type | :tool | :variant, map()) :: [Error.t()]
  def check(fields, owner, env) do
    Enum.flat_map(fields, fn %AST.Field{type: type, annotations: annotations} ->
      type = Analyzer.resolve_type(type, env.types)

      with [] <- Enum.flat_map(annotations, &annotation_errors(&1, type, owner, env)),
           do: disagreements(annotations, env)
    end)
  end

  defp annotation_errors(%AST.Annotation{name: name} = annotation, type, owner, env) do
    cond do
      name not in @names ->
        [unknown_error(annotation, env)]

      name in @store_names and owner != :type ->
        place = if owner == :tool, do: "a field of a tool", else: "the data of a variant"
        hint = "Delete it. It is for the fields of a type that a store table keeps"
        [error(annotation, "'@#{name}' has no effect on #{place}", hint, env)]

      name in @store_names and annotation.value != nil ->
        fix = [fix_code: "@#{name}", fix_changes: :code]
        [error(annotation, "'@#{name}' takes no value", "Write '@#{name}'", env, fix)]

      name in @store_names or not known?(type, env) ->
        []

      name in ["min", "max"] and type not in [:int, :float] ->
        [wrong_field_type(annotation, type, "Int or Float", env)]

      name == "one_of" and type != :string ->
        [wrong_field_type(annotation, type, "String", env)]

      true ->
        value_errors(annotation, type, env)
    end
  end

  # A type that has an error of its own, or has such a type in it, needs no other
  defp known?({:user_type, name}, env), do: is_map_key(env.types, name)
  defp known?({:enum, _name}, _env), do: true

  defp known?(type, env) when is_tuple(type),
    do: type |> Tuple.to_list() |> tl() |> Enum.all?(&known?(&1, env))

  defp known?(type, _env), do: type != :dynamic

  defp unknown_error(%AST.Annotation{name: name, meta: meta} = annotation, env) do
    message = "There is no annotation '@#{name}'"

    case Analyzer.similar_name(name, @names) do
      nil ->
        hint = "The annotations are " <> Enum.map_join(@names, ", ", &"@#{&1}")
        error(annotation, message, hint, env)

      suggestion ->
        error(annotation, message, "Did you mean '@#{suggestion}'?", env,
          fix_code: suggestion,
          span: Analyzer.span_from_meta(meta, name),
          edit_kind: :replace,
          fix_changes: :code
        )
    end
  end

  defp wrong_field_type(%AST.Annotation{name: name} = annotation, type, listed, env) do
    message =
      "Annotation @#{name} can only be applied to #{listed}, got #{Analyzer.format_type(type)}"

    hint = "Change the field type to #{listed}, or remove @#{name}"
    fix = [fix_code: listed |> String.split() |> hd(), fix_changes: :code]
    error(annotation, message, hint, env, fix)
  end

  # ------------------------------------------------------------------
  # Values
  # ------------------------------------------------------------------

  defp value_errors(%AST.Annotation{name: name, value: value} = annotation, type, env) do
    type = value_type(name, type)

    with {:ok, json} <- SchemaGen.annotation_value(value), true <- fits?(json, type, env) do
      []
    else
      _not_one -> [value_error(annotation, type, form(type, value, env), env)]
    end
  end

  # What the value of an annotation has to be, for a field of this type
  defp value_type("one_of", _type), do: :texts
  defp value_type("description", _type), do: :string
  defp value_type(name, {:option, type}), do: value_type(name, type)
  defp value_type(_name, type), do: type

  defp value_error(%AST.Annotation{name: name} = annotation, type, {_what, nil}, env) do
    error(
      annotation,
      "A field of type #{Analyzer.format_type(type)} cannot have a '@#{name}'",
      "Delete it. A '@#{name}' is a number, a text, true or false, or a list or map of these",
      env
    )
  end

  defp value_error(%AST.Annotation{name: name, value: value} = annotation, type, form, env) do
    {what, example} = form
    right = "@#{name}(#{example})"

    needs =
      if type == :texts,
        do: "a list of different texts",
        else: "a value of type #{Analyzer.format_type(type)}"

    hint =
      case SchemaGen.annotation_value(value) do
        :error when value != nil ->
          "Write the value out as in JSON, such as '#{right}'. It cannot be a name, a " <>
            "calculation or a text with '${...}'"

        {:ok, number} when type == :int and is_float(number) ->
          "Such a value is #{what}, as in '#{right}'. A number with a decimal point needs a Float"

        _ ->
          "Such a value is #{what}, as in '#{right}'"
      end

    # `Stage.Packed` can only mean "Packed"
    fix =
      if example == inspect(last_name(value)),
        do: [fix_code: right, fix_changes: :code],
        else: []

    error(annotation, "'@#{name}' needs #{needs}", hint, env, fix)
  end

  # Whether a program would accept this JSON for the type
  defp fits?(value, :int, _env), do: is_integer(value)
  # As in JSON, a whole number is a number
  defp fits?(value, :float, _env), do: is_number(value)
  defp fits?(value, :string, _env), do: is_binary(value)
  defp fits?(value, :bool, _env), do: is_boolean(value)
  defp fits?(_value, :json, _env), do: true
  defp fits?(value, :texts, env), do: value != [] and fits?(value, {:set, :string}, env)
  defp fits?(value, {:option, type}, env), do: fits?(value, type, env)

  defp fits?(value, {:list, item}, env),
    do: is_list(value) and Enum.all?(value, &fits?(&1, item, env))

  defp fits?(value, {:set, item}, env),
    do: fits?(value, {:list, item}, env) and Enum.uniq(value) == value

  defp fits?(value, {:map, key, item}, env) do
    is_map(value) and
      Enum.all?(value, fn {name, entry} -> fits?(name, key, env) and fits?(entry, item, env) end)
  end

  defp fits?(value, {:enum, name}, env), do: value in names_without_data(name, env)
  defp fits?(_value, {:user_type, _}, _env), do: false
  defp fits?(_value, {:result, _, _}, _env), do: false

  # The other types are a text of their own format
  defp fits?(value, type, _env) do
    %{"format" => format} = SchemaGen.inferred_to_schema(type, %{})
    is_binary(value) and TextFormat.valid?(value, format)
  end

  # What a value of this type is, and one as JSON has it. That one is nil if no annotation
  # can hold it.
  defp form({:option, type}, value, env), do: form(type, value, env)

  defp form({holder, item}, value, env) when holder in [:list, :set] do
    {what, example} = form(item, value, env)
    list = if holder == :set, do: "a list without repeats", else: "a list"
    {"#{list} in which each value is #{what}", "[#{example}]"}
  end

  defp form({:map, key, item}, value, env) do
    [{from, _}, {to, _}] = Enum.map([key, item], &form(&1, value, env))
    {"a map from #{from} to #{to}", "{}"}
  end

  defp form({:enum, enum} = type, value, env) do
    case names_without_data(enum, env) do
      [] ->
        not_in_an_annotation(type)

      [first | _] = names ->
        name = Enum.find(names, first, &(&1 == last_name(value)))
        {"one of #{Enum.map_join(names, ", ", &inspect/1)}", inspect(name)}
    end
  end

  defp form(type, _value, _env), do: @forms[type] || not_in_an_annotation(type)

  defp not_in_an_annotation(type),
    do: {"one of type #{Analyzer.format_type(type)}, which an annotation cannot hold", nil}

  # The variants of an enum are texts in JSON if none of them has data.
  defp names_without_data(enum, env) do
    variants = env.enums[enum].variants
    if Enum.all?(variants, &(&1.fields == [])), do: Enum.map(variants, & &1.name), else: []
  end

  defp last_name(%AST.FieldAccess{field: name}), do: name
  defp last_name(%AST.Identifier{name: name}), do: name
  defp last_name(_value), do: nil

  # ------------------------------------------------------------------
  # Two annotations of one field
  # ------------------------------------------------------------------

  defp disagreements(annotations, env) do
    values =
      for %AST.Annotation{name: name, value: value} = annotation <- annotations,
          {:ok, json} <- [SchemaGen.annotation_value(value)],
          into: %{},
          do: {name, {annotation, json}}

    for {limit_name, name, where} <- [
          {"min", "max", "below"},
          {"min", "default", "below"},
          {"max", "default", "above"},
          {"one_of", "default", "not in"}
        ],
        %{^limit_name => {_, limit}, ^name => {annotation, value}} <- [values],
        not allows?(limit_name, limit, value) do
      message = "'@#{name}' is #{where} '@#{limit_name}'"
      error(annotation, message, "Change one of the two", env)
    end
  end

  defp allows?("min", limit, value), do: value >= limit
  defp allows?("max", limit, value), do: value <= limit
  defp allows?("one_of", texts, value), do: value in texts

  defp error(%AST.Annotation{meta: meta}, message, hint, env, fix \\ []) do
    struct!(
      %Error{
        code: "E0025",
        severity: :error,
        message: message,
        location: Analyzer.location_from_meta(meta, env.file),
        fix_hint: hint
      },
      fix
    )
  end
end
