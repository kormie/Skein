defmodule Skein.Runtime.Llm.ReplayBackend do
  @moduledoc """
  LLM backend that serves recorded responses from an active replay context.

  Selected automatically by `Skein.Runtime.Llm` when `Skein.Runtime.Replay`
  has replay state active in the calling process. Never contacts a real
  provider: every call consumes the next recorded `llm` event from the
  trace. A call that is not the recorded one, or asks something else, fails the
  test (`Skein.Runtime.ReplayError`).
  """

  @behaviour Skein.Runtime.Llm.Backend

  alias Skein.Runtime.Llm
  alias Skein.Runtime.Replay

  @impl true
  def chat(model, system, input), do: consume(:chat, model, system, input)

  @impl true
  def json(model, system, input, _schema), do: consume(:json, model, system, input)

  @impl true
  def stream(model, system, input) do
    case consume(:stream, model, system, input) do
      {:ok, text} when is_binary(text) -> {:ok, [text]}
      chunks_or_error -> chunks_or_error
    end
  end

  @impl true
  def embed(model, input), do: replay(%{method: :embed, model: model, input: input})

  defp consume(method, model, system, input) do
    replay(%{method: method, model: model, system: system, input: Llm.input_text(input)})
  end

  defp replay(call) do
    {:ok, answer} = Replay.next_response(:llm, call)
    answer
  end
end
