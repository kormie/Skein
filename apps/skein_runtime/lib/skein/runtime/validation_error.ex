defmodule Skein.Runtime.ValidationError do
  @moduledoc """
  What `req.json[T]` returns if the request body does not fit the type `T`.

  In a program this is a `JsonError`, a record with `message` and `violations`. A program
  can make one too: `JsonError { ... }` compiles to `exception/1`. One that is read from
  JSON is this struct as well (`Skein.Runtime.JsonSchema`), so that all of them are equal
  and all of them are known to the router.

  The router answers with status 400 and the list of violations, so that the client learns
  which field is wrong. It does so if the handler passes the error on with `?`, and if it
  unwraps the result with `!`. That raises the error, which is why this is an exception.
  """

  defexception [:message, :violations]

  @type t :: %__MODULE__{message: String.t(), violations: [String.t()]}

  @doc "Builds a validation error from a list of human-readable violations."
  @spec new([String.t()]) :: t()
  def new(violations) when is_list(violations) do
    %__MODULE__{message: Enum.join(violations, "; "), violations: violations}
  end

  @doc "The error as the record that a program sees."
  @spec record(t()) :: %{message: String.t(), violations: [String.t()]}
  def record(%__MODULE__{} = error), do: Map.take(error, [:message, :violations])
end
