defmodule Skein.Runtime.Handler do
  @moduledoc """
  HTTP request dispatch for compiled Skein handler modules.

  Matches incoming requests against handler metadata from compiled modules,
  extracts route parameters, builds request maps, and dispatches to the
  appropriate handler function.

  ## Route Matching

  Routes use `:param` syntax for path parameters. For example:
  - `/users/:id` matches `/users/123` and binds `id` to `"123"`
  - `/hello/:name` matches `/hello/Ada%20Lovelace` and binds `name` to
    `"Ada Lovelace"`
  - `/users` matches exactly `/users`

  ## Request Map

  Handler functions receive a request map with:
  - `:params` — Map of path parameters extracted from the route
  - `:headers` — Map of request headers
  - `:body` — Raw request body string
  - `:method` — HTTP method atom (`:get`, `:post`, etc.)
  - `:path` — Request path string
  """

  alias Skein.Runtime.Options
  alias Skein.Runtime.Trace

  @doc """
  Dispatches an HTTP request to the appropriate handler in the given module.

  Returns `{:ok, status, body, content_type}` or `{:error, reason}`.
  The `content_type` is one of `:json`, `:text`, or `:html`.
  """
  @spec dispatch(module(), atom(), String.t(), map(), String.t()) ::
          {:ok, non_neg_integer(), String.t(), :json | :text | :html} | {:error, String.t()}
  def dispatch(module, method, path, headers, body) do
    handlers = module.__handlers__()

    case find_handler(handlers, method, path) do
      {:ok, handler_info, params} ->
        Trace.with_span(
          %{kind: :handler, method: method, path: path, route: handler_info.route},
          fn ->
            req = %{
              params: params,
              headers: headers,
              body: body,
              method: method,
              path: path
            }

            handler_fn = handler_info.handler

            try do
              case apply(module, handler_fn, [req]) do
                {:respond_json, status, response_body} ->
                  json_body = encode_json(response_body)
                  {:ok, status, json_body, :json}

                {:respond_text, status, response_body} ->
                  text_body = to_string(response_body)
                  {:ok, status, text_body, :text}

                {:respond_html, status, response_body} ->
                  html_body = to_string(response_body)
                  {:ok, status, html_body, :html}

                # A propagated (`?`) request-validation error becomes a clean
                # 400, not a 200 or 500 (skein-testing#25).
                {:error, %Skein.Runtime.ValidationError{} = error} ->
                  validation_response(error)

                other ->
                  {:ok, 200, encode_json(other), :json}
              end
            rescue
              # A `req.json[T]!` that fails validation raises the error; map it
              # to a 400 rather than letting it surface as a 500.
              error in Skein.Runtime.ValidationError ->
                validation_response(error)
            catch
              {:idempotent_skip} ->
                {:ok, 200, encode_json("already processed"), :json}
            end
          end
        )

      :not_found ->
        {:error, "No handler found for #{method} #{path}"}
    end
  end

  @doc """
  Finds a matching handler for the given method and path.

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

  # Split a path into segments, filtering out empty strings
  defp split_path(path) do
    path
    |> String.split("/")
    |> Enum.reject(&(&1 == ""))
  end

  defp validation_response(%Skein.Runtime.ValidationError{} = error) do
    body = Jason.encode!(%{error: "validation_failed", violations: error.violations})
    {:ok, error.status, body, :json}
  end

  # Option-typed record fields are total in-language ({:some, v} / :none,
  # #294); on the JSON wire they are bare values / absent keys — strip
  # before encoding.
  defp encode_json(value) when is_binary(value), do: Jason.encode!(value)
  defp encode_json(value) when is_integer(value), do: Jason.encode!(value)
  defp encode_json(value) when is_float(value), do: Jason.encode!(value)
  defp encode_json(value) when is_boolean(value), do: Jason.encode!(value)
  defp encode_json(:none), do: Jason.encode!(nil)
  defp encode_json(value) when is_atom(value), do: Jason.encode!(Atom.to_string(value))
  defp encode_json(value) when is_map(value), do: Jason.encode!(Options.strip(value))
  defp encode_json(value) when is_list(value), do: Jason.encode!(Options.strip(value))
  defp encode_json({:some, value}), do: encode_json(value)
  defp encode_json(value), do: Jason.encode!(inspect(value))
end
