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
  - `__state_fields__/0`: The start parameters that the agent keeps as its state
  - `__start_handler__/2` — The `on start(...)` handler
  - `__phase_handler__/3` — Phase-specific handlers dispatched by phase name
  """

  require Logger

  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.Capability
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.SpawnContext
  alias Skein.Runtime.Trace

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

  # ------------------------------------------------------------------
  # Called by `RefundAgent.start(...)` and `RefundAgent.resume(...)`
  # ------------------------------------------------------------------

  @doc """
  Starts an agent for a program, and returns its instance id.

  Runs under `Skein.Runtime.AgentSupervisor`, with the test policy and the scenario
  capabilities of the caller, like `process.spawn`. Returns when `on start` has
  ended. The phases run after that, and nobody waits for them.
  """
  @spec start_instance(module(), map(), String.t() | nil, [map()]) ::
          {:ok, String.t()} | {:error, String.t()}
  def start_instance(module, args, pool, capabilities) do
    with :ok <- Capability.check_scoped("process.spawn", pool, capabilities) do
      instance_id = new_instance_id()
      reply_to = {self(), make_ref()}

      init = %{
        instance_id: instance_id,
        context: SpawnContext.bind(fn -> :ok end),
        reply_to: reply_to
      }

      Trace.with_span(span(:start, module, instance_id, pool), fn ->
        with {:ok, pid} <-
               AgentSupervisor.start_agent(
                 {:gen_statem, :start_link, [__MODULE__, {module, args, init}, []]}
               ),
             :started <- await_start(pid, reply_to) do
          {:ok, instance_id}
        else
          # Fails the test, as it does without an agent. No program sees it as an Err.
          {:error, {%LiveEffectError{} = blocked, _stacktrace}} ->
            raise blocked

          {:error, reason} ->
            {:error, "#{agent_name(module)} did not start: #{describe_reason(reason)}"}
        end
      end)
    end
  end

  # `on start` is a handler like any other, and may take long. It does not run as
  # part of the start of the process, because the supervisor could then start no
  # other agent until it ends.
  defp await_start(pid, {_caller, ref}) do
    monitor = Process.monitor(pid)

    receive do
      {^ref, :started} ->
        Process.demonitor(monitor, [:flush])
        :started

      # The process is gone before the caller hears about it.
      {^ref, {:error, _reason} = failed} ->
        receive do: ({:DOWN, ^monitor, :process, ^pid, _reason} -> failed)

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Resumes the suspended agent with this instance id in the given phase, for a
  program. The phase must be one that the suspended phase has an arrow to.
  """
  @spec resume_instance(module(), String.t(), atom(), String.t() | nil, [map()]) ::
          {:ok, String.t()} | {:error, String.t()}
  def resume_instance(module, instance_id, phase, pool, capabilities) do
    with :ok <- Capability.check_scoped("process.spawn", pool, capabilities) do
      span = :resume |> span(module, instance_id, pool) |> Map.put(:to, phase)

      Trace.with_span(span, fn ->
        with {:ok, pid, suspension} when suspension != nil <-
               AgentSupervisor.find(module, instance_id),
             :ok <- request_resume(pid, phase, suspension, {module, instance_id}) do
          {:ok, instance_id}
        else
          refused -> {:error, describe_refusal(refused, module, instance_id)}
        end
      end)
    end
  end

  # Two people can approve at the same moment. The agent answers the second one only
  # after the phase that the first one sent it to, so this does not wait for that.
  defp request_resume(pid, phase, suspension, {module, instance_id}) do
    unchanged? = fn -> AgentSupervisor.find(module, instance_id) == {:ok, pid, suspension} end

    case await_answer(:gen_statem.send_request(pid, {:resume, phase, suspension}), unchanged?) do
      {:reply, answer} -> answer
      {:error, _gone} -> :error
      :timeout -> {:error, :not_suspended}
    end
  end

  # An agent that is still in the same suspension will answer. One that is not has
  # taken this request or another, and an answer to this one is already on its way.
  defp await_answer(request, unchanged?) do
    if unchanged?.() do
      with :timeout <- :gen_statem.wait_response(request, 100),
           do: await_answer(request, unchanged?)
    else
      :gen_statem.receive_response(request, 100)
    end
  end

  defp describe_refusal(:error, module, id) do
    "No #{agent_name(module)} with id '#{id}' is running. It has finished, the service " <>
      "was restarted, or the id is wrong"
  end

  defp describe_refusal({:error, {:invalid_transition, from, to, allowed}}, module, id) do
    [from, to | allowed] = Enum.map([from, to | allowed], &phase_name(module, &1))
    allowed = if allowed == [], do: "nowhere", else: "only to: #{Enum.join(allowed, ", ")}"

    "#{agent_name(module)} '#{id}' cannot go from phase '#{from}' to '#{to}'. The phase " <>
      "graph lets it go #{allowed}"
  end

  defp describe_refusal(_not_suspended, module, id),
    do: "#{agent_name(module)} '#{id}' is not suspended, so there is nothing to resume"

  defp span(method, module, instance_id, pool) do
    %{
      kind: :agent,
      method: method,
      agent: agent_name(module),
      instance_id: instance_id,
      pool: pool
    }
  end

  defp describe_reason({:handler_failed, _handler, error}), do: describe_error(error)

  defp describe_reason({reason, [_ | _] = stacktrace}), do: describe_raised(reason, stacktrace)
  defp describe_reason(reason), do: inspect(reason)

  @doc """
  Why a process that `start_link/3` started has ended, or why it did not start, as one
  short line: its exit reason, or the reason in `{:error, reason}`.
  """
  @spec describe_end(term()) :: String.t()
  def describe_end(:normal), do: "finished"

  def describe_end({:handler_failed, _handler, error}),
    do: error |> describe_error() |> one_line()

  # Here a crash has no stacktrace.
  def describe_end(reason), do: reason |> describe_raised([]) |> one_line()

  # An error can hold a whole page that a server has answered with.
  defp one_line(text) do
    line = text |> String.split() |> Enum.join(" ")
    if String.length(line) > 300, do: String.slice(line, 0, 300) <> "...", else: line
  end

  defp describe_raised(reason, stacktrace) do
    case Exception.normalize(:error, reason, stacktrace) do
      # The error of a failed `!`.
      %ErlangError{original: error} -> describe_error(error)
      exception -> Exception.message(exception)
    end
  end

  # An error of the program, with the names that the program uses.
  defp describe_error(error) do
    case JsonSchema.encode_for_log(error) do
      # A variant that more than one enum has, such as NotFound.
      ":" <> name when is_atom(error) -> Macro.camelize(name)
      form -> describe_value(form)
    end
  end

  defp describe_value(text) when is_binary(text), do: text

  defp describe_value(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _not_text} -> inspect(value)
    end
  end

  # ------------------------------------------------------------------
  # Called from Elixir
  # ------------------------------------------------------------------

  @doc """
  Starts an agent process. Called by the generated `start_link/1`.

  `module` is the compiled agent module atom.
  `args` is the map of initial parameters passed to `on start(...)`.
  """
  @spec start(module(), map()) :: {:ok, pid()} | {:error, term()}
  def start(module, args) do
    :gen_statem.start(__MODULE__, {module, args, %{}}, [])
  end

  @doc """
  Starts an agent process that is linked to the caller.

  Options:
  - `:instance_id`: an id from `new_instance_id/0`, for a caller that needs to know it
  - `:notify`: a function that the agent calls with `:started` when `on start` has ended,
    before the first phase, and with `{:ended, reason}` when it ends, with the reason in
    words. An agent that is killed or shut down from outside does not get to do that.
  """
  @spec start_link(module(), map(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(module, args, opts \\ []) do
    init = opts |> Keyword.take([:instance_id, :notify]) |> Map.new()
    :gen_statem.start_link(__MODULE__, {module, args, init}, [])
  end

  @doc """
  Returns the instance id of the agent, which the event log and the keys of its
  memory have too.
  """
  @spec instance_id(pid()) :: String.t()
  def instance_id(pid) do
    :gen_statem.call(pid, :instance_id)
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

  A resume follows the phase graph like any transition: the phase that suspended
  must have an arrow to `next_phase`. An agent that was suspended in `on start` can
  go to any phase it declares.
  """
  @spec resume(pid(), atom()) ::
          :ok
          | {:error, :not_suspended}
          | {:error, {:invalid_transition, from :: atom(), to :: atom(), allowed :: [atom()]}}
  def resume(pid, next_phase) do
    :gen_statem.call(pid, {:resume, next_phase, :any})
  end

  # ------------------------------------------------------------------
  # gen_statem callbacks
  # ------------------------------------------------------------------

  @behaviour :gen_statem

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({module, args, init}) do
    instance_id = Map.get_lazy(init, :instance_id, &new_instance_id/0)

    # Store in process dictionary so Memory module can scope keys transparently
    Process.put(:skein_agent_instance_id, instance_id)
    Process.put(:skein_agent_name, agent_name(module))
    AgentSupervisor.register(instance_id, module)

    data = %{
      module: module,
      state: Map.take(args, module.__state_fields__()),
      events: [],
      args: args,
      suspension: nil,
      instance_id: instance_id,
      agent_name: agent_name(module),
      notify: Map.get(init, :notify, fn _what -> :ok end)
    }

    case init do
      %{context: install_context, reply_to: reply_to} ->
        install_context.()
        {:ok, :__starting__, data, [{:next_event, :internal, {:start, reply_to}}]}

      _from_elixir ->
        case run_start(data) do
          {:next_state, phase, data, actions} ->
            data.notify.(:started)
            {:ok, phase, data, actions}

          {:stop, reason, _data} ->
            {:stop, reason}
        end
    end
  end

  @impl true
  # Internal event to execute the phase handler after a transition
  def handle_event(:internal, :execute_phase, phase, data), do: run_phase(phase, data)

  # `on start`, for a caller that waits for it.
  def handle_event(:internal, {:start, {caller, ref}}, :__starting__, data) do
    next = run_start(data)

    send(
      caller,
      {ref, with({:stop, reason, _data} <- next, do: {:error, reason}, else: (_ -> :started))}
    )

    next
  catch
    kind, reason ->
      send(caller, {ref, {:error, {reason, __STACKTRACE__}}})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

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

  def handle_event({:call, from}, :instance_id, _phase, data) do
    {:keep_state, data, [{:reply, from, data.instance_id}]}
  end

  def handle_event({:call, from}, :is_suspended, _phase, data) do
    {:keep_state, data, [{:reply, from, data.suspension != nil}]}
  end

  def handle_event({:call, from}, :get_suspend_reason, _phase, data) do
    {:keep_state, data, [{:reply, from, data.suspension && data.suspension.reason}]}
  end

  # Resume: `which` is the suspension that the caller has seen, or `:any`.
  def handle_event({:call, from}, {:resume, next_phase, which}, _phase, data) do
    case check_resume(data, next_phase, which) do
      :ok ->
        AgentSupervisor.put_suspension(data.instance_id, nil)

        {:next_state, next_phase, %{data | suspension: nil},
         [{:reply, from, :ok}, {:next_event, :internal, :execute_phase}]}

      {:error, _} = refused ->
        {:keep_state, data, [{:reply, from, refused}]}
    end
  end

  # Fallback — ignore unknown events
  def handle_event(_event_type, _event, _phase, data) do
    {:keep_state, data}
  end

  @impl true
  def terminate(reason, _phase, data), do: data.notify.({:ended, describe_end(reason)})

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
        suspension = %{ref: make_ref(), handler: handler, reason: reason}
        AgentSupervisor.put_suspension(data.instance_id, suspension.ref)
        {:next_state, :suspended, %{data | suspension: suspension}, []}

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
            "#{describe_handler(handler, data.module)} ended without transition, stop or suspend"
        )

        stay = if handler == :on_start, do: :__idle__, else: handler
        {:next_state, stay, data, []}
    end
  end

  defp check_resume(%{suspension: nil}, _next_phase, _which), do: {:error, :not_suspended}

  # It was resumed after the caller looked, and is suspended for another reason now.
  defp check_resume(%{suspension: %{ref: ref}}, _next_phase, which) when which not in [:any, ref],
    do: {:error, :not_suspended}

  defp check_resume(%{suspension: %{handler: handler}, module: module}, next_phase, _which) do
    phases = module.__phases__()

    allowed =
      if handler == :on_start,
        do: Enum.map(phases, & &1.name),
        else: Enum.find_value(phases, [], &(&1.name == handler && &1.transitions))

    if next_phase in allowed,
      do: :ok,
      else: {:error, {:invalid_transition, handler, next_phase, allowed}}
  end

  defp describe_handler(:on_start, _module), do: "'on start'"

  defp describe_handler(phase, module),
    do: "the handler of phase '#{phase_name(module, phase)}'"

  # A phase as the program writes it. The state machine has it in lower case.
  defp phase_name(module, phase) do
    phase = Atom.to_string(phase)
    names = get_in(module.__enums__(), ["Phase", "x-skein-variants"]) || %{}
    names |> Map.keys() |> Enum.find(phase, &(String.downcase(&1) == phase))
  end

  defp agent_name(module), do: module |> Atom.to_string() |> String.split(".") |> List.last()

  @doc """
  A new instance id: 16 random bytes in hexadecimal. `Skein.Runtime.Memory` uses it to
  keep the memory of each agent apart, and the event log to say which agent it was.
  """
  @spec new_instance_id() :: String.t()
  def new_instance_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
