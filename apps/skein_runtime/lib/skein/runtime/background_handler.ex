defmodule Skein.Runtime.BackgroundHandler do
  @moduledoc """
  Runs one queue, topic or schedule handler.

  These handlers run inside the process that dispatches them, which holds every
  registration and every message still to come. So a failure ends here. It is
  logged, the trace records an error, and the dispatcher goes on with the next
  handler. The message is not delivered again, and a schedule fires at its next
  time.

  A handler failed if it crashed or if it ended in an `Err`
  (`Skein.Runtime.HandlerError`).
  """

  alias Skein.Runtime.HandlerError
  alias Skein.Runtime.Idempotent
  alias Skein.Runtime.Run
  alias Skein.Runtime.Trace

  @typedoc "A handler of a compiled module, or a function (for testing)."
  @type handler :: {:module, module(), atom()} | {:fn, (term() -> term())}

  @doc """
  Runs `handler` with `input`.

  `span` is what the trace records. Its `:kind` and `source`, the name of the
  queue or topic or the cron expression, name the handler in the log.
  """
  @spec run(map(), String.t(), handler(), term()) :: :ok
  def run(span, source, handler, input) do
    name = ~s(#{span.kind} "#{source}"#{module_name(handler)})

    Run.new(fn ->
      Trace.with_recorded_span(span, fn ->
        case attempt(name, handler, input) do
          :ok -> {:ok, %{}}
          {:error, reason} = failed -> {failed, %{error: reason}}
        end
      end)
    end)

    :ok
  end

  defp attempt(name, handler, input) do
    Idempotent.run(fn -> handler |> call(input) |> HandlerError.check!(name) end)
    :ok
  catch
    :throw, {:idempotent_skip} ->
      :ok

    kind, reason ->
      HandlerError.log(name, kind, reason, __STACKTRACE__)
      {:error, kind |> Exception.normalize(reason, __STACKTRACE__) |> describe(kind)}
  end

  defp call({:module, module, function}, input), do: apply(module, function, [input])
  defp call({:fn, fun}, input), do: fun.(input)

  defp describe(exception, :error), do: Exception.message(exception)
  defp describe(reason, kind), do: Exception.format_banner(kind, reason)

  defp module_name({:module, module, _function}),
    do: " in " <> (module |> inspect() |> String.replace_prefix("Skein.User.", ""))

  defp module_name({:fn, _fun}), do: ""
end
