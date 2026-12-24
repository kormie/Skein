defmodule Skein.Runtime.Trace do
  @moduledoc """
  Runs effect calls and writes an event for each to `Skein.Runtime.EventStore`.

  The event is what the caller says about the call (its `:kind`, and such things as the URL
  or the table), with `:duration_us` and `:outcome`, which is `:ok` or `:error`. If the call
  crashed, `:error` has the reason as text.
  """

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.JsonSchema

  @doc """
  Ensures that the table of the event log exists.
  """
  @spec init() :: :ok
  def init do
    EventStore.init()
  end

  @doc """
  Writes an event.
  """
  @spec record_span(map()) :: :ok
  def record_span(span) when is_map(span) do
    EventStore.append(span)
  end

  @doc """
  Returns the newest `count` events, newest first.
  """
  @spec recent_spans(pos_integer()) :: [map()]
  def recent_spans(count) when is_integer(count) and count > 0 do
    EventStore.recent(count)
  end

  @doc """
  Removes all events from the log in memory.
  """
  @spec clear() :: :ok
  def clear do
    EventStore.clear()
  end

  @doc """
  Writes an event of the kind `:annotation`.
  """
  @spec annotate(String.t(), String.t()) :: :ok
  def annotate(key, value) do
    EventStore.append(%{kind: :annotation, key: key, value: value})
  end

  @doc """
  Runs `trace.annotate(key, value)` of a Skein program. It needs no capability, so the
  list that the compiler passes to every effect is not used.
  """
  @spec annotate(String.t(), String.t(), list()) :: :ok
  def annotate(key, value, _capabilities) do
    annotate(key, value)
  end

  @doc """
  Runs `fun`, writes the event, and returns the result of `fun` or raises what it raised.

  The outcome is `:error` if the result is `{:error, _}` or `fun` raised.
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
  Like `with_span/2`, but `fun` returns `{result, fields}`, and the event gets these fields
  too. They are what a golden test needs, such as the body of a response.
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
