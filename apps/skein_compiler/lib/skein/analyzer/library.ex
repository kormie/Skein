defmodule Skein.Analyzer.Library do
  @moduledoc """
  The types of the standard library.

  A signature has the letters of section 5 of the spec: `List.map(l: List[T], f: &(T -> U))
  -> List[U]`. A letter stands for one type in the whole call. The arguments say which one,
  from left to right, and then every argument has to fit. So `List.map([1], &shout)` is
  wrong if `shout` takes a `String`, and so is `List.concat([1], ["a"])`.

  An argument whose type is not known says nothing about its letters, and fits.
  """

  alias Skein.Analyzer
  alias Skein.AST

  @type signature :: %{params: [Analyzer.skein_type()], return_type: Analyzer.skein_type()}

  t = {:var, "T"}
  u = {:var, "U"}
  k = {:var, "K"}
  v = {:var, "V"}
  e = {:var, "E"}
  f = {:var, "F"}

  @signatures %{
    "String" => %{
      "length" => %{params: [:string], return_type: :int},
      "slice" => %{params: [:string, :int, :int], return_type: :string},
      "contains" => %{params: [:string, :string], return_type: :bool},
      "split" => %{params: [:string, :string], return_type: {:list, :string}},
      "trim" => %{params: [:string], return_type: :string},
      "upcase" => %{params: [:string], return_type: :string},
      "downcase" => %{params: [:string], return_type: :string},
      "starts_with" => %{params: [:string, :string], return_type: :bool},
      "ends_with" => %{params: [:string, :string], return_type: :bool},
      "replace" => %{params: [:string, :string, :string], return_type: :string}
    },
    "Int" => %{
      "parse" => %{params: [:string], return_type: {:result, :int, :string}},
      "to_string" => %{params: [:int], return_type: :string},
      "abs" => %{params: [:int], return_type: :int},
      "min" => %{params: [:int, :int], return_type: :int},
      "max" => %{params: [:int, :int], return_type: :int},
      "clamp" => %{params: [:int, :int, :int], return_type: :int}
    },
    "Float" => %{
      "parse" => %{params: [:string], return_type: {:result, :float, :string}},
      "to_string" => %{params: [:float], return_type: :string},
      "round" => %{params: [:float, :int], return_type: :float},
      "ceil" => %{params: [:float], return_type: :int},
      "floor" => %{params: [:float], return_type: :int}
    },
    "List" => %{
      "length" => %{params: [{:list, t}], return_type: :int},
      "map" => %{params: [{:list, t}, {:fn, [t], u}], return_type: {:list, u}},
      "filter" => %{params: [{:list, t}, {:fn, [t], :bool}], return_type: {:list, t}},
      "reduce" => %{params: [{:list, t}, u, {:fn, [u, t], u}], return_type: u},
      "find" => %{params: [{:list, t}, {:fn, [t], :bool}], return_type: {:option, t}},
      "first" => %{params: [{:list, t}], return_type: {:option, t}},
      "last" => %{params: [{:list, t}], return_type: {:option, t}},
      "head" => %{params: [{:list, t}], return_type: {:option, t}},
      "tail" => %{params: [{:list, t}], return_type: {:list, t}},
      "take" => %{params: [{:list, t}, :int], return_type: {:list, t}},
      "drop" => %{params: [{:list, t}, :int], return_type: {:list, t}},
      "sort" => %{params: [{:list, t}], return_type: {:list, t}},
      "sort_by" => %{params: [{:list, t}, {:fn, [t], u}], return_type: {:list, t}},
      "reverse" => %{params: [{:list, t}], return_type: {:list, t}},
      "flatten" => %{params: [{:list, {:list, t}}], return_type: {:list, t}},
      "concat" => %{params: [{:list, t}, {:list, t}], return_type: {:list, t}},
      "contains" => %{params: [{:list, t}, t], return_type: :bool},
      "any" => %{params: [{:list, t}, {:fn, [t], :bool}], return_type: :bool},
      "all" => %{params: [{:list, t}, {:fn, [t], :bool}], return_type: :bool},
      "none" => %{params: [{:list, t}, {:fn, [t], :bool}], return_type: :bool},
      "zip" => %{params: [{:list, t}, {:list, u}], return_type: {:list, {:list, :dynamic}}},
      "uniq" => %{params: [{:list, t}], return_type: {:list, t}},
      "count" => %{params: [{:list, t}, {:fn, [t], :bool}], return_type: :int},
      "group_by" => %{params: [{:list, t}, {:fn, [t], k}], return_type: {:map, k, {:list, t}}}
    },
    "Map" => %{
      "get" => %{params: [{:map, k, v}, k], return_type: {:option, v}},
      "put" => %{params: [{:map, k, v}, k, v], return_type: {:map, k, v}},
      "delete" => %{params: [{:map, k, v}, k], return_type: {:map, k, v}},
      "keys" => %{params: [{:map, k, v}], return_type: {:list, k}},
      "values" => %{params: [{:map, k, v}], return_type: {:list, v}},
      "entries" => %{params: [{:map, k, v}], return_type: {:list, {:list, :dynamic}}},
      "size" => %{params: [{:map, k, v}], return_type: :int},
      "has" => %{params: [{:map, k, v}, k], return_type: :bool},
      "merge" => %{params: [{:map, k, v}, {:map, k, v}], return_type: {:map, k, v}},
      "map_values" => %{params: [{:map, k, v}, {:fn, [v], u}], return_type: {:map, k, u}},
      "filter" => %{params: [{:map, k, v}, {:fn, [k, v], :bool}], return_type: {:map, k, v}}
    },
    "Set" => %{
      "from" => %{params: [{:list, t}], return_type: {:set, t}},
      "add" => %{params: [{:set, t}, t], return_type: {:set, t}},
      "remove" => %{params: [{:set, t}, t], return_type: {:set, t}},
      "contains" => %{params: [{:set, t}, t], return_type: :bool},
      "size" => %{params: [{:set, t}], return_type: :int},
      "union" => %{params: [{:set, t}, {:set, t}], return_type: {:set, t}},
      "intersection" => %{params: [{:set, t}, {:set, t}], return_type: {:set, t}},
      "difference" => %{params: [{:set, t}, {:set, t}], return_type: {:set, t}},
      "to_list" => %{params: [{:set, t}], return_type: {:list, t}}
    },
    "Option" => %{
      "unwrap" => %{params: [{:option, t}, t], return_type: t},
      "map" => %{params: [{:option, t}, {:fn, [t], u}], return_type: {:option, u}},
      "flat_map" => %{
        params: [{:option, t}, {:fn, [t], {:option, u}}],
        return_type: {:option, u}
      },
      "is_some" => %{params: [{:option, t}], return_type: :bool},
      "is_none" => %{params: [{:option, t}], return_type: :bool}
    },
    "Result" => %{
      "unwrap" => %{params: [{:result, t, e}, t], return_type: t},
      "map" => %{params: [{:result, t, e}, {:fn, [t], u}], return_type: {:result, u, e}},
      "map_err" => %{params: [{:result, t, e}, {:fn, [e], f}], return_type: {:result, t, f}},
      "flat_map" => %{
        params: [{:result, t, e}, {:fn, [t], {:result, u, e}}],
        return_type: {:result, u, e}
      },
      "is_ok" => %{params: [{:result, t, e}], return_type: :bool},
      "is_err" => %{params: [{:result, t, e}], return_type: :bool},
      # Nothing says what the other half is
      "ok" => %{params: [t], return_type: {:result, t, :unknown}},
      "err" => %{params: [e], return_type: {:result, :unknown, e}}
    },
    "Uuid" => %{
      # `uuid.new()` is an effect, so it is not here.
      "parse" => %{params: [:string], return_type: {:result, :uuid, :string}},
      "to_string" => %{params: [:uuid], return_type: :string}
    },
    "Instant" => %{
      # `instant.now()` is an effect, so it is not here.
      "parse" => %{params: [:string], return_type: {:result, :instant, :string}},
      "to_string" => %{params: [:instant], return_type: :string},
      "add" => %{params: [:instant, :duration], return_type: :instant},
      "subtract" => %{params: [:instant, :duration], return_type: :instant},
      "diff" => %{params: [:instant, :instant], return_type: :duration},
      "is_before" => %{params: [:instant, :instant], return_type: :bool},
      "is_after" => %{params: [:instant, :instant], return_type: :bool}
    },
    "Duration" => %{
      "seconds" => %{params: [:int], return_type: :duration},
      "minutes" => %{params: [:int], return_type: :duration},
      "hours" => %{params: [:int], return_type: :duration},
      "days" => %{params: [:int], return_type: :duration},
      "to_seconds" => %{params: [:duration], return_type: :int},
      "to_string" => %{params: [:duration], return_type: :string}
    }
  }

  @doc "The functions of each module, with the letters of the spec as `{:var, letter}`."
  @spec signatures() :: %{String.t() => %{String.t() => signature()}}
  def signatures, do: @signatures

  @doc """
  What a call needs and what it gives: a type for each argument, and the type of the call.
  """
  @spec call(String.t(), String.t(), [AST.expr()], [Analyzer.skein_type()]) ::
          {[Analyzer.skein_type()], Analyzer.skein_type()}
  def call(module, name, args, arg_types) do
    %{params: params, return_type: return_type} = @signatures[module][name]
    literal = arg_types |> List.first() |> literal_fields()

    # A map literal can hold values of several types, and one that is built on it as well.
    params =
      if literal && {module, name} in [{"Map", "put"}, {"Map", "merge"}],
        do: open_values(params),
        else: params

    letters =
      params |> Enum.zip(arg_types) |> Enum.reduce(%{}, fn {p, a}, seen -> bind(p, a, seen) end)

    expected = Enum.map(params, &expected(&1, letters))
    # If two arguments do not go together, that is one mistake. The type of the call is not
    # known then, so that it does not become a second one.
    letters = Map.drop(letters, Map.get(letters, :clash, []))

    returned =
      literal_result(name, literal, args, arg_types, letters) ||
        pairs(module, name, letters) ||
        return_type |> put_letters(letters, :dynamic) |> Analyzer.taken_out()

    {expected, returned}
  end

  # ------------------------------------------------------------------
  # Which type a letter stands for
  # ------------------------------------------------------------------

  defp bind({:var, letter}, actual, letters) do
    first = Map.get(letters, letter, :unknown)

    case common(first, actual) do
      nil -> Map.update(letters, :clash, [letter], &[letter | &1])
      type -> Map.put(letters, letter, type)
    end
  end

  defp bind({:map, _, _} = param, {:map, _, {:fields, _}} = literal, letters),
    do: bind(param, {:map, key_type(literal), value_type(literal)}, letters)

  # What a function takes is checked, but does not say what a letter is. What it gives does,
  # also if a value of any type came before: `List.reduce(xs, memory.get("n")!, &add)`.
  defp bind({:fn, _, return}, {:fn, _, actual}, letters) do
    letters = Map.reject(letters, fn {_letter, type} -> type == :dynamic end)
    bind(return, actual, letters)
  end

  defp bind({:fn, _, _}, _actual, letters), do: letters

  defp bind({kind, param}, {kind, actual}, letters), do: bind(param, actual, letters)

  defp bind({kind, a, b}, {kind, actual_a, actual_b}, letters),
    do: bind(b, actual_b, bind(a, actual_a, letters))

  # A value of any type. So its letters can be anything.
  defp bind(param, actual, letters) when is_tuple(param) do
    if open?(actual) do
      [_kind | parts] = Tuple.to_list(param)
      Enum.reduce(parts, letters, &bind(&1, actual, &2))
    else
      letters
    end
  end

  defp bind(_param, _actual, letters), do: letters

  defp open?(type) when type in [:unknown, :dynamic], do: true
  defp open?({:widened, _, _}), do: true
  defp open?({:fields, _}), do: true
  defp open?(_type), do: false

  # The type that an argument has to have. A letter that is not known stays a letter, and
  # any type fits it. What the library hands to a function was taken out of something.
  defp expected({:fn, params, return}, letters) do
    params = for param <- params, do: param |> put_letters(letters, nil) |> Analyzer.taken_out()
    {:fn, params, put_letters(return, letters, nil)}
  end

  defp expected(param, letters), do: put_letters(param, letters, nil)

  defp put_letters({:var, letter} = var, letters, default) do
    case letters do
      %{^letter => :unknown} -> if default, do: :unknown, else: var
      %{^letter => type} -> type
      _ -> default || var
    end
  end

  defp put_letters(type, letters, default) when is_tuple(type) do
    [kind | parts] = Tuple.to_list(type)
    List.to_tuple([kind | Enum.map(parts, &put_letters(&1, letters, default))])
  end

  defp put_letters(type, _letters, _default), do: type

  # The pairs of `zip` and `entries` are lists, and a list has values of one type. If the
  # two halves differ, nothing is known about what is in them.
  defp pairs("List", "zip", letters), do: pairs(letters["T"], letters["U"])
  defp pairs("Map", "entries", letters), do: pairs(letters["K"], letters["V"])
  defp pairs(_module, _name, _letters), do: nil

  defp pairs(same, same) when same != nil,
    do: {:list, {:list, same}} |> Analyzer.taken_out()

  defp pairs(_first, _second), do: {:list, {:list, :dynamic}}

  # ------------------------------------------------------------------
  # Map literals
  # ------------------------------------------------------------------

  defp open_values(params), do: Enum.map(params, &open_value/1)

  defp open_value({:map, key, _value}), do: {:map, key, :dynamic}
  defp open_value({:var, "V"}), do: :dynamic
  defp open_value(param), do: param

  # What `{ ... }` holds stays known by its name, because that decides how it is written as
  # JSON, and whether it is the input of a tool.
  defp literal_result("put", %{} = fields, [_, key, _], [_, _, value], letters) do
    case key do
      %AST.StringLit{segments: [{:literal, name}]} -> literal(Map.put(fields, name, value))
      _ -> {:map, letters["K"] || :dynamic, values_type([value | Map.values(fields)])}
    end
  end

  defp literal_result("merge", %{} = fields, _args, [_, other], letters) do
    case literal_fields(other) do
      %{} = over ->
        literal(Map.merge(fields, over))

      nil ->
        {:map, letters["K"] || :dynamic, values_type([value_type(other) | Map.values(fields)])}
    end
  end

  defp literal_result("delete", %{} = fields, [_, key], _types, _letters) do
    case key do
      %AST.StringLit{segments: [{:literal, name}]} -> literal(Map.delete(fields, name))
      _ -> literal(fields)
    end
  end

  defp literal_result("filter", %{} = fields, _args, _types, _letters), do: literal(fields)
  defp literal_result(_name, _literal, _args, _types, _letters), do: nil

  defp literal(fields), do: {:map, :string, {:fields, fields}}

  @doc "The fields of a map literal, or nil for any other type."
  @spec literal_fields(Analyzer.skein_type() | nil) ::
          %{String.t() => Analyzer.skein_type()} | nil
  def literal_fields({:map, _key, {:fields, %{} = fields}}), do: fields
  def literal_fields(_type), do: nil

  @doc "The type of the keys of a map literal. `{}` has none, so any type is right."
  @spec key_type(Analyzer.skein_type()) :: Analyzer.skein_type()
  def key_type({:map, _key, {:fields, fields}}) when fields == %{}, do: :unknown
  def key_type({:map, _key, {:fields, _fields}}), do: :string

  @doc """
  The type of the values of a map. For a literal with values of several types that is
  `Json`, and for `{}` it is not known.
  """
  @spec value_type(Analyzer.skein_type()) :: Analyzer.skein_type()
  def value_type({:map, _key, {:fields, fields}}), do: fields |> Map.values() |> values_type()
  def value_type({:map, _key, value}), do: value
  def value_type(_type), do: :dynamic

  defp values_type(types), do: Enum.reduce(types, :unknown, &(common(&1, &2) || :json))

  # ------------------------------------------------------------------
  # The type that two types have in common
  # ------------------------------------------------------------------

  @doc """
  The type of a place that holds an `a` and a `b`, or nil if there is none. `Json` holds
  everything, a value of any type stays one, and the element of `[]` says nothing.
  """
  @spec common(Analyzer.skein_type(), Analyzer.skein_type()) :: Analyzer.skein_type() | nil
  def common(same, same), do: same
  def common(:unknown, type), do: type
  def common(type, :unknown), do: type

  def common({:map, _, {:fields, %{} = a}}, {:map, _, {:fields, %{} = b}}),
    do: literal(merge_fields(a, b))

  def common(a, b) do
    cond do
      open?(a) or open?(b) -> :dynamic
      a == :json or b == :json -> :json
      literal_fields(a) -> common_map(a, b)
      literal_fields(b) -> common_map(b, a)
      true -> common_parts(a, b)
    end
  end

  defp common_map(literal, other) do
    if Analyzer.types_compatible?(literal, other), do: other
  end

  defp common_parts(a, b) when is_tuple(a) and is_tuple(b) and tuple_size(a) == tuple_size(b) do
    case {Tuple.to_list(a), Tuple.to_list(b)} do
      {[kind | as], [kind | bs]} when kind in [:list, :set, :option, :result, :map] ->
        parts = Enum.zip_with(as, bs, &common/2)
        if nil not in parts, do: List.to_tuple([kind | parts])

      _ ->
        nil
    end
  end

  defp common_parts(_a, _b), do: nil

  @doc "The fields of a map literal that is one of two. A field with two types has none."
  @spec merge_fields(map(), map()) :: map()
  def merge_fields(a, b), do: Map.merge(a, b, fn _name, a, b -> common(a, b) || :dynamic end)
end
