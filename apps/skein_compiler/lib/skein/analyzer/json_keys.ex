defmodule Skein.Analyzer.JsonKeys do
  @moduledoc """
  Finds a `Map` in the `T` of `json[T]` whose keys cannot be read from JSON (E0020).

  A key in JSON is a text. The runtime reads it as the type of the key
  (`Skein.Runtime.JsonSchema`), and that works if one text stands for each value. A record,
  a list or an enum with data has no text, and a `Float` has many: `1.5` and `1.50`.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error

  @readable [:string, :int, :bool, :uuid, :instant, :duration, :email, :url, :json, :dynamic]

  @doc "The error for `callee[type]()`, if there is one."
  @spec errors(String.t(), Analyzer.skein_type(), AST.meta(), map()) :: [Error.t()]
  def errors(callee, type, meta, env) do
    case find(type, env, []) do
      nil ->
        []

      {:map, key, _value} = map ->
        [
          %Error{
            code: "E0020",
            severity: :error,
            message:
              "'#{callee}' cannot read a #{Analyzer.format_type(map)}: a key in JSON is a text, " <>
                "and no text stands for #{Analyzer.a_type(key)}",
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint:
              "Use a key that is a String, Int, Bool, Uuid, Instant, Duration, Email, Url or " <>
                "an enum without data, or read a list of records that have the key as a field"
          }
        ]
    end
  end

  # The first such map in a type. A type can contain itself, so `seen` has the names that
  # were opened.
  defp find({:map, key, value} = map, env, seen),
    do: if(readable?(key, env), do: find(value, env, seen), else: map)

  defp find({kind, name}, env, seen) when kind in [:user_type, :enum] do
    if name not in seen do
      declared = if kind == :enum, do: env.enums[name], else: env.types[name]
      first(field_types(declared, env), env, [name | seen])
    end
  end

  defp find({kind, inner}, env, seen) when kind in [:list, :set, :option],
    do: find(inner, env, seen)

  defp find({:result, ok, err}, env, seen), do: first([ok, err], env, seen)
  defp find(_type, _env, _seen), do: nil

  defp first(types, env, seen), do: Enum.find_value(types, &find(&1, env, seen))

  defp field_types(%AST.TypeDecl{fields: fields}, env),
    do: Enum.map(fields, &Analyzer.resolve_type(&1.type, env.types))

  defp field_types(%AST.EnumDecl{variants: variants}, env),
    do: for(v <- variants, field <- v.fields, do: Analyzer.resolve_type(field.type, env.types))

  defp field_types(_not_declared, _env), do: []

  defp readable?({:enum, name}, env) do
    case env.enums[name] do
      %AST.EnumDecl{variants: variants} -> Enum.all?(variants, &(&1.fields == []))
      nil -> true
    end
  end

  defp readable?(key, _env), do: key in @readable
end
