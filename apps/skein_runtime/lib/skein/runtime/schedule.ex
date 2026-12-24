defmodule Skein.Runtime.Schedule do
  @moduledoc """
  Runs schedule handlers at the times that their cron expressions name.

  `Skein.Runtime.Server` registers the `handler schedule "..."` declarations of a module
  when a service starts. One process looks at the clock every second. It runs the handlers
  that are due one after the other, each at most once in a minute.

  ## Configuration

  - `config :skein_runtime, schedule_auto_tick: false`: do not look at the clock. The tests
    of the runtime do this, and pass a time to `tick_at/1`
  - `config :skein_runtime, schedule_tick_ms: 1_000`: how often to look

  ## Cron expressions

  `Skein.Cron` reads them, for the compiler too. The time is UTC. If both the day of the
  month and the weekday are given, one of them is enough, as cron does it.
  """

  use GenServer

  alias Skein.Runtime.BackgroundHandler

  @doc """
  Starts the process.

  Options: `:name`, and `:auto_tick` and `:tick_ms`, which go before the configuration in
  the module doc.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Registers a handler of a compiled module. Returns `{:error, reason}` if the cron
  expression is wrong.
  """
  @spec register(String.t(), module(), atom()) :: :ok | {:error, String.t()}
  def register(cron_expr, module, handler_fn) do
    ensure_started()
    GenServer.call(__MODULE__, {:register, cron_expr, {:module, module, handler_fn}})
  end

  @doc """
  Registers a function, for tests.
  """
  @spec register_fn(String.t(), function()) :: :ok | {:error, String.t()}
  def register_fn(cron_expr, fun) when is_function(fun, 1) do
    ensure_started()
    GenServer.call(__MODULE__, {:register, cron_expr, {:fn, fun}})
  end

  @doc """
  Runs all handlers of this cron expression now, however often they have run in this
  minute. Returns `:ok` also if there are none.
  """
  @spec trigger(String.t()) :: :ok
  def trigger(cron_expr) do
    ensure_started()
    GenServer.call(__MODULE__, {:trigger, cron_expr})
  end

  @doc """
  Runs the handlers that are due at this time, as the process does every second. For tests.
  """
  @spec tick_at(DateTime.t()) :: :ok
  def tick_at(%DateTime{} = datetime) do
    ensure_started()
    GenServer.call(__MODULE__, {:tick_at, datetime})
  end

  @doc """
  Returns the cron expressions that have a handler.
  """
  @spec list_schedules() :: [String.t()]
  def list_schedules do
    ensure_started()
    GenServer.call(__MODULE__, :list_schedules)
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

  @doc "Splits a cron expression into its five fields. See `Skein.Cron.parse/1`."
  @spec parse_cron(String.t()) :: {:ok, map()} | {:error, String.t()}
  defdelegate parse_cron(expression), to: Skein.Cron, as: :parse

  @doc "Prepares a cron expression for `cron_match?/2`. See `Skein.Cron.compile/1`."
  @spec compile_cron(String.t()) :: {:ok, map()} | {:error, String.t()}
  defdelegate compile_cron(expression), to: Skein.Cron, as: :compile

  @doc """
  If the handlers of this cron expression are due at this time.
  """
  @spec cron_match?(map(), DateTime.t()) :: boolean()
  def cron_match?(compiled, %DateTime{} = datetime) do
    weekday = rem(Date.day_of_week(DateTime.to_date(datetime)), 7)

    field_match?(compiled.minute, datetime.minute) and
      field_match?(compiled.hour, datetime.hour) and
      field_match?(compiled.month, datetime.month) and
      date_match?(compiled.day, compiled.weekday, datetime.day, weekday)
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(opts) do
    auto_tick? =
      Keyword.get(
        opts,
        :auto_tick,
        Application.get_env(:skein_runtime, :schedule_auto_tick, true)
      )

    tick_ms =
      Keyword.get(opts, :tick_ms, Application.get_env(:skein_runtime, :schedule_tick_ms, 1_000))

    if auto_tick? do
      {:ok, _ref} = :timer.send_interval(tick_ms, :tick)
    end

    {:ok, %{registrations: %{}, compiled: %{}, last_fired: %{}}}
  end

  @impl true
  def handle_call({:register, cron_expr, handler}, _from, state) do
    case compile_cron(cron_expr) do
      {:ok, compiled} ->
        regs = Map.update(state.registrations, cron_expr, [handler], &[handler | &1])
        compiled_map = Map.put(state.compiled, cron_expr, compiled)
        {:reply, :ok, %{state | registrations: regs, compiled: compiled_map}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:trigger, cron_expr}, _from, state) do
    fire_handlers(cron_expr, Map.get(state.registrations, cron_expr, []))
    {:reply, :ok, state}
  end

  def handle_call({:tick_at, datetime}, _from, state) do
    {:reply, :ok, do_tick(datetime, state)}
  end

  def handle_call(:list_schedules, _from, state) do
    {:reply, Map.keys(state.registrations), state}
  end

  def handle_call(:reset, _from, _state) do
    {:reply, :ok, %{registrations: %{}, compiled: %{}, last_fired: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    {:noreply, do_tick(DateTime.utc_now(), state)}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  # The process looks at the clock many times in a minute, so it notes who has run.
  defp do_tick(datetime, state) do
    minute_key = {datetime.year, datetime.month, datetime.day, datetime.hour, datetime.minute}

    Enum.reduce(state.registrations, state, fn {cron_expr, handlers}, acc ->
      compiled = Map.fetch!(acc.compiled, cron_expr)
      already_fired? = Map.get(acc.last_fired, cron_expr) == minute_key

      if not already_fired? and cron_match?(compiled, datetime) do
        fire_handlers(cron_expr, handlers)
        %{acc | last_fired: Map.put(acc.last_fired, cron_expr, minute_key)}
      else
        acc
      end
    end)
  end

  defp fire_handlers(cron_expr, handlers) do
    Enum.each(handlers, fn handler ->
      BackgroundHandler.run(%{kind: :schedule, cron: cron_expr}, cron_expr, handler, %{})
    end)
  end

  # ------------------------------------------------------------------
  # Matching
  # ------------------------------------------------------------------

  defp field_match?(:any, _value), do: true
  defp field_match?(values, value), do: MapSet.member?(values, value)

  # If both the day of the month and the weekday are given, one of them is enough.
  defp date_match?(:any, weekday_matcher, _day, weekday),
    do: field_match?(weekday_matcher, weekday)

  defp date_match?(day_matcher, :any, day, _weekday), do: field_match?(day_matcher, day)

  defp date_match?(day_matcher, weekday_matcher, day, weekday) do
    field_match?(day_matcher, day) or field_match?(weekday_matcher, weekday)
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
