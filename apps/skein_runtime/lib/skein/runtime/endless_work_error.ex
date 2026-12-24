defmodule Skein.Runtime.EndlessWorkError do
  @moduledoc """
  Raised when an agent or a task that a test started does not come to an end.

  A test goes on when the agent or the task has nothing left to do. An agent that goes
  round in a circle always has, and without a limit it would hold up `skein test` for ever.

  Like a blocked call (`Skein.Runtime.LiveEffectError`), this is not an `Err`, so the
  program cannot go on as if nothing had happened.
  """

  alias Skein.Runtime.Agent
  alias Skein.Runtime.EventStore

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}

  @doc "Builds the error for `what`, which was still at work after `limit` milliseconds."
  @spec still_at_work(String.t(), pos_integer()) :: t()
  def still_at_work(what, limit) do
    new(
      "#{what} was still at work after #{duration(limit)}. A test goes on when an agent has " <>
        "ended, waits for a person or has crashed, and when a task has ended. Look for " <>
        "phases that go round in a circle, or for a function that calls itself without an end."
    )
  end

  @doc "Builds the error for `levels` agents and tasks, each started by the one before it."
  @spec too_deep(pos_integer()) :: t()
  def too_deep(levels) do
    new(
      "The test started an agent or a task that started another one, and so on, #{levels} " <>
        "times. In a test each of them waits for the one that it started. Look for an agent " <>
        "or a task that starts itself again without an end."
    )
  end

  # In a chain, the one that the test waits for need not be the one that has no end.
  defp new(message) do
    last_step =
      Enum.find_value(EventStore.all(), "", fn
        %{kind: :agent} = event ->
          "\nThe last step in the log: #{Agent.describe_event(event)}"

        %{kind: :process, task: task} ->
          ~s(\nThe last step in the log: process.spawn of "#{task}")

        _event ->
          nil
      end)

    %__MODULE__{message: message <> last_step}
  end

  defp duration(limit) when limit < 1_000, do: "#{limit} ms"
  defp duration(limit) when limit < 60_000, do: "#{div(limit, 1_000)} seconds"
  defp duration(limit), do: "#{div(limit, 60_000)} minutes"
end
