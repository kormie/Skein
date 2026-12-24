defmodule Skein.Runtime.EtsTables do
  @moduledoc """
  Owns the named ETS tables of the runtime.

  An ETS table ends with the process that made it. If a request or an agent made the table
  that all of them share, everything in it would be gone when that process ends. So every
  named table is made by this process, which does nothing else and therefore does not
  crash. It is the first child of the runtime application, because its siblings ask for
  tables when they start.
  """

  use GenServer

  @doc """
  Starts the process that owns the tables.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Makes the table `name` with these options, unless it is there. The options must have
  `:public`, because the callers read and write it themselves.
  """
  @spec ensure_table(atom(), list()) :: :ok
  def ensure_table(name, opts) when is_atom(name) and is_list(opts) do
    if :ets.whereis(name) == :undefined do
      request_table(name, opts, 3)
    end

    :ok
  end

  # ------------------------------------------------------------------
  # GenServer callbacks
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    {:ok, %{}}
  end

  @impl true
  def handle_call({:ensure_table, name, opts}, _from, state) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, opts)
    end

    {:reply, :ok, state}
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  # The owner can end just before the call, when the application stops in a test.
  defp request_table(name, opts, retries) do
    ensure_started()
    GenServer.call(__MODULE__, {:ensure_table, name, opts})
  catch
    :exit, _ when retries > 0 -> request_table(name, opts, retries - 1)
  end

  # For a VM in which the application is not started (`--no-start`). It is not linked to
  # the caller, because the tables must outlive it.
  defp ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case GenServer.start(__MODULE__, [], name: __MODULE__) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
        end

      _pid ->
        :ok
    end
  end
end
