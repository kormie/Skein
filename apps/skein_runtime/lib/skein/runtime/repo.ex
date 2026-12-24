defmodule Skein.Runtime.Repo do
  @moduledoc """
  The SQLite connection that the event log is saved through.

  `Skein.Runtime.EventStore.Persistence` starts it when saving is turned on.
  Nothing else uses it: `store.*` and `memory.*` data live in memory only.
  """

  use Ecto.Repo,
    otp_app: :skein_runtime,
    adapter: Ecto.Adapters.SQLite3
end
