defmodule Skein.Runtime.LiveEffectError do
  @moduledoc """
  Raised when a test makes a call that it did not provide for.

  - A live outbound effect (`http.out`, `model`) that the policy of `skein test`
    blocks.
  - A call in a scenario that has stand-ins for other targets of the same kind, but
    none for this one.
  - A tool, called in a scenario, that has no envelope there.

  This is a decision of the test runner and not a domain error, so it is raised
  rather than returned as an `Err(...)`: a program's own error handling must not
  be able to swallow it and let a test "pass" without exercising the real path. The
  message names the call and says what to write in the scenario.
  """

  alias Skein.Runtime.CapabilityStack

  defexception [:effect, :scope, :message]

  @type t :: %__MODULE__{
          effect: String.t(),
          scope: String.t() | nil,
          message: String.t()
        }

  @doc """
  Builds a blocked-effect error for `effect` at `scope` (a host for `http.out`,
  a model for `model`, or nil when unscoped).
  """
  @spec new(String.t(), String.t() | nil) :: t()
  def new(effect, scope) when is_binary(effect) do
    target = if scope, do: "#{effect}:#{scope}", else: effect

    message =
      "Live effect blocked under `skein test`: #{describe(effect, scope)}. " <>
        "Offline tests never reach the network unless you opt in. To fix, either " <>
        "add an `implement` block for this capability #{CapabilityStack.place()}, run it as a " <>
        "golden test against a recorded trace, or allow it explicitly with " <>
        "`--allow-live #{target}`."

    %__MODULE__{effect: effect, scope: scope, message: message}
  end

  @doc """
  Builds the error for a call to `target` in a scenario whose stand-ins of this kind
  are for the targets `others`.
  """
  @spec no_stand_in(String.t(), String.t(), [String.t()]) :: t()
  def no_stand_in(effect, target, others) do
    {capability, without} =
      if effect == "model",
        do: {~s|capability model("provider", "#{target}")|, "for the built-in test model"},
        else:
          {~s|capability #{effect}("#{target}")|,
           "to let it through with `--allow-live #{effect}:#{target}`"}

    message =
      "No stand-in answers #{describe(effect, target)}. The stand-ins " <>
        "#{CapabilityStack.place()} are for: #{Enum.join(others, ", ")}. " <>
        "Write `#{capability}` there too, with an `implement` block, or without one #{without}."

    %__MODULE__{effect: effect, scope: target, message: message}
  end

  @doc """
  Builds the error for a tool that a scenario has no envelope for. `caller` is the
  tool that calls it, or nil when the scenario does.
  """
  @spec no_envelope(String.t(), String.t() | nil) :: t()
  def no_envelope(tool, caller) do
    who = if caller, do: "Tool '#{caller}'", else: "The scenario"

    message =
      "#{who} calls tool '#{tool}', which has no envelope. Write " <>
        "`capability tool.use(#{tool}) { ... }` #{CapabilityStack.place()}, with the effects " <>
        "that '#{tool}' uses."

    %__MODULE__{effect: "tool.use", scope: tool, message: message}
  end

  defp describe("http.out", nil), do: "an outbound HTTP request"
  defp describe("http.out", host), do: "an outbound HTTP request to #{host}"
  defp describe("model", nil), do: "an LLM call"
  defp describe("model", model), do: "an LLM call to model #{model}"
  defp describe(effect, nil), do: "a #{effect} effect"
  defp describe(effect, scope), do: "a #{effect} effect (#{scope})"
end
