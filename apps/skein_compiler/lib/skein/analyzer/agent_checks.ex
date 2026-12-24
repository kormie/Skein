defmodule Skein.Analyzer.AgentChecks do
  @moduledoc """
  The checks that are about agents.

  - The phase graph: arrows to phases that exist (E0030), a way to each phase
    (E0031), a handler for each phase (E0032), and a phase for each handler (E0030).
  - Each `transition(...)` follows an arrow of the graph (E0030, or E0033 in an
    agent without phases).
  - What only a handler of an agent can do: `transition()` (E0033), `suspend()`
    (E0034), `stop()` (E0036) and `emit` (E0039).
  - `start` and `resume` of an agent.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error

  @handler_hint "Move this to an agent handler (on start/on phase). A function can return a " <>
                  "value for the handler to match on"

  # ------------------------------------------------------------------
  # State
  # ------------------------------------------------------------------

  @doc "The parameters of `on start`. An agent may have no such handler."
  @spec start_params(AST.Agent.t()) :: [AST.Field.t()]
  def start_params(%AST.Agent{handlers: handlers}) do
    case Enum.find(handlers, &(&1.kind == :start)) do
      %AST.AgentHandler{params: params} -> params || []
      nil -> []
    end
  end

  @doc """
  The `state` of an agent as a record. It has the declared fields that `on start`
  fills: the ones with a parameter of the same name. No other field ever gets a
  value. The record is called "state", which no type in a program can be called.
  """
  @spec state_record(AST.Agent.t()) :: AST.TypeDecl.t()
  def state_record(%AST.Agent{state: state, meta: meta} = agent) do
    params = MapSet.new(start_params(agent), & &1.name)
    filled = Enum.filter(state || [], &(&1.name in params))
    %AST.TypeDecl{name: "state", fields: filled, constraints: [], meta: meta}
  end

  # ------------------------------------------------------------------
  # Phase transition validation
  # ------------------------------------------------------------------

  @doc """
  Validate that every declared phase transition targets a known Phase
  variant (E0030) and warn of phases that are never reached (E0031).
  """
  @spec validate_phase_transitions(AST.Agent.t(), map()) :: [Error.t()]
  def validate_phase_transitions(%AST.Agent{phases: nil}, _env), do: []

  def validate_phase_transitions(
        %AST.Agent{phases: %AST.EnumDecl{variants: variants}} = agent,
        env
      ) do
    variant_names = MapSet.new(variants, & &1.name)

    Enum.flat_map(variants, fn %AST.Variant{name: source, transitions: targets, meta: vmeta} ->
      Enum.flat_map(targets, fn target ->
        if MapSet.member?(variant_names, target) do
          []
        else
          [
            %Error{
              code: "E0030",
              severity: :error,
              message:
                "Invalid phase transition: '#{source}' declares transition to unknown phase '#{target}'",
              location: Analyzer.location_from_meta(vmeta, env.file),
              fix_hint: "Add '#{target}' as a Phase variant or remove the transition",
              fix_code: "#{target} -> []",
              fix_changes: :rules
            }
          ]
        end
      end)
    end) ++ check_unreachable_phases(agent, env)
  end

  defp check_unreachable_phases(%AST.Agent{phases: %{variants: variants}} = agent, env) do
    arrows = Map.new(variants, &{&1.name, &1.transitions})
    reached = follow_arrows(first_phases(agent), arrows, MapSet.new())

    for %AST.Variant{name: name} <- variants, name not in reached do
      %Error{
        code: "E0031",
        severity: :warning,
        message:
          "Phase '#{name}' is never reached: no arrows lead to it from where the agent begins",
        location: Analyzer.location_from_meta(agent.meta, env.file),
        fix_hint:
          "Go to it in 'on start', add an arrow to it from a phase that is reached, or delete it",
        fix_code: "SomePhase -> [#{name}]",
        fix_changes: :rules
      }
    end
  end

  defp follow_arrows([], _arrows, reached), do: reached

  defp follow_arrows([phase | rest], arrows, reached) do
    if phase in reached,
      do: follow_arrows(rest, arrows, reached),
      else: follow_arrows(Map.get(arrows, phase, []) ++ rest, arrows, MapSet.put(reached, phase))
  end

  # Where the agent can begin: the phases that `on start` goes to. If that suspends, a
  # resume can go to any phase. A name that is no phase is an error of its own, and then
  # nobody knows which one was meant.
  defp first_phases(%AST.Agent{handlers: handlers, phases: %{variants: variants}}) do
    phases = Enum.map(variants, & &1.name)

    case Enum.find(handlers, &(&1.kind == :start)) do
      # It cannot be started yet. The first phase is the best guess.
      nil ->
        Enum.take(phases, 1)

      on_start ->
        first = Enum.map(transitions(on_start), & &1.phase)
        suspends? = Enum.any?(AST.walk(on_start), &is_struct(&1, AST.Suspend))
        if suspends? or Enum.any?(first, &(&1 not in phases)), do: phases, else: first
    end
  end

  # ------------------------------------------------------------------
  # Phase handler checking
  # ------------------------------------------------------------------

  @doc """
  Check that every phase has an `on phase(...)` handler (E0032), and that every such
  handler is for a phase that exists (E0030).
  """
  @spec check_phase_handlers(AST.Agent.t(), map()) :: [Error.t()]
  def check_phase_handlers(%AST.Agent{phases: phases, handlers: handlers, meta: meta}, env) do
    declared = if phases, do: Enum.map(phases.variants, & &1.name), else: []
    handled = for %AST.AgentHandler{kind: :phase, phase: phase} <- handlers, do: phase
    without_handler = Enum.reject(declared, &(&1 in handled))

    # With the phase each of them was probably meant for
    lost_handlers =
      for %AST.AgentHandler{kind: :phase, phase: phase} = handler <- handlers,
          phase not in declared,
          do: {handler, Analyzer.similar_name(phase, without_handler)}

    # A typo in the name of a handler is one mistake, so it gets one error
    missing = without_handler -- Enum.map(lost_handlers, &elem(&1, 1))

    Enum.map(lost_handlers, &lost_handler_error(&1, env)) ++
      Enum.map(missing, &missing_handler_error(&1, meta, env))
  end

  defp lost_handler_error({%AST.AgentHandler{phase: phase, meta: meta}, suggestion}, env) do
    %Error{
      code: "E0030",
      severity: :error,
      message: "There is no phase '#{phase}', so this handler never runs",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint:
        if(suggestion,
          do: "Did you mean '#{suggestion}'? That phase has no handler",
          else: "Delete this handler, or add the phase to 'enum Phase'"
        ),
      fix_code: if(suggestion, do: "on phase(Phase.#{suggestion})"),
      fix_changes: if(suggestion, do: :code, else: :rules)
    }
  end

  defp missing_handler_error(phase, meta, env) do
    %Error{
      code: "E0032",
      severity: :error,
      message: "Phase '#{phase}' has no handler — add 'on phase(Phase.#{phase}) -> { ... }'",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: "Add a handler for this phase",
      fix_code: "on phase(Phase.#{phase}) -> { ... }",
      fix_changes: :code
    }
  end

  # ------------------------------------------------------------------
  # Transition call validation
  # ------------------------------------------------------------------

  @doc """
  Validate `transition()` calls in handler bodies against the declared
  Phase enum and its transition table (E0030/E0033).
  """
  @spec validate_transition_calls(AST.Agent.t(), map()) :: [Error.t()]
  def validate_transition_calls(%AST.Agent{phases: nil, handlers: handlers}, env) do
    Enum.map(Enum.flat_map(handlers, &transitions/1), fn %AST.Transition{meta: tmeta} ->
      %Error{
        code: "E0033",
        severity: :error,
        message: "transition() used but no Phase enum is defined in this agent",
        location: Analyzer.location_from_meta(tmeta, env.file),
        fix_hint: "Define an 'enum Phase { ... }' in the agent",
        fix_code: "enum Phase { Start -> [] }",
        fix_changes: :rules
      }
    end)
  end

  def validate_transition_calls(
        %AST.Agent{phases: %AST.EnumDecl{variants: variants}, handlers: handlers},
        env
      ) do
    transition_map =
      Map.new(variants, fn %AST.Variant{name: name, transitions: targets} ->
        {name, targets}
      end)

    variant_names = MapSet.new(variants, & &1.name)

    Enum.flat_map(handlers, fn handler ->
      source_phase =
        case handler do
          %AST.AgentHandler{kind: :start} -> :start
          %AST.AgentHandler{kind: :phase, phase: phase} -> phase
        end

      Enum.flat_map(transitions(handler), fn %AST.Transition{phase: target_phase, meta: tmeta} ->
        cond do
          not MapSet.member?(variant_names, target_phase) ->
            [
              %Error{
                code: "E0030",
                severity: :error,
                message: "Transition to unknown phase '#{target_phase}'",
                location: Analyzer.location_from_meta(tmeta, env.file),
                fix_hint:
                  if(variants == [],
                    do: "This agent has no phases. Declare them in its 'enum Phase { ... }'",
                    else: "The phases are: #{Enum.join(variant_names, ", ")}"
                  ),
                fix_changes: if(variants == [], do: :rules)
              }
              |> Analyzer.with_similar(target_phase, variant_names, &"transition(Phase.#{&1})")
            ]

          # `on start` can go to any phase, and a handler for a phase that does not
          # exist has an error already
          source_phase == :start or not MapSet.member?(variant_names, source_phase) ->
            []

          true ->
            allowed = Map.get(transition_map, source_phase, [])

            if target_phase in allowed do
              []
            else
              allowed_list = Enum.join(allowed, ", ")
              known = Enum.filter(allowed, &(&1 in variant_names))

              [
                %Error{
                  code: "E0030",
                  severity: :error,
                  message:
                    "Invalid transition: Phase.#{source_phase} cannot transition to Phase.#{target_phase}. Allowed targets: [#{allowed_list}]",
                  location: Analyzer.location_from_meta(tmeta, env.file),
                  fix_hint: transition_hint(allowed, variant_names),
                  # The hint repairs the code. This widens the phase graph, for
                  # a person who decides that the graph is what is wrong.
                  fix_code: "#{source_phase} -> [#{Enum.join(known ++ [target_phase], ", ")}]",
                  fix_changes: :rules
                }
              ]
            end
        end
      end)
    end)
  end

  # Never sends anyone to a phase that does not exist: with a typo in the graph, the
  # call may be what is right.
  defp transition_hint(allowed, phases) do
    {known, unknown} = Enum.split_with(allowed, &(&1 in phases))

    cond do
      known != [] ->
        "Go to an allowed phase instead: #{Enum.join(known, ", ")}"

      unknown != [] ->
        "Correct the phase graph first: there is no phase #{Enum.join(unknown, " or ")}"

      true ->
        "This phase is final: remove the transition"
    end
  end

  # Every transition of a handler, wherever it is.
  defp transitions(%AST.AgentHandler{} = handler),
    do: for(%AST.Transition{} = transition <- AST.walk(handler), do: transition)

  # ------------------------------------------------------------------
  # Where an emit may be
  # ------------------------------------------------------------------

  @doc """
  Reject an `emit` where a value is needed (E0020), because it has none. That leaves
  a line of its own, and the end of an arm or a handler whose value nobody uses.
  """
  @spec check_emit_positions([AST.AgentHandler.t()], map()) :: [Error.t()]
  def check_emit_positions(handlers, env) do
    for handler <- handlers, %AST.Emit{meta: meta} <- emits_as_value(handler.body, false) do
      %Error{
        code: "E0020",
        severity: :error,
        message: "emit has no value, but a value is needed here",
        location: Analyzer.location_from_meta(meta, env.file),
        fix_hint:
          "Put the emit on a line of its own. In an arm of a match, follow it with the value " <>
            "of the arm, or with transition, stop or suspend",
        fix_code: nil
      }
    end
  end

  # `used?` says if something needs the value of the node.
  defp emits_as_value(%AST.Emit{} = emit, true), do: [emit | emits_below(emit)]

  defp emits_as_value(%AST.Block{expressions: expressions}, used?) do
    {last, before} = List.pop_at(expressions, -1)
    Enum.flat_map(before, &emits_as_value(&1, false)) ++ emits_as_value(last, used?)
  end

  defp emits_as_value(%AST.Match{subject: subject, arms: arms}, used?) do
    emits_as_value(subject, true) ++ Enum.flat_map(arms, &emits_as_value(&1.body, used?))
  end

  defp emits_as_value(nil, _used?), do: []
  defp emits_as_value(node, _used?), do: emits_below(node)

  defp emits_below(node), do: node |> AST.children() |> Enum.flat_map(&emits_as_value(&1, true))

  # ------------------------------------------------------------------
  # Starting and resuming
  # ------------------------------------------------------------------

  @doc """
  Check what is special about the call of an agent: `start` needs an `on start`
  handler (E0046), and `resume` names one of the phases of the agent (E0030). The
  arguments are checked like those of any call.
  """
  @spec check_agent_call(AST.Call.t(), AST.Agent.t(), map()) :: [Error.t()]
  def check_agent_call(%AST.Call{agent: %{action: :start}, meta: meta}, agent, env) do
    if Enum.any?(agent.handlers, &(&1.kind == :start)) do
      []
    else
      [
        %Error{
          code: "E0046",
          severity: :error,
          message: "Agent '#{agent.name}' cannot be started: it has no 'on start' handler",
          location: Analyzer.location_from_meta(meta, env.file),
          fix_hint:
            "Add 'on start() -> { ... }' to the agent, with a transition to its first phase",
          fix_code:
            "on start() -> { transition(Phase.#{List.first(phase_names(agent), "Name")}) }",
          fix_changes: :code
        }
      ]
    end
  end

  def check_agent_call(%AST.Call{agent: %{action: :resume}, args: [_id, phase]}, agent, env) do
    phases = phase_names(agent)
    location = Analyzer.location_from_meta(phase.meta, env.file)

    case phase do
      _any when phases == [] ->
        [
          %Error{
            code: "E0030",
            severity: :error,
            message: "Agent '#{agent.name}' cannot be resumed: it has no phases",
            location: location,
            fix_hint: "Declare the phases of the agent in an 'enum Phase { ... }'",
            fix_changes: :rules
          }
        ]

      %AST.FieldAccess{subject: %AST.Identifier{name: "Phase"}, field: name} ->
        if name in phases do
          []
        else
          [
            %Error{
              code: "E0030",
              severity: :error,
              message: "Agent '#{agent.name}' has no phase '#{name}' to resume in",
              location: location,
              fix_hint: "Its phases are: #{Enum.join(phases, ", ")}"
            }
            |> Analyzer.with_similar(name, phases, &"Phase.#{&1}")
          ]
        end

      _other ->
        [
          %Error{
            code: "E0020",
            severity: :error,
            message: "The phase to resume in must be written out, like Phase.Name",
            location: location,
            fix_hint: "Name one of the phases of '#{agent.name}': #{Enum.join(phases, ", ")}",
            fix_code: "Phase.#{List.first(phases)}",
            fix_changes: :code
          }
        ]
    end
  end

  # The wrong number of arguments is reported for every kind of call.
  def check_agent_call(_call, _agent, _env), do: []

  defp phase_names(%AST.Agent{phases: nil}), do: []

  defp phase_names(%AST.Agent{phases: %AST.EnumDecl{variants: variants}}),
    do: Enum.map(variants, & &1.name)

  # ------------------------------------------------------------------
  # Agent-only lifecycle calls outside agent handlers:
  # E0033 transition(), E0034 suspend(), E0036 stop()
  # ------------------------------------------------------------------

  @doc """
  Reject agent-only lifecycle constructs outside agent handlers:
  `transition()` E0033, `suspend()` E0034, `stop()` E0036, `emit` E0039.

  Takes the declarations of a module, or the fns of an agent. The handlers of the
  agents in a module are where these constructs belong.
  """
  @spec check_agent_only_calls([struct()], map()) :: [Error.t()]
  def check_agent_only_calls(declarations, env) do
    declarations
    |> Enum.reject(&match?(%AST.Agent{}, &1))
    |> Enum.flat_map(&AST.walk/1)
    |> Enum.flat_map(fn
      %AST.Transition{meta: meta} -> [agent_only_call_error(:transition, meta, env)]
      %AST.Suspend{meta: meta} -> [agent_only_call_error(:suspend, meta, env)]
      %AST.Stop{meta: meta} -> [agent_only_call_error(:stop, meta, env)]
      %AST.Emit{meta: meta} -> [agent_only_call_error(:emit, meta, env)]
      _ -> []
    end)
  end

  defp agent_only_call_error(:transition, meta, env) do
    %Error{
      code: "E0033",
      severity: :error,
      message:
        "transition() can only be used in agent handlers, not in functions or module handlers",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: @handler_hint,
      fix_code: "on phase(Phase.Name) -> { transition(Phase.Next) }",
      fix_changes: :code
    }
  end

  defp agent_only_call_error(:suspend, meta, env) do
    %Error{
      code: "E0034",
      severity: :error,
      message:
        "suspend() can only be used in agent handlers, not in functions or module handlers",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: @handler_hint,
      fix_code: "on phase(Phase.Name) -> { suspend(\"reason\") }",
      fix_changes: :code
    }
  end

  defp agent_only_call_error(:stop, meta, env) do
    %Error{
      code: "E0036",
      severity: :error,
      message: "stop() can only be used in agent handlers, not in functions or module handlers",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: @handler_hint,
      fix_code: "on phase(Phase.Name) -> { stop() }",
      fix_changes: :code
    }
  end

  defp agent_only_call_error(:emit, meta, env) do
    %Error{
      code: "E0039",
      severity: :error,
      message: "emit can only be used in agent handlers, not in functions or module handlers",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint:
        "Move the emit into an agent handler (on start/on phase); " <>
          "outside agents, record events with event.log(name, data)",
      fix_code: nil
    }
  end
end
