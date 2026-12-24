defmodule Skein.Runtime.Idempotent do
  @moduledoc """
  Idempotency guard for Skein handlers.

  Tracks processed keys in an ETS table. When `check!/1` is called:
  - If the key has NOT been seen before, it is recorded and `:ok` is returned.
  - If the key HAS been seen, `{:idempotent_skip}` is thrown, causing the
    handler dispatch layer (Handler, Queue, Topic) to silently skip execution.

  ## TTL

  Keys expire after `config :skein_runtime, :idempotent_ttl_ms`, a number of
  milliseconds (default: 1 hour) or `:infinity`. `check!/1` treats an expired
  key as new. This module is also a small process, supervised by the runtime
  application, that deletes expired keys once a minute. Without it the table
  would keep every key it ever saw, because most keys are never checked again.

  ## Storage

  Uses an ETS table for in-process storage. This is suitable for development
  and single-node deployments. Production deployments should use a durable
  store (future enhancement).
  """

  use GenServer

  @table :skein_idempotent_keys
  @default_ttl_ms :timer.hours(1)
  @default_sweep_every_ms :timer.minutes(1)

  @doc """
  Starts the process that deletes expired keys.

  Options: `:sweep_every_ms` (default one minute) and `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Checks whether the given key has already been processed.

  If new, records the key and returns `:ok`.
  If already processed, throws `{:idempotent_skip}`.
  """
  @spec check!(String.t()) :: :ok | no_return()
  def check!(key) when is_binary(key) do
    ensure_table()
    now = System.monotonic_time(:millisecond)
    ttl = ttl_ms()

    case :ets.lookup(@table, key) do
      [{^key, timestamp}] ->
        if now - timestamp < ttl do
          throw({:idempotent_skip})
        else
          # Key has expired — treat as new
          :ets.insert(@table, {key, now})
          :ok
        end

      [] ->
        :ets.insert(@table, {key, now})
        :ok
    end
  end

  @doc """
  Checks whether a key has been processed (without throwing).

  Returns `true` if the key has been processed and is still within TTL,
  `false` otherwise.
  """
  @spec processed?(String.t()) :: boolean()
  def processed?(key) when is_binary(key) do
    ensure_table()
    now = System.monotonic_time(:millisecond)
    ttl = ttl_ms()

    case :ets.lookup(@table, key) do
      [{^key, timestamp}] -> now - timestamp < ttl
      _ -> false
    end
  end

  @doc """
  Removes a key from the processed set, allowing it to be reprocessed.
  """
  @spec clear(String.t()) :: :ok
  def clear(key) when is_binary(key) do
    ensure_table()
    :ets.delete(@table, key)
    :ok
  end

  @doc """
  Removes all processed keys. Used in tests.
  """
  @spec reset_all() :: :ok
  def reset_all do
    try do
      :ets.delete_all_objects(@table)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  @doc """
  Removes expired keys from the table and returns how many there were.
  """
  @spec sweep_expired() :: non_neg_integer()
  def sweep_expired do
    sweep_older_than(ttl_ms())
  end

  defp sweep_older_than(:infinity), do: 0

  defp sweep_older_than(ttl) do
    ensure_table()
    cutoff = System.monotonic_time(:millisecond) - ttl

    # Test and delete in one step: a handler may record an expired key again
    # while the sweep runs, and that fresh entry must survive.
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:"=<", :"$1", cutoff}], [true]}])
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(opts) do
    sweep_every_ms = Keyword.get(opts, :sweep_every_ms, @default_sweep_every_ms)
    {:ok, _ref} = :timer.send_interval(sweep_every_ms, :sweep)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep_expired()
    {:noreply, state}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp ensure_table do
    Skein.Runtime.EtsTables.ensure_table(@table, [:set, :public, :named_table])
  end

  # The TTL is re-read from application config at each check and sweep. It
  # is assumed to be effectively constant at runtime: changing it while keys
  # are live shifts expiry for already-recorded keys (a key checked under
  # one TTL may be swept under another). Configure it once at boot.
  defp ttl_ms do
    Application.get_env(:skein_runtime, :idempotent_ttl_ms, @default_ttl_ms)
  end
end
