defmodule Skein.Integration.JsonRoundTripPropertyTest do
  @moduledoc """
  JSON survives the trip, for any declarations.

  Generates a small set of enums and records that may refer to each other and to
  themselves, then a value of one of them, and checks the wire contract:

    * what is written is valid for the derived schema, judged by a separate
      validator (below) that knows only standard JSON Schema keywords;
    * reading it back gives the same value, also if a whole number has no decimal point
      and if a record has fields that its type does not have;
    * a compiled program that reads the value and answers with it gives back the
      same JSON, and its `match` finds the variant.
  """
  # Not async, and nothing stays loaded: the programs below have variants called
  # None and Ok, which other tests must not find when they look a variant up.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.AST
  alias Skein.CodeGen.SchemaGen
  alias Skein.CodeGen.Variant
  alias Skein.Runtime.JsonSchema

  @meta %{line: 1, col: 1, file: "property_test"}

  # The awkward ones: names that lower to an atom with a meaning of its own.
  @variant_names ~w(Active InReview HTTPError None Some Ok Err Error True False Nil Paid2 A Value)
  @field_names ~w(id status reason next note_text value error items)
  # `Label` never has data. An enum that has some cannot be the key of a map in JSON.
  @enum_names ~w(Status Reason Event Label)
  @type_names ~w(Order Line Tree)
  @scalars ~w(Int Float String Bool Uuid Instant Duration Email Url)
  # Several texts can be one Float, so JSON is not read as a map with such keys
  @keys @scalars -- ["Float"]

  setup do
    Skein.TestPrograms.unload()
    on_exit(&Skein.TestPrograms.unload/0)
  end

  # ------------------------------------------------------------------
  # Declarations
  # ------------------------------------------------------------------

  defp type_ref(name, params \\ []), do: %AST.TypeRef{name: name, params: params, meta: @meta}

  defp leaf_type_gen do
    frequency([
      {3, member_of(@scalars)},
      {4, member_of(@enum_names)},
      {2, member_of(@type_names)}
    ])
    |> map(&type_ref/1)
  end

  defp type_gen do
    tree(leaf_type_gen(), fn child ->
      one_of([
        map(child, &type_ref("List", [&1])),
        map(child, &type_ref("Set", [&1])),
        map({member_of(@keys), child}, fn {key, elem} ->
          type_ref("Map", [type_ref(key), elem])
        end),
        map(child, &type_ref("Map", [type_ref("Label"), &1])),
        map(child, &option/1),
        map({child, child}, fn {ok, error} -> type_ref("Result", [ok, error]) end)
      ])
    end)
  end

  # `Option[Option[T]]` has two ways to say None and one JSON form.
  defp option(%AST.TypeRef{name: "Option"} = type), do: type
  defp option(type), do: type_ref("Option", [type])

  defp field_gen(name) do
    map(type_gen(), &%AST.Field{name: name, type: &1, annotations: [], meta: @meta})
  end

  defp fields_gen(min, max) do
    gen all(
          names <-
            uniq_list_of(member_of(@field_names),
              min_length: min,
              max_length: max,
              max_tries: 200
            ),
          fields <- names |> Enum.map(&field_gen/1) |> fixed_list()
        ) do
      fields
    end
  end

  defp enum_gen(name) do
    gen all(
          variant_names <-
            uniq_list_of(member_of(@variant_names), min_length: 1, max_length: 5, max_tries: 200),
          with_data? <- if(name == "Label", do: constant(false), else: boolean()),
          field_lists <-
            variant_names
            |> Enum.map(fn _ -> if with_data?, do: fields_gen(0, 3), else: constant([]) end)
            |> fixed_list()
        ) do
      variants =
        for {variant, fields} <- Enum.zip(variant_names, field_lists) do
          %AST.Variant{name: variant, fields: fields, transitions: [], meta: @meta}
        end

      %AST.EnumDecl{name: name, variants: variants, transitions: [], meta: @meta}
    end
  end

  defp env_gen do
    gen all(
          enums <- @enum_names |> Enum.map(&enum_gen/1) |> fixed_list(),
          field_lists <- @type_names |> Enum.map(fn _ -> fields_gen(1, 4) end) |> fixed_list()
        ) do
      types =
        for {name, fields} <- Enum.zip(@type_names, field_lists) do
          {name, {:type, %AST.TypeDecl{name: name, fields: fields, meta: @meta}}}
        end

      Map.new(types ++ Enum.map(enums, &{&1.name, {:enum, &1}}))
    end
  end

  # ------------------------------------------------------------------
  # Values
  #
  # A recursive declaration may have no finite value (`type Tree { next: Tree }`)
  # or only deep ones. `value_gen/3` returns nil when it runs out of depth, and
  # the property then picks something else.
  # ------------------------------------------------------------------

  defp value_gen(_type, _env, depth) when depth < 0, do: nil

  defp value_gen(%AST.TypeRef{name: name, params: params}, env, depth) do
    case {name, params} do
      {"Int", []} -> integer()
      {"Float", []} -> float()
      {"String", []} -> string(:printable, max_length: 8)
      {"Bool", []} -> boolean()
      {"Uuid", []} -> constant("00000000-0000-4000-8000-00000000000a")
      {"Instant", []} -> constant("2026-07-02T12:00:00Z")
      {"Duration", []} -> integer()
      {"Email", []} -> constant("ada@example.com")
      {"Url", []} -> constant("https://example.com/x")
      {"List", [elem]} -> list_gen(elem, env, depth) || constant([])
      {"Set", [elem]} -> map(list_gen(elem, env, depth) || constant([]), &MapSet.new/1)
      {"Map", [key, elem]} -> map_gen(key, elem, env, depth) || constant(%{})
      {"Option", [inner]} -> option_gen(value_gen(inner, env, depth - 1))
      {"Result", [ok, error]} -> result_gen(ok, error, env, depth)
      {declared, []} -> declared_gen(Map.fetch!(env, declared), env, depth)
    end
  end

  defp list_gen(elem, env, depth) do
    with %{} = gen <- value_gen(elem, env, depth - 1), do: list_of(gen, max_length: 3)
  end

  defp map_gen(%AST.TypeRef{name: "String"}, elem, env, depth) do
    with %{} = gen <- value_gen(elem, env, depth - 1) do
      {string(:alphanumeric, min_length: 1), gen} |> list_of(max_length: 3) |> map(&Map.new/1)
    end
  end

  defp map_gen(%AST.TypeRef{name: name} = key, elem, env, depth) when name in @scalars do
    with %{} = gen <- value_gen(elem, env, depth - 1) do
      {value_gen(key, env, depth), gen} |> list_of(max_length: 3) |> map(&Map.new/1)
    end
  end

  defp map_gen(%AST.TypeRef{name: enum}, elem, env, depth) do
    {:enum, %AST.EnumDecl{variants: variants}} = Map.fetch!(env, enum)

    with %{} = gen <- value_gen(elem, env, depth - 1) do
      keys = Enum.map(variants, &Variant.atom(&1.name))
      {member_of(keys), gen} |> list_of(max_length: 3) |> map(&Map.new/1)
    end
  end

  defp option_gen(nil), do: constant(:none)
  defp option_gen(inner), do: one_of([constant(:none), map(inner, &{:some, &1})])

  defp result_gen(ok, error, env, depth) do
    halves =
      for {tag, type} <- [ok: ok, error: error],
          gen = value_gen(type, env, depth - 1),
          do: map(gen, &{tag, &1})

    if halves != [], do: one_of(halves)
  end

  defp declared_gen({:type, %AST.TypeDecl{fields: fields}}, env, depth) do
    gens = Enum.map(fields, &{String.to_atom(&1.name), value_gen(&1.type, env, depth - 1)})
    if Enum.all?(gens, &elem(&1, 1)), do: gens |> Map.new() |> fixed_map()
  end

  defp declared_gen({:enum, %AST.EnumDecl{variants: variants}}, env, depth) do
    gens =
      for %AST.Variant{name: name, fields: fields} <- variants,
          gens = Enum.map(fields, &value_gen(&1.type, env, depth - 1)),
          Enum.all?(gens) do
        case gens do
          [] -> constant(Variant.atom(name))
          _ -> map(fixed_list(gens), &List.to_tuple([Variant.atom(name) | &1]))
        end
      end

    if gens != [], do: one_of(gens)
  end

  defp typed_value_gen do
    # An Option on its own has no JSON form for None. It needs a field to be
    # absent from, or a list or a map to be null in.
    type_gen()
    |> map(&if(&1.name == "Option", do: type_ref("List", [&1]), else: &1))
    |> typed_value_gen()
  end

  defp typed_value_gen(type_gen) do
    bind({env_gen(), type_gen}, fn {env, type} ->
      gen = value_gen(type, env, 4) || constant(:no_finite_value)
      map(gen, &{env, type, &1})
    end)
    |> filter(fn {_env, _type, value} -> value != :no_finite_value end, 100)
  end

  # ------------------------------------------------------------------
  # A validator that knows only the standard keywords
  # ------------------------------------------------------------------

  defp valid?(json, %{"type" => type} = schema, root) when is_binary(type) do
    json_type?(json, type) and keywords_valid?(json, Map.delete(schema, "type"), root)
  end

  defp valid?(json, schema, root), do: keywords_valid?(json, schema, root)

  defp keywords_valid?(json, schema, root) do
    Enum.all?(schema, fn
      {"$ref", "#/$defs/" <> name} -> valid?(json, root["$defs"][name], root)
      {"const", value} -> json == value
      {"enum", values} -> json in values
      {"oneOf", branches} -> Enum.count(branches, &valid?(json, &1, root)) == 1
      {"anyOf", branches} -> Enum.any?(branches, &valid?(json, &1, root))
      {"items", items} -> Enum.all?(json, &valid?(&1, items, root))
      {"uniqueItems", true} -> json == Enum.uniq(json)
      {"required", names} -> Enum.all?(names, &is_map_key(json, &1))
      {"properties", properties} -> properties_valid?(json, properties, root)
      {"additionalProperties", sub} -> Enum.all?(Map.values(json), &valid?(&1, sub, root))
      {"propertyNames", sub} -> Enum.all?(Map.keys(json), &valid?(&1, sub, root))
      {"pattern", pattern} -> json =~ Regex.compile!(pattern)
      {"format", "duration"} -> json =~ ~r/\AP(-?\d+D)?(T(-?\d+H)?(-?\d+M)?(-?\d+S)?)?\z/
      {"format", _other} -> is_binary(json)
      {"$defs", _} -> true
      {"x-skein-" <> _, _} -> true
    end)
  end

  defp properties_valid?(json, properties, root) do
    Enum.all?(properties, fn {name, sub} ->
      not is_map_key(json, name) or valid?(json[name], sub, root)
    end)
  end

  defp json_type?(json, "object"), do: is_map(json)
  defp json_type?(json, "array"), do: is_list(json)
  defp json_type?(json, "string"), do: is_binary(json)
  defp json_type?(json, "integer"), do: is_integer(json)
  defp json_type?(json, "number"), do: is_number(json)
  defp json_type?(json, "boolean"), do: is_boolean(json)
  defp json_type?(json, "null"), do: is_nil(json)

  defp over_the_wire(json), do: json |> Jason.encode!() |> Jason.decode!()

  # ------------------------------------------------------------------
  # Source text
  # ------------------------------------------------------------------

  defp source(%AST.TypeRef{name: name, params: []}), do: name

  defp source(%AST.TypeRef{name: name, params: params}),
    do: "#{name}[#{Enum.map_join(params, ", ", &source/1)}]"

  defp source(%AST.Field{name: name, type: type}), do: "#{name}: #{source(type)}"

  defp source(%AST.TypeDecl{name: name, fields: fields}),
    do: "type #{name} { #{Enum.map_join(fields, ", ", &source/1)} }"

  # Each enum comes with a function that matches on it and names the variant.
  defp source(%AST.EnumDecl{name: name, variants: variants}) do
    arms =
      Enum.map_join(variants, "\n", fn %AST.Variant{name: variant, fields: fields} ->
        "#{name}.#{variant}#{data(fields, &"_#{&1.name}")} -> \"#{variant}\""
      end)

    """
    enum #{name} { #{Enum.map_join(variants, " ", &"#{&1.name}#{data(&1.fields, fn f -> source(f) end)}")} }
    fn name_of_#{String.downcase(name)}(it: #{name}) -> String { match it { #{arms} } }
    """
  end

  defp data([], _source), do: ""
  defp data(fields, source), do: "(#{Enum.map_join(fields, ", ", source)})"

  defp echo_program(env, type) do
    source = """
    module Echo {
      capability http.in
      #{Enum.map_join(env, "\n", fn {_name, {_kind, decl}} -> source(decl) end)}
      handler http POST "/" (req) -> { respond.json(200, req.json[#{source(type)}]()!) }
    }
    """

    case Skein.Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("#{inspect(errors)}\n#{source}")
    end
  end

  # ------------------------------------------------------------------
  # Properties
  # ------------------------------------------------------------------

  property "a compiled program answers with the JSON it was sent" do
    check all({env, type, value} <- typed_value_gen(), max_runs: 40) do
      mod = echo_program(env, type)
      schema = SchemaGen.type_to_schema(type, env)
      json = value |> JsonSchema.encode(schema) |> over_the_wire()

      assert {:ok, 200, answer, :json} =
               Skein.Runtime.Handler.dispatch(mod, :post, "/", [], Jason.encode!(json))

      assert Jason.decode!(answer) == json
    end
  end

  property "match finds the variant that a decoded name stands for" do
    check all(
            {env, type, value} <-
              @enum_names |> member_of() |> map(&type_ref/1) |> typed_value_gen(),
            max_runs: 40
          ) do
      mod = echo_program(env, type)
      schema = SchemaGen.type_to_schema(type, env)
      json = value |> JsonSchema.encode(schema) |> over_the_wire()
      {:ok, decoded} = JsonSchema.decode(json, schema)

      written = if is_map(json), do: json["type"], else: json
      assert apply(mod, :"name_of_#{String.downcase(type.name)}", [decoded]) == written
    end
  end

  property "a written value is valid for its schema and reads back the same" do
    check all({env, type, value} <- typed_value_gen(), max_runs: 400) do
      schema = SchemaGen.type_to_schema(type, env)
      json = value |> JsonSchema.encode(schema) |> over_the_wire()

      assert valid?(json, schema, schema)
      assert JsonSchema.decode(json, schema) == {:ok, value}
    end
  end

  property "a Float is a float, however JSON writes it" do
    check all({env, type, value} <- typed_value_gen(), max_runs: 200) do
      schema = SchemaGen.type_to_schema(type, env)
      # `+ 0.0` because JSON has no whole number that is -0.0
      value = map_floats(value, &(Float.round(&1) + 0.0))
      json = value |> JsonSchema.encode(schema) |> over_the_wire() |> map_floats(&trunc/1)

      # Two maps with 1 and 1.0 in them are ==
      assert {:ok, decoded} = JsonSchema.decode(json, schema)
      assert decoded === value

      # As a value of unknown type that a program puts into a record
      assert {:ok, conformed} = value |> map_floats(&trunc/1) |> JsonSchema.conform(schema)
      assert conformed === value
    end
  end

  defp map_floats(value, change) when is_float(value), do: change.(value)
  defp map_floats(list, change) when is_list(list), do: Enum.map(list, &map_floats(&1, change))
  defp map_floats(%MapSet{} = set, change), do: MapSet.new(set, &map_floats(&1, change))

  defp map_floats(%{} = map, change),
    do: Map.new(map, fn {key, value} -> {key, map_floats(value, change)} end)

  defp map_floats(tuple, change) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> map_floats(change) |> List.to_tuple()

  defp map_floats(value, _change), do: value

  property "a field that no type has is left out" do
    check all({env, type, value} <- typed_value_gen(), max_runs: 200) do
      schema = SchemaGen.type_to_schema(type, env)
      json = value |> JsonSchema.encode(schema) |> over_the_wire() |> add_fields(schema, schema)

      assert JsonSchema.decode(json, schema) == {:ok, value}
    end
  end

  # Adds a field to each record in the JSON, and to the data of each variant. A Map has no
  # fields: what is in it is data.
  defp add_fields(json, %{"$ref" => "#/$defs/" <> name}, root),
    do: add_fields(json, root["$defs"][name], root)

  defp add_fields(json, %{"anyOf" => [inner, _null]}, root) when json != nil,
    do: add_fields(json, inner, root)

  defp add_fields(json, %{"oneOf" => branches}, root) do
    branch = Enum.find(branches, &(&1["properties"]["type"]["const"] == json["type"]))
    add_fields(json, branch, root)
  end

  defp add_fields(json, %{"properties" => properties}, root) do
    json
    |> Map.new(fn {name, value} -> {name, add_fields(value, properties[name], root)} end)
    |> Map.put("undeclared", %{"id" => 1})
  end

  defp add_fields(json, %{"additionalProperties" => sub}, root),
    do: Map.new(json, fn {key, value} -> {key, add_fields(value, sub, root)} end)

  defp add_fields(json, %{"items" => items}, root) when is_list(json),
    do: Enum.map(json, &add_fields(&1, items, root))

  defp add_fields(json, _schema, _root), do: json

  property "checking a value that is already in program form leaves it alone" do
    check all({env, type, value} <- typed_value_gen()) do
      schema = SchemaGen.type_to_schema(type, env)
      assert JsonSchema.conform(value, schema) == {:ok, value}
    end
  end

  property "writing a value that is already in JSON form leaves it alone" do
    check all({env, type, value} <- typed_value_gen()) do
      schema = SchemaGen.type_to_schema(type, env)
      json = value |> JsonSchema.encode(schema) |> over_the_wire()
      assert json |> JsonSchema.encode(schema) |> over_the_wire() == json
    end
  end

  property "a variant whose type is not known is written the same way, or not at all" do
    check all(
            {env, type, value} <-
              @enum_names |> member_of() |> map(&type_ref/1) |> typed_value_gen(),
            max_runs: 100
          ) do
      echo_program(env, type)
      schema = SchemaGen.type_to_schema(type, env)
      typed = value |> JsonSchema.encode(schema) |> over_the_wire()

      untyped =
        try do
          value |> JsonSchema.encode() |> over_the_wire()
        rescue
          JsonSchema.EncodeError -> :not_written
        end

      # `Result` and Option are always there, so their variants are never certain.
      certain? =
        length(enums_with(value, env)) == 1 and variant_atom(value) not in [:ok, :error] and
          variant_atom(value) not in [:some, :none]

      assert untyped == typed or (untyped == :not_written and not certain?)
    end
  end

  defp enums_with(value, env) do
    arity = if is_tuple(value), do: tuple_size(value) - 1, else: 0

    for {name, {:enum, decl}} <- env,
        Enum.any?(
          decl.variants,
          &(Variant.atom(&1.name) == variant_atom(value) and length(&1.fields) == arity)
        ),
        do: name
  end

  defp variant_atom(value) when is_tuple(value), do: elem(value, 0)
  defp variant_atom(value), do: value
end
