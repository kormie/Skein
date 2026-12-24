defmodule Skein.Runtime.EventStore do
  @moduledoc """
  The event log: what the running program did, in one ordered list.

  `append/1` writes to it. Most events come from the effects, through
  `Skein.Runtime.Trace`, which measures how long a call took.

  ## Kinds of event

  - `:http`, `:llm`, `:tool`, `:store`, `:memory`, `:queue`, `:topic`, `:process`,
    `:timer`, `:uuid`, `:instant`: an effect call. The kind is the name of the effect,
    and `method` is what was called
  - `:handler`, `:schedule`, and `:queue`, `:topic`, `:timer`, `:process` where a
    handler or a task ran: what came in, and how the work ended
  - `:agent`: a step in the life of an agent (`Skein.Runtime.Agent`)
  - `:supervisor`: a supervisor gave up (`Skein.Runtime.SupervisorHost`)
  - `:idempotent`: a handler was skipped, because its key is processed
  - `:annotation`: `trace.annotate(key, value)`
  - `:user_event`: `event.log(name, data)`, or an `emit` of an agent
  - `:state_change`: what `memory.*` put or deleted, with the value

  ## What every event has

  - `id`: a random id
  - `timestamp`: monotonic time in microseconds. After a restart of the program it starts
    somewhere else, so it only orders the events of one start
  - `wall_time`: the time of day, in microseconds since the Unix epoch
  - `run`, `by` and `in_tool`, if it is part of a run (`Skein.Runtime.Run`)

  ## Where the log is

  It is an ordered ETS table. The key of an event is `{timestamp, unique_integer}`, and
  the event has it as `_key` too. The table holds the newest 100,000 events. To change the
  number:

      config :skein_runtime, :event_store_max_events, 100_000

  To keep events after a restart, and more of them, switch on
  `Skein.Runtime.EventStore.Persistence`, which also writes them to a file.
  """

  alias Skein.Runtime.Capability
  alias Skein.Runtime.EventStore.Persistence
  alias Skein.Runtime.Run

  @table :skein_events
  @default_max_events 100_000

  @doc """
  Ensures the event store ETS table exists.
  """
  @spec init() :: :ok
  def init do
    Skein.Runtime.EtsTables.ensure_table(
      @table,
      [:named_table, :ordered_set, :public, read_concurrency: true]
    )
  end

  @doc """
  Runs `event.log(name, data)` of a Skein program.

  The compiler takes `stream` from `capability event.log("...")` of the module, or passes
  `nil` if the declaration names none (spec §3.2). The event has it.

  Returns `{:ok, event_name}`, or an error if the stream is not declared.
  """
  @spec log(String.t() | nil, String.t(), term(), list()) ::
          {:ok, String.t()} | {:error, String.t()}
  def log(stream, event_name, data, capabilities)
      when (is_binary(stream) or is_nil(stream)) and is_binary(event_name) do
    case Capability.check_scoped("event.log", stream, capabilities) do
      :ok ->
        :ok =
          append(%{
            kind: :user_event,
            event: event_name,
            stream: stream,
            data: data
          })

        {:ok, event_name}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Appends an event to the log.

  The event must have a `:kind`. The module doc says what is added to it.
  """
  @spec append(map()) :: :ok
  def append(event) when is_map(event) do
    init()

    timestamp = System.monotonic_time(:microsecond)
    key = {timestamp, System.unique_integer([:monotonic, :positive])}

    enriched =
      Run.context()
      |> Map.merge(event)
      |> Map.put(:id, generate_id())
      |> Map.put(:timestamp, timestamp)
      |> Map.put_new(:wall_time, System.system_time(:microsecond))
      |> Map.put(:_key, key)

    :ets.insert(@table, {key, enriched})
    evict_overflow()

    # The key of the ETS table means nothing in the file.
    if Persistence.enabled?() do
      Persistence.record(Map.delete(enriched, :_key))
    end

    :ok
  end

  @doc """
  Returns the most recent `count` events, newest first.
  """
  @spec recent(pos_integer()) :: [map()]
  def recent(count) when is_integer(count) and count > 0 do
    all() |> Enum.take(count)
  end

  @doc """
  Returns all events, newest first.
  """
  @spec all() :: [map()]
  def all do
    oldest_first() |> Enum.reverse()
  end

  @doc """
  Returns the events whose fields have exactly these values, newest first.

  ## Examples

      EventStore.query(kind: :http)
      EventStore.query(kind: :user_event, event: "login")
      EventStore.query(kind: :state_change, namespace: "sessions")
  """
  @spec query(keyword()) :: [map()]
  def query(filters) when is_list(filters) do
    all()
    |> Enum.filter(fn event ->
      Enum.all?(filters, fn {k, v} ->
        Map.get(event, k) == v
      end)
    end)
  end

  @doc """
  Returns the total number of events, or the count matching filters.

  ## Examples

      EventStore.count()
      EventStore.count(kind: :http)
  """
  @spec count() :: non_neg_integer()
  def count do
    init()
    :ets.info(@table, :size)
  end

  @spec count(keyword()) :: non_neg_integer()
  def count(filters) when is_list(filters) do
    query(filters) |> length()
  end

  @doc """
  Returns all events, oldest first, without their `_key`.
  """
  @spec snapshot() :: [map()]
  def snapshot do
    oldest_first() |> Enum.map(&Map.delete(&1, :_key))
  end

  @doc """
  Removes all events from the store.
  """
  @spec clear() :: :ok
  def clear do
    init()
    :ets.delete_all_objects(@table)
    :ok
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  # The table is an ordered set, so its own order is the order of the keys.
  defp oldest_first do
    init()

    @table
    |> :ets.tab2list()
    |> Enum.map(fn {_key, event} -> event end)
  end

  defp generate_id do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
  end

  # Without a limit, a service that runs for long would use more and more memory.
  defp evict_overflow do
    max = Application.get_env(:skein_runtime, :event_store_max_events, @default_max_events)
    size = :ets.info(@table, :size)

    if is_integer(size) and size > max do
      evict_oldest(size - max)
    end

    :ok
  end

  defp evict_oldest(0), do: :ok

  defp evict_oldest(n) do
    case :ets.first(@table) do
      :"$end_of_table" ->
        :ok

      key ->
        :ets.delete(@table, key)
        evict_oldest(n - 1)
    end
  end
end
