defmodule Skein.Runtime.Tool do
  @moduledoc """
  Runtime dispatcher for compiled Skein tool calls.

  Provides `call/3` for executing registered tools, `list/1` for listing
  available tools, and `schema/2` for retrieving a tool's input/output schema.

  Called by compiled Skein code when `tool.call(...)`, `tool.list()`, or
  `tool.schema(...)` effect calls are encountered.

  Every operation is:
  1. Checked against the module's declared `tool.use` capabilities
  2. Traced with tool name, timing, and outcome metadata
  3. Returns `{:ok, result}` or `{:error, %Tool.Error{}}`

  Tools are registered at module load time from compiled Skein `tool` declarations.
  The registry is an ETS table keyed by tool name.
  """

  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.Replay
  alias Skein.Runtime.Run
  alias Skein.Runtime.Tool.Error
  alias Skein.Runtime.Trace

  @registry_table :skein_tool_registry

  @doc """
  Starts the tool registry. Called during application startup.
  """
  @spec init() :: :ok
  def init do
    Skein.Runtime.EtsTables.ensure_table(@registry_table, [:named_table, :public, :set])
  end

  @doc """
  Registers a tool with its schema and implementation function.

  The `impl` function receives an input map and must return
  `{:ok, result_map}` or `{:error, reason}`.
  """
  @spec register(String.t(), map(), (map() -> {:ok, map()} | {:error, any()})) :: :ok
  def register(name, schema, impl)
      when is_binary(name) and is_map(schema) and is_function(impl, 1) do
    init()
    :ets.insert(@registry_table, {name, schema, impl})
    :ok
  end

  @doc """
  Registers every tool declared by a compiled Skein module.

  Scans the module's `__tools__/0` metadata (emitted by the code
  generator for each `tool` declaration) and registers each tool under
  its declared name. Tools with an `implement` block dispatch to the
  module's compiled `__tool_impl_N__/1` entry point; tools without one
  are registered with a stub that returns an execution error, so
  `tool.list()` and `tool.schema(...)` still see them.

  Registration is idempotent: the registry is keyed by tool name, so
  reloading a module simply overwrites its previous entries.

  Modules with no `__tools__/0` function are a no-op.
  """
  @spec register_module(module()) :: :ok
  def register_module(mod) when is_atom(mod) do
    if function_exported?(mod, :__tools__, 0) do
      Enum.each(mod.__tools__(), &register_declared_tool(mod, &1))
    end

    :ok
  end

  defp register_declared_tool(mod, %{name: name} = tool_meta) do
    impl_fn = Map.get(tool_meta, :impl)

    impl =
      if impl_fn do
        # The input has been checked by now. An implement block reads its fields
        # in program form, and the caller may have sent JSON.
        fn input ->
          {:ok, input} = JsonSchema.conform(input, Map.get(tool_meta, :input_schema, %{}))

          case apply(mod, impl_fn, [input]) do
            {:ok, _} = ok -> ok
            {:error, _} = error -> error
            bare -> {:ok, bare}
          end
        end
      else
        fn _input ->
          {:error, "Tool '#{name}' declares no implement block"}
        end
      end

    register(name, Map.delete(tool_meta, :impl), impl)
  end

  @doc """
  Calls a registered tool by name with the given input.

  Returns `{:ok, result_map}` or `{:error, <ToolError ABI tuple>}` — the
  frozen matchable form (C2/#297), e.g. `{:validation_error, tool, violations}`.

  Requires `tool.use` capability in the capabilities list.
  """
  @spec call(String.t(), any(), [map()]) :: {:ok, any()} | {:error, Error.abi()}
  def call(name, input, capabilities)
      when is_binary(name) and is_list(capabilities) do
    call = %{method: :call, name: name, input: JsonSchema.encode_for_log(input)}

    Trace.with_recorded_span(Map.put(call, :kind, :tool), fn ->
      case check_tool_capability(capabilities, name) do
        :ok ->
          # Push the scenario capability envelope for this tool (if any) so the
          # tool's effects resolve against its `implement` providers (#282). In
          # production no envelope is registered, so this is a transparent no-op.
          CapabilityStack.with_tool_envelope(name, fn -> dispatch_call(call, input) end)

        # `not_sent` tells replay that there is no recorded answer to serve.
        {:error, reason} ->
          {{:error, Error.capability_error(reason)}, %{not_sent: true}}
      end
    end)
    |> Error.to_abi_result()
  end

  # A golden test gives the recorded result, and the implementation does not run. That
  # is why the events of an implementation are marked. Live results are recorded
  # on the span, in JSON form, so the trace is replayable. A recorded result
  # is read back through the output schema, like a live one.
  defp dispatch_call(%{name: name} = call, input) do
    case Replay.next_response(:tool, call) do
      :no_replay ->
        case Run.in_tool(name, fn -> execute_tool(name, input) end) do
          {:ok, result} = ok ->
            {ok, %{response: JsonSchema.encode_for_log(result, output_schema(name))}}

          {:error, error} = failed ->
            schema = JsonSchema.effect_error("ToolError")
            {failed, %{error: error |> Error.to_abi() |> JsonSchema.encode_for_log(schema)}}
        end

      {:ok, {:ok, recorded}} ->
        {conform_output(name, recorded, output_schema(name)), %{replayed: true}}

      {:ok, {:error, _recorded} = failed} ->
        {failed, %{replayed: true}}
    end
  end

  @doc """
  Lists all registered tools.

  Returns `{:ok, [%{name: String.t(), schema: map()}]}`.

  Requires `tool.use` capability.
  """
  @spec list([map()]) :: {:ok, [map()]} | {:error, Error.abi()}
  def list(capabilities) when is_list(capabilities) do
    Trace.with_span(%{kind: :tool, method: :list, name: "*"}, fn ->
      case check_tool_capability(capabilities) do
        :ok ->
          init()

          tools =
            :ets.tab2list(@registry_table)
            |> Enum.map(fn {name, schema, _impl} ->
              %{name: name, schema: schema}
            end)

          {:ok, tools}

        {:error, reason} ->
          {:error, Error.capability_error(reason)}
      end
    end)
    |> Error.to_abi_result()
  end

  @doc """
  Returns the schema for a registered tool.

  Returns `{:ok, schema_map}` or `{:error, <ToolError ABI tuple>}` (C2/#297).

  Requires `tool.use` capability.
  """
  @spec schema(String.t(), [map()]) :: {:ok, map()} | {:error, Error.abi()}
  def schema(name, capabilities) when is_binary(name) and is_list(capabilities) do
    Trace.with_span(%{kind: :tool, method: :schema, name: name}, fn ->
      case check_tool_capability(capabilities, name) do
        :ok ->
          init()

          case :ets.lookup(@registry_table, name) do
            [{^name, schema, _impl}] ->
              {:ok, schema}

            [] ->
              {:error, Error.not_found(name)}
          end

        {:error, reason} ->
          {:error, Error.capability_error(reason)}
      end
    end)
    |> Error.to_abi_result()
  end

  @doc """
  Clears all registered tools. Used in testing.
  """
  @spec clear_registry() :: :ok
  def clear_registry do
    init()
    :ets.delete_all_objects(@registry_table)
    :ok
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp check_tool_capability(capabilities, tool_name \\ nil) do
    tool_caps =
      Enum.filter(capabilities, fn cap ->
        cap.kind == "tool.use"
      end)

    case tool_caps do
      [] ->
        {:error, "Capability 'tool.use(...)' not declared. Tool calls blocked."}

      caps when tool_name != nil ->
        # Check if the specific tool name is declared
        match =
          Enum.any?(caps, fn cap ->
            case cap.params do
              [] -> true
              params -> tool_name in params
            end
          end)

        if match do
          :ok
        else
          declared =
            caps
            |> Enum.flat_map(fn cap -> cap.params end)
            |> Enum.join(", ")

          {:error,
           "Tool '#{tool_name}' not declared in tool.use capabilities. Declared tools: #{declared}"}
        end

      _caps ->
        :ok
    end
  end

  defp execute_tool(name, input) do
    init()

    case :ets.lookup(@registry_table, name) do
      [{^name, schema, impl}] ->
        case validate_input(name, input, schema) do
          :ok ->
            case impl.(input) do
              {:ok, result} ->
                conform_output(name, result, declared_output(schema))

              {:error, reason} when is_binary(reason) ->
                {:error, Error.execution_error(name, reason)}

              {:error, reason} ->
                {:error, Error.execution_error(name, inspect(reason))}
            end

          {:error, _} = error ->
            error
        end

      [] ->
        {:error, Error.not_found(name)}
    end
  end

  # C3/#298: tool OUTPUT is now VALIDATED against the declared output
  # schema (it was only coerced before) — a tool implementation returning
  # a shape that violates its own declaration is a validation error naming
  # the violations, not silent nonsense at the caller. Tools registered
  # without an output schema (hand-registered test doubles) pass through.
  defp conform_output(name, result, schema) when is_map(result) do
    case JsonSchema.conform(result, schema) do
      {:ok, result} ->
        {:ok, result}

      {:error, violations} ->
        {:error, Error.validation_error(name, Enum.map(violations, &"output: #{&1}"))}
    end
  end

  defp conform_output(_name, result, _schema), do: {:ok, result}

  @doc """
  The schema of what a registered tool returns. Empty, which allows anything, if
  the tool declares none or is not registered.
  """
  @spec output_schema(String.t()) :: map()
  def output_schema(name) do
    init()

    case :ets.lookup(@registry_table, name) do
      [{^name, schema, _impl}] -> declared_output(schema)
      [] -> %{}
    end
  end

  defp declared_output(%{output_schema: %{"type" => "object"} = out}), do: out
  defp declared_output(%{"output_schema" => %{"type" => "object"} = out}), do: out
  defp declared_output(_), do: %{}

  @doc """
  Validates tool input against the tool's declared input schema.

  Supports two schema formats:
  - Simple: `%{input: %{field_name => type_atom}}` where type_atom is `:int`, `:string`, `:float`, `:bool`
  - JSON Schema: `%{"type" => "object", "properties" => %{...}, "required" => [...]}`

  Returns `:ok` or `{:error, %Tool.Error{kind: :validation_error}}`.
  """
  @spec validate_input(String.t(), any(), map()) :: :ok | {:error, Error.t()}
  def validate_input(name, input, schema) do
    # Determine which schema format we have
    input_spec = get_input_spec(schema)

    case input_spec do
      nil ->
        # No input schema declared — skip validation
        :ok

      spec when spec == %{} ->
        :ok

      spec ->
        violations = check_fields(input, spec)

        case violations do
          [] -> :ok
          vs -> {:error, Error.validation_error(name, vs)}
        end
    end
  end

  defp get_input_spec(%{input: spec}) when is_map(spec) and map_size(spec) > 0, do: spec

  defp get_input_spec(%{"input_schema" => %{"properties" => _} = schema}),
    do: {:json_schema, schema}

  defp get_input_spec(%{input_schema: %{"properties" => _} = schema}), do: {:json_schema, schema}
  defp get_input_spec(_), do: nil

  defp check_fields(input, {:json_schema, schema}) when not is_map(input) do
    case Map.get(schema, "required", []) do
      [] -> []
      _required -> ["input expected an object, got #{inspect(input)}"]
    end
  end

  # C3/#298: JSON-Schema-format tool inputs validate through the one shared
  # recursive engine — nested shapes, formats, uniqueItems and constraints
  # included — instead of the former shallow field walk. Missing-field
  # messages keep the historical wording.
  defp check_fields(input, {:json_schema, schema}) do
    case JsonSchema.validate(input, schema) do
      :ok ->
        []

      {:error, violations} ->
        Enum.map(violations, fn violation ->
          case Regex.run(~r/\Arequired field '([^']+)' is missing\z/, violation) do
            [_, field] -> "missing required field '#{field}'"
            nil -> violation
          end
        end)
    end
  end

  defp check_fields(input, spec) when is_map(spec) and is_map(input) do
    Enum.flat_map(spec, fn {field_name, expected_type} ->
      case map_get_flex(input, field_name) do
        :missing -> []
        {:found, v} -> check_type(field_name, v, expected_type)
      end
    end)
  end

  defp check_fields(_input, _spec), do: []

  # Flexible map access: tries both string and atom keys
  defp map_get_flex(map, key) when is_map(map) do
    cond do
      Map.has_key?(map, key) ->
        {:found, Map.get(map, key)}

      is_binary(key) ->
        atom_key = safe_to_atom(key)

        if atom_key && Map.has_key?(map, atom_key),
          do: {:found, Map.get(map, atom_key)},
          else: :missing

      is_atom(key) ->
        str_key = Atom.to_string(key)
        if Map.has_key?(map, str_key), do: {:found, Map.get(map, str_key)}, else: :missing

      true ->
        :missing
    end
  end

  defp safe_to_atom(str) when is_binary(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> nil
  end

  defp check_type(field, value, :int) when not is_integer(value),
    do: ["field '#{field}' expected Int, got #{inspect(value)}"]

  defp check_type(field, value, :string) when not is_binary(value),
    do: ["field '#{field}' expected String, got #{inspect(value)}"]

  defp check_type(field, value, :float) when not is_float(value) and not is_integer(value),
    do: ["field '#{field}' expected Float, got #{inspect(value)}"]

  defp check_type(field, value, :bool) when not is_boolean(value),
    do: ["field '#{field}' expected Bool, got #{inspect(value)}"]

  defp check_type(_field, _value, _type), do: []
end

defmodule Skein.Runtime.Tool.Error do
  @moduledoc """
  Structured error type for tool operations.

  Variants:
  - `:capability_error` — missing `tool.use` capability declaration
  - `:not_found` — tool name not registered
  - `:execution_error` — tool implementation returned an error
  - `:validation_error` — input didn't match tool's input schema
  """

  defstruct [:kind, :detail]

  @type kind :: :capability_error | :not_found | :execution_error | :validation_error

  @type t :: %__MODULE__{
          kind: kind(),
          detail: map()
        }

  @spec capability_error(String.t()) :: t()
  def capability_error(reason) do
    %__MODULE__{kind: :capability_error, detail: %{reason: reason}}
  end

  @spec not_found(String.t()) :: t()
  def not_found(name) do
    %__MODULE__{kind: :not_found, detail: %{name: name}}
  end

  @spec execution_error(String.t(), String.t()) :: t()
  def execution_error(tool_name, error) do
    %__MODULE__{kind: :execution_error, detail: %{tool: tool_name, error: error}}
  end

  @spec validation_error(String.t(), [String.t()]) :: t()
  def validation_error(tool_name, violations) do
    %__MODULE__{kind: :validation_error, detail: %{tool: tool_name, violations: violations}}
  end

  @typedoc """
  The frozen structured-error ABI form (C2/#297): the tuple a Skein
  `ToolError` variant pattern lowers to, so `Err(ToolError.NotFound(name))`
  really matches. See `Skein.EffectABI.error_enums/0` and spec §6.5.
  """
  @type abi ::
          {:not_found, String.t()}
          | {:validation_error, String.t(), [String.t()]}
          | {:execution_error, String.t(), String.t()}
          | {:denied, String.t()}

  @doc "Converts the internal error struct to its frozen ABI tuple (C2/#297)."
  @spec to_abi(t() | abi()) :: abi()
  def to_abi(%__MODULE__{kind: :not_found, detail: d}), do: {:not_found, d.name}

  def to_abi(%__MODULE__{kind: :validation_error, detail: d}) do
    {:validation_error, d.tool, d.violations}
  end

  def to_abi(%__MODULE__{kind: :execution_error, detail: d}) do
    {:execution_error, d.tool, to_string_error(d.error)}
  end

  def to_abi(%__MODULE__{kind: :capability_error, detail: d}), do: {:denied, d.reason}
  def to_abi(already_abi), do: already_abi

  @doc "Applies `to_abi/1` to the error side of a result; success passes through."
  @spec to_abi_result({:ok, any()} | {:error, t() | abi()}) :: {:ok, any()} | {:error, abi()}
  def to_abi_result({:error, error}), do: {:error, to_abi(error)}
  def to_abi_result(other), do: other

  # Tool implement bodies return arbitrary Err payloads; render non-string
  # reasons canonically so the ABI field stays a String.
  defp to_string_error(error) when is_binary(error), do: error
  defp to_string_error(error), do: inspect(error)
end
