defmodule Skein.Runtime.Capability do
  @moduledoc """
  Checks a call against the capabilities of its module when it is made.

  The compiler has refused every undeclared target that is written in the source. What a
  target in a variable holds is known only here. Both must follow the same rules.
  """

  @doc """
  Extracts the host from a URL string.

  Returns `{:ok, host}` or `{:error, reason}`.
  """
  @spec extract_host(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def extract_host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        {:ok, host}

      _ ->
        {:error, "Cannot extract host from URL: #{url}"}
    end
  end

  @doc """
  Whether two host names are the same: the letters A to Z may be in upper or lower
  case. The compiler compares the same way (`Skein.Analyzer.Effects.same_target?/3`).
  """
  @spec same_host?(String.t(), String.t()) :: boolean()
  def same_host?(one, other), do: String.downcase(one, :ascii) == String.downcase(other, :ascii)

  @doc """
  Checks a call of `process.spawn`, `timer.*` or `event.log`, the start or resume of an
  agent, and `uuid.new()` and `instant.now()`, which have no label.

  `label` is the pool, group or stream that the capability names (spec §3.2). The program
  does not write it in the call: the compiler passes it. A capability that names none
  allows any label, also `nil`. Otherwise the label must be one that is declared.
  """
  @spec check_scoped(String.t(), String.t() | nil, [map()]) :: :ok | {:error, String.t()}
  def check_scoped(kind, label, capabilities)
      when is_binary(kind) and (is_binary(label) or is_nil(label)) and is_list(capabilities) do
    scoped_caps = Enum.filter(capabilities, fn cap -> cap.kind == kind end)

    cond do
      scoped_caps == [] ->
        {:error, "Capability '#{kind}' not declared. Call blocked."}

      Enum.any?(scoped_caps, fn cap -> cap.params == [] end) ->
        :ok

      true ->
        declared_labels = Enum.flat_map(scoped_caps, fn cap -> cap.params end)

        cond do
          is_nil(label) ->
            {:error,
             "Call carries no scope label but '#{kind}' is declared with " <>
               "label(s): #{Enum.join(declared_labels, ", ")}. Call blocked."}

          label in declared_labels ->
            :ok

          true ->
            {:error,
             "'#{label}' not declared in #{kind} capabilities. " <>
               "Declared: #{Enum.join(declared_labels, ", ")}"}
        end
    end
  end

  @doc """
  Checks if a request may go to this URL. An `http.out` capability that names no host
  allows any.
  """
  @spec check_http(String.t(), [map()]) :: :ok | {:error, String.t()}
  def check_http(url, capabilities) when is_binary(url) and is_list(capabilities) do
    http_caps =
      Enum.filter(capabilities, fn cap ->
        cap.kind == "http.out"
      end)

    case http_caps do
      [] ->
        {:error, "HTTP capability 'http.out' not declared. Request to #{url} blocked."}

      caps ->
        has_wildcard = Enum.any?(caps, fn cap -> cap.params == [] end)

        if has_wildcard do
          :ok
        else
          case extract_host(url) do
            {:ok, host} ->
              allowed_hosts =
                caps
                |> Enum.flat_map(fn cap -> cap.params end)

              if Enum.any?(allowed_hosts, &same_host?(host, &1)) do
                :ok
              else
                {:error,
                 "Host '#{host}' not declared in http.out capabilities. " <>
                   "Allowed hosts: #{Enum.join(allowed_hosts, ", ")}"}
              end

            {:error, reason} ->
              {:error, reason}
          end
        end
    end
  end
end
