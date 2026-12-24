defmodule Skein.Runtime.Agent do
  @moduledoc """
  Runs an agent as a `:gen_statem`.

  Its state is the phase, and its data has the fields of `state { ... }` and the events that
  it emitted. A `transition` goes to the next state with an internal event,
  `:execute_phase`, which then runs the handler of that phase. While a handler runs, the
  process answers nobody.

  ## How a handler ends

  `transition`, `stop` and `suspend` leave the handler from wherever they are, by
  throwing. `run_handler/1` catches that and says how the handler ended. Any other
  end is `{:value, value}`, so no value of a program can be taken for a transition.

  A handler that ends with an `Err` takes the agent down, with the error in the reason. So
  does a transition from one phase to another that the phase graph has no arrow for. After
  any other value the agent stays where it is, and a warning in the log says so.

  ## Its life in the event log

  Every agent writes what happens to it to the event log, as events of the kind
  `:agent`, with its name and its id:

  | Method | When | With |
  |---|---|---|
  | `start` | `on start` has ended, or the agent did not start | `outcome`, `error` |
  | `transition` | it goes to another phase | `phase`, `to` |
  | `suspend` | it waits for a person | `phase`, `reason` |
  | `resume` | somebody sent it on, or tried to | `phase`, `to`, `outcome`, `error` |
  | `idle` | a handler ended without saying what comes next | `phase` |
  | `stop` | it is done | `phase`, `outcome` |
  | `crash` | it failed | `phase`, `outcome`, `error` |

  An agent that is killed, or that ends together with the service, has no time to
  write anything.

  ## What the compiler makes of an agent

  - `start_link/1`: calls `start_link/2` here, with the module
  - `__phases__/0`: the phases, and to which others each may go
  - `__enums__/0`: the JSON Schema of the `Phase` enum
  - `__state_fields__/0`: the parameters of `on start` that the agent keeps as its state
  - `__start_handler__/2`: the body of `on start(...)`
  - `__phase_handler__/3`: the bodies of the `on phase(...)` handlers
  """

  require Logger

  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.Capability
  alias Skein.Runtime.EndlessWorkError
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Replay
  alias Skein.Runtime.Run
  alias Skein.Runtime.SpawnContext
  alias Skein.Runtime.TestPolicy
  alias Skein.Runtime.Trace

  # Thrown to leave a handler, and caught by `run_handler/1`. A program cannot
  # throw, so it cannot make one of these.
  @leave :"$skein_leave_handler"

  # Process dictionary keys: the events of the handler that runs, and its phase.
  @emitted :skein_agent_emitted
  @phase :skein_agent_phase

  # Stands for `on start` where the name of a phase could be too. No phase can be called
  # this, because its name has no space.
  @on_start :"on start"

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
  ended. The phases run after that. A test waits for them, and a running service
  does not.
  """
  @spec start_instance(module(), map(), String.t() | nil, [map()]) ::
          {:ok, String.t()} | {:error, String.t()}
  def start_instance(module, args, pool, capabilities) do
    with :ok <- Capability.check_scoped("process.spawn", pool, capabilities) do
      started_at = now()
      recorded = recorded_start(module)
      # In a golden test an agent has the id that it had in the recording.
      instance_id = recorded["instance_id"] || new_instance_id()
      reply_to = {self(), make_ref()}

      init = %{
        instance_id: instance_id,
        context: SpawnContext.bind_part(fn -> :ok end, instance_id),
        reply_to: reply_to,
        recorded_start: recorded,
        starter: Run.context(),
        pool: pool
      }

      with {:ok, pid} <-
             AgentSupervisor.start_agent(
               {:gen_statem, :start_link, [__MODULE__, {module, args, init}, []]}
             ),
           :started <- await_start(pid, reply_to) do
        settle(pid, module, instance_id)
        {:ok, instance_id}
      else
        # These fail the test, as they do without an agent. No program sees them as an Err.
        {:failed, {%LiveEffectError{} = error, _stacktrace}} ->
          raise error

        {:failed, {:shutdown, error}} when is_exception(error) ->
          raise error

        :timeout ->
          name = name_with_id(module, instance_id)
          raise EndlessWorkError.still_at_work(name, TestPolicy.wait_limit())

        {:failed, reason} ->
          {:error, "#{agent_name(module)} did not start: #{describe_reason(reason)}"}

        # There was no process, or it was killed, so nobody else can log it.
        {:error, reason} ->
          reason = describe_reason(reason)
          about = %{agent: agent_name(module), instance_id: instance_id, pool: pool}
          log_start(about, Run.context(), started_at, reason)
          {:error, "#{agent_name(module)} did not start: #{reason}"}
      end
    end
  end

  defp recorded_start(module) do
    with {:ok, start} <- Replay.next_event(:agent, %{method: :start, agent: agent_name(module)}),
         do: start,
         else: (:no_replay -> nil)
  end

  # In a test, waits until the agent has nothing left to do. It answers a call only then.
  defp settle(pid, module, instance_id) do
    TestPolicy.settle(name_with_id(module, instance_id), fn limit ->
      try do
        :gen_statem.call(pid, :instance_id, limit)
      catch
        :exit, {:timeout, _call} -> :timeout
        :exit, _ended -> :ok
      end
    end)
  end

  defp name_with_id(module, instance_id), do: "#{agent_name(module)} (id #{instance_id})"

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
      {^ref, {:failed, _reason} = failed} ->
        receive do: ({:DOWN, ^monitor, :process, ^pid, _reason} -> failed)

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    after
      TestPolicy.wait_limit() -> :timeout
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
      with {:ok, pid, suspension} when suspension != nil <-
             AgentSupervisor.find(module, instance_id),
           :ok <- request_resume(pid, phase, suspension, {module, instance_id}) do
        settle(pid, module, instance_id)
        {:ok, instance_id}
      else
        refused ->
          reason = describe_refusal(refused, module, instance_id)

          # An agent that is resumed logs that itself.
          EventStore.append(%{
            kind: :agent,
            method: :resume,
            agent: agent_name(module),
            instance_id: instance_id,
            to: phase_name(module, phase),
            pool: pool,
            outcome: :error,
            error: reason
          })

          {:error, reason}
      end
    end
  end

  # Two people can approve at the same moment. The agent answers the second one only
  # after the phase that the first one sent it to, so this does not wait for that.
  defp request_resume(pid, phase, suspension, {module, instance_id}) do
    unchanged? = fn -> AgentSupervisor.find(module, instance_id) == {:ok, pid, suspension} end
    request = :gen_statem.send_request(pid, {:resume, phase, suspension, TestPolicy.test()})

    case await_answer(request, unchanged?) do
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
    "No #{agent_name(module)} with id '#{id}' is running. It has finished or crashed, the " <>
      "service was restarted, or the id is wrong"
  end

  defp describe_refusal({:error, {:invalid_transition, _, _, _} = wrong}, module, id),
    do: "#{agent_name(module)} '#{id}' #{describe_wrong_step(wrong, module)}"

  defp describe_refusal(_not_suspended, module, id),
    do: "#{agent_name(module)} '#{id}' is not suspended, so there is nothing to resume"

  defp describe_wrong_step({:invalid_transition, handler, to, allowed}, module) do
    from =
      if handler == @on_start, do: "'on start'", else: "phase '#{phase_name(module, handler)}'"

    allowed = Enum.map_join(allowed, ", ", &phase_name(module, &1))
    allowed = if allowed == "", do: "nowhere", else: "only to: #{allowed}"

    "cannot go from #{from} to '#{phase_name(module, to)}'. The phase graph lets it go #{allowed}"
  end

  # The start of an agent is something that its starter did, so it is part of the run of
  # the starter. An agent that nobody in a run started is the start of a run.
  defp log_start(about, starter, started_at, error) do
    event =
      Map.merge(about, %{
        kind: :agent,
        method: :start,
        duration_us: now() - started_at,
        outcome: if(error, do: :error, else: :ok)
      })

    starter
    |> Map.put_new(:run, about.instance_id)
    |> Run.within(fn ->
      EventStore.append(if(error, do: Map.put(event, :error, error), else: event))
    end)
  end

  # Everything after the start.
  defp log(data, method, fields) do
    event = data |> about() |> Map.merge(fields) |> Map.merge(%{kind: :agent, method: method})
    EventStore.append(event)
    event
  end

  # Which agent an event is about.
  defp about(data) do
    Map.merge(data.supervised, %{agent: data.agent_name, instance_id: data.instance_id})
  end

  # The same as `log/3`, for what a golden test compares with its recording.
  defp log_step(data, method, fields) do
    event = log(data, method, fields)
    Replay.next_event(:agent, event)
    event
  end

  # An error that fails the test is the result of the test. The agent ends, but OTP should
  # not report a crash next to it.
  defp or_fail_test(data, fun) do
    fun.()
  catch
    :error, error ->
      if TestPolicy.fail_test(error),
        do: {:stop, {:shutdown, error}, data},
        else: :erlang.raise(:error, error, __STACKTRACE__)
  end

  @doc """
  An event of an agent as one line of text, for people. It ends with the id, which is
  what `RefundAgent.resume` needs. What the event does not have is left out.
  """
  @spec describe_event(map()) :: String.t()
  def describe_event(event) do
    event = Map.new(event, fn {key, value} -> {to_string(key), value} end)
    event = if event["agent"], do: event, else: Map.put(event, "agent", "An agent")
    # Before a golden test has found the start in its recording, there is none.
    id = if event["instance_id"], do: " (id #{event["instance_id"]})", else: ""

    (sentence(to_string(event["method"]), event) <> id)
    |> String.replace(~r/[[:cntrl:]\s]+/u, " ")
  end

  # A reason can hold a whole response body.
  @longest_reason 2_000

  defp sentence("start", %{"outcome" => failed} = event) when failed in [:error, "error"],
    do: "#{event["agent"]} did not start#{because(event["error"])}"

  defp sentence("start", %{"supervisor" => supervisor} = event) when supervisor != nil,
    do: "#{event["agent"]} started by supervisor '#{supervisor}'"

  defp sentence("start", event), do: "#{event["agent"]} started"
  defp sentence("transition", event), do: "#{event["agent"]} went#{from(event)}#{to(event)}"

  defp sentence("suspend", event),
    do: "#{event["agent"]} suspended#{in_phase(event)}#{because(event["reason"])}"

  # The reason names the agent.
  defp sentence("resume", %{"error" => error}) when error != nil,
    do: "Resume refused#{because(error)}"

  defp sentence("resume", event),
    do: "#{event["agent"]} was resumed and went#{from(event)}#{to(event)}"

  defp sentence("idle", event) do
    "#{event["agent"]} does nothing more#{in_phase(event)}: " <>
      "the handler ended without transition, stop or suspend"
  end

  defp sentence("stop", event), do: "#{event["agent"]} finished#{in_phase(event)}"

  defp sentence("crash", event),
    do: "#{event["agent"]} crashed#{in_phase(event)}#{because(event["error"])}"

  # In a recording that a person wrote.
  defp sentence("", event), do: "#{event["agent"]} did something"
  defp sentence(method, event), do: "#{event["agent"]} did '#{method}'"

  defp from(%{"phase" => phase}) when phase != nil, do: " from #{phase}"
  defp from(_on_start_or_not_said), do: ""
  defp to(%{"to" => phase}) when phase != nil, do: " to #{phase}"
  defp to(_not_said), do: " to another phase"
  defp in_phase(%{"phase" => nil}), do: " in 'on start'"
  defp in_phase(%{"phase" => phase}), do: " in #{phase}"
  defp in_phase(_not_said), do: ""

  defp because(nil), do: ""

  # A person can write an error as a JSON object.
  defp because(reason) do
    text = Trace.error_text(reason)

    if String.length(text) > @longest_reason,
      do: ": #{String.slice(text, 0, @longest_reason)}...",
      else: ": #{text}"
  end

  defp describe_reason({:handler_failed, _handler, error}), do: Trace.error_text(error)
  defp describe_reason({reason, [_ | _] = stacktrace}), do: Trace.crash_text(reason, stacktrace)
  defp describe_reason(reason), do: inspect(reason)

  # ------------------------------------------------------------------
  # Called from Elixir
  # ------------------------------------------------------------------

  @doc """
  Starts an agent process that is not linked to the caller. `args` is a map of the
  parameters of `on start(...)`.
  """
  @spec start(module(), map()) :: {:ok, pid()} | {:error, term()}
  def start(module, args) do
    :gen_statem.start(__MODULE__, {module, args, %{}}, [])
  end

  @doc """
  Starts an agent process that is linked to the caller.

  `supervised` is what a supervisor wants to find in the events that the agent logs
  about itself.
  """
  @spec start_link(module(), map(), map()) :: {:ok, pid()} | {:error, term()}
  def start_link(module, args, supervised \\ %{}) do
    :gen_statem.start_link(__MODULE__, {module, args, %{supervised: supervised}}, [])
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
  Returns the phase that the agent is in, in lower case, or `:suspended`.
  """
  @spec get_phase(pid()) :: atom()
  def get_phase(pid) do
    :gen_statem.call(pid, :get_phase)
  end

  @doc """
  Returns the fields of `state { ... }` with their values.
  """
  @spec get_state(pid()) :: map()
  def get_state(pid) do
    :gen_statem.call(pid, :get_state)
  end

  @doc """
  Returns the events that the agent emitted, oldest first.
  """
  @spec get_events(pid()) :: [map()]
  def get_events(pid) do
    :gen_statem.call(pid, :get_events)
  end

  @doc """
  If the agent is suspended.
  """
  @spec is_suspended?(pid()) :: boolean()
  def is_suspended?(pid) do
    :gen_statem.call(pid, :is_suspended)
  end

  @doc """
  Returns why the agent is suspended, or `nil` if it is not.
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
    :gen_statem.call(pid, {:resume, next_phase, :any, TestPolicy.test()})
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

    # `Skein.Runtime.Memory` keeps the memory of each agent apart by these.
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
      recorded_start: init[:recorded_start],
      starter: Map.get_lazy(init, :starter, &Run.context/0),
      pool: init[:pool],
      supervised: init[:supervised] || %{}
    }

    case init do
      %{context: install_context, reply_to: reply_to} ->
        install_context.()
        {:ok, :__starting__, data, [{:next_event, :internal, {:start, reply_to}}]}

      _from_elixir ->
        Run.put(Run.part(data.starter, instance_id))

        case run_start(data) do
          {:next_state, phase, data, actions} -> {:ok, phase, data, actions}
          {:stop, reason, _data} -> {:stop, reason}
        end
    end
  end

  @impl true
  def handle_event(:internal, :execute_phase, phase, data),
    do: or_fail_test(data, fn -> run_phase(phase, data) end)

  # `on start`, for a caller that waits for it.
  def handle_event(:internal, {:start, {caller, ref}}, :__starting__, data) do
    next = or_fail_test(data, fn -> run_start(data) end)

    send(
      caller,
      {ref, with({:stop, reason, _data} <- next, do: {:failed, reason}, else: (_ -> :started))}
    )

    next
  catch
    kind, reason ->
      send(caller, {ref, {:failed, {reason, __STACKTRACE__}}})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # The end of an agent that stopped in `on start`.
  def handle_event(:internal, :finish, _phase, data), do: {:stop, :normal, data}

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

  # Resume: `which` is the suspension that the caller has seen, or `:any`. `test` is the test
  # that the caller belongs to.
  def handle_event({:call, from}, {:resume, next_phase, which, test}, _phase, data) do
    case check_resume(data, next_phase, which) do
      :ok ->
        AgentSupervisor.put_suspension(data.instance_id, nil)
        TestPolicy.put_test(test)

        step = %{
          phase: handler_phase(data.suspension.handler, data),
          to: phase_name(data.module, next_phase),
          outcome: :ok
        }

        or_fail_test(data, fn ->
          log_step(data, :resume, step)

          {:next_state, next_phase, %{data | suspension: nil},
           [{:reply, from, :ok}, {:next_event, :internal, :execute_phase}]}
        end)

      {:error, _} = refused ->
        {:keep_state, data, [{:reply, from, refused}]}
    end
  end

  def handle_event(_event_type, _event, _phase, data) do
    {:keep_state, data}
  end

  @impl true
  # A failed `on start` has been logged as such.
  def terminate(_reason, :__starting__, _data), do: :ok

  def terminate(:normal, _phase, data) do
    step = %{phase: current_phase(data), outcome: :ok}
    or_fail_test(data, fn -> log_step(data, :stop, step) end)
  end

  # Not for the golden test to compare: it has failed already.
  def terminate({:shutdown, error}, _phase, data) when is_exception(error) do
    error = Exception.message(error)
    log(data, :crash, %{phase: current_phase(data), outcome: :error, error: error})
  end

  def terminate(reason, _phase, data) do
    error =
      case reason do
        {:handler_failed, _handler, _error} -> describe_reason(reason)
        _raised -> Trace.crash_text(reason, [])
      end

    step = %{phase: current_phase(data), outcome: :error, error: error}
    or_fail_test(data, fn -> log_step(data, :crash, step) end)
  end

  # ------------------------------------------------------------------
  # Running a handler
  # ------------------------------------------------------------------

  defp run_start(data) do
    Process.put(@phase, @on_start)
    started_at = now()

    {outcome, _events} =
      ended =
      try do
        data.args
        |> data.module.__start_handler__(data.state)
        |> follow_graph(@on_start, data.module)
      catch
        kind, reason ->
          log_start(data, started_at, Trace.crash_text(reason, __STACKTRACE__))
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    error =
      with {:value, {:error, error}} <- outcome, do: Trace.error_text(error), else: (_ -> nil)

    log_start(data, started_at, error)
    after_handler(ended, @on_start, data)
  end

  defp log_start(data, started_at, error) do
    data |> about() |> Map.put(:pool, data.pool) |> log_start(data.starter, started_at, error)
    outcome = if error, do: :error, else: :ok
    Replay.compare(data.recorded_start, %{outcome: outcome, error: error})
  end

  defp run_phase(phase, data) do
    Process.put(@phase, phase)

    phase
    |> data.module.__phase_handler__(data.state, data.events)
    |> follow_graph(phase, data.module)
    |> after_handler(phase, data)
  end

  # The compiler has checked every `transition`. This is for a mistake of the compiler, and
  # for code that it did not make. The handler has then failed, as with an `Err`.
  defp follow_graph({{:transition, next_phase}, events} = ended, handler, module) do
    case check_arrow(handler, next_phase, module) do
      :ok -> ended
      {:error, wrong} -> {{:value, {:error, describe_wrong_step(wrong, module)}}, events}
    end
  end

  defp follow_graph(ended, _handler, _module), do: ended

  # What gen_statem does next.
  defp after_handler({outcome, events}, handler, data) do
    data = %{data | events: data.events ++ events}

    case outcome do
      {:transition, next_phase} ->
        log_step(data, :transition, %{
          phase: handler_phase(handler, data),
          to: phase_name(data.module, next_phase)
        })

        {:next_state, next_phase, data, [{:next_event, :internal, :execute_phase}]}

      {:suspend, reason} ->
        suspension = %{ref: make_ref(), handler: handler, reason: reason}
        AgentSupervisor.put_suspension(data.instance_id, suspension.ref)
        event = log_step(data, :suspend, %{phase: handler_phase(handler, data), reason: reason})
        Logger.info(describe_event(event))
        {:next_state, :suspended, %{data | suspension: suspension}, []}

      # A process cannot end as part of a start that works.
      :stop when handler == @on_start ->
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

        log_step(data, :idle, %{phase: handler_phase(handler, data)})

        stay = if handler == @on_start, do: :__idle__, else: handler
        {:next_state, stay, data, []}
    end
  end

  defp check_resume(%{suspension: nil}, _next_phase, _which), do: {:error, :not_suspended}

  # It was resumed after the caller looked, and is suspended for another reason now.
  defp check_resume(%{suspension: %{ref: ref}}, _next_phase, which) when which not in [:any, ref],
    do: {:error, :not_suspended}

  defp check_resume(%{suspension: %{handler: handler}, module: module}, next_phase, _which),
    do: check_arrow(handler, next_phase, module)

  # `on start` can go to any phase.
  defp check_arrow(handler, next_phase, module) do
    phases = module.__phases__()

    allowed =
      if handler == @on_start,
        do: Enum.map(phases, & &1.name),
        else: Enum.find_value(phases, [], &(&1.name == handler && &1.transitions))

    if next_phase in allowed,
      do: :ok,
      else: {:error, {:invalid_transition, handler, next_phase, allowed}}
  end

  defp describe_handler(@on_start, _module), do: "'on start'"

  defp describe_handler(phase, module),
    do: "the handler of phase '#{phase_name(module, phase)}'"

  defp handler_phase(@on_start, _data), do: nil
  defp handler_phase(phase, data), do: phase_name(data.module, phase)

  # The phase of the last handler that ran.
  defp current_phase(data), do: handler_phase(Process.get(@phase), data)

  # A phase as the program writes it. The state machine has it in lower case.
  defp phase_name(module, phase) do
    phase = Atom.to_string(phase)
    names = get_in(module.__enums__(), ["Phase", "x-skein-variants"]) || %{}
    names |> Map.keys() |> Enum.find(phase, &(String.downcase(&1) == phase))
  end

  defp now, do: System.monotonic_time(:microsecond)

  defp agent_name(module), do: module |> Atom.to_string() |> String.split(".") |> List.last()

  # 16 random bytes in hexadecimal. `Skein.Runtime.Memory` uses it to keep the memory of
  # each agent apart, and the event log to say which agent it was.
  defp new_instance_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
