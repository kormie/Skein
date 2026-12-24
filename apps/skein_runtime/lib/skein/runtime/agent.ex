defmodule Skein.Runtime.Agent do
  @moduledoc """
  Runtime support for Skein agent state machines.

  Provides a thin wrapper around `:gen_statem` that manages the agent lifecycle:
  - Starting agents with initial parameters
  - Phase transitions with validation
  - Stop and emit operations
  - State access within handlers

  Uses internal events to trigger phase handler execution. When a transition
  occurs, the gen_statem moves to the new state and queues an `:execute_phase`
  internal event, which then runs the phase handler.

  ## How a handler ends

  `transition`, `stop` and `suspend` leave the handler from wherever they are, by
  throwing. `run_handler/1` catches that and says how the handler ended. Any other
  end is `{:value, value}`, so no value of a program can be taken for a transition.

  A handler that ends with an `Err` takes the agent down, with the error in the
  reason. After any other value the agent stays where it is, and a warning in the
  log says so.

  ## Generated Module Interface

  Each compiled Skein agent generates a module with:
  - `start_link/1` — Start the agent with initial params
  - `__phases__/0` — Return phase metadata (variants and transitions)
  - `__state_fields__/0` — The start parameters that the agent keeps as its state
  - `__start_handler__/2` — The `on start(...)` handler
  - `__phase_handler__/3` — Phase-specific handlers dispatched by phase name
  """

  require Logger

  alias Skein.Runtime.EventStore

  # Thrown to leave a handler, and caught by `run_handler/1`. A program cannot
  # throw, so it cannot make one of these.
  @leave :"$skein_leave_handler"

  # Process dictionary keys: the events of the handler that runs, and its phase.
  @emitted :skein_agent_emitted
  @phase :skein_agent_phase

  @typedoc "How a handler ended."
  @type outcome ::
          {:transition, phase :: atom()}
          | {:suspend, reason :: String.t()}
          | :stop
          | {:value, term()}

  # ------------------------------------------------------------------
  # Called by the generated handlers
  # ------------------------------------------------------------------

  @doc """
  Runs the body of a handler. Returns how it ended, and the events it emitted.
  """
  @spec run_handler((-> term())) :: {outcome(), [map()]}
  def run_handler(body) when is_function(body, 0) do
    Process.put(@emitted, [])

    outcome =
      try do
        {:value, body.()}
      catch
        :throw, {@leave, outcome} -> outcome
      end

    {outcome, @emitted |> Process.delete() |> Enum.reverse()}
  end

  @doc """
  Leaves the handler that is running: `transition`, `suspend` or `stop`.
  """
  @spec leave_handler(outcome()) :: no_return()
  def leave_handler(outcome), do: throw({@leave, outcome})

  @doc """
  Records an event of an agent, at once, so that it is there whatever happens
  next.
  """
  @spec emit(String.t(), map()) :: :ok
  def emit(name, data) do
    Process.put(@emitted, [Map.put(data, :event, name) | Process.get(@emitted, [])])

    if instance_id = Process.get(:skein_agent_instance_id) do
      EventStore.append(%{
        kind: :user_event,
        event: name,
        data: data,
        agent: Process.get(:skein_agent_name),
        instance_id: instance_id,
        phase: Process.get(@phase),
        wall_time: System.system_time(:microsecond)
      })
    end

    :ok
  end

  @doc """
  Starts an agent process. Called by the generated `start_link/1`.

  `module` is the compiled agent module atom.
  `args` is the map of initial parameters passed to `on start(...)`.
  """
  @spec start(module(), map()) :: {:ok, pid()} | {:error, term()}
  def start(module, args) do
    :gen_statem.start(__MODULE__, {module, args}, [])
  end

  @spec start_link(module(), map()) :: {:ok, pid()} | {:error, term()}
  def start_link(module, args) do
    :gen_statem.start_link(__MODULE__, {module, args}, [])
  end

  @doc """
  Returns the current phase of the agent.
  """
  @spec get_phase(pid()) :: atom()
  def get_phase(pid) do
    :gen_statem.call(pid, :get_phase)
  end

  @doc """
  Returns the current state data of the agent.
  """
  @spec get_state(pid()) :: map()
  def get_state(pid) do
    :gen_statem.call(pid, :get_state)
  end

  @doc """
  Returns the list of events emitted by the agent.
  """
  @spec get_events(pid()) :: [map()]
  def get_events(pid) do
    :gen_statem.call(pid, :get_events)
  end

  @doc """
  Returns whether the agent is currently suspended.
  """
  @spec is_suspended?(pid()) :: boolean()
  def is_suspended?(pid) do
    :gen_statem.call(pid, :is_suspended)
  end

  @doc """
  Returns the suspension reason if the agent is suspended, nil otherwise.
  """
  @spec get_suspend_reason(pid()) :: String.t() | nil
  def get_suspend_reason(pid) do
    :gen_statem.call(pid, :get_suspend_reason)
  end

  @doc """
  Resumes a suspended agent, transitioning it to the given phase.

  The agent must be in the `:suspended` state. The `next_phase` atom
  determines which phase handler will be executed next.
  """
  @spec resume(pid(), atom()) :: :ok | {:error, :not_suspended}
  def resume(pid, next_phase) do
    :gen_statem.call(pid, {:resume, next_phase})
  end

  # ------------------------------------------------------------------
  # gen_statem callbacks
  # ------------------------------------------------------------------

  @behaviour :gen_statem

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({module, args}) do
    # Generate a unique instance ID for memory scoping
    instance_id = generate_instance_id()
    agent_name = module |> Atom.to_string() |> String.split(".") |> List.last()

    # Store in process dictionary so Memory module can scope keys transparently
    Process.put(:skein_agent_instance_id, instance_id)
    Process.put(:skein_agent_name, agent_name)

    data = %{
      module: module,
      state: Map.take(args, module.__state_fields__()),
      events: [],
      args: args,
      suspend_reason: nil,
      instance_id: instance_id,
      agent_name: agent_name
    }

    case run_start(data) do
      {:next_state, phase, data, actions} -> {:ok, phase, data, actions}
      {:keep_state, data} -> {:ok, :__idle__, data}
      {:stop, reason, _data} -> {:stop, reason}
    end
  end

  @impl true
  # Internal event to execute the phase handler after a transition
  def handle_event(:internal, :execute_phase, phase, data), do: run_phase(phase, data)

  # The end of an agent that stopped in `on start`.
  def handle_event(:internal, :finish, _phase, data), do: {:stop, :normal, data}

  # Query operations via call
  def handle_event({:call, from}, :get_phase, phase, data) do
    {:keep_state, data, [{:reply, from, phase}]}
  end

  def handle_event({:call, from}, :get_state, _phase, data) do
    {:keep_state, data, [{:reply, from, data.state}]}
  end

  def handle_event({:call, from}, :get_events, _phase, data) do
    {:keep_state, data, [{:reply, from, data.events}]}
  end

  def handle_event({:call, from}, :is_suspended, phase, data) do
    {:keep_state, data, [{:reply, from, phase == :suspended}]}
  end

  def handle_event({:call, from}, :get_suspend_reason, _phase, data) do
    {:keep_state, data, [{:reply, from, data.suspend_reason}]}
  end

  # Resume: transition from :suspended to a new phase
  def handle_event({:call, from}, {:resume, next_phase}, :suspended, data) do
    new_data = %{data | suspend_reason: nil}

    {:next_state, next_phase, new_data,
     [{:reply, from, :ok}, {:next_event, :internal, :execute_phase}]}
  end

  # Resume when not suspended: error
  def handle_event({:call, from}, {:resume, _next_phase}, _phase, data) do
    {:keep_state, data, [{:reply, from, {:error, :not_suspended}}]}
  end

  # Fallback — ignore unknown events
  def handle_event(_event_type, _event, _phase, data) do
    {:keep_state, data}
  end

  # ------------------------------------------------------------------
  # Running a handler
  # ------------------------------------------------------------------

  defp run_start(data) do
    Process.put(@phase, :start)
    after_handler(data.module.__start_handler__(data.args, data.state), :on_start, data)
  end

  defp run_phase(phase, data) do
    Process.put(@phase, phase)
    after_handler(data.module.__phase_handler__(phase, data.state, data.events), phase, data)
  end

  # What gen_statem does next.
  defp after_handler({outcome, events}, handler, data) do
    data = %{data | events: data.events ++ events}

    case outcome do
      {:transition, next_phase} ->
        {:next_state, next_phase, data, [{:next_event, :internal, :execute_phase}]}

      {:suspend, reason} ->
        {:next_state, :suspended, %{data | suspend_reason: reason}, []}

      # A process cannot end as part of a start that works.
      :stop when handler == :on_start ->
        {:next_state, :__finished__, data, [{:next_event, :internal, :finish}]}

      :stop ->
        {:stop, :normal, data}

      {:value, {:error, error}} ->
        {:stop, {:handler_failed, handler, error}, data}

      {:value, _value} ->
        Logger.warning(
          "Agent #{data.agent_name} (#{data.instance_id}) does nothing more: " <>
            "#{describe_handler(handler)} ended without transition, stop or suspend"
        )

        {:keep_state, data}
    end
  end

  defp describe_handler(:on_start), do: "'on start'"
  defp describe_handler(phase), do: "the handler of phase '#{phase}'"

  # Generates a unique instance ID for memory scoping.
  # Uses 16 cryptographically random bytes, hex-encoded (32 chars).
  # Stored in the process dictionary as :skein_agent_instance_id so that
  # Skein.Runtime.Memory can transparently scope keys per agent instance.
  defp generate_instance_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
