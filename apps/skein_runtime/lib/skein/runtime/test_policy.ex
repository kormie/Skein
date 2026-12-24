defmodule Skein.Runtime.TestPolicy do
  @moduledoc """
  Keeps tests away from the real world.

  `skein test` puts a policy around each test. An effect asks for it after the stand-ins of
  the scenario (`CapabilityStack`) and the recorded trace (`Replay`) had no answer. Under a
  policy, `uuid.new()` and `instant.now()` give the same values in every run, and `http.out`
  and `model` are blocked. `skein run` has no policy, so there the effect is live.

  `skein test --allow-live <effect>[:<scope>]` makes exceptions: `--allow-live model` for
  all models, `--allow-live http.out:api.stripe.com` for one host. Only `http.out`, `model`,
  `uuid` and `instant` can be allowed. `store`, `memory` and `event.log` never leave the VM
  and are empty at the start of each test.

  The policy is in the process dictionary. `snapshot/0` and `restore/1` pass it to a process
  that the test starts.

  ## What a test starts

  An agent or a task of `process.spawn` is part of the test that starts it. `settle/2` waits
  until it has nothing left to do. A blocked call or a false `assert` in it fails the test,
  although it happens in another process: `fail_test/1` sends the error to the test. When
  the test has ended, nothing that it started begins any more (`over?/0`), and `stop_work/0`
  ends what still runs.

  The work of a timer runs at a moment that has nothing to do with the test, so no test
  waits for it, and none fails with it. The same goes for an agent that it starts or
  resumes (`put_test/1`).
  """

  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.AssertionError
  alias Skein.Runtime.Capability
  alias Skein.Runtime.EndlessWorkError
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Replay
  alias Skein.Runtime.ReplayError

  @key {__MODULE__, :policy}

  # How long a test waits for an agent or a task, in milliseconds. A real model may take
  # two minutes to answer once.
  @wait_limit 5_000
  @live_wait_limit 300_000

  # An agent that a test starts can start another one and wait for it, and so on. One that
  # starts itself again would fill the memory long before the time is up.
  @deepest 1_000

  # What all processes of a test share: how many ids and times it has used, and if it is over.
  @shared %{uuid: 1, instant: 2, over: 3}

  # The first `instant.now()` of a test. Each call is one second later.
  @instant_base ~U[2026-01-01 00:00:00Z]

  @gatable_effects ["http.out", "model", "uuid", "instant"]

  @type scope :: String.t() | :all
  @type allow_entry :: {String.t(), scope()}
  @type policy :: %{
          allow: %{optional(String.t()) => :all | MapSet.t(String.t())},
          shared: :atomics.atomics_ref(),
          wait_limit: pos_integer(),
          depth: non_neg_integer(),
          # Where `fail_test/1` sends an error.
          test: reference() | nil
        }

  @doc """
  Runs `fun` with a fresh test policy installed, then removes it (even on error).

  Options:
  - `:allow_live` — a list of `{effect, scope | :all}` entries permitting live
    effects (parse user input with `parse_allow_live/1`).
  - `:wait_limit`: how many milliseconds an agent or a task may take, see `settle/2`.

  Deterministic `uuid`/`instant` counters start fresh, so two tests never share
  generated values.
  """
  @spec with_policy(keyword(), (-> result)) :: result when result: term()
  def with_policy(opts, fun) when is_list(opts) and is_function(fun, 0) do
    previous = Process.get(@key)
    policy = new_policy(opts)
    Process.put(@key, policy)

    try do
      result = fun.()
      raise_failure()
      result
    after
      :atomics.put(policy.shared, @shared.over, 1)
      restore_previous(previous)
    end
  end

  @doc "True when a test policy is active in the calling process."
  @spec active?() :: boolean()
  def active?, do: Process.get(@key) != nil

  @doc """
  True if there is a policy and it does not allow this effect and scope.
  """
  @spec block_live?(String.t(), scope()) :: boolean()
  def block_live?(effect_key, scope \\ :all) when is_binary(effect_key) do
    case Process.get(@key) do
      nil -> false
      %{allow: allow} -> not allowed?(allow, effect_key, scope)
    end
  end

  @doc """
  True when the person who runs the tests allowed this effect to go live, with
  `--allow-live`. Outside a policy this is always false.
  """
  @spec allows_live?(String.t(), scope() | nil) :: boolean()
  def allows_live?(effect_key, scope) when is_binary(effect_key),
    do: active?() and not block_live?(effect_key, scope || :all)

  @doc "Produces the next deterministic test UUID (`...-0000000000NN`, from 1)."
  @spec next_uuid() :: binary()
  def next_uuid do
    n = bump(:uuid)
    "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
  end

  @doc "Produces the next deterministic test instant (fixed base, +1s per call)."
  @spec next_instant() :: binary()
  def next_instant do
    # bump/1 is 1-based; instant steps from the base (offset 0) on the first call.
    offset = bump(:instant) - 1
    @instant_base |> DateTime.add(offset, :second) |> DateTime.to_iso8601()
  end

  # ------------------------------------------------------------------
  # What a test starts
  # ------------------------------------------------------------------

  @doc """
  In a test, waits until an agent or a task has nothing left to do, and fails the test with
  it. Outside a test, does nothing.

  `wait` gets the time limit, and returns `:timeout` when the time is up. `what` says in the
  error who was still at work.
  """
  @spec settle(String.t(), (pos_integer() -> term())) :: :ok
  def settle(what, wait) do
    limit = wait_limit()

    if limit != :infinity do
      waited = wait.(limit)
      Replay.raise_difference()
      raise_failure()
      if waited == :timeout, do: raise(EndlessWorkError.still_at_work(what, limit))
    end

    :ok
  end

  @doc "How many milliseconds a test waits for an agent or a task. Nobody else waits."
  @spec wait_limit() :: pos_integer() | :infinity
  def wait_limit do
    case Process.get(@key) do
      %{wait_limit: limit} -> limit
      nil -> if Replay.active?(), do: @wait_limit, else: :infinity
    end
  end

  @doc """
  If this error, with which an agent or a task ends, fails the test that started it. If so,
  the test gets to know it.

  Those are the errors of the test itself. A crash of the program is not one of them,
  because a test may want to see what the program does then. In a golden test, a false
  `assert` is such a crash: it is in the recording, or it is a difference.
  """
  @spec fail_test(term()) :: boolean()
  def fail_test(%ReplayError{}), do: true
  def fail_test(%AssertionError{} = error), do: not Replay.active?() and send_to_test(error)

  def fail_test(%struct{} = error) when struct in [LiveEffectError, EndlessWorkError],
    do: send_to_test(error)

  def fail_test(_error), do: false

  defp send_to_test(error) do
    test = test()
    if test, do: send(test, {test, error})
    test != nil
  end

  # Only the process of the test ever finds one. The others can follow from the first one, so
  # they stay in the mailbox. No other test looks for them.
  defp raise_failure do
    if test = test() do
      receive do: ({^test, error} -> raise(error)), after: (0 -> :ok)
    end
  end

  @doc "The test that fails with the calling process, or nil if no test does."
  @spec test() :: reference() | nil
  def test, do: Process.get(@key)[:test]

  @doc """
  Says which test fails with the calling process. An agent that is resumed goes on for
  whoever resumed it: a test, or a timer that no test waits for.
  """
  @spec put_test(reference() | nil) :: :ok
  def put_test(test) do
    if policy = Process.get(@key), do: Process.put(@key, %{policy | test: test})
    :ok
  end

  @doc "The policy for an agent or a task that the calling process is about to start."
  @spec part() :: policy() | nil
  def part do
    case Process.get(@key) do
      nil -> nil
      %{depth: @deepest} -> raise EndlessWorkError.too_deep(@deepest)
      policy -> %{policy | depth: policy.depth + 1}
    end
  end

  @doc "If the test that the calling process belongs to has ended."
  @spec over?() :: boolean()
  def over? do
    case Process.get(@key) do
      nil -> false
      %{shared: shared} -> :atomics.get(shared, @shared.over) == 1
    end
  end

  @doc """
  Ends the agents, the tasks and the timers. The test runner does it after each test.

  The timers come last, because an agent or a task can set one until it ends.
  """
  @spec stop_work() :: :ok
  def stop_work do
    AgentSupervisor.stop_all()
    Skein.Runtime.Process.reset_all()
    Skein.Runtime.Timer.reset_all()
  end

  @doc "Captures the active policy for hand-off to spawned work."
  @spec snapshot() :: policy() | nil
  def snapshot, do: Process.get(@key)

  @doc "Installs a captured policy in the calling process (e.g. spawned work)."
  @spec restore(policy() | nil) :: :ok
  def restore(nil), do: clear()

  def restore(policy) when is_map(policy) do
    Process.put(@key, policy)
    :ok
  end

  @doc "Clears the policy in the calling process."
  @spec clear() :: :ok
  def clear do
    Process.delete(@key)
    :ok
  end

  @doc """
  Empties the store, the memory and the event log. The test runner does it before each test.
  """
  @spec reset_scenario_state() :: :ok
  def reset_scenario_state do
    Skein.Runtime.Store.clear_all()
    Skein.Runtime.Memory.clear_all()
    Skein.Runtime.EventStore.clear()
    :ok
  end

  @doc """
  Parses one `--allow-live` argument (`<effect>[:<scope>]`) into an allow entry.

  Returns `{:ok, {effect, scope | :all}}` or `{:error, message}` for an unknown
  effect. The message names the offending token and the accepted effects.
  """
  @spec parse_allow_live(String.t()) :: {:ok, allow_entry()} | {:error, String.t()}
  def parse_allow_live(arg) when is_binary(arg) do
    {effect, scope} =
      case String.split(arg, ":", parts: 2) do
        [effect] -> {effect, :all}
        [effect, scope] -> {effect, scope}
      end

    cond do
      effect not in @gatable_effects ->
        {:error,
         "Unknown --allow-live effect '#{effect}'. " <>
           "Expected one of: #{Enum.join(@gatable_effects, ", ")}."}

      scope != :all and String.trim(scope) == "" ->
        {:error, "Empty scope in --allow-live '#{arg}'. Use '#{effect}' to allow all scopes."}

      true ->
        {:ok, {effect, scope}}
    end
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp new_policy(opts) do
    allow =
      opts
      |> Keyword.get(:allow_live, [])
      |> Enum.reduce(%{}, fn {effect, scope}, acc -> merge_allow(acc, effect, scope) end)

    live? = is_map_key(allow, "model") or is_map_key(allow, "http.out")

    %{
      allow: allow,
      shared: :atomics.new(map_size(@shared), []),
      wait_limit: opts[:wait_limit] || if(live?, do: @live_wait_limit, else: @wait_limit),
      depth: 0,
      test: Process.alias()
    }
  end

  # :all wins over any specific scopes; otherwise accumulate the scope set.
  defp merge_allow(acc, effect, :all), do: Map.put(acc, effect, :all)

  defp merge_allow(acc, effect, scope) do
    case Map.get(acc, effect) do
      :all -> acc
      nil -> Map.put(acc, effect, MapSet.new([scope]))
      %MapSet{} = set -> Map.put(acc, effect, MapSet.put(set, scope))
    end
  end

  defp allowed?(allow, effect_key, scope) do
    case Map.get(allow, effect_key) do
      :all -> true
      nil -> false
      %MapSet{} = set -> scope != :all and Enum.any?(set, &same_scope?(effect_key, &1, scope))
    end
  end

  # The same rule as for the capability of the effect
  defp same_scope?("http.out", allowed, scope), do: Capability.same_host?(allowed, scope)
  defp same_scope?(_effect, allowed, scope), do: allowed == scope

  defp bump(counter) do
    case Process.get(@key) do
      nil ->
        # Generators are only meaningful under a policy; default to 1/0 step so a
        # stray call is still deterministic rather than crashing.
        next(counter)

      %{shared: shared} ->
        :atomics.add_get(shared, Map.fetch!(@shared, counter), 1)
    end
  end

  defp next(:uuid), do: 1
  defp next(:instant), do: 1

  defp restore_previous(nil), do: clear()
  defp restore_previous(policy), do: Process.put(@key, policy)
end
