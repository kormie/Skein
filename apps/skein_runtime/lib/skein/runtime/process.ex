defmodule Skein.Runtime.Process do
  @moduledoc """
  Runs `process.spawn` of a Skein program: a task of its own, under a DynamicSupervisor.

  If the task crashes, the process that started it goes on, and the task is not started
  again.
  """

  use DynamicSupervisor

  alias Skein.Runtime.Capability
  alias Skein.Runtime.HandlerError
  alias Skein.Runtime.Memory
  alias Skein.Runtime.Replay
  alias Skein.Runtime.Run
  alias Skein.Runtime.SpawnContext
  alias Skein.Runtime.TestPolicy
  alias Skein.Runtime.Trace

  @doc """
  Starts the supervisor of the tasks.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    DynamicSupervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc """
  Runs `fun` in a task, for a caller in Elixir.
  """
  @spec spawn(function(), list()) :: {:ok, pid()} | {:error, term()}
  def spawn(fun, capabilities) when is_function(fun, 0) do
    case check_capability(capabilities) do
      :ok ->
        ensure_started()
        bound = SpawnContext.bind(fun)

        Trace.with_span(%{kind: :process, method: :spawn}, fn ->
          case DynamicSupervisor.start_child(__MODULE__, %{
                 id: make_ref(),
                 start: {Task, :start_link, [bound]},
                 restart: :temporary
               }) do
            {:ok, pid} -> {:ok, pid}
            {:error, reason} -> {:error, inspect(reason)}
          end
        end)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Runs `process.spawn("name")` of a Skein program. There is no work, so all that happens is
  an event with the name. `spawn/4` says what `pool` is.

  Elixir code can also pass a function and its arguments.
  """
  @spec spawn(String.t() | nil | function(), String.t() | list(), list()) ::
          {:ok, pid()} | {:error, term()}
  def spawn(pool, task_name, capabilities)
      when (is_binary(pool) or is_nil(pool)) and is_binary(task_name) and is_list(capabilities) do
    case Capability.check_scoped("process.spawn", pool, capabilities) do
      :ok ->
        ensure_started()

        Trace.with_span(%{kind: :process, method: :spawn, task: task_name, pool: pool}, fn ->
          case DynamicSupervisor.start_child(__MODULE__, %{
                 id: make_ref(),
                 start: {Task, :start_link, [fn -> :ok end]},
                 restart: :temporary
               }) do
            {:ok, pid} -> {:ok, pid}
            {:error, reason} -> {:error, inspect(reason)}
          end
        end)

      {:error, _reason} = error ->
        error
    end
  end

  def spawn(fun, args, capabilities) when is_function(fun) and is_list(args) do
    case check_capability(capabilities) do
      :ok ->
        ensure_started()
        bound = SpawnContext.bind(fn -> apply(fun, args) end)

        Trace.with_span(%{kind: :process, method: :spawn}, fn ->
          case DynamicSupervisor.start_child(__MODULE__, %{
                 id: make_ref(),
                 start: {Task, :start_link, [bound]},
                 restart: :temporary
               }) do
            {:ok, pid} -> {:ok, pid}
            {:error, reason} -> {:error, inspect(reason)}
          end
        end)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Runs `process.spawn("name", &some_fn)` of a Skein program.

  The compiler takes `pool` from `capability process.spawn("...")` of the module, or passes
  `nil` if the declaration names none (spec §3.2).
  """
  @spec spawn(String.t() | nil, String.t(), function(), list()) ::
          {:ok, pid()} | {:error, term()}
  def spawn(pool, task_name, fun, capabilities)
      when (is_binary(pool) or is_nil(pool)) and is_binary(task_name) and is_function(fun, 0) and
             is_list(capabilities) do
    case Capability.check_scoped("process.spawn", pool, capabilities) do
      :ok ->
        ensure_started()
        # In a golden test a task has the id that it had in the recording.
        id = recorded_id(task_name) || Run.new_id()
        span = %{kind: :process, method: :spawn, task: task_name, pool: pool, instance_id: id}
        fun = Memory.bind(fun)

        work =
          SpawnContext.bind_part(
            fn ->
              try do
                run_part(~s(task "#{task_name}"), %{span | method: :run}, fun)
              catch
                :error, error ->
                  # The test says what went wrong, and OTP reports no crash next to it.
                  if TestPolicy.fail_test(error),
                    do: exit({:shutdown, error}),
                    else: :erlang.raise(:error, error, __STACKTRACE__)
              end
            end,
            id
          )

        with {:ok, pid} = started <-
               Trace.with_span(span, fn -> start_supervised_task(work) end) do
          settle(pid, task_name)
          started
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  # Runs `fun` in a task of this supervisor. The work of a timer runs in one too.
  @spec start_supervised_task((-> any())) :: {:ok, pid()} | {:error, String.t()}
  def start_supervised_task(fun) when is_function(fun, 0) do
    ensure_started()

    case DynamicSupervisor.start_child(__MODULE__, %{
           id: make_ref(),
           start: {Task, :start_link, [fun]},
           restart: :temporary
         }) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  @doc false
  # Does the work of such a task. The event says how it went, so it is written when the
  # work ends. If `work` returns an `Err`, the task crashes with it, so that OTP reports it.
  # `name` says in that report which task it was.
  @spec run_task(String.t(), map(), (-> any())) :: any()
  def run_task(name, span, work),
    do: Trace.with_span(span, fn -> HandlerError.check!(work.(), name) end)

  # In a golden test, the task must end as it did in the recording.
  defp run_part(name, span, work) do
    run_task(name, span, work)
  rescue
    error ->
      reason = Trace.crash_text(error, __STACKTRACE__)
      Replay.next_event(:process, Map.merge(span, %{outcome: :error, error: reason}))
      reraise error, __STACKTRACE__
  else
    _result -> Replay.next_event(:process, Map.put(span, :outcome, :ok))
  end

  defp recorded_id(task_name) do
    with {:ok, spawned} <- Replay.next_event(:process, %{method: :spawn, task: task_name}),
         do: spawned["instance_id"],
         else: (:no_replay -> nil)
  end

  # In a test, waits until the task has ended.
  defp settle(pid, task_name) do
    TestPolicy.settle(~s(The task "#{task_name}"), fn limit ->
      monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        limit -> :timeout
      end
    end)
  end

  @doc """
  Ends all tasks, for tests.
  """
  @spec reset_all() :: :ok
  def reset_all do
    try do
      if Process.whereis(__MODULE__) do
        __MODULE__
        |> DynamicSupervisor.which_children()
        |> Enum.each(fn {_, pid, _, _} ->
          if is_pid(pid), do: DynamicSupervisor.terminate_child(__MODULE__, pid)
        end)
      end
    catch
      :exit, _ -> :ok
    end

    :ok
  end

  defp check_capability(capabilities) do
    if Enum.any?(capabilities, fn cap -> cap.kind == "process.spawn" end) do
      :ok
    else
      {:error, "Capability 'process.spawn' not declared. Process spawning blocked."}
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
