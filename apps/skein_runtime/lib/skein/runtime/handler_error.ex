defmodule Skein.Runtime.HandlerError do
  @moduledoc """
  Makes a handler that ended in an `Err` fail.

  Inside a function an `Err` is a value like any other. A handler has no caller
  that could look at it, so an `Err` that is passed up with `?`, or is the last
  value of the body, means that the handler did not do its work. The runtime
  raises this error for it. From there on it is treated exactly as a crash.

  | Kind | What a failure does |
  |---|---|
  | HTTP | answers 500 and does not say why (`Skein.Runtime.Router`) |
  | queue, topic, schedule | the other handlers go on (`Skein.Runtime.BackgroundHandler`) |
  | `timer.*`, `process.spawn` | ends the task (`Skein.Runtime.Process`) |

  In all of them the log has the reason, and nothing is tried again. For an HTTP,
  queue, topic or schedule handler an `Err` is one line in the log, and a crash has
  its stack trace. OTP reports a task that ended, in its own format.
  """

  require Logger

  alias Skein.Runtime.JsonSchema

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}

  # An error may hold a whole response body.
  @longest_reason 2_000

  @doc "Returns `value`, or raises if it is an `Err`. `name` says which handler it is from."
  @spec check!(term(), String.t()) :: term()
  def check!({:error, reason}, name) do
    text = reason |> text() |> String.slice(0, @longest_reason)
    raise __MODULE__, "#{name} ended in Err(#{text})"
  end

  def check!(value, _name), do: value

  @doc "Logs why the handler `name` failed."
  @spec log(String.t(), Exception.kind(), term(), Exception.stacktrace()) :: :ok
  def log(_name, :error, %__MODULE__{message: message}, _stacktrace),
    do: Logger.error("Skein handler failed: #{message}")

  def log(name, kind, reason, stacktrace) do
    Logger.error(
      "Skein handler crashed for #{name}: " <> Exception.format(kind, reason, stacktrace)
    )
  end

  # On one line, and as close to what the program says as can be done without
  # the type: a string has quotes, and a variant is its name.
  defp text(reason) when is_exception(reason), do: Exception.message(reason)

  defp text(reason) do
    case JsonSchema.encode_for_log(reason) do
      variant when is_binary(variant) and not is_binary(reason) -> variant
      data -> encode(data)
    end
  end

  # Text that is not valid UTF-8 has no JSON form.
  defp encode(data) do
    case Jason.encode(data) do
      {:ok, json} -> json
      {:error, _} -> inspect(data)
    end
  end
end
