defmodule Skein.Runtime.ReplayError do
  @moduledoc """
  Raised when the program of a golden test does something else than its recording, or
  when the recording has a mistake.

  It is raised, and not returned as an `Err`, so that the error handling of the
  program cannot hide it. Otherwise a test could pass although the program asked
  the model something new, only because it has a fallback for a model that fails.
  """

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}
end
