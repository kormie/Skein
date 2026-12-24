defmodule Skein.Runtime.Run do
  @moduledoc """
  Which run an event belongs to.

  A run is everything that one trigger caused: one HTTP request, one message of a
  queue or topic, one tick of a schedule, one firing of a timer, or one agent that a
  `supervisor` declaration or Elixir code started. The agents and tasks that it starts
  are part of it, also when they work on after the request has been answered.

  The context is a map in the process dictionary, and `Skein.Runtime.EventStore` puts
  its fields on every event that the process appends:

  - `run`: the id of the run
  - `by`: the id of the agent or task that did it. The first process of a run has none.
  - `in_tool`: the name of the tool whose implementation did it

  With these, one run can be taken out of a log that many requests write to, and a
  golden test can give each agent and task its own recorded answers.
  """

  @key :skein_run

  @type context :: %{
          optional(:run) => String.t(),
          optional(:by) => String.t(),
          optional(:in_tool) => String.t()
        }

  @doc "The context of the calling process. Empty outside a run."
  @spec context() :: context()
  def context, do: Process.get(@key, %{})

  @doc "Makes this the context of the calling process, until it ends."
  @spec put(context()) :: :ok
  def put(context) do
    Process.put(@key, context)
    :ok
  end

  @doc "Runs `fun` in this context, and then goes back to the one before."
  @spec within(context(), (-> result)) :: result when result: var
  def within(context, fun) do
    before = context()
    put(context)

    try do
      fun.()
    after
      put(before)
    end
  end

  @doc "Runs `fun` as the start of a new run."
  @spec new((-> result)) :: result when result: var
  def new(fun), do: within(%{run: new_id()}, fun)

  @doc "Runs `fun` as part of the implementation of this tool."
  @spec in_tool(String.t(), (-> result)) :: result when result: var
  def in_tool(name, fun), do: context() |> Map.put_new(:in_tool, name) |> within(fun)

  @doc """
  The context for the agent or task with this id, which the owner of `context` starts.
  Outside a run it starts one of its own, with the same id.
  """
  @spec part(context(), String.t()) :: context()
  def part(context, id), do: context |> Map.put_new(:run, id) |> Map.put(:by, id)

  @doc "An id for a run or a task."
  @spec new_id() :: String.t()
  def new_id, do: 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
