defmodule Skein.Runtime.Handler do
  @moduledoc """
  Finds the HTTP handler of a module that a request is for, and runs it.

  A route has parameters: `/hello/:name` matches `/hello/Ada%20Lovelace`, with `name` as
  `"Ada Lovelace"`.

  The handler gets the request as a map:
  - `:params`: the parameters of the route
  - `:headers`: a map of the request headers, with their names in lower case
  - `:body`: the body as it was sent
  - `:method`: `"GET"`, `"POST"` and so on
  - `:path`: the path as it was sent, without the query

  The compiler knows this map (`Skein.Analyzer.Requests`) and refuses a program that reads
  anything else from it.
  """

  alias Skein.Runtime.HandlerError
  alias Skein.Runtime.Idempotent
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.Run
  alias Skein.Runtime.Trace

  @doc """
  Runs the handler of the module that this request is for.

  Returns `{:ok, status, body, content_type}`, or `{:error, reason}` if the
  module has no handler for the request. The `content_type` is one of `:json`,
  `:text`, or `:html`.

  Raises if the handler fails: a crash goes through, and a handler that ends in
  an `Err` raises `Skein.Runtime.HandlerError`.
  """
  @spec dispatch(module(), atom(), String.t(), map(), String.t()) ::
          {:ok, non_neg_integer(), String.t(), :json | :text | :html} | {:error, String.t()}
  def dispatch(module, method, path, headers, body) do
    handlers = module.__handlers__()

    case find_handler(handlers, method, path) do
      {:ok, handler_info, params} ->
        span = %{kind: :handler, method: method, path: path, route: handler_info.route}

        req = %{
          params: params,
          headers: headers,
          body: body,
          method: method_name(method),
          path: path
        }

        Run.new(fn ->
          Trace.with_span(span, fn -> run(module, handler_info.handler, req) end)
        end)

      :not_found ->
        {:error, "No handler found for #{method} #{path}"}
    end
  end

  # An answer that is an error leaves an `idempotent(key)` free, so that the caller
  # can try again.
  defp run(module, function, req) do
    Idempotent.run(
      fn -> call(module, function, req) end,
      fn {:ok, status, _body, _type} -> status < 400 end
    )
  catch
    {:idempotent_skip} ->
      {:ok, 200, Jason.encode!("already processed"), :json}
  end

  defp call(module, function, req) do
    case apply(module, function, [req]) do
      # Compiled code has put the body in JSON form.
      {:respond_json, status, response_body} ->
        {:ok, status, Jason.encode!(response_body), :json}

      {:respond_text, status, response_body} ->
        text_body = to_string(response_body)
        {:ok, status, text_body, :text}

      {:respond_html, status, response_body} ->
        html_body = to_string(response_body)
        {:ok, status, html_body, :html}

      # A request body that does not fit its type is the mistake of the caller.
      {:error, %Skein.Runtime.ValidationError{} = error} ->
        validation_response(error)

      # Any other `Err` is a failure, and the router answers 500.
      {:error, _} = failed ->
        HandlerError.check!(failed, "#{req.method} #{req.path}")
    end
  rescue
    # A `req.json[T]()!` raises it.
    error in Skein.Runtime.ValidationError ->
      validation_response(error)

    Idempotent.InProgressError ->
      {:ok, 409, Jason.encode!(%{error: "Already in progress"}), :json}
  end

  @doc """
  The response of a handler whose body ends in `value`.

  Compiled code calls this. What `respond.*` returns is a response already, and an
  `Err` is a failure that `dispatch/5` deals with. Any other value is the JSON body
  of a 200. `schema` is what the compiler knew about its type.
  """
  @spec response(term(), map()) :: term()
  def response({kind, _status, _body} = response, _schema)
      when kind in [:respond_json, :respond_text, :respond_html],
      do: response

  def response({:error, _} = failed, _schema), do: failed
  def response(value, schema), do: {:respond_json, 200, JsonSchema.encode(value, schema)}

  @doc """
  Finds the handler for this method and path.

  Returns `{:ok, handler_info, params}` or `:not_found`.
  """
  @spec find_handler([map()], atom(), String.t()) ::
          {:ok, map(), map()} | :not_found
  def find_handler(handlers, method, path) do
    path_segments = split_path(path)

    result =
      Enum.find_value(handlers, fn handler ->
        if handler.method == method do
          route_segments = split_path(handler.route)

          case match_route(route_segments, path_segments, %{}) do
            {:ok, params} -> {:ok, handler, params}
            :no_match -> nil
          end
        end
      end)

    result || :not_found
  end

  @doc """
  Matches a route pattern against a request path, extracting parameters.

  A parameter is percent-decoded. One that is not percent-encoded UTF-8 is handed
  over as it was sent.

  Returns `{:ok, params}` or `:no_match`.
  """
  @spec match_route([String.t()], [String.t()], map()) :: {:ok, map()} | :no_match
  def match_route([], [], params), do: {:ok, params}
  def match_route([], _path, _params), do: :no_match
  def match_route(_route, [], _params), do: :no_match

  def match_route([":" <> param_name | route_rest], [value | path_rest], params) do
    params = Map.put(params, String.to_atom(param_name), percent_decode(value))
    match_route(route_rest, path_rest, params)
  end

  def match_route([segment | route_rest], [segment | path_rest], params) do
    match_route(route_rest, path_rest, params)
  end

  def match_route(_route, _path, _params), do: :no_match

  defp percent_decode(segment) do
    decoded = URI.decode(segment)
    if String.valid?(decoded), do: decoded, else: segment
  rescue
    ArgumentError -> segment
  end

  defp split_path(path) do
    path
    |> String.split("/")
    |> Enum.reject(&(&1 == ""))
  end

  defp method_name(method), do: method |> Atom.to_string() |> String.upcase()

  defp validation_response(%Skein.Runtime.ValidationError{} = error) do
    body = Jason.encode!(%{error: "validation_failed", violations: error.violations})
    {:ok, error.status, body, :json}
  end
end
