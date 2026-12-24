defmodule Skein.Runtime.Idempotent do
  @moduledoc """
  Idempotency guard for Skein handlers.

  One run per key succeeds. `idempotent(key)` in a handler compiles to
  `check!/1`, and the runtime runs the handler in `run/2`:

  - The first run claims the key and goes on.
  - If it succeeds, the key is processed: a later run is skipped, by throwing
    `{:idempotent_skip}`. An event says so, because the run itself ends as `ok`.
  - If it fails, the key is free again, so that a retry does the work. The same
    goes for the first key of a run that is skipped at its second.
  - While it is still running, another run with the key fails with
    `InProgressError`. It cannot be skipped, because nobody knows yet whether
    the work will be done.

  This is not exactly-once processing. A run that fails halfway has done half of
  its work, and the retry starts at the beginning. All handlers share one set of
  keys, which is in memory: it is gone when the VM stops, and each node has its
  own.

  ## TTL

  Keys expire after `config :skein_runtime, :idempotent_ttl_ms`, a number of
  milliseconds (default: 1 hour) or `:infinity`. `check!/1` treats an expired
  key as new. This module is also a small process, supervised by the runtime
  application, that deletes expired keys once a minute. Without it the table
  would keep every key it ever saw, because most keys are never checked again.
  """

  use GenServer

  alias Skein.Runtime.EventStore

  defmodule InProgressError do
    @moduledoc "Raised when another run with the same key has not finished yet."
    defexception [:key]

    @impl true
    def message(%{key: key}),
      do: "Another run with the idempotent key #{inspect(key)} has not finished"
  end

  # An entry is `{key, claimed_at, owner}`. The owner is the process that runs the
  # handler, or `:done` once the key is processed.
  @table :skein_idempotent_keys
  # In the process dictionary, the entries that belong to the current run.
  @claims :skein_idempotent_claims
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
  Runs a handler, and returns what it returns.

  The keys that it claims are processed if it succeeds, and free again if it
  raises, exits or is skipped, or if `succeeded?` is false for its result.
  """
  @spec run((-> result), (result -> boolean())) :: result when result: term()
  def run(handler, succeeded? \\ fn _result -> true end) do
    Process.put(@claims, [])

    try do
      result = handler.()
      {result, succeeded?.(result)}
    catch
      kind, reason ->
        finish(false)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      {result, succeeded?} ->
        finish(succeeded?)
        result
    end
  end

  defp finish(succeeded?) do
    for {key, claimed_at, _owner} = entry <- Process.delete(@claims) do
      if succeeded?,
        do: replace(entry, {key, claimed_at, :done}),
        else: :ets.delete_object(@table, entry)
    end
  end

  @doc """
  Claims the key for the current run and returns `:ok`.

  Throws `{:idempotent_skip}` if the key is processed, and raises
  `InProgressError` if another run has it. A key that this run has already is not
  claimed again. Outside of `run/2` there is nothing to wait for, and the key is
  processed at once.
  """
  @spec check!(String.t()) :: :ok | no_return()
  def check!(key) when is_binary(key) do
    ensure_table()
    claims = Process.get(@claims)
    entry = {key, now(), if(claims, do: self(), else: :done)}

    case claim(entry) do
      :ok when is_list(claims) -> Process.put(@claims, [entry | claims])
      claimed when claimed in [:ok, :ours] -> :ok
      :processed -> skip(key)
      :running -> raise InProgressError, key: key
    end

    :ok
  end

  defp skip(key) do
    EventStore.append(%{kind: :idempotent, method: :skip, key: key})
    throw({:idempotent_skip})
  end

  # Handlers run at the same time. Each step that takes a key is atomic, and if
  # another run was faster, this looks again at what it left.
  defp claim({key, _claimed_at, _owner} = entry) do
    with false <- :ets.insert_new(@table, entry),
         [current] <- :ets.lookup(@table, key),
         :free <- state(current),
         true <- replace(current, entry) do
      :ok
    else
      true -> :ok
      taken when taken in [:processed, :ours, :running] -> taken
      _changed -> claim(entry)
    end
  end

  # A run that was killed could not give its key back.
  defp state({_key, claimed_at, owner}) do
    cond do
      now() - claimed_at >= ttl_ms() -> :free
      owner == :done -> :processed
      owner == self() -> :ours
      Process.alive?(owner) -> :running
      true -> :free
    end
  end

  defp replace(current, entry),
    do: :ets.select_replace(@table, [{current, [], [{:const, entry}]}]) == 1

  @doc """
  Checks whether a key has been processed (without throwing).

  Returns `true` if the key has been processed and is still within TTL,
  `false` otherwise.
  """
  @spec processed?(String.t()) :: boolean()
  def processed?(key) when is_binary(key) do
    ensure_table()

    case :ets.lookup(@table, key) do
      [{^key, _claimed_at, :done} = entry] -> state(entry) == :processed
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
    cutoff = now() - ttl

    # Test and delete in one step: a handler may record an expired key again
    # while the sweep runs, and that fresh entry must survive.
    :ets.select_delete(@table, [{{:_, :"$1", :_}, [{:"=<", :"$1", cutoff}], [true]}])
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

  defp now, do: System.monotonic_time(:millisecond)

  # The TTL is re-read from application config at each check and sweep. It
  # is assumed to be effectively constant at runtime: changing it while keys
  # are live shifts expiry for already-recorded keys (a key checked under
  # one TTL may be swept under another). Configure it once at boot.
  defp ttl_ms do
    Application.get_env(:skein_runtime, :idempotent_ttl_ms, @default_ttl_ms)
  end
end
