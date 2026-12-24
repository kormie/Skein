defmodule Skein.Runtime.CapabilityStack do
  @moduledoc """
  What a scenario says about the code that runs right now.

  A scenario declares capabilities, each with or without a stand-in (`implement`).
  Those written directly in the scenario are for the calls that the scenario makes
  itself, in `given`, in `expect` and in the functions they use. Those inside
  `capability tool.use(T) { ... }`, the envelope of the tool, are for the calls that
  the tool makes. The scenario is the outermost envelope: compiled code pushes it
  before `given` runs, `tool.call` pushes the envelope of the tool, and only the top
  of the stack counts. So a tool never uses a stand-in from outside its envelope.

  The stack is empty in production, where nothing here has any effect.

  ## Envelope

      %{
        # not set for the scenario itself
        tool: "Billing.Refund",
        # A key is a capability kind, for calls to any target, or a kind with the
        # target that the capability names. The value is the stand-in, or
        # `:test_default` for a capability that is declared without one.
        providers: %{
          "uuid" => (-> term()),
          {"http.out", "api.stripe.com"} => (request -> term()),
          {"model", "claude-opus-4-8"} => :test_default
        },
        # the envelopes of the tools that this tool, or this scenario, calls
        nested: %{"Other.Tool" => envelope}
      }

  The stack belongs to one process. `Skein.Runtime.SpawnContext` hands it to work
  that is started in another one.
  """

  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.TestPolicy

  @key {__MODULE__, :stack}

  @type provider :: (-> term()) | (term() -> term())
  @type envelope :: %{
          optional(:tool) => String.t(),
          optional(:providers) => %{
            optional(String.t() | {String.t(), String.t()}) => provider() | :test_default
          },
          optional(:nested) => %{optional(String.t()) => envelope()}
        }

  @doc "Pushes an envelope onto the stack."
  @spec push(envelope()) :: :ok
  def push(envelope) when is_map(envelope) do
    Process.put(@key, [envelope | stack()])
    :ok
  end

  @doc "Pops the top envelope. Returns the popped envelope, or nil when empty."
  @spec pop() :: envelope() | nil
  def pop do
    case stack() do
      [] ->
        nil

      [top | rest] ->
        Process.put(@key, rest)
        top
    end
  end

  @doc "The active (innermost) envelope, or nil when none is active."
  @spec current() :: envelope() | nil
  def current, do: List.first(stack())

  @doc "Where in the scenario the capabilities of the code that runs now are written."
  @spec place() :: String.t()
  def place do
    case current() do
      %{tool: tool} -> "inside `capability tool.use(#{tool})` in the scenario"
      _ -> "directly in the scenario"
    end
  end

  @doc "Current stack depth."
  @spec depth() :: non_neg_integer()
  def depth, do: length(stack())

  @doc """
  Runs `fun` with `envelope` pushed, popping it afterward even on error. The
  stack is always restored to exactly its prior state.
  """
  @spec with_envelope(envelope(), (-> result)) :: result when result: term()
  def with_envelope(envelope, fun) when is_map(envelope) and is_function(fun, 0) do
    push(envelope)

    try do
      fun.()
    after
      pop()
    end
  end

  @doc """
  What the active envelope says about a call that needs a capability of this kind
  and, if the kind has targets, goes to this target.

  - `{:implement, provider}`: this stand-in answers.
  - `:no_provider`: nothing. The caller goes on with replay, then the default of
    the test runner, then the real thing.
  - `{:not_for, targets}`: there are stand-ins of this kind, but only for these
    other targets. The caller must refuse, with `LiveEffectError.no_stand_in/3`. The
    scenario meant to answer such calls, and a default answer would hide that it did
    not. The compiler reports that as E0028 when it can see the call. It does not
    apply to a target that `--allow-live` names.
  """
  @spec resolve(String.t(), String.t() | nil) ::
          {:implement, provider()} | :no_provider | {:not_for, [String.t()]}
  def resolve(kind, target \\ nil) when is_binary(kind) do
    providers = Map.get(current() || %{}, :providers, %{})

    case Map.get(providers, {kind, comparable(kind, target)}) || Map.get(providers, kind) do
      nil -> for_other_targets(providers, kind, target)
      :test_default -> :no_provider
      provider -> {:implement, provider}
    end
  end

  defp for_other_targets(providers, kind, target) do
    targets = for {{^kind, other}, provider} <- providers, is_function(provider), do: other

    if targets == [] or TestPolicy.allows_live?(kind, target),
      do: :no_provider,
      else: {:not_for, Enum.sort(targets)}
  end

  # The compiler writes the hosts in lower case.
  defp comparable("http.out", host) when is_binary(host), do: String.downcase(host, :ascii)
  defp comparable(_kind, target), do: target

  @doc """
  Runs `fun` with the envelope that the active one has for the tool `name`. A tool
  that calls itself, directly or through another tool, keeps the envelope it has.

  Outside a scenario it only runs `fun`. In a scenario, a tool without an envelope
  is refused. The compiler reports that as E0028 when it can see the call, and this
  is the same rule for a call made by a tool of another module, or with a name that
  only the running program knows.
  """
  @spec with_tool_envelope(String.t(), (-> result)) :: result when result: term()
  def with_tool_envelope(name, fun) when is_binary(name) and is_function(fun, 0) do
    case stack() do
      [] ->
        fun.()

      [current | _] = stack ->
        envelope =
          Map.get(current, :nested, %{})[name] ||
            Enum.find(stack, &(&1[:tool] == name)) ||
            raise LiveEffectError.no_envelope(name, current[:tool])

        with_envelope(envelope, fun)
    end
  end

  @doc "Captures the current stack for hand-off to spawned work."
  @spec snapshot() :: [envelope()]
  def snapshot, do: stack()

  @doc "Installs a captured stack in the calling process (e.g. spawned work)."
  @spec restore([envelope()]) :: :ok
  def restore(captured) when is_list(captured) do
    Process.put(@key, captured)
    :ok
  end

  @doc "Clears the stack in the calling process."
  @spec clear() :: :ok
  def clear do
    Process.delete(@key)
    :ok
  end

  defp stack, do: Process.get(@key, [])
end
