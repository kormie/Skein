defmodule Skein.Analyzer.Arguments do
  @moduledoc """
  Checks what a program hands to `respond`, `idempotent` and the filter of a query
  (E0020). These have no signature that `Skein.Analyzer` could compare a call with.

  An `Email` or a `Url` does where a `String` is needed, because it is a text. In a filter the
  three do for each other. A `Json`, and a value whose type is not known, goes through.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Library
  alias Skein.Analyzer.Requests
  alias Skein.Analyzer.ToolInputs
  alias Skein.AST
  alias Skein.Error

  @doc """
  Whether a value of the type `given` can be handed to a call that needs `expected`.

  This is a little more strict than `Analyzer.types_compatible?/2`. Where a
  function belongs, a value whose type is not known does not fit. It could be a function of
  another module, which would run with the permissions of that module. The name of a tool can
  be a `String` that the program got from somewhere.
  """
  @spec fits?(Analyzer.skein_type(), Analyzer.skein_type()) :: boolean()
  def fits?(given, :json), do: data?(given)
  def fits?(:string, {:user_type, "ToolName"}), do: true

  # A function gets what the call hands to it, and gives what the call needs
  def fits?({:fn, takes, gives}, {:fn, gets, needs}) when length(takes) == length(gets) do
    Enum.all?(Enum.zip(gets, takes), fn {got, taken} -> fits?(got, taken) end) and
      fits?(gives, needs)
  end

  def fits?(_given, {:fn, _, _}), do: false

  # The whole output of a tool is an object. A program that needs one of its fields has to say
  # which. It is like a record, so it is no map: `Map.has` would not find its fields.
  def fits?({:fields, _} = type, expected),
    do: not whole_output?(type) or object?(expected)

  # A place that holds the output of a tool can hold a map literal too, see `Library.common/2`
  def fits?({:map, _, {:fields, _}}, {:fields, _}), do: true

  # `[]` and `None` hold nothing, so they fit
  def fits?({kind, :unknown}, {kind, _}) when kind in [:list, :set, :option], do: true

  def fits?({kind, given}, {kind, expected}) when kind in [:list, :set, :option],
    do: fits?(given, expected)

  def fits?(given, expected), do: Analyzer.types_compatible?(given, expected)

  @doc """
  Whether a type is the whole output of a tool. What one of its fields holds is not known if
  the tool is in another file, so that is not an object for sure.
  """
  @spec whole_output?(Analyzer.skein_type()) :: boolean()
  def whole_output?({:fields, {:tool, _name, [_field | _]}}), do: false
  def whole_output?({:fields, _}), do: true
  def whole_output?(_type), do: false

  defp object?({:user_type, name}), do: name != "ToolName"
  defp object?({:widened, _, _}), do: true
  defp object?({kind, _}) when kind in [:fields, :var], do: true
  defp object?(expected), do: expected in [:unknown, :dynamic]

  defp data?({:fn, _params, _return}), do: false
  defp data?(%{} = fields), do: fields |> Map.values() |> data?()
  defp data?(types) when is_list(types), do: Enum.all?(types, &data?/1)
  defp data?(type) when is_tuple(type), do: type |> Tuple.to_list() |> Enum.all?(&data?/1)
  defp data?(_type), do: true

  @typep argument :: {AST.expr(), Analyzer.skein_type()}

  @doc "The errors for the status and the body of `respond.<kind>`."
  @spec respond(String.t(), argument(), argument(), AST.meta(), map()) :: [Error.t()]
  def respond(kind, status, body, meta, env),
    do: status(kind, status, meta, env) ++ body(kind, body, meta, env)

  defp status(kind, {status, type}, meta, env) do
    number = written_out(status)

    cond do
      not allowed?(type, :int) ->
        hint = "The status comes first, as in respond.#{kind}(200, body)"
        message = "The status of 'respond.#{kind}' is an Int"
        [mismatch(message, hint, {status, type}, :int, meta, env)]

      number && number not in 100..599 ->
        message = "HTTP has no status #{number}: it is a number from 100 to 599"
        [error(message, "A usual one is 200, 400, 404 or 500", status, meta, env)]

      true ->
        []
    end
  end

  defp written_out(%AST.IntLit{value: value}), do: value
  defp written_out(%AST.UnaryOp{op: :negate, operand: %AST.IntLit{value: value}}), do: -value
  defp written_out(_status), do: nil

  defp body("json", {_, type} = body, meta, env) do
    if fits?(type, :json) do
      []
    else
      hint = "Pass the value that goes out"
      [mismatch("The body of 'respond.json' is Json", hint, body, :json, meta, env)]
    end
  end

  defp body(kind, {_, type} = body, meta, env) do
    if text?(type) do
      []
    else
      hint =
        if Requests.whole_value_hint(type, env) || is_atom(type),
          do: "Pass a String as the body",
          else: "Pass a String as the body, or send the value with respond.json(200, body)"

      [mismatch("The body of 'respond.#{kind}' is a String", hint, body, :string, meta, env)]
    end
  end

  @doc "The errors for the key of `idempotent`."
  @spec key(argument(), AST.meta(), map()) :: [Error.t()]
  def key({_, type} = key, meta, env) do
    message = "The key of 'idempotent' is a String"
    hint = "Pass a String that is the same when the work is the same"
    if text?(type), do: [], else: [mismatch(message, hint, key, :string, meta, env)]
  end

  @doc """
  The errors for the filter of a query on a table with records of type `record`.

  A filter names fields of the record, with the value that each has to have. The names in a
  map literal are known, and so are the fields of a record.
  """
  @spec filter(String.t(), argument(), AST.TypeDecl.t(), AST.meta(), map()) :: [Error.t()]
  def filter(query, {_, type} = filter, record, meta, env) do
    case ToolInputs.fields(type, env) do
      {_kind, given} ->
        declared = Map.new(record.fields, &{&1.name, Analyzer.resolve_type(&1.type, env.types)})

        for {name, one_of} <- Enum.sort(given),
            type <- Library.alternatives(one_of),
            type != :absent,
            error <- in_filter(query, name, type, declared[name], record, filter, meta, env),
            uniq: true,
            do: error

      nil ->
        message = "The filter of #{query} is a map"
        hint = "Name the fields that have to match, as in { name: value }. {} gives every record"

        if allowed?(type, {:map, :string, :json}) or whole_output?(type),
          do: [],
          else: [mismatch(message, hint, filter, {:map, :string, :json}, meta, env)]
    end
  end

  defp in_filter(query, name, _type, nil, record, {node, _}, meta, env) do
    names = Enum.map(record.fields, & &1.name)
    similar = Analyzer.similar_name(name, names)
    fields = "'#{record.name}' has fields: #{names |> Enum.sort() |> Enum.join(", ")}"
    hint = if similar, do: "Did you mean '#{similar}'? #{fields}", else: fields
    [error("Unknown field '#{name}' in the filter of #{query}", hint, node, meta, env)]
  end

  # As in a record literal, an Option field has the value itself
  defp in_filter(query, name, given, expected, _record, {node, _}, meta, env) do
    given = value_in(given)
    expected = value_in(expected)

    if allowed?(Library.texts(given), Library.texts(expected)) do
      []
    else
      type = Analyzer.format_type(expected)
      message = "Field '#{name}' in the filter of #{query} expects #{type}"
      hint = "Give '#{name}' a value of type #{type}"
      [mismatch(message, hint, {node, given}, expected, meta, env)]
    end
  end

  defp value_in({:option, type}), do: type
  defp value_in(type), do: type

  defp text?(type), do: allowed?(Library.texts(type), :string)

  # A `Json` can turn out to be anything
  defp allowed?(:json, _expected), do: true
  defp allowed?(type, expected), do: fits?(type, expected)

  # `message` says what belongs there, and this adds what is there
  defp mismatch(message, hint, {node, type}, expected, meta, env) do
    hint = Analyzer.mismatch_hint(hint, type, expected, env)
    error("#{message}, got #{Analyzer.format_type(type)}", hint, node, meta, env)
  end

  defp error(message, hint, node, meta, env) do
    %Error{
      code: "E0020",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(Map.get(node, :meta) || meta, env.file),
      fix_hint: hint
    }
  end
end
