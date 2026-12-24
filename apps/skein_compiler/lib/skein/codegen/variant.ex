defmodule Skein.CodeGen.Variant do
  @moduledoc """
  The run-time atom for an enum variant.

  `Active` is the atom `:active`, `InReview` is `:in_review`, and a variant
  with data is a tuple headed by that atom: `Shipped(code)` is
  `{:shipped, code}`. Code generation, schema derivation and the duplicate
  check in the analyzer must all agree on this, so it lives in one place.
  """

  # These keep their capital. Lowered, `True`, `False` and `Nil` would be the
  # atoms for true, false and null, and a value could no longer be told apart
  # from a Bool. `Error(e)` would be the same tuple as `Err(e)`, and a handler
  # that ends in one would count as failed.
  @reserved ~w(True False Nil Error)

  @doc """
  Returns the atom for a variant name. Takes `"Active"` or `"Status.Active"`.

  `Err` is `:error`, so a Result is the usual `{:ok, _} | {:error, _}`.
  """
  @spec atom(String.t()) :: atom()
  def atom(name) when is_binary(name) do
    case name |> String.split(".") |> List.last() do
      "Err" -> :error
      base when base in @reserved -> String.to_atom(base)
      base -> base |> snake_case() |> String.to_atom()
    end
  end

  @doc """
  Returns the atom for a phase of an agent, as the agent runtime names it in
  transitions and events: `InReview` is `:inreview`. A program that uses the
  phase as a value, `Phase.InReview`, has the atom that `atom/1` returns.
  """
  @spec phase_atom(String.t()) :: atom()
  def phase_atom(name) when is_binary(name), do: name |> String.downcase() |> String.to_atom()

  defp snake_case(name) do
    name
    |> String.graphemes()
    |> Enum.with_index()
    |> Enum.map_join(fn {char, index} ->
      lower = String.downcase(char)

      if index > 0 and char == String.upcase(char) and char != lower,
        do: "_" <> lower,
        else: lower
    end)
  end
end
