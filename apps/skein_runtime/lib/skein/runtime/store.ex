defmodule Skein.Runtime.Store do
  @moduledoc """
  Runs the `store.<table>.<method>` calls of a compiled program.

  Records live in memory, in one ETS table (`:skein_store`) with the key
  `{table_name, id}`. They are gone when the VM stops. One ETS table for all means that a
  table name is never made into an atom.

  Every operation checks the capability first, and leaves an event in the log.
  """

  alias Skein.Runtime.Trace

  @table :skein_store

  @doc """
  Retrieves a record by its primary key (id).

  Returns `{:ok, record}` or `{:error, :not_found}`, which is what the pattern
  `Err(NotFound)` matches.
  """
  @spec get(String.t(), any(), [map()]) ::
          {:ok, map()} | {:error, :not_found | {:denied, String.t()}}
  def get(table_name, id, capabilities) when is_binary(table_name) and is_list(capabilities) do
    Trace.with_span(%{kind: :store, method: :get, table: table_name}, fn ->
      case check_store_capability(table_name, capabilities) do
        :ok ->
          ensure_table()

          case :ets.lookup(@table, {table_name, id}) do
            [{{^table_name, ^id}, record}] -> {:ok, record}
            [] -> {:error, :not_found}
          end

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Inserts or updates a record, keyed by its primary field.

  For callers in Elixir: the record is not checked, and its primary field is `"id"`. A
  compiled program calls `put/5`. Returns `{:ok, record}` or `{:error, reason}`.
  """
  @spec put(String.t(), map(), [map()]) ::
          {:ok, map()} | {:error, {:denied | :failed, String.t()}}
  def put(table_name, record, capabilities)
      when is_binary(table_name) and is_map(record) and is_list(capabilities) do
    put(table_name, record, nil, "id", capabilities)
  end

  @doc """
  Inserts or updates a record with the primary field `"id"`, after a check against the
  schema. See `put/5`.
  """
  @spec put(String.t(), map(), map() | nil, [map()]) ::
          {:ok, map()} | {:error, {:denied | :failed, String.t()}}
  def put(table_name, record, schema, capabilities)
      when is_binary(table_name) and is_map(record) and is_list(capabilities) do
    put(table_name, record, schema, "id", capabilities)
  end

  @doc """
  Inserts or updates a record. `store.<table>.put(record)` in a program is compiled to this.

  The schema comes from the record type of the table. The compiler has checked the type of
  the record already, but data from outside, such as a request body, can still break a rule
  like `@min`. That gives `{:error, {:failed, reason}}`, which is `StoreError.Failed(reason)`
  in Skein. If the schema is `nil`, nothing is checked.

  `primary_field` is the field with `@primary`. The compiler makes sure that there is exactly
  one (E0043).
  """
  @spec put(String.t(), map(), map() | nil, String.t(), [map()]) ::
          {:ok, map()} | {:error, {:denied | :failed, String.t()}}
  def put(table_name, record, schema, primary_field, capabilities)
      when is_binary(table_name) and is_map(record) and is_binary(primary_field) and
             is_list(capabilities) do
    Trace.with_span(%{kind: :store, method: :put, table: table_name}, fn ->
      with :ok <- check_store_capability(table_name, capabilities) |> denied(),
           {:ok, record} <- conform(record, schema) do
        ensure_table()

        case extract_primary(record, primary_field) do
          nil ->
            {:error,
             {:failed, "Record must have a value for its primary field '#{primary_field}'"}}

          key ->
            :ets.insert(@table, {{table_name, key}, record})
            {:ok, record}
        end
      end
    end)
  end

  # What the pattern `StoreError.Denied(reason)` matches.
  defp denied(:ok), do: :ok
  defp denied({:error, reason}), do: {:error, {:denied, reason}}

  # The record is stored in the form that the program reads back. A field that
  # came out of a response body may still be in its JSON form.
  defp conform(record, nil), do: {:ok, record}

  defp conform(record, schema) when is_map(schema) do
    case Skein.Runtime.JsonSchema.conform(record, schema) do
      {:ok, record} ->
        {:ok, record}

      {:error, violations} ->
        {:error, {:failed, "record violates the table's schema: " <> Enum.join(violations, "; ")}}
    end
  end

  @doc """
  Deletes a record by its primary key.

  Returns `{:ok, id}` or `{:error, reason}`.
  """
  @spec delete(String.t(), any(), [map()]) :: {:ok, any()} | {:error, {:denied, String.t()}}
  def delete(table_name, id, capabilities) when is_binary(table_name) and is_list(capabilities) do
    Trace.with_span(%{kind: :store, method: :delete, table: table_name}, fn ->
      case check_store_capability(table_name, capabilities) do
        :ok ->
          ensure_table()
          :ets.delete(@table, {table_name, id})
          {:ok, id}

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Queries records matching the given filters.

  Filters is a map of field names (atoms or strings) to values. A record matches if all
  of them are equal. The value for an `Option` field is the one inside, as in a record
  literal, or an `Option`.

  Returns `{:ok, records}`, where the list may be empty, or `{:error, reason}`. A filter
  on a field that the records do not have is an error, so that a typing mistake does not
  look like "no results".
  """
  @spec query(String.t(), map(), [map()]) ::
          {:ok, [map()]} | {:error, {:denied | :failed, String.t()}}
  def query(table_name, filters, capabilities)
      when is_binary(table_name) and is_map(filters) and is_list(capabilities) do
    Trace.with_span(%{kind: :store, method: :query, table: table_name}, fn ->
      case check_store_capability(table_name, capabilities) do
        :ok ->
          ensure_table()

          records =
            :ets.match_object(@table, {{table_name, :_}, :_})
            |> Enum.map(fn {{_table, _id}, record} -> record end)

          case validate_filter_keys(table_name, records, filters) do
            :ok ->
              {:ok, Enum.filter(records, fn record -> matches_filters?(record, filters) end)}

            {:error, _} = error ->
              error
          end

        {:error, reason} ->
          {:error, {:denied, reason}}
      end
    end)
  end

  @doc """
  Clears all records from a table. Used in testing.
  """
  @spec clear(String.t()) :: :ok
  def clear(table_name) when is_binary(table_name) do
    ensure_table()
    :ets.match_delete(@table, {{table_name, :_}, :_})
    :ok
  end

  @doc """
  Clears all tables. The test runner does it before every test.
  """
  @spec clear_all() :: :ok
  def clear_all do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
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

  # The primary field name arrives as a string from compiled literals;
  # compiled records are atom-keyed, direct callers may pass either.
  defp extract_primary(record, primary_field) when is_map(record) do
    Map.get(record, String.to_atom(primary_field)) || Map.get(record, primary_field)
  end

  # The ETS table has no schema, so the known fields are the fields of its records. In an
  # empty table every filter is allowed, and matches nothing.
  defp validate_filter_keys(table_name, records, filters) do
    known = known_fields(records)

    if MapSet.size(known) == 0 do
      :ok
    else
      unknown =
        filters
        |> Map.keys()
        |> Enum.map(&to_string/1)
        |> Enum.reject(fn key -> MapSet.member?(known, key) end)

      case unknown do
        [] ->
          :ok

        keys ->
          allowed = known |> MapSet.to_list() |> Enum.sort() |> Enum.join(", ")

          {:error,
           {:failed,
            "Unknown filter field#{plural(keys)} #{Enum.map_join(keys, ", ", &inspect/1)} " <>
              "for query on table '#{table_name}'. Allowed fields: #{allowed}"}}
      end
    end
  end

  defp known_fields(records) do
    Enum.reduce(records, MapSet.new(), fn record, acc ->
      record
      |> Map.keys()
      |> Enum.reduce(acc, fn key, inner -> MapSet.put(inner, to_string(key)) end)
    end)
  end

  defp plural([_]), do: ""
  defp plural(_), do: "s"

  # A filter is a map of strings. A record has the atom keys of its type, or
  # strings if a plain map was stored.
  defp matches_filters?(record, filters) when is_map(record) and is_map(filters) do
    fields = Map.new(record, fn {key, value} -> {to_string(key), value} end)

    Enum.all?(filters, fn {key, value} ->
      case Map.fetch(fields, to_string(key)) do
        # Not a pattern: a Float can be the 5 that JSON has for 5.0
        {:ok, stored} -> stored == value or stored == {:some, value}
        :error -> false
      end
    end)
  end

  defp check_store_capability(table_name, capabilities) do
    store_caps =
      Enum.filter(capabilities, fn cap ->
        cap.kind == "store.table"
      end)

    case store_caps do
      [] ->
        {:error,
         "Store capability 'store.table(\"#{table_name}\")' not declared. " <>
           "Store operations on '#{table_name}' blocked."}

      caps ->
        allowed_tables =
          caps
          |> Enum.flat_map(fn cap -> cap.params end)

        if table_name in allowed_tables do
          :ok
        else
          {:error,
           "Table '#{table_name}' not declared in store.table capabilities. " <>
             "Allowed tables: #{Enum.join(allowed_tables, ", ")}"}
        end
    end
  end
end
