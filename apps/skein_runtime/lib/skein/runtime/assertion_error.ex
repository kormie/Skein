defmodule Skein.Runtime.AssertionError do
  @moduledoc """
  Raised by a Skein `assert` that fails.

  It has the asserted expression as text and its place in the source. If the expression is
  a comparison, it also has the operator and the two values.
  """

  alias Skein.Runtime.ValidationError

  defexception [:op, :left, :right, :expr, :file, :line]

  @type t :: %__MODULE__{
          op: atom() | nil,
          left: term(),
          right: term(),
          expr: String.t() | nil,
          file: String.t() | nil,
          line: pos_integer() | nil
        }

  @impl true
  def message(%__MODULE__{} = error) do
    header =
      case error.expr do
        nil -> "Assertion failed"
        expr -> "Assertion failed: #{expr}"
      end

    if error.op do
      header <>
        "\n        left:  #{shown(error.left)}" <>
        "\n        right: #{shown(error.right)}"
    else
      header
    end
  end

  # A `JsonError` is a struct for the runtime, and a record like any other for the program
  defp shown(value), do: inspect(value, inspect_fun: &inspect_record/2)

  defp inspect_record(%ValidationError{} = error, opts),
    do: error |> ValidationError.record() |> Inspect.inspect(opts)

  defp inspect_record(value, opts), do: Inspect.inspect(value, opts)

  @doc """
  The place of the `assert` as `file:line`, or `nil` if it is not known.
  """
  @spec location(t()) :: String.t() | nil
  def location(%__MODULE__{file: file, line: line})
      when is_binary(file) and is_integer(line) do
    "#{file}:#{line}"
  end

  def location(%__MODULE__{}), do: nil
end
