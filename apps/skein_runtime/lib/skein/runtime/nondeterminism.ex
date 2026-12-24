defmodule Skein.Runtime.Nondeterminism do
  @moduledoc """
  Decides what `uuid.new()` and `instant.now()` return. The first of these that applies:

  1. the stand-in of the scenario (`Skein.Runtime.CapabilityStack`)
  2. the recorded value, in a golden test (`Skein.Runtime.Replay`)
  3. in any other test, a value that is the same in each run of the test
     (`Skein.Runtime.TestPolicy`), unless `--allow-live` names the effect
  4. a random id, or the time of the clock
  """

  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.Replay
  alias Skein.Runtime.Stdlib
  alias Skein.Runtime.TestPolicy
  alias Skein.Runtime.Trace

  @doc "The answer to `uuid.new()`."
  @spec uuid() :: binary()
  def uuid, do: generate(:uuid)

  @doc "The answer to `instant.now()`."
  @spec instant() :: binary()
  def instant, do: generate(:instant)

  # The value is recorded on the span, so that the trace replays.
  defp generate(kind) do
    Trace.with_recorded_span(%{kind: kind}, fn ->
      case CapabilityStack.resolve(Atom.to_string(kind)) do
        {:implement, provider} ->
          value = provider.()
          {value, %{value: value, implemented: true}}

        :no_provider ->
          replayed_or_new(kind)
      end
    end)
  end

  defp replayed_or_new(kind) do
    case Replay.next_response(kind) do
      {:ok, value} ->
        {value, %{replayed: true}}

      :no_replay ->
        value = test_default_or_live(kind)
        {value, %{value: value}}
    end
  end

  defp test_default_or_live(kind) do
    if TestPolicy.block_live?(Atom.to_string(kind)) do
      deterministic(kind)
    else
      live(kind)
    end
  end

  defp deterministic(:uuid), do: TestPolicy.next_uuid()
  defp deterministic(:instant), do: TestPolicy.next_instant()

  defp live(:uuid), do: Stdlib.Uuid.new()
  defp live(:instant), do: Stdlib.Instant.now()
end
