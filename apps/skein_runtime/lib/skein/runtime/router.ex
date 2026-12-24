defmodule Skein.Runtime.Router do
  @moduledoc """
  Makes a plug from the HTTP handlers of compiled Skein modules.

  It answers 404 if no handler has the route, 405 for a method that it does not know, 413
  for a body of more than 8 MB, and 500 if the handler fails. The 500 does not say why. All
  other answers come from
  `Skein.Runtime.Handler`, also the 400 for a body that does not fit the `T` of
  `req.json[T]`, and the 409 for an `idempotent` key that another run holds.

      router = Skein.Runtime.Router.build(MySkeinModule)
      Bandit.start_link(plug: router, port: 4000)
  """

  require Logger

  alias Skein.Runtime.Handler
  alias Skein.Runtime.HandlerError

  # The largest request body, in bytes. The whole body is in memory while its handler runs,
  # so there has to be a limit. Phoenix has the same one, and it is ample for JSON. The page
  # about handlers names it.
  @max_body_bytes 8_000_000

  @doc """
  Returns a plug for the handlers of one module.
  """
  @spec build(module()) :: module()
  def build(skein_module) do
    router_name =
      Module.concat([Skein.Runtime.Router, Generated, skein_module])

    # The module may have been compiled again.
    if :code.is_loaded(router_name) do
      :code.purge(router_name)
      :code.delete(router_name)
    end

    contents =
      quote do
        @behaviour Plug

        @impl true
        def init(opts), do: opts

        @impl true
        def call(conn, _opts) do
          Skein.Runtime.Router.dispatch(conn, unquote(skein_module))
        end
      end

    Module.create(router_name, contents, Macro.Env.location(__ENV__))
    router_name
  end

  @doc """
  Returns a plug for the handlers of several modules. The first module with a route for the
  request handles it.
  """
  @spec build_multi([module()]) :: module()
  def build_multi(skein_modules) do
    router_name =
      Module.concat([
        Skein.Runtime.Router,
        Generated,
        Multi,
        :"M#{:erlang.phash2(skein_modules)}"
      ])

    if :code.is_loaded(router_name) do
      :code.purge(router_name)
      :code.delete(router_name)
    end

    contents =
      quote do
        @behaviour Plug

        @impl true
        def init(opts), do: opts

        @impl true
        def call(conn, _opts) do
          Skein.Runtime.Router.dispatch_multi(conn, unquote(skein_modules))
        end
      end

    Module.create(router_name, contents, Macro.Env.location(__ENV__))
    router_name
  end

  @doc """
  Answers a request with the handlers of one module.
  """
  @spec dispatch(Plug.Conn.t(), module()) :: Plug.Conn.t()
  def dispatch(conn, skein_module) do
    dispatch_multi(conn, [skein_module])
  end

  @doc """
  Answers a request with the handlers of the first module that has a route for it.
  """
  @spec dispatch_multi(Plug.Conn.t(), [module()]) :: Plug.Conn.t()
  def dispatch_multi(conn, skein_modules) do
    case read_body(conn, "") do
      {:ok, body, conn} ->
        answer(conn, skein_modules, body)

      {:too_large, conn} ->
        error = %{error: "Request body too large", max_bytes: @max_body_bytes}
        send_error(conn, 413, error)

      {:error, reason} ->
        Logger.warning("Skein router: failed to read request body: #{inspect(reason)}")
        send_error(conn, 400, %{error: "Bad Request"})
    end
  end

  # A server may hand over the body in several pieces.
  defp read_body(conn, read) do
    case Plug.Conn.read_body(conn, length: @max_body_bytes) do
      {_, piece, conn} when byte_size(read) + byte_size(piece) > @max_body_bytes ->
        {:too_large, conn}

      {:more, piece, conn} ->
        read_body(conn, read <> piece)

      {:ok, piece, conn} ->
        {:ok, read <> piece, conn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_error(conn, status, error) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(error))
  end

  defp answer(conn, skein_modules, body) do
    case method_atom(conn.method) do
      {:ok, method} ->
        path = conn.request_path
        headers = Map.new(conn.req_headers)

        attempt_modules(conn, skein_modules, method, path, headers, body)

      :error ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(405, ~s({"error":"Method Not Allowed"}))
    end
  end

  defp attempt_modules(conn, [], _method, _path, _headers, _body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(404, ~s({"error":"Not Found"}))
  end

  defp attempt_modules(conn, [skein_module | rest], method, path, headers, body) do
    try do
      case Handler.dispatch(skein_module, method, path, headers, body) do
        {:ok, status, resp_body, content_type} ->
          conn
          |> Plug.Conn.put_resp_content_type(content_type_string(content_type))
          |> Plug.Conn.send_resp(status, resp_body)

        {:error, _reason} ->
          attempt_modules(conn, rest, method, path, headers, body)
      end
    rescue
      exception ->
        HandlerError.log("#{conn.method} #{path}", :error, exception, __STACKTRACE__)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, ~s({"error":"Internal Server Error"}))
    end
  end

  defp content_type_string(:json), do: "application/json"
  defp content_type_string(:text), do: "text/plain"
  defp content_type_string(:html), do: "text/html"

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  # The method comes from outside. If any text became an atom, a client could fill the
  # table of atoms, and the VM would stop.
  defp method_atom("GET"), do: {:ok, :get}
  defp method_atom("POST"), do: {:ok, :post}
  defp method_atom("PUT"), do: {:ok, :put}
  defp method_atom("PATCH"), do: {:ok, :patch}
  defp method_atom("DELETE"), do: {:ok, :delete}
  defp method_atom("HEAD"), do: {:ok, :head}
  defp method_atom("OPTIONS"), do: {:ok, :options}
  defp method_atom(_other), do: :error
end
