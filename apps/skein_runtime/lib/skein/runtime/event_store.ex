defmodule Skein.Runtime.EventStore do
  @moduledoc """
  Unified append-only event log for the Skein runtime.

  Every runtime event — effect spans, trace annotations, user-defined events,
  and memory state changes — flows through a single ordered log. This provides
  a unified "what happened" record that subsumes the previously separate
  trace and memory audit concerns.

  ## Event Kinds

  - `:http`, `:llm`, `:tool`, `:store`, `:memory`, `:queue`, `:topic`, `:process`,
    `:timer`, `:uuid`, `:instant` — an effect call, with timing. The kind is the name
    of the effect, and `method` is what was called
  - `:handler`, `:schedule`, and `:queue`, `:topic`, `:timer`, `:process` where a
    handler or a task ran — what came in, and how the work ended
  - `:agent` — a step in the life of an agent (`Skein.Runtime.Agent`)
  - `:idempotent` — a handler was skipped, because its key is processed
  - `:annotation` — a `trace.annotate(key, value)` marker
  - `:user_event` — a `event.log(name, data)` user-defined event
  - `:state_change` — a memory mutation (put/delete) recording the data change

  ## Storage

  Backed by a single ETS ordered set (`:skein_events`). Events are keyed by
  `{monotonic_timestamp, unique_integer}` for stable chronological ordering.
  Events from before a restart get keys that sort before every event after it,
  because their monotonic timestamps mean nothing here.

  The log is size-bounded: once it exceeds the configured maximum, the oldest
  events are evicted on append. Configure the bound with:

      config :skein_runtime, :event_store_max_events, 100_000

  **Durable persistence is opt-in** (issue #299 / roadmap C6). By default
  the log is in-memory only: events older than the bound are gone and
  nothing survives a VM restart. Calling
  `Skein.Runtime.EventStore.Persistence.enable/1` — which `skein run` does
  by default, writing to `<project>/.skein/events.db` (`--no-persist` opts
  out) — makes every ordinary `append/1` also write the event
  asynchronously to SQLite (`Skein.Runtime.EventStore.SqliteBackend`), and
  reloads previously persisted events into the ETS log so a restarted
  service sees its history. ETS eviction never deletes persisted rows:
  SQLite keeps the full history beyond the in-memory bound. Persisted
  events round-trip through JSON — see
  `Skein.Runtime.EventStore.Persistence` for the exact reloaded shape
  (FROZEN at the Wave F gate #332 — see `event_store_snapshot_test.exs`).

  Every event gets automatic metadata:
  - `id` — unique hex identifier
  - `timestamp` — monotonic microsecond timestamp, comparable until the next restart
  - `wall_time` — the time of day, in microseconds since the Unix epoch
  - `_key` — internal ETS ordering key
  - `run`, `by` and `in_tool` — which run it belongs to, and which part of it, if it
    is part of one (`Skein.Runtime.Run`)

  ## Design

  `Trace` and `Memory` delegate to this store for their unique concerns:

  - `Trace` provides the timing/instrumentation API (`with_span`, `annotate`)
  - `Memory` provides scoped KV state with capability checking and ETS caching

  User-defined events (`event.log` in Skein source) are handled directly by
  this module via `log/4` — there is no separate EventLog module. One way to
  do a thing: all queries go through `EventStore.query/1`.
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
  Logs a structured user event. This is the runtime entry point for the
  `event.log(name, data)` effect call in Skein source.

  The stream is the scoped capability label (spec §3.2) threaded in by the
  compiler from the module's `capability event.log(stream)` declaration
  (`nil` when the declaration is parameterless). Calls outside the declared
  stream are blocked; the stream is recorded on the stored event.

  Returns `{:ok, event_name}` — the spec §6.10 contract is
  `event.log(name, data) -> Result[String, String]` (C1/#296), so a
  scope-label denial is an `Err` the program can see.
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

  The event map must contain at least a `:kind` field. Automatic metadata
  (`id`, `timestamp`, `wall_time`, `_key`, and the run) is added before storage.

  Returns `:ok`.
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

    # Opt-in durability (#299): when persistence is enabled, the enriched
    # event (minus the non-JSON-encodable ETS ordering key) is written
    # asynchronously to SQLite.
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
  Queries events by filter criteria. Returns matching events newest first.

  Supported filters:
  - `kind:` — filter by event kind (atom)
  - Any other key — exact match against event fields

  ## Examples

      EventStore.query(kind: :effect)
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

      EventStore.count()                          # total
      EventStore.count(kind: :effect)             # effects only
      EventStore.count(kind: :state_change)       # state changes only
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
  Returns all events in chronological order (oldest first).

  Internal metadata (`_key`) is stripped for clean serialization.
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

  # Drops the oldest events once the log exceeds the configured bound, so
  # long-running services don't leak memory through unbounded event growth.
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
