defmodule Skein.Runtime.Uuid do
  @moduledoc """
  Runs `uuid.new()` of a Skein program.

  A new id is another one each time, so it is an effect and needs `capability uuid`.
  `Skein.Runtime.Nondeterminism` decides what the answer is. The functions that only work
  with an id, such as `Uuid.parse`, are in the standard library.
  """

  alias Skein.Runtime.Capability
  alias Skein.Runtime.Nondeterminism

  @doc """
  Returns a new id as text. It cannot fail, so it returns no `Result`. Raises if the
  capability is missing, which the compiler reports as E0012.
  """
  @spec new([map()]) :: binary()
  def new(capabilities) when is_list(capabilities) do
    case Capability.check_scoped("uuid", nil, capabilities) do
      :ok -> Nondeterminism.uuid()
      {:error, reason} -> raise RuntimeError, reason
    end
  end
end
