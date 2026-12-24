# LLM backends that fail, or answer in odd shapes, on purpose. Only tests need
# them; test_helper.exs loads this file.

defmodule Skein.Runtime.Llm.FailingBackend do
  @moduledoc """
  Test backend that always returns provider errors.
  """

  @behaviour Skein.Runtime.Llm.Backend

  @impl true
  def chat(_model, _system, _input) do
    {:error, Skein.Runtime.Llm.Error.provider_error("500", "Internal server error")}
  end

  @impl true
  def json(_model, _system, _input, _schema) do
    {:error, Skein.Runtime.Llm.Error.provider_error("500", "Internal server error")}
  end

  @impl true
  def embed(_model, _input) do
    {:error, Skein.Runtime.Llm.Error.provider_error("500", "Embedding failed")}
  end
end

defmodule Skein.Runtime.Llm.InvalidJsonBackend do
  @moduledoc """
  Test backend that returns invalid JSON text.
  """

  @behaviour Skein.Runtime.Llm.Backend

  @impl true
  def chat(_model, _system, _input) do
    {:ok, "not valid json at all"}
  end

  @impl true
  def json(_model, _system, _input, _schema) do
    {:ok, "this is not { valid json"}
  end
end

defmodule Skein.Runtime.Llm.EmptyStreamBackend do
  @moduledoc """
  Test backend that streams zero chunks (empty response).
  """

  @behaviour Skein.Runtime.Llm.Backend

  @impl true
  def chat(_model, _system, _input), do: {:ok, ""}

  @impl true
  def json(_model, _system, _input, _schema), do: {:ok, %{}}

  @impl true
  def stream(_model, _system, _input) do
    {:ok, []}
  end
end

defmodule Skein.Runtime.Llm.FailingStreamBackend do
  @moduledoc """
  Test backend that returns errors during streaming.
  """

  @behaviour Skein.Runtime.Llm.Backend

  @impl true
  def chat(_model, _system, _input) do
    {:error, Skein.Runtime.Llm.Error.provider_error("500", "Internal server error")}
  end

  @impl true
  def json(_model, _system, _input, _schema) do
    {:error, Skein.Runtime.Llm.Error.provider_error("500", "Internal server error")}
  end

  @impl true
  def stream(_model, _system, _input) do
    {:error, Skein.Runtime.Llm.Error.provider_error("500", "Stream failed")}
  end
end

defmodule Skein.Runtime.Llm.DynamicStreamBackend do
  @moduledoc """
  Test backend that streams a configurable list of chunks.
  Used with `set_backend({DynamicStreamBackend, chunks})`.
  """

  @spec stream(String.t(), String.t(), any(), [String.t()]) ::
          {:ok, [String.t()]}
  def stream(_model, _system, _input, chunks) when is_list(chunks) do
    {:ok, chunks}
  end
end

defmodule Skein.Runtime.Llm.AskingBackend do
  @moduledoc """
  Test backend that asks a test process for every answer, and waits for it. Set it
  with `Llm.set_backend({AskingBackend, self()})`. The test gets
  `{:model_asked, pid, input}`, and answers with `answer/2`.
  """

  def answer(pid, answer), do: send(pid, {:model_answer, answer})

  def chat(_model, _system, input, owner), do: ask(owner, input)
  def json(_model, _system, input, _schema, owner), do: ask(owner, input)

  defp ask(owner, input) do
    send(owner, {:model_asked, self(), input})

    receive do
      {:model_answer, answer} -> {:ok, answer}
    end
  end
end
