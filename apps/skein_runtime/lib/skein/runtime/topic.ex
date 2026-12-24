defmodule Skein.Runtime.Topic do
  @moduledoc """
  Hands each message of a topic to all handlers of that topic.

  It works like `Skein.Runtime.Queue`: one process, which runs the handlers one after the
  other, with the messages that wait in its mailbox.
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
  Registers a handler of a compiled module for a topic.
  """
  @spec subscribe(String.t(), module(), atom()) :: :ok
  def subscribe(topic_name, module, handler_fn) do
    ensure_started()
    GenServer.call(__MODULE__, {:subscribe, topic_name, {:module, module, handler_fn}})
  end

  @doc """
  Registers a function for a topic, for tests.
  """
  @spec subscribe_fn(String.t(), function()) :: :ok
  def subscribe_fn(topic_name, fun) when is_function(fun, 1) do
    ensure_started()
    GenServer.call(__MODULE__, {:subscribe, topic_name, {:fn, fun}})
  end

  @doc """
  Runs `topic.publish(name, data)` of a Skein program. Returns `{:ok, topic_name}` and does
  not wait for the handlers.
  """
  @spec publish(String.t(), term(), list()) :: {:ok, String.t()} | {:error, {:denied, String.t()}}
  def publish(topic_name, message, capabilities) do
    Trace.with_span(%{kind: :topic, method: :publish, topic: topic_name}, fn ->
      case check_capability("topic.publish", topic_name, capabilities) do
        :ok ->
          ensure_started()
          GenServer.cast(__MODULE__, {:publish, topic_name, message})
          {:ok, topic_name}

        {:error, _reason} = error ->
          error
      end
    end)
  end

  @doc """
  Returns the names of the topics that have a handler.
  """
  @spec list_topics() :: [String.t()]
  def list_topics do
    ensure_started()
    GenServer.call(__MODULE__, :list_topics)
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
  def handle_call({:subscribe, topic_name, handler}, _from, state) do
    subs = Map.update(state.subscriptions, topic_name, [handler], &[handler | &1])
    {:reply, :ok, %{state | subscriptions: subs}}
  end

  def handle_call(:list_topics, _from, state) do
    {:reply, Map.keys(state.subscriptions), state}
  end

  def handle_call(:reset, _from, _state) do
    {:reply, :ok, %{subscriptions: %{}}}
  end

  @impl true
  def handle_cast({:publish, topic_name, message}, state) do
    case Map.get(state.subscriptions, topic_name, []) do
      [] ->
        :ok

      handlers ->
        Enum.each(handlers, fn handler ->
          BackgroundHandler.run(%{kind: :topic, topic: topic_name}, topic_name, handler, message)
        end)
    end

    {:noreply, state}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp check_capability(kind, name, capabilities) do
    matching_caps = Enum.filter(capabilities, fn cap -> cap.kind == kind end)

    case matching_caps do
      [] ->
        {:error, {:denied, "Capability '#{kind}' not declared. Operation on '#{name}' blocked."}}

      caps ->
        match =
          Enum.any?(caps, fn cap ->
            case cap.params do
              [] -> true
              params -> name in params
            end
          end)

        if match do
          :ok
        else
          declared = caps |> Enum.flat_map(fn cap -> cap.params end) |> Enum.join(", ")

          {:error,
           {:denied, "'#{name}' not declared in #{kind} capabilities. Declared: #{declared}"}}
        end
    end
  end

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
