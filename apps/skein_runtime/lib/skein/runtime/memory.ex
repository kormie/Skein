defmodule Skein.Runtime.Memory do
  @moduledoc """
  Runs `memory.put`, `memory.get`, `memory.delete` and `memory.list` of a Skein program.

  The values are in one ETS table, under `{namespace, key}`. They are gone when the VM
  stops. The namespace is the one that `capability memory.kv("...")` names: the program does
  not write it in the call, the compiler passes it. In an agent, the key also gets the name
  and the id of the agent, so that two agents never see each other's values.

  Names stay strings all the way. An atom for each would be a leak, because the VM never
  frees atoms.

  Every call is an event in the log. `put` and `delete` write a second one, `:state_change`,
  with the value.
  """

  alias Skein.Runtime.Trace
  alias Skein.Runtime.EventStore

  @table :skein_memory

  @doc """
  Stores a value under a key, and returns it.
  """
  @spec put(String.t(), String.t(), any(), [map()]) :: {:ok, any()} | {:error, String.t()}
  def put(namespace, key, value, capabilities),
    do: put(namespace, key, value, value, capabilities)

  @doc """
  Like `put/4`, with the JSON form of the value for the event log.

  Compiled code calls this one. The program reads back `value` itself. The log
  holds `json`, because events are written to disk and shown as JSON.
  """
  @spec put(String.t(), String.t(), any(), any(), [map()]) :: {:ok, any()} | {:error, String.t()}
  def put(namespace, key, value, json, capabilities)
      when is_binary(namespace) and is_binary(key) and is_list(capabilities) do
    Trace.with_span(%{kind: :memory, method: :put, namespace: namespace}, fn ->
      case check_memory_capability(namespace, capabilities) do
        :ok ->
          scoped = scope_key(key)
          ensure_table()
          :ets.insert(@table, {{namespace, scoped}, value})

          EventStore.append(%{
            kind: :state_change,
            namespace: namespace,
            operation: :put,
            key: scoped,
            value: json
          })

          {:ok, value}

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Returns the value under a key, or `{:error, :not_found}`, which is what the pattern
  `Err(NotFound)` compiles to.
  """
  @spec get(String.t(), String.t(), [map()]) :: {:ok, any()} | {:error, :not_found | String.t()}
  def get(namespace, key, capabilities)
      when is_binary(namespace) and is_binary(key) and is_list(capabilities) do
    Trace.with_span(%{kind: :memory, method: :get, namespace: namespace}, fn ->
      case check_memory_capability(namespace, capabilities) do
        :ok ->
          scoped = scope_key(key)
          ensure_table()

          case :ets.lookup(@table, {namespace, scoped}) do
            [{{^namespace, ^scoped}, value}] -> {:ok, value}
            [] -> {:error, :not_found}
          end

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Deletes a key, and returns it, also if it was not there.
  """
  @spec delete(String.t(), String.t(), [map()]) :: {:ok, String.t()} | {:error, String.t()}
  def delete(namespace, key, capabilities)
      when is_binary(namespace) and is_binary(key) and is_list(capabilities) do
    Trace.with_span(%{kind: :memory, method: :delete, namespace: namespace}, fn ->
      case check_memory_capability(namespace, capabilities) do
        :ok ->
          scoped = scope_key(key)
          ensure_table()
          :ets.delete(@table, {namespace, scoped})

          EventStore.append(%{
            kind: :state_change,
            namespace: namespace,
            operation: :delete,
            key: scoped
          })

          {:ok, key}

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Returns the keys that start with `prefix`. An agent gets only its own, without its name
  and id.
  """
  @spec list(String.t(), String.t(), [map()]) :: [String.t()] | {:error, String.t()}
  def list(namespace, prefix, capabilities)
      when is_binary(namespace) and is_binary(prefix) and is_list(capabilities) do
    Trace.with_span(%{kind: :memory, method: :list, namespace: namespace}, fn ->
      case check_memory_capability(namespace, capabilities) do
        :ok ->
          ensure_table()

          instance_prefix = agent_prefix()

          :ets.match(@table, {{namespace, :"$1"}, :_})
          |> Enum.map(fn [key] -> key end)
          |> Enum.filter(fn key ->
            in_scope =
              if instance_prefix, do: String.starts_with?(key, instance_prefix), else: true

            unscoped =
              if instance_prefix && in_scope,
                do: String.replace_prefix(key, instance_prefix, ""),
                else: key

            in_scope && (prefix == "" || prefix == "*" || String.starts_with?(unscoped, prefix))
          end)
          |> Enum.map(&unscope_key/1)

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Deletes everything in a namespace, for tests.
  """
  @spec clear(String.t()) :: :ok
  def clear(namespace) when is_binary(namespace) do
    ensure_table()
    :ets.match_delete(@table, {{namespace, :_}, :_})
    :ok
  end

  @doc """
  Deletes everything. The test runner does this before each test.
  """
  @spec clear_all() :: :ok
  def clear_all do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc """
  Works out from the event log what is in a namespace, as `%{key => value}`. The values are
  in JSON form, as they are in the log.

  Nothing in the runtime calls this. The log drops its oldest events, so after enough of
  them the result lacks the keys that were written long ago.
  """
  @spec rebuild_from_events(String.t()) :: %{String.t() => any()}
  def rebuild_from_events(namespace) when is_binary(namespace) do
    EventStore.query(kind: :state_change, namespace: namespace)
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn event, acc ->
      case event.operation do
        :put -> Map.put(acc, event.key, event.value)
        :delete -> Map.delete(acc, event.key)
      end
    end)
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp ensure_table do
    Skein.Runtime.EtsTables.ensure_table(
      @table,
      [:named_table, :set, :public, read_concurrency: true]
    )
  end

  defp scope_key(key) do
    case {Process.get(:skein_agent_name), Process.get(:skein_agent_instance_id)} do
      {name, id} when is_binary(name) and is_binary(id) ->
        "#{name}:#{id}:#{key}"

      _ ->
        key
    end
  end

  # The key as the program wrote it.
  defp unscope_key(scoped_key) do
    case {Process.get(:skein_agent_name), Process.get(:skein_agent_instance_id)} do
      {name, id} when is_binary(name) and is_binary(id) ->
        prefix = "#{name}:#{id}:"

        if String.starts_with?(scoped_key, prefix) do
          String.replace_prefix(scoped_key, prefix, "")
        else
          scoped_key
        end

      _ ->
        scoped_key
    end
  end

  # What the keys of the agent that is calling start with. `nil` outside an agent.
  defp agent_prefix do
    case {Process.get(:skein_agent_name), Process.get(:skein_agent_instance_id)} do
      {name, id} when is_binary(name) and is_binary(id) -> "#{name}:#{id}:"
      _ -> nil
    end
  end

  defp check_memory_capability(namespace, capabilities) do
    memory_caps =
      Enum.filter(capabilities, fn cap ->
        cap.kind == "memory.kv"
      end)

    case memory_caps do
      [] ->
        {:error,
         "Memory capability 'memory.kv(\"#{namespace}\")' not declared. " <>
           "Memory operations on '#{namespace}' blocked."}

      caps ->
        has_wildcard = Enum.any?(caps, fn cap -> cap.params == [] end)

        if has_wildcard do
          :ok
        else
          allowed_namespaces =
            caps
            |> Enum.flat_map(fn cap -> cap.params end)

          if namespace in allowed_namespaces do
            :ok
          else
            {:error,
             "Namespace '#{namespace}' not declared in memory.kv capabilities. " <>
               "Allowed namespaces: #{Enum.join(allowed_namespaces, ", ")}"}
          end
        end
    end
  end
end
