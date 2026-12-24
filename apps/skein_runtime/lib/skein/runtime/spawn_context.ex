defmodule Skein.Runtime.SpawnContext do
  @moduledoc """
  Hands on what a process knows about its test and its run to the agent or task that it
  starts.

  Both are in the process dictionary, and a new process has an empty one. Without this,
  the work of a `process.spawn` in a test would send real requests and read the real
  clock.

  `bind/1` carries the envelopes of the scenario (`Skein.Runtime.CapabilityStack`) and the
  policy of `skein test` (`Skein.Runtime.TestPolicy`). When the test is over, the function
  that it returns does nothing.

  `bind_part/2` is for an agent, or a task of `process.spawn`, which are part of the run of
  the process that starts them. It carries the run (`Skein.Runtime.Run`) and the replay of
  a golden test (`Skein.Runtime.Replay`) as well, and the test fails with the agent or the
  task. The work of a timer gets none of this, because a timer starts a new run each time it
  fires, and no test waits for it.

  Outside a test there are no envelopes and no policy, and `bind/1` changes nothing.
  """

  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.Replay
  alias Skein.Runtime.Run
  alias Skein.Runtime.TestPolicy

  @doc """
  Returns a function that runs `fun` with the scenario and the policy of the calling
  process. Call this before the new process starts, and the returned function in it.
  """
  @spec bind((-> result)) :: (-> result) when result: var
  def bind(fun) when is_function(fun, 0) do
    stack = CapabilityStack.snapshot()
    policy = TestPolicy.snapshot()

    fn ->
      CapabilityStack.restore(stack)
      TestPolicy.restore(policy)
      TestPolicy.put_test(nil)
      if TestPolicy.over?(), do: exit(:normal)
      fun.()
    end
  end

  @doc """
  Like `bind/1`, for an agent or task that is part of the run of the calling process.
  `id` is the id of the agent or task.
  """
  @spec bind_part((-> result), String.t()) :: (-> result) when result: var
  def bind_part(fun, id) when is_function(fun, 0) do
    run = Run.part(Run.context(), id)
    replay = Replay.part(Replay.context(), id)
    policy = TestPolicy.part()

    bind(fn ->
      TestPolicy.restore(policy)
      Run.put(run)
      Replay.put(replay)
      fun.()
    end)
  end
end
