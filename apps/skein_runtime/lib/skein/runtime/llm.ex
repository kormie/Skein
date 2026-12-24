defmodule Skein.Runtime.Llm do
  @moduledoc """
  Runs `llm.chat`, `llm.json`, `llm.stream` and `llm.embed` of a Skein program.

  Each call is checked against the `model` capabilities of the module, answered by a
  backend, and written to the event log with the whole prompt and the whole answer. A
  backend is a module with the behaviour `Skein.Runtime.Llm.Backend`, or such a module with
  its configuration as `{module, config}`. `skein.toml` chooses one. Without it,
  `Skein.Runtime.Llm.TestBackend` answers.

  An error reaches the program in the form of its `LlmError` enum (spec §6.4), such as
  `{:rate_limit, 1000}`. Backends return a `Skein.Runtime.Llm.Error`, and
  `Skein.Runtime.Llm.Error.to_abi/1` converts it.
  """

  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Llm.Error
  alias Skein.Runtime.Llm.Response
  alias Skein.Runtime.Replay
  alias Skein.Runtime.TestPolicy
  alias Skein.Runtime.Trace

  @default_truncate_length 200

  # `List[Float]`, which is what `llm.embed` returns
  @embedding %{"type" => "array", "items" => %{"type" => "number"}}

  @doc """
  Asks the model, and returns the text of its answer.
  """
  @spec chat(String.t(), String.t(), any(), [map()]) ::
          {:ok, String.t()} | {:error, Error.abi()}
  def chat(model, system, input, capabilities)
      when is_binary(model) and is_binary(system) and is_list(capabilities) do
    backend = resolve_backend(model)
    span = Map.merge(%{kind: :llm, method: :chat, model: model}, backend_span_meta(backend))

    with_enriched_span(span, asked(system, input), fn ->
      case check_model_capability(model, capabilities) do
        :ok ->
          call_chat(backend, model, system, input)

        {:error, reason} ->
          {:not_sent, Error.capability_error(reason)}
      end
    end)
    |> Error.to_abi_result()
  end

  @doc """
  Asks the model for JSON that fits `schema`, and returns it as a value of the program.

  An answer that is not JSON is a `ParseFailed`, and one that does not fit the schema an
  `InvalidSchema`.
  """
  @spec json(String.t(), String.t(), any(), map(), [map()]) ::
          {:ok, map()} | {:error, Error.abi()}
  def json(model, system, input, schema, capabilities)
      when is_binary(model) and is_binary(system) and is_map(schema) and is_list(capabilities) do
    backend = resolve_backend(model)
    span = Map.merge(%{kind: :llm, method: :json, model: model}, backend_span_meta(backend))

    with_enriched_span(span, asked(system, input), fn ->
      case check_model_capability(model, capabilities) do
        :ok ->
          with {:ok, answer} <- call_json(backend, model, system, input, schema),
               do: decode_answer(answer, schema)

        {:error, reason} ->
          {:not_sent, Error.capability_error(reason)}
      end
    end)
    |> Error.to_abi_result()
  end

  @doc """
  Asks the model, calls `on_chunk` with each piece of the answer, and returns the whole
  text. The pieces come when the answer is complete, not while the model writes.
  """
  @spec stream(String.t(), String.t(), any(), function(), [map()]) ::
          {:ok, String.t()} | {:error, Error.abi()}
  def stream(model, system, input, on_chunk, capabilities)
      when is_binary(model) and is_binary(system) and is_function(on_chunk, 1) and
             is_list(capabilities) do
    backend = resolve_backend(model)
    span = Map.merge(%{kind: :llm, method: :stream, model: model}, backend_span_meta(backend))

    answer =
      with_enriched_span(span, asked(system, input), fn ->
        case check_model_capability(model, capabilities) do
          :ok ->
            with {:ok, chunks} <- call_stream(backend, model, system, input),
                 do: {:ok, chunks, :chunks}

          {:error, reason} ->
            {:not_sent, Error.capability_error(reason)}
        end
      end)

    # The event of this call is written by now. `on_chunk` can make calls of its own, and a
    # golden test needs the events in the order of the calls.
    with {:ok, chunks} <- answer do
      Enum.each(chunks, on_chunk)
      {:ok, Enum.join(chunks)}
    end
    |> Error.to_abi_result()
  end

  @doc """
  Returns the embedding of a text, as a list of numbers. How many depends on the model. An
  answer that is something else is an `InvalidSchema`.
  """
  @spec embed(String.t(), String.t(), [map()]) ::
          {:ok, [float()]} | {:error, Error.abi()}
  def embed(model, input, capabilities)
      when is_binary(model) and is_binary(input) and is_list(capabilities) do
    backend = resolve_embed_backend(model)
    span = Map.merge(%{kind: :llm, method: :embed, model: model}, backend_span_meta(backend))

    with_enriched_span(span, %{input: input}, fn ->
      case check_model_capability(model, capabilities) do
        :ok ->
          with {:ok, answer} <- call_embed(backend, model, input),
               do: decode_answer(answer, @embedding)

        {:error, reason} ->
          {:not_sent, Error.capability_error(reason)}
      end
    end)
    |> Error.to_abi_result()
  end

  @doc """
  Chooses the backend for all calls from now on: a module, or `{module, config}`.
  """
  @spec set_backend(module() | {module(), any()}) :: :ok
  def set_backend(backend) when is_atom(backend) do
    :persistent_term.put(:skein_llm_backend, backend)
    :ok
  end

  def set_backend({module, _config} = backend) when is_atom(module) do
    :persistent_term.put(:skein_llm_backend, backend)
    :ok
  end

  @doc """
  Returns the backend that answers calls.
  """
  @spec get_backend() :: module() | {module(), any()}
  def get_backend do
    try do
      :persistent_term.get(:skein_llm_backend)
    rescue
      ArgumentError ->
        Application.get_env(:skein_runtime, :llm_backend, Skein.Runtime.Llm.TestBackend)
    end
  end

  @doc """
  The text that a model is sent for `input`. Anything but a string goes as JSON.
  """
  @spec input_text(any()) :: String.t()
  def input_text(input) when is_binary(input), do: input
  def input_text(input), do: input |> JsonSchema.encode() |> Jason.encode!()

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  # The stand-in of a scenario answers first, then the recording of a golden test, and
  # then the backend. In a test, a backend that reaches a real model needs
  # `--allow-live model`.
  defp resolve_backend(model) do
    cond do
      # Also when only other models have a stand-in: the backend then refuses the
      # call, after the program's own permission check.
      CapabilityStack.resolve("model", model) != :no_provider ->
        Skein.Runtime.Llm.ProviderBackend

      Replay.active?() ->
        Skein.Runtime.Llm.ReplayBackend

      true ->
        enforce_live_policy(get_backend(), model)
    end
  end

  # A scenario cannot stand in for `llm.embed`: the `LlmResponse` of its `implement` block
  # has text, and an embedding is numbers.
  defp resolve_embed_backend(model) do
    cond do
      Replay.active?() ->
        Skein.Runtime.Llm.ReplayBackend

      true ->
        enforce_live_policy(get_backend(), model)
    end
  end

  # Backends that never use the network.
  @offline_backends [
    Skein.Runtime.Llm.TestBackend,
    Skein.Runtime.Llm.StreamingTestBackend,
    Skein.Runtime.Llm.ReplayBackend,
    Skein.Runtime.Llm.ProviderBackend
  ]

  defp enforce_live_policy(backend, model) do
    if live_backend?(backend) and TestPolicy.block_live?("model", model) do
      raise LiveEffectError.new("model", model)
    end

    backend
  end

  defp live_backend?({module, _config}), do: live_backend?(module)
  defp live_backend?(module) when is_atom(module), do: module not in @offline_backends

  # The event says which backend answered, so that nobody has to guess if tokens were spent.
  defp backend_span_meta({module, config}) do
    meta = %{backend: backend_name(module)}

    case config do
      %{base_url: base_url} when is_binary(base_url) -> Map.put(meta, :base_url, base_url)
      _ -> meta
    end
  end

  defp backend_span_meta(module) when is_atom(module) do
    %{backend: backend_name(module)}
  end

  defp backend_name(module), do: module |> Module.split() |> List.last()

  defp call_chat({module, config}, model, system, input) do
    module.chat(model, system, input, config)
  end

  defp call_chat(module, model, system, input) when is_atom(module) do
    module.chat(model, system, input)
  end

  defp call_json(backend, model, system, input, schema) do
    schema = JsonSchema.standard(schema)

    case backend do
      {module, config} -> module.json(model, system, input, schema, config)
      module -> module.json(model, system, input, schema)
    end
  end

  defp call_stream({module, config}, model, system, input) do
    module.stream(model, system, input, config)
  end

  defp call_stream(module, model, system, input) when is_atom(module) do
    module.stream(model, system, input)
  end

  defp call_embed({module, config}, model, input) do
    module.embed(model, input, config)
  end

  defp call_embed(module, model, input) when is_atom(module) do
    module.embed(model, input)
  end

  defp check_model_capability(model, capabilities) do
    model_caps =
      Enum.filter(capabilities, fn cap ->
        cap.kind == "model"
      end)

    case model_caps do
      [] ->
        {:error, "Model capability 'model(...)' not declared. LLM calls blocked."}

      caps ->
        # The capability has a provider and a model, or only a model.
        match =
          Enum.any?(caps, fn cap ->
            case cap.params do
              [] -> true
              [single] -> single == model
              [_provider, declared_model | _] -> declared_model == model
            end
          end)

        if match do
          :ok
        else
          declared =
            caps
            |> Enum.map(fn cap -> Enum.join(cap.params, "/") end)
            |> Enum.join(", ")

          {:error, "Model '#{model}' not declared in capabilities. Declared models: #{declared}"}
        end
    end
  end

  # An answer that does not fit the type is recorded too: a golden test reads it again,
  # by the type that the program has then.
  defp decode_answer(answer, schema) do
    with {:ok, parsed} <- parse_answer(answer),
         {:ok, decoded} <- decode_by_schema(parsed, schema) do
      {:ok, decoded, if(is_struct(answer, Response), do: answer, else: {:json, parsed})}
    else
      {:error, error} -> {:error, error, answer}
    end
  end

  defp parse_answer(%Response{text: text}), do: parse_json_response(text)
  defp parse_answer(text) when is_binary(text), do: parse_json_response(text)
  defp parse_answer(parsed), do: {:ok, parsed}

  defp parse_json_response(raw_text) do
    case Jason.decode(raw_text) do
      {:ok, parsed} ->
        {:ok, parsed}

      {:error, %Jason.DecodeError{} = decode_error} ->
        # Models often put the JSON in a sentence or in a code fence.
        case extract_json_candidate(raw_text) do
          {:ok, candidate} ->
            case Jason.decode(candidate) do
              {:ok, parsed} ->
                {:ok, parsed}

              {:error, _} ->
                {:error, Error.parse_failed(raw_text, "JSON", Exception.message(decode_error))}
            end

          :error ->
            {:error, Error.parse_failed(raw_text, "JSON", Exception.message(decode_error))}
        end
    end
  end

  # What is in the first code fence, or else from the first opening bracket to the last
  # closing one of its kind.
  defp extract_json_candidate(raw_text) do
    fenced =
      Regex.run(~r/```(?:json)?\s*(.*?)```/s, raw_text, capture: :all_but_first)

    cond do
      is_list(fenced) and fenced != [] ->
        {:ok, fenced |> hd() |> String.trim()}

      true ->
        bracket_span(raw_text)
    end
  end

  defp bracket_span(text) do
    # An object or an array, whichever starts first.
    [slice_between(text, "{", "}"), slice_between(text, "[", "]")]
    |> Enum.flat_map(fn
      {:ok, {offset, span}} -> [{offset, span}]
      :error -> []
    end)
    |> Enum.min_by(fn {offset, _span} -> offset end, fn -> nil end)
    |> case do
      nil -> :error
      {_offset, span} -> {:ok, span}
    end
  end

  defp slice_between(text, open, close) do
    with [{start, _} | _] <- :binary.matches(text, open),
         matches when matches != [] <- :binary.matches(text, close),
         {last, _} <- List.last(matches),
         true <- last > start do
      {:ok, {start, binary_part(text, start, last - start + 1)}}
    else
      _ -> :error
    end
  end

  defp decode_by_schema(parsed, schema) do
    case JsonSchema.decode(parsed, schema) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, violations} -> {:error, Error.invalid_schema(violations)}
    end
  end

  # -- What the event says ---------------------------------------------------

  # What the model is sent, whole: a golden test compares it.
  defp asked(system, input) do
    %{
      system: system,
      input: input_text(input),
      input_type: if(is_binary(input), do: :text, else: :structured)
    }
  end

  defp with_enriched_span(metadata, asked, fun) do
    truncate = @default_truncate_length
    span_meta = Map.merge(metadata, asked)

    start = System.monotonic_time(:microsecond)

    try do
      result = fun.()
      duration = System.monotonic_time(:microsecond) - start

      {outcome, caller_result, response_meta} = extract_result_meta(result, truncate)

      span =
        span_meta
        |> Map.merge(response_meta)
        |> Map.merge(%{duration_us: duration, outcome: outcome})

      Trace.record_span(span)
      caller_result
    rescue
      exception ->
        duration = System.monotonic_time(:microsecond) - start

        span =
          Map.merge(span_meta, %{
            duration_us: duration,
            outcome: :error,
            error: Trace.crash_text(exception, __STACKTRACE__)
          })

        Trace.record_span(span)
        reraise exception, __STACKTRACE__
    end
  end

  # Returns the outcome, the result of the call without what only the event needs, and the
  # fields of the event. `:output` is short, for people. `:response` is whole, for a golden
  # test.
  defp extract_result_meta({:ok, %Response{} = resp}, truncate) do
    meta = %{
      output: Response.truncate(resp.text, truncate),
      response: resp.text,
      actual_model: resp.model,
      stop_reason: resp.stop_reason
    }

    meta =
      if resp.usage do
        Map.put(meta, :usage, %{
          input_tokens: resp.usage.input_tokens,
          output_tokens: resp.usage.output_tokens
        })
      else
        meta
      end

    {:ok, {:ok, resp.text}, meta}
  end

  # The decoded value of a json call, and the JSON it came from. The trace
  # keeps the JSON. A replay takes a string for the text of a response, so a
  # response that is just a string is kept as text, with its quotes.
  defp extract_result_meta({:ok, decoded, {:json, json}}, _truncate) do
    response = if is_binary(json), do: Jason.encode!(json), else: json
    {:ok, {:ok, decoded}, %{response: response}}
  end

  # The pieces of a streamed answer, as the program gets them.
  defp extract_result_meta({:ok, chunks, :chunks}, truncate) do
    text = Enum.join(chunks)
    {:ok, {:ok, chunks}, %{output: Response.truncate(text, truncate), response: chunks}}
  end

  defp extract_result_meta({:ok, parsed, %Response{} = resp}, truncate) do
    meta = %{
      output: Response.truncate(resp.text || inspect(parsed), truncate),
      response: resp.text || parsed,
      actual_model: resp.model,
      stop_reason: resp.stop_reason
    }

    meta =
      if resp.usage do
        Map.put(meta, :usage, %{
          input_tokens: resp.usage.input_tokens,
          output_tokens: resp.usage.output_tokens
        })
      else
        meta
      end

    {:ok, {:ok, parsed}, meta}
  end

  defp extract_result_meta({:ok, text} = result, truncate) when is_binary(text) do
    {:ok, result, %{output: Response.truncate(text, truncate), response: text}}
  end

  defp extract_result_meta({:ok, value} = result, _truncate) do
    {:ok, result, %{response: value}}
  end

  defp extract_result_meta({:error, error}, _truncate) do
    {:error, {:error, error}, %{error: error_json(error)}}
  end

  # An answer that could not be read.
  defp extract_result_meta({:error, error, answer}, truncate) do
    {:ok, _answer, meta} = extract_result_meta({:ok, answer}, truncate)
    {:error, {:error, error}, Map.put(meta, :error, error_json(error))}
  end

  # The check that refused the call refuses it again in a golden test.
  defp extract_result_meta({:not_sent, error}, _truncate) do
    {:error, {:error, error}, %{error: error_json(error), not_sent: true}}
  end

  defp error_json(error),
    do: error |> Error.to_abi() |> JsonSchema.encode_for_log(JsonSchema.effect_error("LlmError"))
