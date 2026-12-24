defmodule Skein.Runtime.Server do
  @moduledoc """
  HTTP server for Skein handler modules, powered by Bandit + Plug.

  Starts a Bandit HTTP server that routes requests through a Plug pipeline
  built from the compiled Skein module's handler declarations.

  ## Usage

      {:ok, pid} = Skein.Runtime.Server.start_link(
        module: Skein.User.MyService,
        port: 4000
      )

  The server will:
  1. Build a Plug router from `__handlers__/0` on the compiled module
  2. Start the declared supervisors and their agents (see `Skein.Runtime.SupervisorHost`).
     They live as long as the server
  3. Start Bandit on the given port
  4. Dispatch requests to compiled Skein handlers
  5. Return JSON responses
  6. Serve trace data at `GET /__skein/traces`

  The server is the level above the supervisors, so it follows the rule of OTP: when one
  of them gives up, it ends too, with the reason
  `{:shutdown, {:supervisor_gave_up, message}}`. When one of them cannot start its agents,
  `start_link/1` returns `{:error, {:shutdown, {:supervisor_failed, message}}}`. The
  messages are for people.
  """

  use GenServer

  alias Skein.Runtime.Router
  alias Skein.Runtime.SupervisorHost

  @doc """
  Starts the HTTP server.

  Options:
  - `:modules` — A list of compiled Skein modules to mount (preferred)
  - `:module` — A single compiled Skein module (shorthand for `modules: [m]`)
  - `:port` — Port to listen on (default: 4000)

  At least one of `:modules`/`:module` is required. Every module's HTTP
  handlers are mounted behind one server and its background (schedule/
  queue/topic) handlers are registered.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc """
  Stops the server.
  """
  @spec stop(pid() | atom()) :: :ok
  def stop(server) do
    GenServer.stop(server)
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(opts) do
    modules =
      case Keyword.get(opts, :modules) do
        nil -> [Keyword.fetch!(opts, :module)]
        mods when is_list(mods) -> mods
      end

    port = Keyword.get(opts, :port, 4000)

    # To report why a supervisor ended, and not just end with it.
    Process.flag(:trap_exit, true)

    router = Router.build_multi(modules)
    Enum.each(modules, &register_background_handlers/1)

    with {:ok, supervisors} <- start_supervisors(modules),
         {:ok, bandit_pid} <- start_http(router, port) do
      {:ok,
       %{
         modules: modules,
         module: hd(modules),
         port: port,
         bandit_pid: bandit_pid,
         supervisors: supervisors
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # Linked to this process, so they live exactly as long as the service.
  defp start_supervisors(modules) do
    Enum.reduce_while(modules, {:ok, %{}}, fn module, {:ok, supervisors} ->
      case SupervisorHost.start_supervisors(module) do
        {:ok, pids} ->
          started = pids |> Enum.zip(SupervisorHost.declarations(module)) |> Map.new()
          {:cont, {:ok, Map.merge(supervisors, started)}}

        {:error, message} ->
          {:halt, {:error, {:shutdown, {:supervisor_failed, message}}}}
      end
    end)
  end

  defp start_http(router, port) do
    with {:error, reason} <- Bandit.start_link(plug: router, port: port, ip: {127, 0, 0, 1}),
         do: {:error, {:listen_failed, reason}}
  end

  @impl true
  def handle_info({:EXIT, pid, :shutdown}, %{supervisors: supervisors} = state)
      when is_map_key(supervisors, pid) do
    message = supervisors |> Map.fetch!(pid) |> SupervisorHost.gave_up()
    {:stop, {:shutdown, {:supervisor_gave_up, message}}, state}
  end

  def handle_info({:EXIT, _pid, reason}, state) when reason != :normal,
    do: {:stop, reason, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if Process.alive?(state.bandit_pid) do
      Supervisor.stop(state.bandit_pid)
    end

    :ok
  end

  # Schedule, queue, and topic handlers fire from runtime dispatch rather
  # than HTTP routing — register each one so a running service receives them.
  defp register_background_handlers(module) do
    if function_exported?(module, :__handlers__, 0) do
      Enum.each(module.__handlers__(), &register_background_handler(&1, module))
    end

    :ok
  end

  defp register_background_handler(%{source: :schedule} = handler, module) do
    Skein.Runtime.Schedule.register(handler.route, module, handler.handler)
  end

  defp register_background_handler(%{source: :queue} = handler, module) do
    Skein.Runtime.Queue.subscribe(handler.route, module, handler.handler)
  end

  defp register_background_handler(%{source: :topic} = handler, module) do
    Skein.Runtime.Topic.subscribe(handler.route, module, handler.handler)
  end

  defp register_background_handler(_handler, _module), do: :ok
end
