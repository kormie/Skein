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

  There are five fields: minute, hour, day of the month, month and weekday. The time is UTC.
  Each field is a list, with commas, of `*`, `n`, `a-b`, `*/n` or `a-b/n`. Weekday 0 and 7
  are both Sunday. If both the day of the month and the weekday are given, one of them is
  enough, as cron does it.
  """

  use GenServer

  alias Skein.Runtime.BackgroundHandler

  @field_specs [
    {:minute, 0, 59},
    {:hour, 0, 23},
    {:day, 1, 31},
    {:month, 1, 12},
    {:weekday, 0, 7}
  ]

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

  @doc """
  Splits a cron expression into its five fields.

  ## Examples

      iex> Skein.Runtime.Schedule.parse_cron("*/5 * * * *")
      {:ok, %{minute: "*/5", hour: "*", day: "*", month: "*", weekday: "*"}}

      iex> Skein.Runtime.Schedule.parse_cron("bad")
      {:error, "Invalid cron expression: expected 5 space-separated fields"}
  """
  @spec parse_cron(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse_cron(expr) when is_binary(expr) do
    fields = String.split(expr, " ", trim: true)

    case fields do
      [minute, hour, day, month, weekday] ->
        {:ok,
         %{
           minute: minute,
           hour: hour,
           day: day,
           month: month,
           weekday: weekday
         }}

      _ ->
        {:error, "Invalid cron expression: expected 5 space-separated fields"}
    end
  end

  @doc """
  Prepares a cron expression for `cron_match?/2`. A field becomes `:any` for `*`, or the set
  of its numbers.
  """
  @spec compile_cron(String.t()) :: {:ok, map()} | {:error, String.t()}
  def compile_cron(expr) when is_binary(expr) do
    with {:ok, fields} <- parse_cron(expr) do
      @field_specs
      |> Enum.reduce_while({:ok, %{}}, fn {key, min, max}, {:ok, acc} ->
        case compile_field(Map.fetch!(fields, key), min, max) do
          {:ok, matcher} ->
            {:cont, {:ok, Map.put(acc, key, matcher)}}

          {:error, reason} ->
            {:halt, {:error, "Invalid cron field '#{key}': #{reason}"}}
        end
      end)
      |> case do
        {:ok, compiled} -> {:ok, normalize_weekday(compiled)}
        error -> error
      end
    end
  end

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
  # Cron field compilation and matching
  # ------------------------------------------------------------------

  defp compile_field("*", _min, _max), do: {:ok, :any}

  defp compile_field(field, min, max) do
    field
    |> String.split(",")
    |> Enum.reduce_while({:ok, MapSet.new()}, fn term, {:ok, acc} ->
      case compile_term(term, min, max) do
        {:ok, values} -> {:cont, {:ok, MapSet.union(acc, values)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp compile_term(term, min, max) do
    {base, step} =
      case String.split(term, "/") do
        [base] -> {base, 1}
        [base, step] -> {base, step}
        _ -> {term, :invalid}
      end

    with {:ok, step} <- parse_step(step),
         {:ok, range_min, range_max} <- parse_base(base, min, max) do
      {:ok, MapSet.new(range_min..range_max//1, & &1) |> step_filter(range_min, step)}
    end
  end

  defp parse_step(1), do: {:ok, 1}

  defp parse_step(step) when is_binary(step) do
    case Integer.parse(step) do
      {n, ""} when n >= 1 -> {:ok, n}
      _ -> {:error, "invalid step '#{step}'"}
    end
  end

  defp parse_step(:invalid), do: {:error, "too many '/' separators"}

  defp parse_base("*", min, max), do: {:ok, min, max}

  defp parse_base(base, min, max) do
    case String.split(base, "-") do
      [single] ->
        with {:ok, n} <- parse_field_int(single, min, max) do
          {:ok, n, n}
        end

      [from, to] ->
        with {:ok, from_n} <- parse_field_int(from, min, max),
             {:ok, to_n} <- parse_field_int(to, min, max) do
          if from_n <= to_n do
            {:ok, from_n, to_n}
          else
            {:error, "range '#{base}' is reversed"}
          end
        end

      _ ->
        {:error, "invalid range '#{base}'"}
    end
  end

  defp parse_field_int(value, min, max) do
    case Integer.parse(value) do
      {n, ""} when n >= min and n <= max -> {:ok, n}
      {n, ""} -> {:error, "value #{n} out of range #{min}-#{max}"}
      _ -> {:error, "'#{value}' is not a number"}
    end
  end

  defp step_filter(values, range_min, step) do
    MapSet.filter(values, fn n -> rem(n - range_min, step) == 0 end)
  end

  # Weekday 7 is Sunday, same as 0.
  defp normalize_weekday(%{weekday: :any} = compiled), do: compiled

  defp normalize_weekday(%{weekday: weekdays} = compiled) do
    normalized =
      if MapSet.member?(weekdays, 7) do
        weekdays |> MapSet.delete(7) |> MapSet.put(0)
      else
        weekdays
      end

    %{compiled | weekday: normalized}
  end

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