end

defmodule Skein.Runtime.Llm.Error do
  @moduledoc """
  What a backend returns when a call fails. There is one kind for each variant of the
  `LlmError` enum of Skein (spec §6.4). The kind of `Denied` is `:capability_error`.
  """

  defstruct [:kind, :detail]

  @type kind ::
          :parse_failed
          | :refused
          | :rate_limit
          | :timeout
          | :content_filtered
          | :invalid_schema
          | :provider_error
          | :capability_error

  @type t :: %__MODULE__{
          kind: kind(),
          detail: map()
        }

  @spec parse_failed(String.t(), String.t(), String.t()) :: t()
  def parse_failed(raw, expected_type, parse_error) do
    %__MODULE__{
      kind: :parse_failed,
      detail: %{raw: raw, expected_type: expected_type, parse_error: parse_error}
    }
  end

  @spec refused(String.t()) :: t()
  def refused(reason) do
    %__MODULE__{kind: :refused, detail: %{reason: reason}}
  end

  @spec rate_limit(non_neg_integer()) :: t()
  def rate_limit(retry_after_ms) do
    %__MODULE__{kind: :rate_limit, detail: %{retry_after_ms: retry_after_ms}}
  end

  @spec timeout(non_neg_integer()) :: t()
  def timeout(elapsed_ms) do
    %__MODULE__{kind: :timeout, detail: %{elapsed_ms: elapsed_ms}}
  end

  @spec content_filtered(String.t()) :: t()
  def content_filtered(filter) do
    %__MODULE__{kind: :content_filtered, detail: %{filter: filter}}
  end

  @spec invalid_schema([String.t()]) :: t()
  def invalid_schema(violations) do
    %__MODULE__{kind: :invalid_schema, detail: %{violations: violations}}
  end

  @spec provider_error(String.t(), String.t()) :: t()
  def provider_error(code, message) do
    %__MODULE__{kind: :provider_error, detail: %{code: code, message: message}}
  end

  # A redirect is never followed: the server that it names was not configured, and it
  # would get the prompt and the key.
  @doc false
  @spec redirected(300..399) :: t()
  def redirected(status) do
    provider_error(
      "#{status}",
      "The model server answered with a redirect. Skein does not follow it, because the " <>
        "prompt and the API key would go to an address that you did not configure. " <>
        "Set the final address in the configuration"
    )
  end

  @spec capability_error(String.t()) :: t()
  def capability_error(reason) do
    %__MODULE__{kind: :capability_error, detail: %{reason: reason}}
  end

  @typedoc """
  The error as a Skein program sees it. The pattern `Err(LlmError.RateLimit(ms))` compiles
  to `{:error, {:rate_limit, ms}}`, for example. `Skein.EffectABI.error_enums/0` has the list.
  """
  @type abi ::
          {:parse_failed, String.t(), String.t(), String.t()}
          | {:refused, String.t()}
          | {:rate_limit, integer()}
          | {:timeout, integer()}
          | {:content_filtered, String.t()}
          | {:invalid_schema, [String.t()]}
          | {:provider_error, String.t(), String.t()}
          | {:denied, String.t()}

  @doc """
  Converts the error to the form that a program sees. The stand-in of a scenario returns
  one in that form already, and it stays as it is.
  """
  @spec to_abi(t() | abi()) :: abi()
  def to_abi(%__MODULE__{kind: :parse_failed, detail: d}) do
    {:parse_failed, d.raw, d.expected_type, d.parse_error}
  end

  def to_abi(%__MODULE__{kind: :refused, detail: d}), do: {:refused, d.reason}
  def to_abi(%__MODULE__{kind: :rate_limit, detail: d}), do: {:rate_limit, d.retry_after_ms}
  def to_abi(%__MODULE__{kind: :timeout, detail: d}), do: {:timeout, d.elapsed_ms}
  def to_abi(%__MODULE__{kind: :content_filtered, detail: d}), do: {:content_filtered, d.filter}
  def to_abi(%__MODULE__{kind: :invalid_schema, detail: d}), do: {:invalid_schema, d.violations}

  def to_abi(%__MODULE__{kind: :provider_error, detail: d}) do
    {:provider_error, d.code, d.message}
  end

  def to_abi(%__MODULE__{kind: :capability_error, detail: d}), do: {:denied, d.reason}
  def to_abi(already_abi), do: already_abi

  @doc "Applies `to_abi/1` to the error of a result. An `:ok` stays as it is."
  @spec to_abi_result({:ok, any()} | {:error, t() | abi()}) :: {:ok, any()} | {:error, abi()}
  def to_abi_result({:error, error}), do: {:error, to_abi(error)}
  def to_abi_result(other), do: other
