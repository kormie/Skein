defmodule Skein.Runtime.SupervisorHost do
  @moduledoc """
  Starts the OTP supervisors that a program declares.

  `__supervisors__/0` of a compiled module says what there is to start: for each
  `supervisor` its strategy and restart limit, and for each `child` the module of the
  agent, the arguments of its `on start`, and its restart policy. The compiler has
  checked that each child is an agent that can be started with these arguments.

  The agents of a supervisor start in the order of the source, each after `on start`
  of the one before it has ended.

  The event log has an event of kind `:supervisor` for each `:child_started`,
  `:child_ended` and `:gave_up`. A supervisor starts an agent again with the same call,
  so restarts are in the log too. An agent that is shut down, because a sibling crashed
  or the service stops, does not leave a `:child_ended`.
  """

  alias Skein.Runtime.Agent
  alias Skein.Runtime.EventStore

  require Logger

  # What OTP does when a supervisor does not say.
  @default_max_restarts {3, 5}

  @typedoc "An entry of `__supervisors__/0`."
  @type declaration :: %{
          name: String.t(),
          strategy: atom(),
          max_restarts: {pos_integer(), pos_integer()} | nil,
          children: [
            %{target: String.t(), agent: module(), args: map(), restart: Supervisor.restart()}
          ]
        }

  @doc """
  Starts a supervisor for each `supervisor` in the compiled module `mod`, linked to the
  caller.

  Returns their pids in the order of `__supervisors__/0`, or says in words which agent
  could not be started and why. The caller should trap exits: the process of a
  supervisor that cannot start its agents ends with that error.
  """
  @spec start_supervisors(module()) :: {:ok, [pid()]} | {:error, String.t()}
  def start_supervisors(mod) do
    started =
      Enum.reduce_while(declarations(mod), [], fn declaration, pids ->
        case start_supervisor(declaration) do
          {:ok, pid} -> {:cont, [pid | pids]}
          {:error, reason} -> {:halt, {:error, describe_failed_start(declaration, reason)}}
        end
      end)

    if is_list(started), do: {:ok, Enum.reverse(started)}, else: started
  end

  @doc "The supervisors that a compiled module declares."
  @spec declarations(module()) :: [declaration()]
  def declarations(mod) do
    if function_exported?(mod, :__supervisors__, 0), do: mod.__supervisors__(), else: []
  end

  defp start_supervisor(%{strategy: strategy, children: children} = declaration) do
    {max_restarts, max_seconds} = declaration.max_restarts || @default_max_restarts

    children
    |> Enum.with_index(fn child, index ->
      %{
        id: {child.target, index},
        start: {__MODULE__, :start_child, [declaration.name, child]},
        restart: child.restart
      }
    end)
    |> Supervisor.start_link(
      strategy: strategy,
      max_restarts: max_restarts,
      max_seconds: max_seconds
    )
  end

  @doc """
  Starts an agent for a supervisor, and logs how it starts and how it ends. The
  supervisor calls this for every restart too.

  A `temporary` agent that cannot start is left out, with a warning, because the service
  can do without it.
  """
  @spec start_child(String.t(), map()) :: {:ok, pid()} | :ignore | {:error, term()}
  def start_child(supervisor, %{target: target, agent: agent, args: args, restart: restart}) do
    instance_id = Agent.new_instance_id()

    about = %{
      kind: :supervisor,
      supervisor: supervisor,
      child: target,
      agent_module: agent,
      instance_id: instance_id,
      restart: restart
    }

    # The agent logs this itself. It can be at its end before its start is known here.
    notify = fn
      :started ->
        EventStore.append(Map.merge(about, %{event: :child_started, pid: inspect(self())}))

      {:ended, why} ->
        EventStore.append(Map.merge(about, %{event: :child_ended, reason: why}))
    end

    with {:error, reason} <-
           Agent.start_link(agent, args, instance_id: instance_id, notify: notify) do
      why = Agent.describe_end(reason)
      notify.({:ended, why})

      if restart == :temporary do
        Logger.warning(
          "Supervisor '#{supervisor}' goes on without '#{target}', which could not start: #{why}"
        )

        :ignore
      else
        {:error, reason}
      end
    end
  end

  defp describe_failed_start(%{name: name}, reason) do
    {:shutdown, {:failed_to_start_child, {target, _index}, why}} = reason
    "Supervisor '#{name}' could not start '#{target}': #{Agent.describe_end(why)}"
  end

  @doc """
  Says in one sentence or two why this supervisor has given up, and logs it. For the
  process that sees it end with the reason `:shutdown`.
  """
  @spec gave_up(declaration()) :: String.t()
  def gave_up(%{name: name} = declaration) do
    {count, seconds} = declaration.max_restarts || @default_max_restarts
    times = if count == 1, do: "once", else: "#{count} times"
    last = last_counted_end(declaration)

    reason =
      "Supervisor '#{name}' gave up: it had to restart its agents more than #{times} in " <>
        "#{seconds} seconds. " <> describe_last(last)

    child = if last, do: %{child: last.child}, else: %{}

    EventStore.append(
      Map.merge(%{kind: :supervisor, event: :gave_up, supervisor: name, reason: reason}, child)
    )

    reason
  end

  # The newest end that made the supervisor start an agent again. An agent that something
  # killed did not get to log its end.
  defp last_counted_end(%{name: name, children: children}) do
    agents = Enum.map(children, & &1.agent)

    [kind: :supervisor, event: :child_ended, supervisor: name]
    |> EventStore.query()
    |> Enum.find(&(&1[:agent_module] in agents and counts?(&1)))
  end

  defp counts?(%{restart: :temporary}), do: false
  defp counts?(%{restart: :transient, reason: "finished"}), do: false
  defp counts?(_ended), do: true

  defp describe_last(nil), do: "The log says how they ended"

  defp describe_last(%{child: child, reason: "finished"}) do
    "'#{child}' had finished: with restart: permanent an agent is started again also after " <>
      "a stop()"
  end

  defp describe_last(%{child: child, reason: reason}),
    do: "The last error was in '#{child}': #{reason}"
end
