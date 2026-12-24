defmodule Skein.CodeGen.SchemaGen do
  @moduledoc """
  Generates JSON Schemas from Skein type declarations.

  The derived schema is the wire contract: it says exactly what a value of the
  type looks like as JSON. The runtime reads and writes JSON by walking the
  same schema (`Skein.Runtime.JsonSchema`).

  Used for:
  - `req.json[T]` and `llm.json[T]`
  - tool input and output, and tool manifests
  - typed store tables
  - writing values as JSON (`respond.json`, request bodies, event payloads)

  ## Schema Mapping

  | Skein Type | JSON Schema |
  |------------|-------------|
  | Int | `{"type": "integer"}` |
  | Float | `{"type": "number"}` |
  | String | `{"type": "string"}` |
  | Bool | `{"type": "boolean"}` |
  | Uuid | `{"type": "string", "format": "uuid"}` |
  | Instant | `{"type": "string", "format": "date-time"}` |
  | Duration | `{"type": "string", "format": "duration"}` |
  | Email | `{"type": "string", "format": "email"}` |
  | Url | `{"type": "string", "format": "uri"}` |
  | List[T] | `{"type": "array", "items": T}` |
  | Set[T] | `{"type": "array", "uniqueItems": true, "items": T}` |
  | Map[K, V] | `{"type": "object", "additionalProperties": V, "propertyNames": K}` |
  | Option[T] | T's schema (field omitted from `required`) |
  | enum, no data | `{"type": "string", "enum": [names]}` |
  | enum with data | `{"oneOf": [{"type": "object", ...}]}`, `type` names the variant |
  | Result[T, E] | an enum `Ok(value: T)`, `Err(error: E)` |

  A key in a JSON object is always text. `propertyNames` says which texts are a `K`, and is
  left out for a `String`, where any text is one. An `Int` has a `pattern` there, so that
  each number has one text. It is also left out if no text stands for a `K`, as for a
  record, or if several do, as for a `Float`. The compiler does not let a program read
  JSON as such a map.

  A type that can contain itself, directly or through other types, has one
  definition under `$defs`. Everywhere else it is a `$ref` to that definition,
  so the size of a schema does not grow with the number of ways round the cycle.

  ## Markers

  JSON Schema has no way to say some things the runtime must know, so they are
  carried as `x-` keywords, which validators ignore:

  - `x-skein-optional: true` marks an `Option`.
  - `x-skein-variants` is on every enum. It maps the written name to the atom
    used inside a program, followed by the data field names in order:
    `{"Active": ["active"], "Shipped": ["shipped", "code"]}`.
  - `x-skein-key` in `propertyNames` says what the text of a key is read as: an `"integer"`
    or a `"boolean"`.
  - `x-skein-json-error: true` marks the `JsonError` of `req.json[T]()`, which the runtime
    has as a struct of its own.
  - `x-skein-tool-output: [tool, field, ...]` stands for a schema that is not
    known here: that of a field (or, with no field, the whole) of the output of
    a tool in another module. Only `inferred_to_schema/2` writes it, and the
    runtime finds the schema in the tool registry.
  """

  alias Skein.Analyzer.Library
  alias Skein.AST
  alias Skein.CodeGen.Variant

  @typedoc "Declarations by name, for resolving type references."
  @type env :: %{optional(String.t()) => {:type, AST.TypeDecl.t()} | {:enum, AST.EnumDecl.t()}}

  # What the functions below work with: the declarations, and the names of those
  # that can contain themselves.
  @typep scope :: %{env: env(), recursive: MapSet.t(String.t())}

  @spec to_json_schema(AST.TypeDecl.t(), env()) :: map()
  def to_json_schema(%AST.TypeDecl{} = decl, env \\ %{}),
    do: derive(env, &declared_schema({:type, decl}, &1))

  @doc """
  Generates a JSON Schema object from a list of `AST.Field` structs.

  Used by tool declarations to derive schemas from field lists without
  requiring a full `TypeDecl`.
  """
  @spec fields_to_schema([AST.Field.t()], env()) :: map()
  def fields_to_schema(fields, env \\ %{}) when is_list(fields),
    do: derive(env, &object_schema(fields, &1))

  @spec enum_to_schema(AST.EnumDecl.t(), env()) :: map()
  def enum_to_schema(%AST.EnumDecl{} = decl, env \\ %{}),
    do: derive(env, &declared_schema({:enum, decl}, &1))

  @spec to_json(AST.TypeDecl.t()) :: String.t()
  def to_json(%AST.TypeDecl{} = type_decl) do
    type_decl
    |> to_json_schema()
    |> Jason.encode!()
  end

  @spec type_to_schema(AST.TypeRef.t(), env()) :: map()
  def type_to_schema(%AST.TypeRef{} = type_ref, env \\ %{}),
    do: derive(env, &ref_schema(type_ref, &1))

  @doc """
  The schema for a type the analyzer inferred, as opposed to one written in
  the source. A part whose type is not known gets the empty schema.
  """
  @spec inferred_to_schema(term(), env()) :: map()
  def inferred_to_schema(type, env), do: derive(env, &inferred_schema(type, &1))

  @doc """
  The schemas of `enums`, by name. The runtime looks a variant up here when the
  compiler did not know its type.

  The definitions that these schemas refer to are under `"$defs"`, once for all
  of them.
  """
  @spec enum_schemas([AST.EnumDecl.t()], env()) :: %{String.t() => map()}
  def enum_schemas(enums, env \\ %{}) do
    scope = scope(env)

    enums
    |> Map.new(&{&1.name, declared_schema({:enum, &1}, scope)})
    |> put_definitions(scope)
  end

  @doc "The declaration behind `Result`, which is written like any enum."
  @spec result_decl() :: AST.EnumDecl.t()
  def result_decl do
    json = %AST.TypeRef{name: "Json", params: [], meta: %{}}
    result_decl(json, json)
  end

  # Readers look at the top of a schema to see what kind of value it is for, so
  # a definition is written out there, and referred to further down.
  defp derive(env, build) do
    scope = scope(env)

    schema =
      case build.(scope) do
        %{"$ref" => "#/$defs/" <> name} = schema ->
          env
          |> Map.fetch!(name)
          |> declared_schema(scope)
          |> Map.merge(Map.delete(schema, "$ref"))

        schema ->
          schema
      end

    put_definitions(schema, scope)
  end

  # ------------------------------------------------------------------
  # Recursive types
  # ------------------------------------------------------------------

  @spec scope(env()) :: scope()
  defp scope(env), do: %{env: env, recursive: recursive_names(env)}

  # The names on a cycle: those that can be reached from themselves.
  defp recursive_names(env) do
    graph = :digraph.new()

    try do
      mentions = Map.new(env, fn {name, declared} -> {name, mentioned(declared)} end)
      Enum.each(mentions, fn {name, _mentioned} -> :digraph.add_vertex(graph, name) end)

      # A name that is not declared has no vertex, and then no edge is added.
      for {name, mentioned} <- mentions, other <- mentioned do
        :digraph.add_edge(graph, name, other)
      end

      graph |> :digraph_utils.cyclic_strong_components() |> List.flatten() |> MapSet.new()
    after
      :digraph.delete(graph)
    end
  end

  defp mentioned({:type, %AST.TypeDecl{fields: fields}}),
    do: Enum.flat_map(fields, &mentioned(&1.type))

  defp mentioned({:enum, %AST.EnumDecl{variants: variants}}),
    do: for(variant <- variants, field <- variant.fields, name <- mentioned(field.type), do: name)

  defp mentioned(%AST.TypeRef{name: name, params: params}),
    do: [name | Enum.flat_map(params, &mentioned/1)]

  defp put_definitions(schema, scope) do
    case definitions(referenced(schema), scope, %{}) do
      none when map_size(none) == 0 -> schema
      definitions -> Map.put(schema, "$defs", definitions)
    end
  end

  defp definitions([], _scope, acc), do: acc

  defp definitions([name | rest], scope, acc) when is_map_key(acc, name),
    do: definitions(rest, scope, acc)

  defp definitions([name | rest], scope, acc) do
    schema = scope.env |> Map.fetch!(name) |> declared_schema(scope)
    definitions(referenced(schema) ++ rest, scope, Map.put(acc, name, schema))
  end

  defp referenced(%{"$ref" => "#/$defs/" <> name}), do: [name]

  defp referenced(%{} = schema),
    do: schema |> Map.values() |> Enum.flat_map(&referenced/1) |> Enum.uniq()

  defp referenced(list) when is_list(list),
    do: list |> Enum.flat_map(&referenced/1) |> Enum.uniq()

  defp referenced(_other), do: []

  # ------------------------------------------------------------------
  # Schemas for declarations and type references
  # ------------------------------------------------------------------

  # No program can declare a type with this name (E0011)
  defp declared_schema({:type, %AST.TypeDecl{name: "JsonError", fields: fields}}, scope),
    do: fields |> object_schema(scope) |> Map.put("x-skein-json-error", true)

  defp declared_schema({:type, %AST.TypeDecl{fields: fields}}, scope),
    do: object_schema(fields, scope)

  defp declared_schema({:enum, %AST.EnumDecl{variants: variants}}, scope) do
    schema =
      if data_variants?(variants) do
        branches = Enum.map(variants, &variant_schema(&1, scope))
        %{"oneOf" => Enum.sort_by(branches, & &1["properties"]["type"]["const"])}
      else
        %{"type" => "string", "enum" => variants |> Enum.map(& &1.name) |> Enum.sort()}
      end

    Map.put(schema, "x-skein-variants", variant_index(variants))
  end

  defp data_variants?(variants), do: Enum.any?(variants, &(&1.fields != []))

  defp variant_index(variants) do
    Map.new(variants, fn %AST.Variant{name: name, fields: fields} ->
      {name, [Atom.to_string(Variant.atom(name)) | Enum.map(fields, & &1.name)]}
    end)
  end

  defp variant_schema(%AST.Variant{name: name, fields: fields}, scope) do
    schema = object_schema(fields, scope)

    %{
      schema
      | "properties" => Map.put(schema["properties"], "type", %{"const" => name}),
        "required" => Enum.sort(["type" | schema["required"]])
    }
  end

  defp object_schema(fields, scope) do
    properties =
      Map.new(fields, fn %AST.Field{name: name, type: type, annotations: annotations} ->
        {name, type |> ref_schema(scope) |> apply_annotations(annotations)}
      end)

    required =
      fields
      |> Enum.reject(&is_optional?/1)
      |> Enum.map(& &1.name)
      |> Enum.sort()

    %{"type" => "object", "properties" => properties, "required" => required}
  end

  defp ref_schema(%AST.TypeRef{name: name, params: params}, scope) do
    case {name, params} do
      {"Int", []} ->
        %{"type" => "integer"}

      {"Float", []} ->
        %{"type" => "number"}

      {"String", []} ->
        %{"type" => "string"}

      {"Bool", []} ->
        %{"type" => "boolean"}

      {"Uuid", []} ->
        %{"type" => "string", "format" => "uuid"}

      {"Instant", []} ->
        %{"type" => "string", "format" => "date-time"}

      {"Duration", []} ->
        %{"type" => "string", "format" => "duration"}

      {"Email", []} ->
        %{"type" => "string", "format" => "email"}

      {"Url", []} ->
        %{"type" => "string", "format" => "uri"}

      {any, []} when any in ["Json", "dynamic"] ->
        # Any JSON value. The empty schema permits everything.
        %{}

      {"List", [elem]} ->
        list_schema(ref_schema(elem, scope))

      {"Set", [elem]} ->
        set_schema(ref_schema(elem, scope))

      {"Map", [key, value]} ->
        map_schema(ref_schema(key, scope), ref_schema(value, scope))

      {"Option", [inner]} ->
        option_schema(ref_schema(inner, scope))

      {"Result", [ok, error]} ->
        declared_schema({:enum, result_decl(ok, error)}, scope)

      # Nothing else gets here: the analyzer has counted the parameters (E0056)
      {user_type, []} ->
        named_schema(user_type, scope)
    end
  end

  defp list_schema(items), do: %{"type" => "array", "items" => nullable(items)}
  defp set_schema(items), do: Map.put(list_schema(items), "uniqueItems", true)

  defp map_schema(key, value) do
    schema = %{"type" => "object", "additionalProperties" => nullable(value)}
    names = key_schema(key)
    if names, do: Map.put(schema, "propertyNames", names), else: schema
  end

  # Which texts are a key, for the schema of the key as a value. nil if there is nothing to
  # say.
  defp key_schema(%{"x-skein-optional" => true}), do: nil
  defp key_schema(%{"type" => "string", "format" => _} = key), do: key
  defp key_schema(%{"type" => "string", "x-skein-variants" => _} = key), do: key

  defp key_schema(%{"type" => "integer"}),
    do: %{"type" => "string", "pattern" => "^(0|-?[1-9][0-9]*)$", "x-skein-key" => "integer"}

  defp key_schema(%{"type" => "boolean"}),
    do: %{"type" => "string", "enum" => ["false", "true"], "x-skein-key" => "boolean"}

  defp key_schema(_key), do: nil

  # Keep the inner type for JSON-Schema validation but tag the field so
  # the decode boundary coerces it to Some(v)/None.
  defp option_schema(inner), do: Map.put(inner, "x-skein-optional", true)

  # None is an absent field in a record. A list element or a map value cannot
  # be absent, so there None is null.
  defp nullable(%{"x-skein-optional" => true} = schema) do
    inner = Map.delete(schema, "x-skein-optional")
    %{"anyOf" => [inner, %{"type" => "null"}], "x-skein-optional" => true}
  end

  defp nullable(schema), do: schema

  # A Result is an enum with two variants, and goes over the wire like one.
  defp result_decl(ok, error) do
    variant = fn name, field, type ->
      field = %AST.Field{name: field, type: type, annotations: [], meta: %{}}
      %AST.Variant{name: name, fields: [field], transitions: [], meta: %{}}
    end

    %AST.EnumDecl{
      name: "Result",
      variants: [variant.("Ok", "value", ok), variant.("Err", "error", error)],
      transitions: [],
      meta: %{}
    }
  end

  defp named_schema(name, scope) do
    case Map.fetch(scope.env, name) do
      {:ok, declared} ->
        if MapSet.member?(scope.recursive, name),
          do: %{"$ref" => "#/$defs/" <> name},
          else: declared_schema(declared, scope)

      :error ->
        %{"type" => "object"}
    end
  end

  # ------------------------------------------------------------------
  # Schemas for inferred types
  # ------------------------------------------------------------------

  @scalars %{
    int: "Int",
    float: "Float",
    string: "String",
    bool: "Bool",
    uuid: "Uuid",
    instant: "Instant",
    duration: "Duration",
    email: "Email",
    url: "Url"
  }

  defp inferred_schema(scalar, scope) when is_map_key(@scalars, scalar),
    do: inferred_schema({:user_type, @scalars[scalar]}, scope)

  defp inferred_schema({:list, elem}, scope), do: list_schema(inferred_schema(elem, scope))
  defp inferred_schema({:set, elem}, scope), do: set_schema(inferred_schema(elem, scope))
  defp inferred_schema({:option, inner}, scope), do: option_schema(inferred_schema(inner, scope))

  # A map literal: the type of each field is known.
  defp inferred_schema({:map, _key, {:fields, _} = fields}, scope),
    do: inferred_schema(fields, scope)

  defp inferred_schema({:fields, {:tool, name, path}}, _scope),
    do: %{"x-skein-tool-output" => [name | path]}

  defp inferred_schema({:fields, fields}, scope) do
    properties =
      Map.new(fields, fn {name, type} ->
        {name, type |> Library.field_type() |> inferred_schema(scope)}
      end)

    %{"type" => "object", "properties" => properties}
  end

  defp inferred_schema({:map, key, _value} = map, scope) do
    value = Library.value_type(map)
    map_schema(inferred_schema(key, scope), inferred_schema(value, scope))
  end

  defp inferred_schema({:result, ok, error}, scope) do
    schema = declared_schema({:enum, result_decl()}, scope)
    payload = %{"Ok" => {"value", ok}, "Err" => {"error", error}}

    Map.update!(schema, "oneOf", fn branches ->
      Enum.map(branches, fn branch ->
        {field, type} = payload[branch["properties"]["type"]["const"]]
        put_in(branch, ["properties", field], inferred_schema(type, scope))
      end)
    end)
  end

  defp inferred_schema({kind, name}, scope) when kind in [:user_type, :enum],
    do: ref_schema(%AST.TypeRef{name: name, params: [], meta: %{}}, scope)

  defp inferred_schema(_not_known, _scope), do: %{}

  # ------------------------------------------------------------------
  # Annotation application
  # ------------------------------------------------------------------

  # The keyword that holds the value of each annotation. The others are for the store.
  @keywords %{
    "min" => "minimum",
    "max" => "maximum",
    "one_of" => "enum",
    "default" => "default",
    "description" => "description"
  }

  defp apply_annotations(schema, annotations) do
    for %AST.Annotation{name: name, value: value} <- annotations,
        keyword = @keywords[name],
        into: schema do
      # The analyzer has refused every value that is not one (E0025)
      {:ok, json} = annotation_value(value)
      {keyword, json}
    end
  end

  @doc """
  The value of an annotation as JSON. `:error` if it is not written out: nothing runs to
  work out a name, a calculation or `${...}`.
  """
  @spec annotation_value(AST.expr() | nil) :: {:ok, term()} | :error
  def annotation_value(%type{value: value})
      when type in [AST.IntLit, AST.FloatLit, AST.BoolLit],
      do: {:ok, value}

  def annotation_value(%AST.UnaryOp{op: :negate, operand: operand}) do
    case annotation_value(operand) do
      {:ok, number} when is_number(number) -> {:ok, -number}
      _ -> :error
    end
  end

  def annotation_value(%AST.StringLit{segments: segments}) do
    if List.keymember?(segments, :interpolation, 0),
      do: :error,
      else: {:ok, Enum.map_join(segments, fn {:literal, text} -> text end)}
  end

  def annotation_value(%AST.ListLit{elements: elements}) do
    values = for element <- elements, {:ok, value} <- [annotation_value(element)], do: value
    if length(values) == length(elements), do: {:ok, values}, else: :error
  end

  def annotation_value(%AST.MapLit{entries: entries}) do
    {names, elements} = Enum.unzip(entries)

    with {:ok, values} <- annotation_value(%AST.ListLit{elements: elements}),
         do: {:ok, names |> Enum.zip(values) |> Map.new()}
  end

  def annotation_value(_not_written_out), do: :error

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp is_optional?(%AST.Field{type: %AST.TypeRef{name: "Option"}}), do: true
  defp is_optional?(_), do: false
end