end

defmodule Skein.Runtime.Llm.Backend do
  @moduledoc """
  What a module needs to answer the model calls of a program.
  """

  @callback chat(model :: String.t(), system :: String.t(), input :: any()) ::
              {:ok, String.t()} | {:error, Skein.Runtime.Llm.Error.t()}

  @callback json(model :: String.t(), system :: String.t(), input :: any(), schema :: map()) ::
              {:ok, String.t() | map()} | {:error, Skein.Runtime.Llm.Error.t()}

  @callback stream(model :: String.t(), system :: String.t(), input :: any()) ::
              {:ok, [String.t()]} | {:error, Skein.Runtime.Llm.Error.t()}

  @callback embed(model :: String.t(), input :: String.t()) ::
              {:ok, [number()]} | {:error, Skein.Runtime.Llm.Error.t()}

  @optional_callbacks [stream: 3, embed: 2]
end

defmodule Skein.Runtime.Llm.TestBackend do
  @moduledoc """
  Answers without a model: always the same text, or JSON, for the same call.
  """

  @behaviour Skein.Runtime.Llm.Backend

  @impl true
  def chat(_model, _system, input) do
    {:ok, "Test response for: #{inspect(input)}"}
  end

  @impl true
  def json(_model, _system, _input, schema) do
    case Skein.Runtime.Llm.TestData.synthesize(schema) do
      %{} = object -> {:ok, object}
      # A bare string would be taken for the text of a response.
      value -> {:ok, Jason.encode!(value)}
    end
  end

  @impl true
  def stream(_model, _system, input) do
    text = "Test response for: #{inspect(input)}"
    {:ok, chunk_text(text)}
  end

  defp chunk_text(text) do
    text
    |> String.codepoints()
    |> Enum.chunk_every(8)
    |> Enum.map(&Enum.join/1)
  end

  @impl true
  def embed(_model, input) do
    # Eight numbers between -1 and 1 that depend only on the input.
    hash = :erlang.phash2(input, 1_000_000)

    vector =
      for i <- 0..7 do
        :erlang.phash2({hash, i}, 2_000_001) / 1_000_000 - 1.0
      end

    {:ok, vector}
  end
