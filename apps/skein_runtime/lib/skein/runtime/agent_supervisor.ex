defmodule Skein.Runtime.AgentSupervisor do
  @moduledoc """
  Runs the agents that a program starts with `RefundAgent.start(...)`, and finds a
  running agent by its instance id.

  An agent started here is not linked to the process that asked for it, so an HTTP
  request that starts one can end. It is never started again: what it did before a
  crash is done, and only the program knows if it is safe to do it twice. An agent
  that must be there all the time belongs in a `supervisor` declaration.

  The registry has every agent that is running, also the ones that a `supervisor`
  declaration or Elixir code started. With an id goes the module of the agent, and
  the suspension that it is in, if any.
  """

  use Supervisor

  @instances Skein.Runtime.AgentInstances
  @registry Skein.Runtime.AgentRegistry

  @typedoc "Identifies one suspension: an agent that is suspended again has another."
  @type suspension :: reference() | nil

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(_opts \\ []), do: Supervisor.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @instances, strategy: :one_for_one}
    ]

    # An agent that the registry has lost could not be resumed.
    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc "Starts an agent process, with the given function and arguments."
  @spec start_agent({module(), atom(), [term()]}) :: DynamicSupervisor.on_start_child()
  def start_agent(start) do
    ensure_started()
    DynamicSupervisor.start_child(@instances, %{id: :agent, start: start, restart: :temporary})
  end

  @doc "The processes of the agents that were started here and are running."
  @spec running() :: [pid()]
  def running do
    ensure_started()
    for {_, pid, _, _} <- DynamicSupervisor.which_children(@instances), is_pid(pid), do: pid
  end

  @doc """
  Stops every agent that was started here. The test runner does this after each
  test, so that no agent works on into the next one.
  """
  @spec stop_all() :: :ok
  def stop_all do
    case running() do
      [] ->
        :ok

      # One of them may have started another in the meantime.
      pids ->
        Enum.each(pids, &DynamicSupervisor.terminate_child(@instances, &1))
        stop_all()
    end
  end

  @doc "Makes the calling process known as the agent with this id."
  @spec register(String.t(), module()) :: :ok
  def register(instance_id, module) do
    ensure_started()
    {:ok, _registry} = Registry.register(@registry, instance_id, {module, nil})
    :ok
  end

  @doc "Notes the suspension that the calling agent is in now."
  @spec put_suspension(String.t(), suspension()) :: :ok
  def put_suspension(instance_id, suspension) do
    Registry.update_value(@registry, instance_id, fn {module, _} -> {module, suspension} end)
    :ok
  end

  @doc "Finds the running agent with this id."
  @spec find(module(), String.t()) :: {:ok, pid(), suspension()} | :error
  def find(module, instance_id) do
    ensure_started()

    # The registry hears that an agent has ended only a moment later.
    with [{pid, {^module, suspension}}] <- Registry.lookup(@registry, instance_id),
         true <- Process.alive?(pid) do
      {:ok, pid, suspension}
    else
      _none_or_another_agent -> :error
    end
  end

  # The application supervises this. Without it (`--no-start`), whoever needs it
  # first starts it, and does not take it along when it ends.
  defp ensure_started do
    if Process.whereis(__MODULE__) == nil do
      case start_link() do
        {:ok, pid} -> Process.unlink(pid)
        {:error, {:already_started, _pid}} -> true
      end
    end

    :ok
  end
end
