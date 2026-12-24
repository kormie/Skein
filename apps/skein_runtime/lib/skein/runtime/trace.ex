defmodule Skein.Runtime.Trace do
  @moduledoc """
  Trace capture and storage for Skein effect calls.

  This module is a facade over `Skein.Runtime.EventStore`. All spans are
  stored in the unified event log and can be queried alongside user events,
  memory state changes, and annotations.

  Records trace spans for every effect call with timing, metadata, and outcome.

  Spans are stored as maps with at minimum:
  - `:kind` — the effect type (e.g., `:http`)
  - `:method` — the specific operation (e.g., `:get`, `:post`)
  - `:url` — the target URL
  - `:status` — HTTP status code (if applicable)
  - `:duration_us` — wall-clock duration in microseconds
  - `:outcome` — `:ok` or `:error`
  - `:timestamp` — monotonic timestamp when the span was recorded
  """

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.JsonSchema

  @doc """
  Ensures the event store ETS table exists. Called automatically by the application.
  """
  @spec init() :: :ok
  def init do
    EventStore.init()
  end

  @doc """
  Records a trace span. Adds a monotonic timestamp automatically.
  """
  @spec record_span(map()) :: :ok
  def record_span(span) when is_map(span) do
    EventStore.append(span)
  end

  @doc """
  Returns the most recent `count` spans, ordered newest first.
  """
  @spec recent_spans(pos_integer()) :: [map()]
  def recent_spans(count) when is_integer(count) and count > 0 do
    EventStore.recent(count)
  end

  @doc """
  Removes all recorded spans.
  """
  @spec clear() :: :ok
  def clear do
    EventStore.clear()
  end

  @doc """
  Adds a key-value annotation to the trace log.

  Annotations are recorded as spans with `kind: :annotation`, making them
  visible alongside regular effect spans in the trace output.

  This is the runtime backing for `trace.annotate(key, value)` in Skein source.
  """
  @spec annotate(String.t(), String.t()) :: :ok
  def annotate(key, value) do
    EventStore.append(%{kind: :annotation, key: key, value: value})
  end

  @doc """
  Adds a key-value annotation to the trace log.

  Three-argument form used by compiled Skein code. The capabilities
  argument is accepted for consistency with other effect calls but is
  not used — trace annotations do not require any capability.
  """
  @spec annotate(String.t(), String.t(), list()) :: :ok
  def annotate(key, value, _capabilities) do
    annotate(key, value)
  end

  @doc """
  Executes a function and records a trace span with timing.

  The `metadata` map should contain at least `:kind`, `:method`, and `:url`.
  The function's return value determines the outcome:
  - `{:ok, _}` or any non-error value → `:ok`
  - `{:error, _}` → `:error`
  - exception → `:error` with error message

  Returns the function's return value (re-raises exceptions).
  """
  @spec with_span(map(), (-> any())) :: any()
  def with_span(metadata, fun) when is_map(metadata) and is_function(fun, 0) do
    start = System.monotonic_time(:microsecond)

    try do
      result = fun.()
      duration = System.monotonic_time(:microsecond) - start

      {outcome, status} =
        case result do
          {:error, _} -> {:error, nil}
          {:ok, %{status: s}} -> {:ok, s}
          _ -> {:ok, nil}
        end

      span =
        metadata
        |> Map.merge(%{duration_us: duration, outcome: outcome})
        |> then(fn s -> if status, do: Map.put(s, :status, status), else: s end)

      EventStore.append(span)
      result
    rescue
      exception ->
        duration = System.monotonic_time(:microsecond) - start

        span =
          Map.merge(metadata, %{
            duration_us: duration,
            outcome: :error,
            error: crash_text(exception, __STACKTRACE__)
          })

        EventStore.append(span)
        reraise exception, __STACKTRACE__
    end
  end

  @doc """
  Executes a function and records a trace span with timing plus extra
  span fields supplied by the function itself.

  Like `with_span/2`, but `fun` returns `{result, extra_meta}` — the extra
  map is merged into the recorded span while only `result` is returned to
  the caller. Used by effect runtimes that record response payloads
  (HTTP bodies, tool results) so traces are replayable.
  """
  @spec with_recorded_span(map(), (-> {any(), map()})) :: any()
  def with_recorded_span(metadata, fun) when is_map(metadata) and is_function(fun, 0) do
    start = System.monotonic_time(:microsecond)

    try do
      {result, extra} = fun.()
      duration = System.monotonic_time(:microsecond) - start

      outcome =
        case result do
          {:error, _} -> :error
          _ -> :ok
        end

      span =
        metadata
        |> Map.merge(extra)
        |> Map.merge(%{duration_us: duration, outcome: outcome})

      EventStore.append(span)
      result
    rescue
      exception ->
        duration = System.monotonic_time(:microsecond) - start

        span =
          Map.merge(metadata, %{
            duration_us: duration,
            outcome: :error,
            error: crash_text(exception, __STACKTRACE__)
          })

        EventStore.append(span)
        reraise exception, __STACKTRACE__
    end
  end

  @doc """
  Why a process crashed, as text for the event log. All events that a crash causes say the
  same: that of the tool which failed, and that of the agent which it took down.
  """
  @spec crash_text(term(), Exception.stacktrace()) :: String.t()
  def crash_text(reason, stacktrace) do
    case Exception.normalize(:error, reason, stacktrace) do
      # The error of a failed `!`.
      %ErlangError{original: error} -> error_text(error)
      exception -> Exception.message(exception)
    end
  end

  @doc "An error of the program as text, with the names that the program uses."
  @spec error_text(term()) :: String.t()
  def error_text(error) do
    case JsonSchema.encode_for_log(error) do
      # A variant that more than one enum has, such as NotFound.
      ":" <> name when is_atom(error) -> Macro.camelize(name)
      text when is_binary(text) -> text
      value -> encode(value)
    end
  end

  defp encode(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _not_text} -> inspect(value)
    end
  end
end
