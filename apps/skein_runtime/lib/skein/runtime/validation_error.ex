defmodule Skein.Runtime.ValidationError do
  @moduledoc """
  What `req.json[T]` returns if the request body does not fit the type `T`.

  In a program this is a `JsonError`, a record with `message` and `violations`. A program
  can make one too: `JsonError { ... }` compiles to `exception/1`.

  The router answers with status 400 and the list of violations, so that the client learns
  which field is wrong. It does so if the handler passes the error on with `?`, and if it
  unwraps the result with `!`. That raises the error, which is why this is an exception.
  """

  defexception [:message, :violations, status: 400]

  @type t :: %__MODULE__{
          message: String.t(),
          violations: [String.t()],
          status: non_neg_integer()
        }

  @doc "Builds a validation error from a list of human-readable violations."
  @spec new([String.t()]) :: t()
  def new(violations) when is_list(violations) do
    %__MODULE__{
      message: Enum.join(violations, "; "),
      violations: violations,
      status: 400
    }
  end
end
