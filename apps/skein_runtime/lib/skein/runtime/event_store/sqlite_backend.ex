defmodule Skein.Runtime.EventStore.SqliteBackend do
  @moduledoc """
  Reads and writes the events in the SQLite file.

  Each event is one row of the table `skein_events`, with the whole event as JSON.
  `Skein.Runtime.EventStore.Persistence` says when events are written, and what they look
  like when they are read back. `skein trace` reads the file through this module too.
  """

  alias Exqlite.Sqlite3
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Repo

  @table_name "skein_events"
  @max_sqlite_integer 0x7FFF_FFFF_FFFF_FFFF

  # The name goes into the SQL below as it is, so it must be a plain identifier.
  unless Regex.match?(~r/^[a-zA-Z_][a-zA-Z0-9_]*$/, @table_name) do
    raise ArgumentError, "@table_name must be a plain SQL identifier, got: #{@table_name}"
  end

  @doc """
  Creates the table, unless it is there.
  """
  @spec migrate() :: :ok
  def migrate do
    Ecto.Adapters.SQL.query!(Repo, """
    CREATE TABLE IF NOT EXISTS #{@table_name} (
      id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      timestamp INTEGER NOT NULL,
      data TEXT NOT NULL
    )
    """)

    Ecto.Adapters.SQL.query!(Repo, """
    CREATE INDEX IF NOT EXISTS idx_skein_events_kind ON #{@table_name} (kind)
    """)

    Ecto.Adapters.SQL.query!(Repo, """
    CREATE INDEX IF NOT EXISTS idx_skein_events_timestamp ON #{@table_name} (timestamp)
    """)

    :ok
  end

  @doc """
  Appends an event to the log in memory and to the file.
  """
  @spec append(map()) :: :ok
  def append(event) when is_map(event) do
    EventStore.init()

    timestamp = System.monotonic_time(:microsecond)
    key = {timestamp, System.unique_integer([:monotonic, :positive])}
    id = generate_id()

    enriched =
      event
      |> Map.put(:id, id)
      |> Map.put(:timestamp, timestamp)
      |> Map.put(:_key, key)

    :ets.insert(:skein_events, {key, enriched})

    persist(Map.delete(enriched, :_key))
  end

  @doc """
  Writes an event of the log to the file. It has its `:id` and `:timestamp`, and no `:_key`.
  """
  @spec persist(map()) :: :ok
  def persist(%{id: id, timestamp: timestamp} = event)
      when is_binary(id) and is_integer(timestamp) do
    kind = to_string(Map.get(event, :kind, "unknown"))
    data = encode_event(event)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      INSERT INTO #{@table_name} (id, kind, timestamp, data) VALUES (?1, ?2, ?3, ?4)
      """,
      [id, kind, timestamp, data]
    )

    :ok
  end

  @doc """
  Reads all events, oldest first.

  The order is that in which they were written. The timestamps cannot tell it, because
  their clock starts again with each start of the VM.
  """
  @spec load_all() :: [map()]
  def load_all do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(Repo, """
      SELECT data FROM #{@table_name} ORDER BY rowid ASC
      """)

    Enum.map(rows, fn [data] -> decode_event(data) end)
  end

  @doc """
  Reads the newest events of the database file at `db_path`, newest first.

  Uses a read-only connection of its own, not `Skein.Runtime.Repo`, so another
  process can look at a database while a service writes to it, or after the
  service has stopped. It never creates the file or changes an event in it.

  Options:
  - `:limit` (required) is the most events to return, or `:infinity`
  - `:kind` keeps only events of this kind, given as a string
  - `:run` keeps only events of the run with this id

  The limit counts the events that are left.
  """
  @spec read_recent(String.t(), keyword()) :: {:ok, [map()]} | {:error, String.t()}
  def read_recent(db_path, opts) when is_binary(db_path) do
    sql = """
    SELECT data FROM #{@table_name}
    WHERE (?1 IS NULL OR kind = ?1) AND (?2 IS NULL OR data ->> 'run' = ?2)
    ORDER BY rowid DESC LIMIT ?3
    """

    limit = opts |> Keyword.fetch!(:limit) |> min(@max_sqlite_integer)

    with {:ok, rows} <- read_only_query(db_path, sql, [opts[:kind], opts[:run], limit]) do
      {:ok, Enum.map(rows, fn [data] -> decode_event(data) end)}
    end
  end

  @doc """
  The id of the newest run that `what` names, or `nil`. Reads the file as
  `read_recent/2` does.

  `what` is the id of the run, or of an agent or task in it, or a name that the trace
  shows: the path of the request, also with its method (`POST /notes`), the queue, the
  topic, the cron expression, the agent, or the task of a timer or of `process.spawn`.

  With `to_replay: true`, only a run that `newest_run/1` could return.
  """
  @spec find_run(String.t(), String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def find_run(db_path, what, opts \\ []) when is_binary(db_path) and is_binary(what) do
    in_a_run = if opts[:to_replay], do: "IN (#{replayable_runs()})", else: "IS NOT NULL"

    # A resume that was refused is an event of the request that tried it, and has the id
    # of an agent that is part of another run.
    sql = """
    SELECT data ->> 'run' FROM #{@table_name}
    WHERE data ->> 'run' #{in_a_run}
      AND NOT (kind = 'agent' AND data ->> 'method' = 'resume' AND data ->> 'outcome' IS 'error')
      AND (?1 IN (data ->> 'run', data ->> 'instance_id')
           OR kind = 'handler' AND ?1 IN (
             data ->> 'path',
             data ->> 'method' || ' ' || (data ->> 'path'),
             upper(data ->> 'method') || ' ' || (data ->> 'path'))
           OR kind = 'schedule' AND data ->> 'cron' = ?1
           OR kind IN ('timer', 'process') AND data ->> 'task' = ?1
           OR kind = 'agent' AND data ->> 'agent' = ?1
           OR kind IN ('queue', 'topic') AND data ->> 'method' IS NULL
              AND data ->> kind = ?1)
    ORDER BY rowid DESC LIMIT 1
    """

    with {:ok, rows} <- read_only_query(db_path, sql, [what]), do: {:ok, first_value(rows)}
  end

  @doc """
  The id of the newest run that did something a golden test can replay, or `nil`. Reads the
  file as `read_recent/2` does.
  """
  @spec newest_run(String.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def newest_run(db_path) when is_binary(db_path) do
    sql = "#{replayable_runs()} ORDER BY rowid DESC LIMIT 1"
    with {:ok, rows} <- read_only_query(db_path, sql, []), do: {:ok, first_value(rows)}
  end

  # The rule of `Skein.Runtime.Replay.recording/1`. A test keeps them the same.
  defp replayable_runs do
    """
    SELECT data ->> 'run' FROM #{@table_name}
    WHERE data ->> 'run' IS NOT NULL
      AND (kind IN ('http', 'llm', 'uuid', 'instant')
           OR kind = 'tool' AND data ->> 'method' = 'call'
           OR kind = 'process' AND data ->> 'instance_id' IS NOT NULL
           OR kind = 'agent' AND NOT (data ->> 'method' = 'resume'
                                      AND data ->> 'outcome' IS 'error'))
      AND data ->> 'in_tool' IS NULL AND data ->> 'not_sent' IS NULL
    """
  end

  defp first_value([[value]]), do: value
  defp first_value([]), do: nil

  @doc """
  Lists the kinds of event that the database file at `db_path` holds, in
  alphabetical order. Reads the file as `read_recent/2` does.
  """
  @spec kinds(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def kinds(db_path) when is_binary(db_path) do
    sql = "SELECT DISTINCT kind FROM #{@table_name} ORDER BY kind"

    with {:ok, rows} <- read_only_query(db_path, sql, []) do
      {:ok, List.flatten(rows)}
    end
  end

  defp read_only_query(db_path, sql, params) do
    with {:ok, conn} <- open_read_only(db_path) do
      try do
        with {:ok, statement} <- Sqlite3.prepare(conn, sql),
             :ok <- Sqlite3.bind(statement, params),
             {:ok, rows} <- Sqlite3.fetch_all(conn, statement) do
          {:ok, rows}
        else
          {:error, reason} -> {:error, to_string(reason)}
        end
      after
        Sqlite3.close(conn)
      end
    end
  end

  defp open_read_only(db_path) do
    case Sqlite3.open(db_path, mode: :readonly) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, to_string(reason)}
    end
  end

  @doc """
  Reads the events whose fields have these values. See `Skein.Runtime.EventStore.query/1`.
  """
  @spec query(keyword()) :: [map()]
  def query(filters) when is_list(filters) do
    events = load_all()

    Enum.filter(events, fn event ->
      Enum.all?(filters, fn {k, v} ->
        Map.get(event, k) == v
      end)
    end)
  end

  @doc """
  Puts the events of the file into the log in memory, except those that are there already.

  They go before every event since the VM started, in the order in which they were written.
  Their timestamps cannot do that: the monotonic clock starts near the same value each time.
  """
  @spec load_into_ets() :: :ok
  def load_into_ets do
    EventStore.init()

    existing_ids =
      :skein_events
      |> :ets.tab2list()
      |> MapSet.new(fn {_key, event} -> Map.get(event, :id) end)

    before_this_run =
      :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond) - 1

    for event <- load_all(), not MapSet.member?(existing_ids, event.id) do
      key = {before_this_run, System.unique_integer([:monotonic, :positive])}
      enriched = Map.put(event, :_key, key)
      :ets.insert(:skein_events, {key, enriched})
    end

    :ok
  end

  @doc """
  Deletes all events in the file.
  """
  @spec clear() :: :ok
  def clear do
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{@table_name}")
    :ok
  end

  @doc """
  An event as JSON text, without the internal `:_key`.

  What a program puts in an event is JSON already: the compiler writes it by its
  type (`Skein.Runtime.JsonSchema.encode_for_log/2`). The rest comes from the
  runtime, and must not cost the whole event either. There an Option is its bare
  value, or left out, a tuple is a list, and what JSON has no form for is text.
  """
  @spec encode_event(map()) :: String.t()
  def encode_event(event) when is_map(event) do
    event
    |> Map.delete(:_key)
    |> json_value()
    |> Jason.encode!()
  end

  defp decode_event(json) do
    json
    |> Jason.decode!()
    |> atomize_event()
  end

  defp json_value({:some, v}), do: json_value(v)
  defp json_value(:none), do: nil

  # nil and booleans are native JSON values, never text.
  defp json_value(v) when is_boolean(v) or is_nil(v) or is_number(v), do: v
  defp json_value(v) when is_atom(v), do: Atom.to_string(v)
  defp json_value(v) when is_binary(v), do: String.replace_invalid(v)
  defp json_value(v) when is_list(v), do: Enum.map(v, &json_value/1)
  defp json_value(v) when is_tuple(v), do: v |> Tuple.to_list() |> json_value()
  defp json_value(%MapSet{} = v), do: v |> MapSet.to_list() |> json_value()

  defp json_value(%_{} = v) do
    if Jason.Encoder.impl_for(v) == Jason.Encoder.Any, do: inspect(v), else: v
  end

  defp json_value(v) when is_map(v) do
    for {key, value} <- v, value != :none, into: %{}, do: {json_key(key), json_value(value)}
  end

  defp json_value(v), do: inspect(v)

  defp json_key(key) when is_atom(key) or is_number(key), do: to_string(key)
  defp json_key(key) when is_binary(key), do: String.replace_invalid(key)
  defp json_key(key), do: inspect(key)

  # The keys, and below the keys of the values, that are atoms again after reading.
  @atom_keys ~w(id kind timestamp method operation namespace key value event stream data order outcome duration_us wall_time)

  defp atomize_event(map) when is_map(map) do
    map
    |> Enum.map(fn {k, v} ->
      atom_key = if k in @atom_keys, do: String.to_atom(k), else: k
      value = atomize_value(atom_key, v)
      {atom_key, value}
    end)
    |> Map.new()
  end

  @atom_value_keys [:kind, :method, :operation, :outcome]

  defp atomize_value(key, v) when key in @atom_value_keys and is_binary(v) do
    String.to_atom(v)
  end

  defp atomize_value(_key, v), do: v

  defp generate_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
