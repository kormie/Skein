defmodule Skein.Runtime.Timer do
  @moduledoc """
  Runs `timer.after`, `timer.interval` and `timer.cancel` of a Skein program.

  One process waits for all timers. The work of a timer runs in a task of its own
  (`Skein.Runtime.Process`), so work that crashes or takes long does not hold up the others.
  The timers are in an ETS table, and are gone when the VM stops.
  """

  use GenServer

  alias Skein.Runtime.Capability
  alias Skein.Runtime.Memory
  alias Skein.Runtime.Run
  alias Skein.Runtime.SpawnContext
  alias Skein.Runtime.Trace

  @table :skein_runtime_timers

  @doc """
  Starts the process.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Runs `timer.after(delay, "task")` of a Skein program. There is no work, so when the time
  is up all that happens is an event with the name. Elixir code can also pass a function,
  which runs in the process that waits for the timers.

  The compiler takes `group` from `capability timer("...")` of the module, or passes `nil`
  if the declaration names none (spec §3.2).

  Returns `{:ok, timer_ref}`, which is what `cancel/3` needs, or `{:error, reason}` if the
  group is not declared.
  """
  # `after` is a reserved word of Elixir, so the name is written with `unquote`.
  def unquote(:after)(group, delay_ms, callback, capabilities)

  def unquote(:after)(group, delay_ms, callback, capabilities)
      when (is_binary(group) or is_nil(group)) and is_integer(delay_ms) and delay_ms >= 0 and
             (is_function(callback, 0) or is_binary(callback) or
                (is_tuple(callback) and elem(callback, 0) == :named_work)) do
    case Capability.check_scoped("timer", group, capabilities) do
      :ok ->
        ensure_started()

        Trace.with_span(
          %{kind: :timer, method: :after, delay_ms: delay_ms, group: group},
          fn ->
            timer_ref = generate_ref()
            fire = normalize_callback(callback)

            erlang_ref =
              :erlang.send_after(delay_ms, __MODULE__, {:fire, timer_ref, :once, fire})

            :ets.insert(@table, {timer_ref, erlang_ref, :once, fire, delay_ms})
            {:ok, timer_ref}
          end
        )

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Runs `timer.after(delay, "task", &some_fn)` of a Skein program.
  """
  def unquote(:after)(group, delay_ms, task, work, capabilities)
      when (is_binary(group) or is_nil(group)) and is_integer(delay_ms) and delay_ms >= 0 and
             is_binary(task) and is_function(work, 0) do
    # `work` runs in another process, so it takes the memory, the stand-ins and the test
    # policy of this one with it.
    apply(__MODULE__, :after, [
      group,
      delay_ms,
      {:named_work, task, SpawnContext.bind(Memory.bind(work))},
      capabilities
    ])
  end

  @doc """
  Runs `timer.interval(every, "task")` of a Skein program: like `after/4`, again and again
  until it is cancelled.
  """
  @spec interval(String.t() | nil, integer(), function() | String.t(), list()) ::
          {:ok, String.t()} | {:error, String.t()}
  def interval(group, interval_ms, callback, capabilities)
      when (is_binary(group) or is_nil(group)) and is_integer(interval_ms) and interval_ms > 0 and
             (is_function(callback, 0) or is_binary(callback) or
                (is_tuple(callback) and elem(callback, 0) == :named_work)) do
    case Capability.check_scoped("timer", group, capabilities) do
      :ok ->
        ensure_started()

        Trace.with_span(
          %{kind: :timer, method: :interval, interval_ms: interval_ms, group: group},
          fn ->
            timer_ref = generate_ref()
            fire = normalize_callback(callback)

            erlang_ref =
              :erlang.send_after(
                interval_ms,
                __MODULE__,
                {:fire, timer_ref, :recurring, fire}
              )

            :ets.insert(@table, {timer_ref, erlang_ref, :recurring, fire, interval_ms})
            {:ok, timer_ref}
          end
        )

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Runs `timer.interval(every, "task", &some_fn)` of a Skein program.
  """
  @spec interval(String.t() | nil, integer(), String.t(), (-> any()), list()) ::
          {:ok, String.t()} | {:error, String.t()}
  def interval(group, interval_ms, task, work, capabilities)
      when (is_binary(group) or is_nil(group)) and is_integer(interval_ms) and interval_ms > 0 and
             is_binary(task) and is_function(work, 0) do
    # As in `after/5`.
    bound = SpawnContext.bind(Memory.bind(work))
    interval(group, interval_ms, {:named_work, task, bound}, capabilities)
  end

  @doc """
  Cancels a timer. For `group`, see `after/4`.

  An unknown timer, or one that has fired, is no error. Returns `{:ok, timer_ref}`, or
  `{:error, reason}` if the group is not declared.
  """
  @spec cancel(String.t() | nil, String.t(), list()) ::
          {:ok, String.t()} | {:error, String.t()}
  def cancel(group, timer_ref, capabilities)
      when (is_binary(group) or is_nil(group)) and is_binary(timer_ref) do
    case Capability.check_scoped("timer", group, capabilities) do
      :ok ->
        cancel_impl(timer_ref)

      {:error, _reason} = error ->
        error
    end
  end

  defp cancel_impl(timer_ref) do
    ensure_started()

    Trace.with_span(%{kind: :timer, method: :cancel, timer_ref: timer_ref}, fn ->
      case :ets.lookup(@table, timer_ref) do
        [{^timer_ref, erlang_ref, _type, _callback, _ms}] ->
          :erlang.cancel_timer(erlang_ref)
          :ets.delete(@table, timer_ref)

        [] ->
          :ok
      end

      {:ok, timer_ref}
    end)
  end

  @doc """
  Cancels all timers, for tests.
  """
  @spec reset_all() :: :ok
  def reset_all do
    try do
      if :ets.whereis(@table) != :undefined do
        @table
        |> :ets.tab2list()
        |> Enum.each(fn {_ref, erlang_ref, _type, _callback, _ms} ->
          :erlang.cancel_timer(erlang_ref)
        end)

        :ets.delete_all_objects(@table)
      end
    rescue
      ArgumentError -> :ok
    end

    # The process goes on. If each test ended it, its supervisor would soon give up, and the
    # whole application would end.
    :ok
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    init_table()
    {:ok, %{}}
  end

  @impl true
  def handle_info({:fire, timer_ref, :once, callback}, state) do
    :ets.delete(@table, timer_ref)
    safe_execute(callback)
    {:noreply, state}
  end

  def handle_info({:fire, timer_ref, :recurring, callback}, state) do
    case :ets.lookup(@table, timer_ref) do
      [{^timer_ref, _old_ref, :recurring, ^callback, interval_ms}] ->
        new_erlang_ref =
          :erlang.send_after(interval_ms, __MODULE__, {:fire, timer_ref, :recurring, callback})

        :ets.insert(@table, {timer_ref, new_erlang_ref, :recurring, callback, interval_ms})
        safe_execute(callback)

      [] ->
        # It was cancelled when this message was on its way.
        :ok
    end

    {:noreply, state}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp normalize_callback(task) when is_binary(task), do: {:task, task}
  defp normalize_callback({:named_work, _task, _work} = callback), do: callback
  defp normalize_callback(callback) when is_function(callback, 0), do: callback

  defp safe_execute({:task, task_name}) do
    Trace.with_span(%{kind: :timer, event: :fire, task: task_name}, fn -> :ok end)
  end

  # The event says how the work went, so the task writes it, when it ends.
  defp safe_execute({:named_work, task_name, work}) do
    span = %{kind: :timer, event: :fire, task: task_name}

    Skein.Runtime.Process.start_supervised_task(fn ->
      Run.new(fn -> Skein.Runtime.Process.run_task(~s(timer "#{task_name}"), span, work) end)
    end)
  end

  defp safe_execute(callback) when is_function(callback, 0) do
    Trace.with_span(%{kind: :timer, event: :fire}, fn ->
      try do
        callback.()
      rescue
        e -> {:error, Exception.message(e)}
      end
    end)
  end

  defp generate_ref do
    :crypto.strong_rand_bytes(8)
    |> Base.encode16(case: :lower)
  end

  defp init_table do
    Skein.Runtime.EtsTables.ensure_table(
      @table,
      [:named_table, :set, :public, read_concurrency: true]
    )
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
