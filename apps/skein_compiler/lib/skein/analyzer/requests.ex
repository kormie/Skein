defmodule Skein.Analyzer.Requests do
  @moduledoc """
  The type of what a handler gets.

  For an HTTP handler, the runtime makes the same map for every request
  (`Skein.Runtime.Handler.dispatch/5`), and the route says which parameters are in it. So
  the type of each part is known, and a part that is not there is an error (E0020).

  The request and its `params` are records, like the state of an agent. Their names are
  `request` and `params`, which no type of a program can have. So no function has a
  parameter of these types, and an error says which parts to pass.

  What a queue or a topic hands over is whatever some program published. Its type is not
  known, and `msg.json[T]()` checks it when the program runs.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error

  @request {:user_type, "request"}
  @params {:user_type, "params"}

  # In the order in which an error lists them
  @fields [
    {"params", @params},
    {"headers", {:map, :string, :string}},
    {"body", :string},
    {"method", :string},
    {"path", :string}
  ]

  @doc "The types that only this module knows the fields of."
  @spec types() :: [Analyzer.skein_type()]
  def types, do: [@request, @params]

  @doc "The names of the fields of a request."
  @spec fields() :: [String.t()]
  def fields, do: Enum.map(@fields, &elem(&1, 0))

  @doc """
  The names that a program can read from the `params` of a request. A route can have other
  parameters too, such as `:user-id`.
  """
  @spec readable_parameters(String.t()) :: [String.t()]
  def readable_parameters(route), do: route |> parameters() |> Enum.filter(&name?/1)

  @doc "What is in scope in the body of a handler. Only a schedule can have no parameter."
  @spec variables(AST.Handler.t()) :: %{String.t() => Analyzer.skein_type()}
  def variables(%AST.Handler{param: nil}), do: %{}
  def variables(%AST.Handler{source: "http", param: param}), do: %{param => @request}
  def variables(%AST.Handler{param: param}), do: %{param => :dynamic}

  @doc """
  Can a program call `name.json[T]()`? A request goes with its type to other names, and a
  message is known by the name of the parameter alone.
  """
  @spec json?(String.t(), map()) :: boolean()
  def json?(name, env) do
    case {env.variables[name], env[:handler]} do
      {@request, _handler} -> true
      {:dynamic, %AST.Handler{param: ^name, source: source}} -> source != "http"
      _ -> false
    end
  end

  @doc "The type of a field of the request or of its `params`, or an error."
  @spec field(Analyzer.skein_type(), String.t(), AST.meta(), map()) ::
          {:ok, Analyzer.skein_type()} | {:error, Error.t()}
  def field(@request, field, meta, %{handler: handler} = env) do
    case List.keyfind(@fields, field, 0) do
      {^field, type} -> {:ok, type}
      nil -> {:error, request_field_error(field, handler, meta, env)}
    end
  end

  def field(@params, field, meta, %{handler: %AST.Handler{route: route}} = env) do
    names = parameters(route)

    if field in names,
      do: {:ok, :string},
      else: {:error, parameter_error(field, names, route, meta, env)}
  end

  @doc "The types of all `params` of a request by name. nil for any other type."
  @spec parameter_types(Analyzer.skein_type(), map()) ::
          %{String.t() => Analyzer.skein_type()} | nil
  def parameter_types(@params, %{handler: %AST.Handler{route: route}}),
    do: Map.new(parameters(route), &{&1, :string})

  def parameter_types(_type, _env), do: nil

  @doc """
  The hint for a request, or all of its `params`, where a value of another type has to be.
  `nil` for any other type.
  """
  @spec whole_value_hint(Analyzer.skein_type(), map()) :: String.t() | nil
  def whole_value_hint(@request, env) do
    "The type of a request has no name in the language. Pass the parts that are needed, such as " <>
      Enum.map_join(["body" | first_parameter(env)], " or ", &"#{env.handler.param}.#{&1}")
  end

  def whole_value_hint(@params, env) do
    case first_parameter(env) do
      [parameter] ->
        "The parameters of a route are fields. Read the one that is needed, such as " <>
          "#{env.handler.param}.#{parameter}"

      [] ->
        "This route has no parameters"
    end
  end

  def whole_value_hint(_type, _env), do: nil

  # The parameters of a route, as `Skein.Runtime.Handler` finds them
  defp parameters(route),
    do: for(":" <> name <- String.split(route, "/", trim: true), do: name)

  defp first_parameter(%{handler: %AST.Handler{route: route}}) do
    route |> readable_parameters() |> Enum.take(1) |> Enum.map(&"params.#{&1}")
  end

  defp name?(text), do: text =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  # ------------------------------------------------------------------
  # Errors
  # ------------------------------------------------------------------

  defp request_field_error("json", %AST.Handler{param: param}, meta, env) do
    %{
      error("'json' of a request is a function, and not a field", meta, env)
      | fix_hint:
          "Write #{param}.json[T]() with the type of the body in the place of T, or " <>
            "#{param}.json[Json]() for any JSON",
        fix_code: "#{param}.json[T]()",
        fix_changes: :code
    }
  end

  defp request_field_error(field, %AST.Handler{route: route}, meta, env) do
    error = error("A request has no field '#{field}'", meta, env)

    cond do
      field in parameters(route) ->
        suggest(error, field, "params.#{field}", meta)

      similar = Analyzer.similar_name(field, fields()) ->
        suggest(error, field, similar, meta)

      String.starts_with?(field, "query") or field == "search" ->
        %{
          error
          | fix_hint:
              "Skein has no query parameters: what comes after '?' in an address does not " <>
                "reach the handler. Put the value in the route, as in " <>
                "\"#{with_parameter(route, "name")}\", or in the body"
        }

      true ->
        %{error | fix_hint: "It has: #{Enum.join(fields(), ", ")}"}
    end
  end

  defp parameter_error(field, names, route, meta, env) do
    {readable, unreadable} = Enum.split_with(names, &name?/1)
    error = error("The route \"#{route}\" has no parameter '#{field}'", meta, env)

    cond do
      names == [] ->
        %{
          error
          | fix_hint:
              "It has none. A part of a route that starts with ':' is one, as in " <>
                "\"#{with_parameter(route, field)}\""
        }

      similar = Analyzer.similar_name(field, readable) ->
        suggest(error, field, similar, meta)

      meant = unreadable_parameter(field, unreadable, readable) ->
        name = if name?(plain(meant)), do: plain(meant), else: field

        %{
          error
          | fix_hint:
              "A program cannot read ':#{meant}': a name has only the letters A to Z, digits " <>
                "and '_', and does not start with a digit. Call it ':#{name}' in the route"
        }

      true ->
        %{error | fix_hint: "Its parameters are: #{Enum.join(names, ", ")}"}
    end
  end

  # A parameter that no program can read, if the program means it. `req.params.user-id` is
  # `req.params.user` minus `id`, and `req.params.user_id` is what people try next.
  defp unreadable_parameter(field, unreadable, readable) do
    Enum.find(unreadable, fn name ->
      String.starts_with?(name, field) or
        Analyzer.similar_name(field, [plain(name)]) != nil
    end) || if(readable == [], do: hd(unreadable))
  end

  defp plain(name), do: String.replace(name, ~r/[^A-Za-z0-9_]+/, "_")

  defp with_parameter(route, name), do: String.trim_trailing(route, "/") <> "/:" <> name

  # The suggestion can replace the name of the field as it is
  defp suggest(error, field, suggestion, meta) do
    span = Analyzer.span_from_meta(meta, field)

    %{
      error
      | fix_hint: "Did you mean '#{suggestion}'?",
        fix_code: suggestion,
        fix_changes: :code,
        span: span,
        edit_kind: if(span, do: :replace)
    }
  end

  defp error(message, meta, env) do
    %Error{
      code: "E0020",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, env.file)
    }
  end
end
