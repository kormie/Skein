defmodule Skein.Runtime.EventStore.Persistence do
  @moduledoc """
  Writes the event log to a SQLite file as well, once `enable/1` was called.

  `skein run` calls it with `<project>/.skein/events.db`, unless it is started with
  `--no-persist`. It opens the file through `Skein.Runtime.Repo`, puts the events that are
  in it back into the log, and from then on `Skein.Runtime.EventStore.append/1` hands
  every event to this process.

  This process writes the events one after the other, and the program does not wait for
  it. So the last ones can be lost if the VM crashes. `flush/0` waits until all are
  written. The log in memory drops its oldest events, and the file keeps them.

  ## What an event looks like when it is read back

  It has gone through JSON, so it is not quite the event that was appended:

  - The keys `id`, `kind`, `timestamp`, `event`, `stream`, `data`, `method`, `operation`,
    `namespace`, `key`, `value`, `order`, `outcome`, `duration_us` and `wall_time` are
    atoms again. All other keys are strings
  - The values of `kind`, `method`, `operation` and `outcome` are atoms again. Any other
    atom is a string. `nil`, `true` and `false` stay what they are
  - An enum value with data that the runtime put in is a list, `["shipped", "ups"]`. An
    optional field that is present is its bare value, and one that is absent is missing
  - A map inside an event has strings as keys, all the way down
  - `timestamp` is from an earlier start of the VM, so it orders only the events of that
    start. Between two starts, the order is that in which they were written
  - `wall_time` is missing in an event of an old file that did not have it

  `event_store_snapshot_test.exs` has examples.
  """

  use GenServer

  require Logger

  alias Skein.Runtime.EventStore.SqliteBackend
  alias Skein.Runtime.Repo

  @flag :skein_event_persistence

  # ------------------------------------------------------------------
  # Client API
  # ------------------------------------------------------------------

  @doc """
  Starts the process. The runtime application does this. `enable/1` does it too, for a VM
  in which the application is not started.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Saves events to the SQLite file at `db_path` from now on, and loads those that are in it.

  A second call with the same path changes nothing. One with another path closes the file
  that is open and goes on with the new one.
  """
  @spec enable(String.t()) :: :ok | {:error, term()}
  def enable(db_path) when is_binary(db_path) do
    with :ok <- ensure_started() do
      GenServer.call(__MODULE__, {:enable, db_path}, 30_000)
    end
  end

  @doc """
  Stops saving events. The file stays open, and what is in it stays there.
  """
  @spec disable() :: :ok
  def disable do
    :persistent_term.put(@flag, false)
    :ok
  end

  @doc """
  If events are being saved.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    :persistent_term.get(@flag, false)
  end

  @doc """
  Hands an event to this process, and does not wait until it is written.
  `Skein.Runtime.EventStore.append/1` calls this.
  """
  @spec record(map()) :: :ok
  def record(event) when is_map(event) do
    GenServer.cast(__MODULE__, {:record, event})
  end

  @doc """
  Waits until every event that was handed over is written.
  """
  @spec flush() :: :ok
  def flush do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      _pid -> GenServer.call(__MODULE__, :flush, 30_000)
    end
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    {:ok, %{db_path: nil}}
  end

  @impl true
  def handle_call({:enable, db_path}, _from, state) do
    if enabled?() and state.db_path == db_path do
      {:reply, :ok, state}
    else
      case do_enable(db_path, state) do
        {:ok, new_state} -> {:reply, :ok, new_state}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end
  end

  def handle_call(:flush, _from, state) do
    # Messages are taken in order, so every event sent before this one is written now.
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:record, event}, state) do
    if enabled?() do
      try do
        SqliteBackend.persist(event)
      rescue
        error ->
          Logger.warning("EventStore persistence write failed: #{Exception.message(error)}")
      end
    end

    {:noreply, state}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp do_enable(db_path, state) do
    File.mkdir_p!(Path.dirname(db_path))

    with :ok <- ensure_repo(db_path, state) do
      :ok = SqliteBackend.migrate()
      :ok = SqliteBackend.load_into_ets()
      :persistent_term.put(@flag, true)
      {:ok, %{state | db_path: db_path}}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp ensure_repo(db_path, state) do
    case start_repo(db_path) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, _pid}} ->
        if state.db_path == db_path do
          :ok
        else
          restart_repo(db_path)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp restart_repo(db_path) do
    try do
      GenServer.stop(Repo, :normal, 5000)
    catch
      :exit, _ -> :ok
    end

    case start_repo(db_path) do
      {:ok, _pid} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Every event is one INSERT that holds the whole event, prompts included, so
  # Ecto's debug log of each query would print them all.
  defp start_repo(db_path) do
    Repo.start_link(database: db_path, pool_size: 1, log: false)
  end

  defp ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case start_link() do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          {:error, reason} -> {:error, reason}
        end

      _pid ->
        :ok
    end
  end
end
