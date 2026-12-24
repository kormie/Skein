defmodule SkeinRuntime.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Most of these also have an ensure_started/0, for programs that use the runtime
    # without the application (`mix run --no-start`).
    children = [
      # First, because it owns the ETS tables that the others ask for.
      Skein.Runtime.EtsTables,
      # Writes the event log to a file, if somebody turns it on.
      Skein.Runtime.EventStore.Persistence,
      Skein.Runtime.Process,
      Skein.Runtime.AgentSupervisor,
      Skein.Runtime.Queue,
      Skein.Runtime.Topic,
      Skein.Runtime.Schedule,
      Skein.Runtime.Timer,
      # Deletes expired idempotent(key) records.
      Skein.Runtime.Idempotent
    ]

    opts = [strategy: :one_for_one, name: SkeinRuntime.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
