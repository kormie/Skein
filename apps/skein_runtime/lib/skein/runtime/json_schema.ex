defmodule Skein.Runtime.JsonSchema do
  @moduledoc """
  Reads and writes JSON for Skein values, by walking a derived schema.

  Inside a program a value and its JSON form differ in a few places. This
  module is the only one that converts between them, so every boundary
  (`req.json[T]`, `llm.json[T]`, `respond.json`, request bodies, tool input and
  output, stored records, event payloads) follows one rule: the JSON form is
  exactly what the schema derived by `Skein.CodeGen.SchemaGen` describes.

  | In a program | As JSON |
  |---|---|
  | record, `%{name: "Ada"}` | object, `{"name": "Ada"}` |
  | `JsonError`, a `Skein.Runtime.ValidationError` | object, `{"message": "...", "violations": [...]}` |
  | `None` in a record field | the field is absent |
  | `None` in a list or map | `null` |
  | `Some(v)` | `v` |
  | variant of an enum with no data, `:active` | its name, `"Active"` |
  | variant of an enum with data, `{:shipped, "1Z"}` | `{"type": "Shipped", "code": "1Z"}` |
  | `Ok(v)` / `Err(e)` | `{"type": "Ok", "value": v}` / `{"type": "Err", "error": e}` |
  | `Set` | array |
  | `Map` | object. A key is the text that its value has: `1` is `"1"` |
  | `Duration` | ISO 8601 text, `"PT30S"` |
  | `Float`, `5.0` | number, `5.0`, and `5` is read as the same |
  | `Uuid` | text. It is read in lower case |
  | `Instant` | ISO 8601 text. One with an offset is read as UTC |

  Inside a program a `Duration` is a number of seconds. Where its type is not
  known, nothing tells it apart from an `Int`, and it is written as that number.

  A field that the type does not have is no error, and it is left out. A `Map`, a
  `Json` and a value of unknown type have no declared fields, so they keep everything.

  Three functions do the work:

    * `decode/2` turns parsed JSON into a program value.
    * `encode/2` turns a program value into data that is ready for a JSON
      encoder.
    * `conform/2` checks a value that is already inside the program, such as
      the output of a tool, and fills in what is missing. Parts of it may still
      be in JSON form, because a tool may pass on fields of a response body.
  """

  defmodule EncodeError do
    @moduledoc "Raised when a value has no JSON form, or more than one."
    defexception [:message]

    @type t :: %__MODULE__{message: String.t()}
  end

  alias Skein.CodeGen.SchemaGen
  alias Skein.CodeGen.TextFormat
  alias Skein.Runtime.Stdlib.Instant
  alias Skein.Runtime.Stdlib.Uuid
  alias Skein.Runtime.Tool
  alias Skein.Runtime.ValidationError

  @type schema :: map()

  # The enums that every program has, by name: `Result`, and the errors of
  # Skein's own effects.
  @result SchemaGen.enum_schemas([SchemaGen.result_decl()])
  @effect_errors Skein.Analyzer.builtin_enum_decls() |> Map.values() |> SchemaGen.enum_schemas()

  # The largest number that a Float can hold. An integer beyond it cannot be converted.
  @largest_float 1.7976931348623157e308

  # ------------------------------------------------------------------
  # Entry points
  # ------------------------------------------------------------------

  @doc """
  Checks `value` against `schema`.

  Returns `:ok` or `{:error, violations}`, where each violation is a sentence
  that starts with the path of the field (`"address.city: expected string"`).
  An empty schema allows anything (the `Json` type). A value may be in JSON
  form or in program form.
  """
  @spec validate(term(), schema()) :: :ok | {:error, [String.t()]}
  def validate(value, schema), do: check(value, schema, reading(schema, :program))

  @doc "Turns parsed JSON into the program value that `schema` describes."
  @spec decode(term(), schema()) :: {:ok, term()} | {:error, [String.t()]}
  def decode(json, schema), do: read(json, schema, reading(schema, :json))

  @doc "Checks a value from inside the program and completes it. See the module doc."
  @spec conform(term(), schema()) :: {:ok, term()} | {:error, [String.t()]}
  def conform(value, schema), do: read(value, schema, reading(schema, :program))

  @doc """
  Turns a program value into its JSON form.

  `schema` is what the compiler knew about the type of the value. It may be
  empty, or have parts that are. There the value itself is all there is to go
  by, and a variant is looked up in the enums of every Skein module that is
  loaded (`__enums__/0`). It can only have come from one of those.

  Raises `EncodeError` if the variant is in several enums that write it
  differently, or if the value has no JSON form at all. Sending the wrong JSON
  would be worse, since nobody would notice.
  """
  @spec encode(term(), schema()) :: term()
  def encode(value, schema \\ %{}), do: write_all(value, schema, true)

  @doc """
  The text of a request body: a string as it is, and anything else as JSON.

  Returns the `EncodeError` rather than raising it, because the caller has an
  error of its own to report it with.
  """
  @spec encode_body(term(), schema()) :: String.t() | EncodeError.t()
  def encode_body(value, schema \\ %{})
  def encode_body(text, _schema) when is_binary(text), do: text

  def encode_body(value, schema) do
    value |> encode(schema) |> Jason.encode!()
  rescue
    error in EncodeError ->
      error

    # Text that is not valid UTF-8.
    error in Jason.EncodeError ->
      %EncodeError{message: "Cannot write the body as JSON: #{Exception.message(error)}."}
  end

  @doc """
  Like `encode/2`, for logs and traces. Never raises: a part that cannot be
  written becomes a text description of it, because recording what a program
  did must not stop the program.
  """
  @spec encode_for_log(term(), schema()) :: term()
  def encode_for_log(value, schema \\ %{}), do: write_all(value, schema, false)

  @doc "The schema of an error type of Skein's own effects, such as `LlmError`."
  @spec effect_error(String.t()) :: schema()
  def effect_error(name), do: Map.fetch!(@effect_errors, name)

  @doc """
  The schema without the `x-skein-` markers, for a reader outside Skein.
  """
  @spec standard(term()) :: term()
  def standard(%{} = schema) do
    for {keyword, value} <- schema,
        not String.starts_with?(keyword, "x-skein-"),
        into: %{},
        do: {keyword, standard(value)}
  end

  def standard(list) when is_list(list), do: Enum.map(list, &standard/1)
  def standard(value), do: value

  defp reading(schema, from), do: %{defs: defs(schema), from: from}
  defp defs(schema), do: Map.get(schema, "$defs", %{})

  defp check(value, schema, ctx) do
    case violations(value, schema, nil, ctx) do
      [] -> :ok
      violations -> {:error, violations}
    end
  end

  defp read(value, schema, ctx) do
    with :ok <- check(value, schema, ctx), do: {:ok, convert(value, schema, ctx)}
  end

  # ------------------------------------------------------------------
  # Checking
  # ------------------------------------------------------------------

  defp violations(_value, schema, _path, _ctx) when map_size(schema) == 0, do: []

  defp violations(value, %{"$ref" => _} = schema, path, ctx),
    do: violations(value, resolve(schema, ctx), path, ctx)

  # An Option that is already inside the program is tagged.
  defp violations(:none, %{"x-skein-optional" => true}, _path, _ctx), do: []

  defp violations({:some, inner}, %{"x-skein-optional" => true} = schema, path, ctx),
    do: violations(inner, required(schema), path, ctx)

  # `T or null`, for an Option in a list or a map.
  defp violations(nil, %{"anyOf" => [_, %{"type" => "null"}]}, _path, _ctx), do: []

  defp violations(value, %{"anyOf" => [inner, %{"type" => "null"}]}, path, ctx),
    do: violations(value, inner, path, ctx)

  defp violations(value, %{"x-skein-variants" => _} = schema, path, ctx) do
    case variant(value, schema) do
      {:ok, _name, nil} -> []
      {:ok, name, fields} -> violations(fields, branch(schema, name), path, ctx)
      {:error, message} -> [at(path, message)]
    end
  end

  defp violations(value, %{"oneOf" => branches}, path, ctx) when is_list(branches) do
    if Enum.any?(branches, &(violations(value, &1, path, ctx) == [])) do
      []
    else
      [at(path, "matches no oneOf branch")]
    end
  end

  defp violations(%MapSet{} = set, %{"type" => "array"} = schema, path, ctx),
    do: violations(MapSet.to_list(set), schema, path, ctx)

  defp violations(%ValidationError{} = error, %{"type" => "object"} = schema, path, ctx),
    do: violations(ValidationError.record(error), schema, path, ctx)

  defp violations(value, %{"type" => "object"} = schema, path, ctx)
       when is_map(value) and not is_struct(value) do
    properties = Map.get(schema, "properties", %{})

    required =
      schema
      |> Map.get("required", [])
      |> Enum.reject(&match?({:ok, _}, fetch_field(value, &1)))
      |> Enum.map(&at(path, "required field '#{&1}' is missing"))

    property_violations =
      Enum.flat_map(properties, fn {field, field_schema} ->
        case fetch_field(value, field) do
          :error -> []
          {:ok, sub_value} -> violations(sub_value, field_schema, join(path, field), ctx)
        end
      end)

    required ++ property_violations ++ entry_violations(value, schema, path, ctx)
  end

  defp violations(_value, %{"type" => "object"}, path, _ctx), do: [at(path, "expected object")]

  defp violations(value, %{"type" => "array"} = schema, path, ctx) when is_list(value) do
    items_schema = Map.get(schema, "items", %{})

    element_violations =
      value
      |> Enum.with_index()
      |> Enum.flat_map(fn {element, index} ->
        violations(element, items_schema, "#{path || "value"}[#{index}]", ctx)
      end)

    unique_violations =
      if Map.get(schema, "uniqueItems", false) and length(Enum.uniq(value)) != length(value) do
        [at(path, "items must be unique")]
      else
        []
      end

    element_violations ++ unique_violations
  end

  defp violations(_value, %{"type" => "array"}, path, _ctx), do: [at(path, "expected array")]

  # Inside a program a Duration is a number of seconds.
  defp violations(value, %{"format" => "duration"}, _path, %{from: :program})
       when is_integer(value),
       do: []

  defp violations(value, %{"type" => type} = schema, path, _ctx) do
    case scalar_type_violation(value, type, path) do
      [] -> constraint_violations(value, schema, path)
      type_violation -> type_violation
    end
  end

  # No "type" (e.g. a bare "const" property or unconstrained schema).
  defp violations(value, %{} = schema, path, _ctx) do
    constraint_violations(value, schema, path)
  end

  # Map[K, V]: every value, and every key unless K is a String.
  defp entry_violations(value, %{"additionalProperties" => %{} = sub} = schema, path, ctx) do
    names = Map.get(schema, "propertyNames", %{})

    in_values =
      Enum.flat_map(value, fn {key, sub_value} ->
        violations(sub_value, sub, join(path, key), ctx)
      end)

    Enum.map(key_violations(Map.keys(value), names, ctx), &at(path, &1)) ++ in_values
  end

  defp entry_violations(_value, _schema, _path, _ctx), do: []

  defp key_violations(_keys, names, _ctx) when map_size(names) == 0, do: []

  defp key_violations(keys, names, ctx) do
    wrong =
      for key <- keys,
          message <- key_violation(key, names, ctx),
          do: "key #{inspect(key)}: #{message}"

    # "PT1M" and "PT60S" are one Duration, and a map can have only one value for it
    if wrong == [] do
      for {_key, [one, other | _]} <- Enum.group_by(keys, &read_key(&1, names, ctx)),
          do: "two keys are the same: #{inspect(one)} and #{inspect(other)}"
    else
      wrong
    end
  end

  defp key_violation(key, %{"x-skein-key" => type}, _ctx),
    do: if(key_of_type(key, type) == :error, do: ["expected #{type}"], else: [])

  defp key_violation(key, names, ctx), do: violations(key, names, nil, ctx)

  # Inside a program a key can be a value already
  defp key_of_type(key, "integer") when is_integer(key), do: {:ok, key}
  defp key_of_type(key, "boolean") when is_boolean(key), do: {:ok, key}
  defp key_of_type("true", "boolean"), do: {:ok, true}
  defp key_of_type("false", "boolean"), do: {:ok, false}

  # One text for each number, as the `pattern` in the schema says: no "01" and no "+1"
  defp key_of_type(key, "integer") when is_binary(key) do
    case Integer.parse(key) do
      {number, ""} -> if Integer.to_string(number) == key, do: {:ok, number}, else: :error
      _ -> :error
    end
  end

  defp key_of_type(_key, _type), do: :error

  # The key that a program finds (the text has been checked)
  defp read_key(key, names, _ctx) when map_size(names) == 0, do: key_name(key)

  defp read_key(key, %{"x-skein-key" => type}, _ctx) do
    {:ok, key} = key_of_type(key, type)
    key
  end

  defp read_key(key, names, ctx), do: convert(key, names, ctx)

  defp scalar_type_violation(value, "string", _path) when is_binary(value), do: []
  defp scalar_type_violation(_value, "string", path), do: [at(path, "expected string")]
  defp scalar_type_violation(value, "integer", _path) when is_integer(value), do: []
  defp scalar_type_violation(_value, "integer", path), do: [at(path, "expected integer")]

  defp scalar_type_violation(value, "number", path) when is_number(value),
    do: if(abs(value) <= @largest_float, do: [], else: [at(path, "out of range for a Float")])

  defp scalar_type_violation(_value, "number", path), do: [at(path, "expected number")]
  defp scalar_type_violation(value, "boolean", _path) when is_boolean(value), do: []
  defp scalar_type_violation(_value, "boolean", path), do: [at(path, "expected boolean")]
  defp scalar_type_violation(_value, _other, _path), do: []

  defp constraint_violations(value, schema, path) do
    Enum.flat_map(schema, fn
      {"enum", allowed} when is_list(allowed) ->
        if value in allowed,
          do: [],
          else: [at(path, "must be one of #{Enum.map_join(allowed, ", ", &inspect/1)}")]

      {"const", expected} ->
        if value == expected, do: [], else: [at(path, "must equal #{inspect(expected)}")]

      {"minimum", min} when is_number(value) ->
        if value >= min, do: [], else: [at(path, "must be >= #{min}")]

      {"maximum", max} when is_number(value) ->
        if value <= max, do: [], else: [at(path, "must be <= #{max}")]

      {"format", format} when is_binary(value) ->
        format_violation(value, format, path)

      _ ->
        []
    end)
  end

  defp format_violation(value, format, path) do
    if TextFormat.valid?(value, format), do: [], else: [at(path, expected_text(format))]
  end

  defp expected_text("uuid"), do: "expected a uuid"
  defp expected_text("date-time"), do: "expected a date-time (ISO 8601)"
  defp expected_text("email"), do: "expected an email address"
  defp expected_text("uri"), do: "expected a URI"

  defp expected_text("duration"),
    do: "expected a duration in whole seconds, such as \"PT30S\" or \"P1DT2H\""

  # ------------------------------------------------------------------
  # Converting to program form (the value has been checked)
  # ------------------------------------------------------------------

  defp convert(value, %{"$ref" => _} = schema, ctx),
    do: convert(value, resolve(schema, ctx), ctx)

  # `match` needs an Option to be Some or None, never a bare value.
  defp convert(value, %{"x-skein-optional" => true} = schema, ctx) do
    case value do
      :none -> :none
      nil when is_map_key(schema, "anyOf") -> :none
      {:some, inner} -> {:some, convert(inner, required(schema), ctx)}
      inner -> {:some, convert(inner, required(schema), ctx)}
    end
  end

  defp convert(value, %{"x-skein-variants" => index} = schema, ctx) do
    {:ok, name, fields} = variant(value, schema)
    [tag | field_names] = Map.fetch!(index, name)

    case field_names do
      [] ->
        String.to_atom(tag)

      _ ->
        fields = convert(fields, branch(schema, name), ctx)
        List.to_tuple([String.to_atom(tag) | Enum.map(field_names, &fields[String.to_atom(&1)])])
    end
  end

  # The error of `req.json[T]()`. The program has it as a struct wherever it came from, and
  # any other type gets the record that is in it.
  defp convert(%ValidationError{} = error, %{"type" => "object"} = schema, ctx),
    do: error |> ValidationError.record() |> convert(schema, ctx)

  defp convert(value, %{"x-skein-json-error" => true} = schema, ctx),
    do: struct!(ValidationError, convert(value, Map.delete(schema, "x-skein-json-error"), ctx))

  # A record has the fields that its type declares and no others: one that came with a
  # name that the type does not have is left out. An absent Option field becomes None, so
  # a record always has all of its fields. The keys are atoms, which is what compiled
  # field access reads. The schema has all of these names, so the set of atoms is closed.
  defp convert(value, %{"type" => "object", "properties" => properties}, ctx)
       when is_map(value) do
    for {field, sub_schema} <- properties,
        {:ok, sub_value} <- [field_or_none(value, field, sub_schema)],
        into: %{},
        do: {String.to_atom(field), convert(sub_value, sub_schema, ctx)}
  end

  # Map[K, V]: keys are data, so they do not become atoms like the names of fields.
  defp convert(value, %{"type" => "object", "additionalProperties" => sub} = schema, ctx)
       when is_map(value) do
    names = Map.get(schema, "propertyNames", %{})

    Map.new(value, fn {key, sub_value} ->
      {read_key(key, names, ctx), convert(sub_value, sub, ctx)}
    end)
  end

  defp convert(value, %{"type" => "array", "uniqueItems" => true} = schema, ctx),
    do: MapSet.new(value, &convert(&1, Map.get(schema, "items", %{}), ctx))

  defp convert(value, %{"type" => "array", "items" => items}, ctx) when is_list(value),
    do: Enum.map(value, &convert(&1, items, ctx))

  defp convert(value, %{"format" => "duration"}, _ctx) when is_binary(value) do
    {:ok, seconds} = TextFormat.duration_seconds(value)
    seconds
  end

  # JSON has one kind of number: `5` is 5.0 where the type is Float.
  defp convert(value, %{"type" => "number"}, _ctx) when is_integer(value), do: value * 1.0

  # One Uuid can have several texts, and so can one Instant. A program has the one that
  # `Uuid.parse` and `Instant.parse` give, so that it finds and compares what it has read.
  defp convert(value, %{"format" => "uuid"}, _ctx) when is_binary(value) do
    {:ok, uuid} = Uuid.parse(value)
    uuid
  end

  defp convert(value, %{"format" => "date-time"}, _ctx) when is_binary(value) do
    {:ok, instant} = Instant.parse(value)
    instant
  end

  defp convert(value, _schema, _ctx), do: value

  defp field_or_none(value, field, schema) do
    with :error <- fetch_field(value, field),
         do: if(optional?(schema), do: {:ok, :none}, else: :error)
  end

  # ------------------------------------------------------------------
  # Converting to JSON form
  # ------------------------------------------------------------------

  # It takes about a millisecond to go through the loaded modules. So that is
  # done only for a value that needs it, and then once: the first variant of
  # unknown type stops the writing, and it starts again with `variants` there.
  defp write_all(value, schema, strict) do
    ctx = %{defs: defs(schema), strict: strict, variants: nil}

    try do
      write(value, schema, ctx)
    catch
      :variants_needed -> write(value, schema, %{ctx | variants: loaded_variants()})
    end
  end

  # The output of a tool in another module. Its schema is in the registry, since
  # the tool was called.
  defp write(value, %{"x-skein-tool-output" => [tool | path]}, ctx) do
    schema = Tool.output_schema(tool)
    ctx = %{ctx | defs: defs(schema)}
    write(value, Enum.reduce(path, schema, &field_schema(&2, &1, ctx)), ctx)
  end

  defp write(value, %{"$ref" => _} = schema, ctx), do: write(value, resolve(schema, ctx), ctx)

  defp write(:none, %{"x-skein-optional" => true}, _ctx), do: nil

  defp write({:some, inner}, %{"x-skein-optional" => true} = schema, ctx),
    do: write(inner, required(schema), ctx)

  defp write(value, %{"anyOf" => [inner, %{"type" => "null"}]}, ctx) when value != nil,
    do: write(value, inner, ctx)

  # The schema says which enum it is, so the written name is certain.
  defp write(value, %{"x-skein-variants" => _} = schema, ctx) do
    case variant(value, schema) do
      {:ok, name, nil} -> name
      {:ok, name, fields} -> write(fields, branch(schema, name), ctx)
      {:error, _not_this_enum} -> write_unknown(value, ctx)
    end
  end

  defp write(value, %{"type" => "object"} = schema, ctx)
       when is_map(value) and not is_struct(value) do
    properties = Map.get(schema, "properties", %{})
    entries = Map.get(schema, "additionalProperties", %{})
    names = Map.get(schema, "propertyNames", %{})

    for {key, sub_value} <- value,
        sub_schema = Map.get(properties, key_name(key), entries),
        not absent?(sub_value, sub_schema, ctx),
        into: %{} do
      {write_key(key, names, ctx), write(sub_value, sub_schema, ctx)}
    end
  end

  defp write(value, %{"type" => "array"} = schema, ctx) when is_list(value),
    do: Enum.map(value, &write(&1, Map.get(schema, "items", %{}), ctx))

  defp write(%MapSet{} = value, %{"type" => "array"} = schema, ctx),
    do: value |> MapSet.to_list() |> write(schema, ctx)

  defp write(value, %{"format" => "duration"}, _ctx) when is_integer(value), do: "PT#{value}S"

  defp write(value, _schema, ctx), do: write_unknown(value, ctx)

  # None in a record field, or in a map literal, is a field that is not there.
  # A map value declared as an Option is `null` instead. An enum may have a
  # variant called None, and that one is written.
  defp absent?(:none, %{"$ref" => _} = schema, ctx),
    do: absent?(:none, resolve(schema, ctx), ctx)

  defp absent?(:none, %{"anyOf" => _}, _ctx), do: false
  defp absent?(:none, %{"x-skein-optional" => true}, _ctx), do: true
  defp absent?(:none, %{"x-skein-variants" => _}, _ctx), do: false
  defp absent?(:none, _unknown, ctx), do: declaring(:none, 0, ctx) == []
  defp absent?(_value, _schema, _ctx), do: false

  # Atom keys stay atoms here. The JSON encoder writes both alike.
  defp write_key(key, names, _ctx) when map_size(names) == 0 and (is_atom(key) or is_binary(key)),
    do: key

  defp write_key(key, names, ctx) do
    case write(key, names, ctx) do
      name when is_binary(name) or is_number(name) or is_atom(name) -> name
      _ -> no_form(key, "it is the key of a map, and the key of a JSON object is text", ctx)
    end
  end

  # ------------------------------------------------------------------
  # Writing a value whose type is not known
  # ------------------------------------------------------------------

  defp write_unknown(value, _ctx)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: value

  # An Option, unless some enum has such a variant.
  defp write_unknown({:some, inner} = value, ctx) do
    case declaring(:some, 1, ctx) do
      [] -> write_unknown(inner, ctx)
      candidates -> ambiguous(value, ["an Option" | names_of(candidates)], ctx)
    end
  end

  defp write_unknown(:none, ctx) do
    case declaring(:none, 0, ctx) do
      [] -> nil
      candidates -> ambiguous(:none, ["an Option" | names_of(candidates)], ctx)
    end
  end

  defp write_unknown(list, ctx) when is_list(list), do: Enum.map(list, &write_unknown(&1, ctx))

  defp write_unknown(%MapSet{} = set, ctx),
    do: set |> MapSet.to_list() |> write_unknown(ctx)

  defp write_unknown(%ValidationError{} = error, _ctx), do: ValidationError.record(error)

  defp write_unknown(%_{} = struct, ctx) do
    if Jason.Encoder.impl_for(struct) == Jason.Encoder.Any,
      do: no_form(struct, "it is not a Skein value", ctx),
      else: struct
  end

  defp write_unknown(%{} = map, ctx), do: write(map, %{"type" => "object"}, ctx)

  # An atom that no enum declares came from the runtime itself, not from a
  # variant, so there is no written name to get wrong.
  defp write_unknown(atom, ctx) when is_atom(atom) do
    case declaring(atom, 0, ctx) do
      [] -> Atom.to_string(atom)
      candidates -> write_variant(atom, candidates, ctx)
    end
  end

  defp write_unknown(tuple, ctx) when is_tuple(tuple) and tuple_size(tuple) > 1 do
    case declaring(elem(tuple, 0), tuple_size(tuple) - 1, ctx) do
      [] -> no_form(tuple, "it is not a variant of any enum in this program", ctx)
      candidates -> write_variant(tuple, candidates, ctx)
    end
  end

  defp write_unknown(value, ctx), do: no_form(value, "it is not data", ctx)

  defp write_variant(value, candidates, ctx) do
    forms =
      candidates
      |> Enum.uniq_by(&{&1.schema, &1.defs})
      |> Enum.map(&write(value, &1.schema, %{ctx | defs: &1.defs}))

    case Enum.uniq(forms) do
      [json] -> json
      _several -> ambiguous(value, names_of(candidates), ctx)
    end
  end

  defp names_of(candidates), do: Enum.map(candidates, & &1.name)

  defp ambiguous(value, names, ctx) do
    {last, others} = names |> Enum.sort() |> List.pop_at(-1)

    no_form(
      value,
      "it could be #{Enum.join(others, ", ")} or #{last}, which are written differently, and " <>
        "its type was not known when the program was compiled. Put it in a record field, or " <>
        "return it from a function, that declares the type",
      ctx
    )
  end

  # The variants that are `tag` with `arity` data fields inside a program.
  defp declaring(_tag, _arity, %{variants: nil}), do: throw(:variants_needed)
  defp declaring(tag, arity, %{variants: variants}), do: Map.get(variants, {tag, arity}, [])

  # Every variant there is, by its atom and the number of its data fields. An
  # enum of the program goes before an error enum of Skein's own: `NotFound` and
  # `Timeout` are names that programs use too.
  defp loaded_variants do
    program =
      for {module, _file} <- :code.all_loaded(),
          name = skein_module(module),
          function_exported?(module, :__enums__, 0),
          do: {name <> ".", module.__enums__()}

    Map.merge(by_tag([{"", @effect_errors}]), by_tag([{"", @result} | program]))
  end

  defp skein_module(module) do
    case Atom.to_string(module) do
      "Elixir.Skein.User." <> name -> name
      "Elixir.Skein.Agent." <> name -> name
      _ -> nil
    end
  end

  defp by_tag(sources) do
    variants =
      for {prefix, enums} <- sources,
          {defs, enums} = Map.pop(enums, "$defs", %{}),
          {enum, %{"x-skein-variants" => index} = schema} <- enums,
          {name, [tag | fields]} <- index do
        variant = %{name: "#{prefix}#{enum}.#{name}", schema: schema, defs: defs}
        {{String.to_atom(tag), length(fields)}, variant}
      end

    Enum.group_by(variants, &elem(&1, 0), &elem(&1, 1))
  end

  defp no_form(value, reason, %{strict: true}),
    do: raise(EncodeError, "Cannot write #{inspect(value)} as JSON: #{reason}.")

  defp no_form(value, _reason, %{strict: false}), do: inspect(value)

  # ------------------------------------------------------------------
  # Enum variants
  # ------------------------------------------------------------------

  # Finds which variant a value is, in program form or in JSON form. Returns
  # its name and its fields by name, or nil for the fields when the enum has no
  # data. The fields include the "type" that the JSON form has, so both forms
  # can be walked with the same branch of the schema.
  defp variant(value, %{"x-skein-variants" => index} = schema)
       when is_atom(value) or (is_tuple(value) and tuple_size(value) > 0) do
    [tag | data] = if is_tuple(value), do: Tuple.to_list(value), else: [value]

    found =
      Enum.find(index, fn {_name, [variant_tag | fields]} ->
        is_atom(tag) and variant_tag == Atom.to_string(tag) and length(fields) == length(data)
      end)

    case found do
      nil ->
        {:error, "must be one of #{names(schema)}, got #{brief(value)}"}

      {name, _} when not is_map_key(schema, "oneOf") ->
        {:ok, name, nil}

      {name, [_tag | fields]} ->
        {:ok, name, fields |> Enum.zip(data) |> Map.new() |> Map.put("type", name)}
    end
  end

  defp variant(value, %{"oneOf" => _, "x-skein-variants" => index} = schema) do
    with true <- is_map(value) and not is_struct(value),
         {:ok, name} <- fetch_field(value, "type") do
      if is_binary(name) and is_map_key(index, name),
        do: {:ok, name, value},
        else: {:error, "\"type\" must be one of #{names(schema)}, got #{brief(name)}"}
    else
      _ -> {:error, "expected an object whose \"type\" is one of #{names(schema)}"}
    end
  end

  defp variant(value, %{"x-skein-variants" => index} = schema) do
    if is_binary(value) and is_map_key(index, value),
      do: {:ok, value, nil},
      else: {:error, "must be one of #{names(schema)}, got #{brief(value)}"}
  end

  defp names(%{"x-skein-variants" => index}),
    do: index |> Map.keys() |> Enum.map_join(", ", &inspect/1)

  # Enough to recognise the value. It may be a whole request body.
  defp brief(value), do: inspect(value, limit: 5, printable_limit: 60)

  defp branch(%{"oneOf" => branches}, name),
    do: Enum.find(branches, &(&1["properties"]["type"]["const"] == name))

  # ------------------------------------------------------------------
  # Schemas and keys
  # ------------------------------------------------------------------

  # A reference to a recursive type. Keywords next to the `$ref` still apply.
  defp resolve(%{"$ref" => "#/$defs/" <> name} = schema, %{defs: defs}),
    do: defs |> Map.fetch!(name) |> Map.merge(Map.delete(schema, "$ref"))

  defp optional?(schema), do: Map.get(schema, "x-skein-optional", false)

  # The schema of a field of a record. Empty if there is no such field.
  defp field_schema(schema, name, ctx) do
    case if(is_map_key(schema, "$ref"), do: resolve(schema, ctx), else: schema) do
      %{"properties" => %{^name => field}} -> field
      _ -> %{}
    end
  end

  # The schema of the value inside an Option.
  defp required(%{"anyOf" => [inner, _null]}), do: inner
  defp required(schema), do: Map.delete(schema, "x-skein-optional")

  defp fetch_field(map, name) do
    with :error <- Map.fetch(map, name), do: Map.fetch(map, existing_atom(name))
  end

  # A name that is not an atom yet cannot be a key of the map either.
  defp existing_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key), do: key

  defp join(nil, key), do: path_part(key)
  defp join(path, key), do: "#{path}.#{path_part(key)}"

  defp path_part(key) when is_binary(key) or is_atom(key) or is_number(key), do: to_string(key)
  defp path_part(key), do: inspect(key)

  defp at(nil, message), do: message
  defp at(path, message), do: "#{path}: #{message}"
end
