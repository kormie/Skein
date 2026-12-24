defmodule Skein.Runtime.Queue do
  @moduledoc """
  Hands each message of a queue to the handlers of that queue.

  `Skein.Runtime.Server` registers the `handler queue "..."` declarations of a module when
  a service starts. One process does all the work: it takes the messages in the order in
  which they were published, and runs the handlers one after the other. The messages that
  wait are in its mailbox, so they are gone when the VM stops.
  """

  use GenServer

  alias Skein.Runtime.BackgroundHandler
  alias Skein.Runtime.Trace

  @doc """
  Starts the process.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, %{}, name: name)
  end

  @doc """
  Registers a handler of a compiled module for a queue.
  """
  @spec subscribe(String.t(), module(), atom()) :: :ok
  def subscribe(queue_name, module, handler_fn) do
    ensure_started()
    GenServer.call(__MODULE__, {:subscribe, queue_name, {:module, module, handler_fn}})
  end

  @doc """
  Registers a function for a queue, for tests.
  """
  @spec subscribe_fn(String.t(), function()) :: :ok
  def subscribe_fn(queue_name, fun) when is_function(fun, 1) do
    ensure_started()
    GenServer.call(__MODULE__, {:subscribe, queue_name, {:fn, fun}})
  end

  @doc """
  Puts a message in a queue, for a caller in Elixir. Does not wait for the handlers.
  """
  @spec publish(String.t(), map()) :: :ok
  def publish(queue_name, message) do
    ensure_started()
    GenServer.cast(__MODULE__, {:publish, queue_name, message})
  end

  @doc """
  Runs `queue.publish(name, data)` of a Skein program. Returns `{:ok, queue_name}` as soon
  as the message is in the queue.
  """
  @spec publish(String.t(), term(), list()) :: {:ok, String.t()} | {:error, {:denied, String.t()}}
  def publish(queue_name, message, capabilities) do
    Trace.with_span(%{kind: :queue, method: :publish, queue: queue_name}, fn ->
      case Skein.Runtime.Capability.check_scoped("queue.publish", queue_name, capabilities) do
        :ok ->
          publish(queue_name, message)
          {:ok, queue_name}

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Returns the names of the queues that have a handler.
  """
  @spec list_queues() :: [String.t()]
  def list_queues do
    ensure_started()
    GenServer.call(__MODULE__, :list_queues)
  end

  @doc """
  Forgets all handlers, for tests.
  """
  @spec reset_all() :: :ok
  def reset_all do
    try do
      if Process.whereis(__MODULE__) do
        GenServer.call(__MODULE__, :reset)
      end
    catch
      :exit, _ -> :ok
    end

    :ok
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    {:ok, %{subscriptions: %{}}}
  end

  @impl true
  def handle_call({:subscribe, queue_name, handler}, _from, state) do
    subs = Map.update(state.subscriptions, queue_name, [handler], &[handler | &1])
    {:reply, :ok, %{state | subscriptions: subs}}
  end

  def handle_call(:list_queues, _from, state) do
    {:reply, Map.keys(state.subscriptions), state}
  end

  def handle_call(:reset, _from, _state) do
    {:reply, :ok, %{subscriptions: %{}}}
  end

  @impl true
  def handle_cast({:publish, queue_name, message}, state) do
    case Map.get(state.subscriptions, queue_name, []) do
      [] ->
        :ok

      handlers ->
        Enum.each(handlers, fn handler ->
          BackgroundHandler.run(%{kind: :queue, queue: queue_name}, queue_name, handler, message)
        end)
    end

    {:noreply, state}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  # For a VM in which the application is not started (`--no-start`).
  defp ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case start_link() do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
        end

      _pid ->
        :ok
    end
  end
end
