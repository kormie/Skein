defmodule Skein.Runtime.Instant do
  @moduledoc """
  Runs `instant.now()` of a Skein program.

  Reading the clock gives another answer each time, so it is an effect and needs
  `capability instant`. `Skein.Runtime.Nondeterminism` decides what the answer is. The
  functions that only work with a time, such as `Instant.add`, are in the standard
  library.
  """

  alias Skein.Runtime.Capability
  alias Skein.Runtime.Nondeterminism

  @doc """
  Returns the time now as text. It cannot fail, so it returns no `Result`. Raises if the
  capability is missing, which the compiler reports as E0012.
  """
  @spec now([map()]) :: binary()
  def now(capabilities) when is_list(capabilities) do
    case Capability.check_scoped("instant", nil, capabilities) do
      :ok -> Nondeterminism.instant()
      {:error, reason} -> raise RuntimeError, reason
    end
  end
end
