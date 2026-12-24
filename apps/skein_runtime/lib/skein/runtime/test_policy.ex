defmodule Skein.Runtime.TestPolicy do
  @moduledoc """
  Keeps tests away from the real world.

  `skein test` puts a policy around each scenario and golden test. An effect asks for it
  after the stand-ins of the scenario (`CapabilityStack`) and the recorded trace (`Replay`)
  had no answer. Under a policy, `uuid.new()` and `instant.now()` give the same values in
  every run, and `http.out` and `model` are blocked. `skein run` has no policy, so there
  the effect is live.

  `skein test --allow-live <effect>[:<scope>]` makes exceptions: `--allow-live model` for
  all models, `--allow-live http.out:api.stripe.com` for one host. Only `http.out`, `model`,
  `uuid` and `instant` can be allowed. `store`, `memory` and `event.log` never leave the VM
  and are empty at the start of each test.

  The policy is in the process dictionary. `snapshot/0` and `restore/1` pass it to a process
  that the test starts.
  """

  alias Skein.Runtime.Capability

  @key {__MODULE__, :policy}

  # The first `instant.now()` of a test. Each call is one second later.
  @instant_base ~U[2026-01-01 00:00:00Z]

  @gatable_effects ["http.out", "model", "uuid", "instant"]

  @type scope :: String.t() | :all
  @type allow_entry :: {String.t(), scope()}
  @type policy :: %{
          allow: %{optional(String.t()) => :all | MapSet.t(String.t())},
          uuid: non_neg_integer(),
          instant: non_neg_integer()
        }

  @doc """
  Runs `fun` with a fresh test policy installed, then removes it (even on error).

  Options:
  - `:allow_live` — a list of `{effect, scope | :all}` entries permitting live
    effects (parse user input with `parse_allow_live/1`).

  Deterministic `uuid`/`instant` counters start fresh, so two tests never share
  generated values.
  """
  @spec with_policy(keyword(), (-> result)) :: result when result: term()
  def with_policy(opts, fun) when is_list(opts) and is_function(fun, 0) do
    previous = Process.get(@key)
    Process.put(@key, new_policy(opts))

    try do
      fun.()
    after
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
  Empties the store, the memory and the event log. The test runner does it before each
  scenario and golden test.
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

    %{allow: allow, uuid: 0, instant: 0}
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

      policy ->
        n = Map.get(policy, counter, 0) + 1
        Process.put(@key, Map.put(policy, counter, n))
        n
    end
  end

  defp next(:uuid), do: 1
  defp next(:instant), do: 1

  defp restore_previous(nil), do: clear()
  defp restore_previous(policy), do: Process.put(@key, policy)
end