end

defmodule Skein.Runtime.Llm.StreamingTestBackend do
  @moduledoc """
  Answers a stream always with the same pieces, for the tests of the runtime.
  """

  @behaviour Skein.Runtime.Llm.Backend

  @impl true
  def chat(_model, _system, input) do
    {:ok, "Test response for: #{inspect(input)}"}
  end

  @impl true
  def json(_model, _system, _input, _schema) do
    {:ok, %{"action" => "approve", "amount" => 100, "reason" => "Test decision"}}
  end

  @impl true
  def stream(_model, _system, _input) do
    {:ok, ["Hello, ", "world!"]}
  end
end

defmodule Skein.Runtime.Llm.TestData do
  @moduledoc """
  Makes a value that fits a JSON Schema, so that `llm.json[T]` with
  `Skein.Runtime.Llm.TestBackend` returns a `T`. It is parsed JSON: the keys are strings.
  """

  @spec synthesize(map()) :: term()
  # `llm.json` without a type still needs an object.
  def synthesize(schema) when map_size(schema) == 0, do: %{}

  # Where a type contains itself, stop: take a variant that does not recurse,
  # leave the field out, or leave the list empty.
  def synthesize(%{"oneOf" => branches}),
    do: branches |> Enum.find(hd(branches), &(not recursive?(&1))) |> synthesize()

  def synthesize(%{"anyOf" => [schema, %{"type" => "null"}]}),
    do: if(recursive?(schema), do: nil, else: synthesize(schema))

  def synthesize(%{"const" => value}), do: value
  def synthesize(%{"enum" => [first | _]}), do: first

  def synthesize(%{"type" => "object", "properties" => properties} = schema) do
    required = Map.get(schema, "required", [])

    for {name, sub_schema} <- properties,
        name in required or not recursive?(sub_schema),
        into: %{},
        do: {name, synthesize(sub_schema)}
  end

  # A Map can be empty.
  def synthesize(%{"type" => "object"}), do: %{}

  def synthesize(%{"type" => "array", "items" => items}),
    do: if(recursive?(items), do: [], else: [synthesize(items)])

  def synthesize(%{"type" => "array"}), do: []

  def synthesize(%{"type" => "integer"} = schema), do: Map.get(schema, "minimum", 1)
  def synthesize(%{"type" => "number"} = schema), do: Map.get(schema, "minimum", 1) * 1.0
  def synthesize(%{"type" => "boolean"}), do: true

  def synthesize(%{"type" => "string", "format" => format}), do: string_for_format(format)
  def synthesize(%{"type" => "string"}), do: "test"

  def synthesize(_schema), do: "test"

  defp recursive?(%{"$ref" => _}), do: true
  defp recursive?(%{} = schema), do: schema |> Map.values() |> Enum.any?(&recursive?/1)
  defp recursive?(list) when is_list(list), do: Enum.any?(list, &recursive?/1)
  defp recursive?(_other), do: false

  defp string_for_format("duration"), do: "PT1S"
  defp string_for_format("uuid"), do: "00000000-0000-0000-0000-000000000000"
  defp string_for_format("date-time"), do: "2026-01-01T00:00:00Z"
  defp string_for_format("email"), do: "test@example.com"
  defp string_for_format("uri"), do: "https://example.com"
  defp string_for_format(_), do: "test"
end
