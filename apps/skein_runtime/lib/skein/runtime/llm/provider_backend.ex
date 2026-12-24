defmodule Skein.Runtime.Llm.ProviderBackend do
  @moduledoc """
  LLM backend that answers from the `implement` block that a scenario has for the model.

  The block gets an `LlmRequest` (`%{model, system, prompt}`) and returns
  `Result[LlmResponse, LlmError]`. `llm.json[T]` decodes the text of the response like the
  text of a real model.

  An `LlmResponse` holds only text, so there is no block for `llm.embed`, and
  `Skein.Runtime.Llm.embed/3` never calls this backend. `embed/2` is here because the
  behaviour asks for it.
  """

  @behaviour Skein.Runtime.Llm.Backend

  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Llm.Error

  @impl true
  def chat(model, system, input), do: provide(model, system, input)

  @impl true
  def json(model, system, input, _schema), do: provide(model, system, input)

  @impl true
  def stream(model, system, input) do
    case provide(model, system, input) do
      {:ok, text} when is_binary(text) -> {:ok, [text]}
      other -> other
    end
  end

  @impl true
  def embed(_model, _input) do
    {:error,
     Error.provider_error(
       "implement",
       "llm.embed has no implement provider (LlmResponse is text-only)"
     )}
  end

  defp provide(model, system, input) do
    case CapabilityStack.resolve("model", model) do
      {:implement, provider} ->
        request = %{model: model, system: system, prompt: Skein.Runtime.Llm.input_text(input)}

        case provider.(request) do
          {:ok, %{text: text}} -> {:ok, text}
          {:ok, text} when is_binary(text) -> {:ok, text}
          {:error, _} = error -> error
          other -> {:ok, other}
        end

      {:not_for, models} ->
        raise LiveEffectError.no_stand_in("model", model, models)

      :no_provider ->
        {:error, Error.provider_error("implement", "no model provider on the capability stack")}
    end
  end
end
