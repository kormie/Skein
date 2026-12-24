defmodule Skein.Runtime.Replay do
  @moduledoc """
  Runs a golden test against the recording of a run.

  A recording is a JSON array of events, oldest first. `skein trace --golden` takes
  them out of the event log, and `recording/1` says which fields it keeps.

  | Kind | What a test does with it |
  |---|---|
  | `http`, `llm`, `tool` | compares the call with the recorded one, and gives the recorded answer |
  | `uuid`, `instant` | gives the recorded value |
  | `agent` | an agent starts with the recorded id, and must go the recorded way |
  | `process` | a task that was spawned with work gets the recorded id, and must end as it did |

  Everything else works as in any other test. The store and the memory are empty when
  the test starts, and events and messages go where they always go.

  ## One queue for each part of the run

  An agent or a task works next to the process that started it, so the order of
  their calls differs from run to run. The order of the calls of one process does
  not. That is why every event has the id of the agent or task that made it (`by`,
  see `Skein.Runtime.Run`), and each of them takes only its own events. All of them
  share one table, so that no event is given out twice.

  A start, a resume and a spawn return only when the agent or task has nothing left to
  do. So the body of a golden test sees what it did.

  ## When the program does something else

  The first difference raises `Skein.Runtime.ReplayError`, and `with_replay/2` raises
  it again at the end if it happened in an agent or a task. A recorded call that the
  program did not make is a difference too.
  """

  alias Skein.Runtime.Agent
  alias Skein.Runtime.Http
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.ReplayError
  alias Skein.Runtime.Trace

  # {the table with what is left of the recording, the agent or task that we are}
  @replay :skein_replay

  @type context :: {:ets.table(), String.t() | nil} | nil

  # What a recording has of an event, by its kind: what a test compares, and what it
  # gives to the program.
  @fields %{
    "http" =>
      ~w(method url request_body status response_body response_headers error redirected_to),
    "llm" => ~w(method model system input response error),
    "tool" => ~w(method name input response error),
    "uuid" => ~w(value),
    "instant" => ~w(value),
    "agent" => ~w(method agent instance_id phase to reason error outcome),
    "process" => ~w(method task instance_id error outcome)
  }

  # The other events of the log, which a test does not compare.
  @not_compared ~w(handler queue topic schedule timer store memory state_change idempotent) ++
                  ~w(annotation user_event supervisor)

  # Of the fields, the ones that need not be text.
  @any_json ~w(request_body status response_body response_headers input response error value)

  # A difference is reported in this order: first another call, then the same call
  # with something else in it.
  @which_call ~w(agent method model name url task phase to outcome)
  @what_with ~w(system input request_body reason error)

  # A test need not use up the identifiers and times.
  @must_be_used ~w(http llm tool agent process)

  # ------------------------------------------------------------------
  # The recording
  # ------------------------------------------------------------------

  @doc """
  Reads a recording from a file. Raises if there is none, or if it is not one, so that
  the golden test fails.
  """
  @spec load_trace(String.t()) :: list(map())
  def load_trace(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, events} <- Jason.decode(contents),
         true <- is_list(events) and Enum.all?(events, &is_map/1),
         nil <- events |> Enum.with_index(1) |> Enum.find_value(&mistake/1) do
      events
    else
      {:error, :enoent} ->
        raise "There is no recording #{Path.expand(path)}. Do in the running service what the " <>
                "test does, then save it with 'skein trace --golden #{path}'."

      {:error, %Jason.DecodeError{} = error} ->
        raise "The recording #{path} is not JSON: #{Exception.message(error)}"

      {:error, reason} ->
        raise "Cannot read the recording #{path}: #{:file.format_error(reason)}"

      false ->
        raise "The recording #{path} must be a JSON array with one object for each event"

      mistake ->
        raise "The recording #{path} has a mistake: #{mistake}"
    end
  end

  # A person can write a recording. What is not compared because its name has a typing
  # mistake would look as if it were.
  defp mistake({%{"kind" => kind} = event, position}) when is_map_key(@fields, kind) do
    fields = @fields[kind] ++ ["by"]

    # An older recording can have the time that a call took.
    unknown = Map.keys(event) -- ["kind", "duration_us" | fields]
    no_text = Enum.find(fields -- @any_json, &(event[&1] != nil and not is_binary(event[&1])))

    cond do
      unknown != [] ->
        "event #{position} has the field '#{hd(unknown)}', which a recorded '#{kind}' event " <>
          "cannot have. It can have: #{Enum.join(fields, ", ")}"

      no_text ->
        "the '#{no_text}' of event #{position} is not text"

      true ->
        nil
    end
  end

  defp mistake({%{"kind" => kind}, _position}) when kind in @not_compared, do: nil

  defp mistake({%{"kind" => kind}, position}) when is_binary(kind) do
    "event #{position} has the kind '#{kind}', which no event has. A golden test uses these: " <>
      (@fields |> Map.keys() |> Enum.sort() |> Enum.join(", "))
  end

  defp mistake({_event, position}), do: "event #{position} does not say which 'kind' it is"

  @doc """
  What a golden test needs of the events of one run, oldest first.
  """
  @spec recording([map()]) :: [map()]
  def recording(events) do
    for event <- replayed(events) do
      fields = ["kind", "by" | Map.fetch!(@fields, event["kind"])]
      event |> Map.take(fields) |> Map.reject(&match?({_field, nil}, &1))
    end
  end

  @doc """
  The text of the file for what `recording/1` returned. It is made to be read and compared
  by people, so each event starts with what was called.
  """
  @spec to_json([map()]) :: String.t()
  def to_json(recording) do
    recording
    |> Enum.map(fn event ->
      fields = ["kind" | Map.fetch!(@fields, event["kind"])] ++ ["by"]

      Jason.OrderedObject.new(
        for field <- fields, is_map_key(event, field), do: {field, event[field]}
      )
    end)
    |> Jason.encode!(pretty: true)
    |> Kernel.<>("\n")
  end

  @doc """
  What of this run was still at work when its last event was written, in words. A golden
  test would run out of recorded answers in the middle of it. Oldest event first.
  """
  @spec unfinished([map()]) :: [String.t()]
  def unfinished(events) do
    events =
      for event <- Enum.map(events, &with_string_keys/1), event["in_tool"] == nil, do: event

    ended =
      for %{"kind" => kind, "by" => id} = event <- events,
          kind == "agent" or event["method"] == "run",
          into: %{},
          do: {id, event["method"] in ~w(suspend idle stop crash run)}

    parts =
      for %{"kind" => kind, "method" => method, "instance_id" => id} = event <- events,
          {kind, method} in [{"agent", "start"}, {"process", "spawn"}],
          event["outcome"] != "error" and not Map.get(ended, id, false),
          do: "#{event["agent"] || ~s(the task "#{event["task"]}")} (id #{id})"

    if Enum.any?(events, &trigger?/1), do: parts, else: ["what started the run" | parts]
  end

  # The event that is written when the first process of the run ends.
  defp trigger?(%{"by" => by}) when by != nil, do: false
  defp trigger?(%{"kind" => "agent", "instance_id" => id, "run" => run}), do: id == run
  defp trigger?(%{"kind" => kind, "method" => "publish"}) when kind in ~w(queue topic), do: false
  defp trigger?(%{"kind" => "timer"} = event), do: to_string(event["event"]) == "fire"
  defp trigger?(%{"kind" => kind}), do: kind in ~w(handler queue topic schedule)

  defp replayed(events), do: events |> Enum.map(&with_string_keys/1) |> Enum.filter(&replayed?/1)

  # ------------------------------------------------------------------
  # Running a test
  # ------------------------------------------------------------------

  @doc """
  Runs `fun` as the body of a golden test with this recording. The events may also be
  those of the event log itself.
  """
  @spec with_replay([map()], (-> result)) :: result when result: var
  def with_replay(trace, fun) when is_list(trace) and is_function(fun, 0) do
    table = :ets.new(:skein_replay, [:public])

    trace
    |> replayed()
    |> Enum.with_index()
    |> Enum.group_by(fn {event, _index} -> {event["by"], event["kind"]} end)
    |> Enum.each(&:ets.insert(table, &1))

    before = context()
    put({table, nil})

    try do
      fun.()
    catch
      # What an agent did differently may be the reason why the test fails here.
      kind, reason ->
        raise_difference(table)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        raise_difference(table)
        check_all_used(table)
        result
    after
      put(before)
      :ets.delete(table)
    end
  end

  @doc "If the calling process is part of a golden test."
  @spec active?() :: boolean()
  def active?, do: context() != nil

  @doc "The replay that the calling process is part of."
  @spec context() :: context()
  def context, do: Process.get(@replay)

  @doc "Makes this the replay that the calling process is part of."
  @spec put(context()) :: :ok
  def put(context) do
    if context, do: Process.put(@replay, context), else: Process.delete(@replay)
    :ok
  end

  @doc "The same replay, for the agent or task with this id."
  @spec part(context(), String.t()) :: context()
  def part(nil, _id), do: nil
  def part({table, _by}, id), do: {table, id}

  @doc """
  Takes the next recorded answer to a call of this kind.

  `call` has what the program asks for, with the fields that the event has. A field
  that the recording leaves out is not compared, so that a person can write one.

  Returns `:no_replay` outside a golden test. Raises `Skein.Runtime.ReplayError` if the
  recording has another call here, or none.
  """
  @spec next_response(atom(), map()) :: {:ok, term()} | :no_replay
  def next_response(kind, call \\ %{}) when is_atom(kind) and is_map(call) do
    with {:ok, event} <- next_event(kind, call), do: {:ok, response(event)}
  end

  @doc "Like `next_response/2`, but returns the whole event."
  @spec next_event(atom(), map()) :: {:ok, map()} | :no_replay
  def next_event(kind, call) when is_atom(kind) and is_map(call) do
    with {table, by} <- context() || :no_replay do
      call = call |> Map.put(:kind, kind) |> with_string_keys()
      queue = {by, call["kind"]}

      case :ets.lookup(table, queue) do
        [{_queue, [{event, _index} | rest]}] ->
          compare(event, call)
          :ets.insert(table, {queue, rest})
          {:ok, event}

        _used_up ->
          fail(where(call) <> no_more(call))
      end
    end
  end

  @doc """
  Raises `Skein.Runtime.ReplayError` if one of these fields differs from the recorded
  event. `next_event/2` compares what is known when a call begins. This is for what is
  known only when it ends. Outside a golden test the event is `nil`.
  """
  @spec compare(map() | nil, map()) :: :ok
  def compare(nil, _fields), do: :ok

  def compare(event, fields) do
    now = with_string_keys(fields)

    if field = Enum.find(@which_call ++ @what_with, &differs?(&1, event, now)),
      do: fail(where(event) <> describe_difference(field, event, Map.merge(event, now))),
      else: :ok
  end

  @doc """
  Fails the golden test with this message.

  An agent or a task ends with the error that this raises, and nobody would hear of it. So
  the message is also kept for `with_replay/2`. Only the first one is: the others can
  follow from it.
  """
  @spec fail(String.t()) :: no_return()
  def fail(message) do
    with {table, _by} <- context(), do: :ets.insert_new(table, {:difference, message})
    raise ReplayError, message
  end

  @doc """
  In a golden test, raises what an agent or a task has done differently up to now.
  """
  @spec raise_difference() :: term()
  def raise_difference, do: with({table, _by} <- context(), do: raise_difference(table))

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  # What a tool did is part of its recorded answer. A call that was refused before it was
  # sent has no answer: the same check refuses it again.
  defp replayed?(%{"in_tool" => tool}) when tool != nil, do: false
  defp replayed?(%{"not_sent" => true}), do: false
  defp replayed?(%{"kind" => "tool", "method" => method}), do: method == "call"
  defp replayed?(%{"kind" => "agent", "method" => "resume", "outcome" => "error"}), do: false
  # A task without work has nothing to replay.
  defp replayed?(%{"kind" => "process"} = event), do: event["instance_id"] != nil

  defp replayed?(%{"kind" => kind}), do: is_map_key(@fields, kind)
  defp replayed?(_event), do: false

  # Events of the running program have atoms where a file has text.
  defp with_string_keys(event) do
    for {key, value} <- event, into: %{} do
      key = to_string(key)
      {key, if(key in ~w(kind method outcome), do: to_string(value), else: value)}
    end
  end

  defp response(%{"kind" => kind, "response" => response}) when kind in ~w(llm tool),
    do: {:ok, response}

  defp response(%{"kind" => "llm"} = event), do: {:error, error(event, "LlmError")}
  defp response(%{"kind" => "tool"} = event), do: {:error, error(event, "ToolError")}
  defp response(%{"kind" => kind, "value" => value}) when kind in ~w(uuid instant), do: value

  defp response(%{"kind" => kind} = event) when kind in ~w(uuid instant),
    do: fail("The recording of #{describe(event)} has no 'value'.")

  defp response(event), do: event

  # Text is not an error that the program got: the call crashed, and crashes again.
  defp error(%{"error" => crash}, _enum) when is_binary(crash), do: raise(crash)

  defp error(%{"error" => json} = event, enum) do
    case JsonSchema.decode(json, JsonSchema.effect_error(enum)) do
      {:ok, error} ->
        error

      {:error, violations} ->
        fail(
          "The recorded error of #{describe(event)} does not have the form of " <>
            "#{enum}: #{Enum.join(violations, "; ")}"
        )
    end
  end

  defp error(event, _enum),
    do: fail("The recording of #{describe(event)} has no 'response' and no 'error'.")

  # ------------------------------------------------------------------
  # Differences
  # ------------------------------------------------------------------

  # An event of an agent has its name already.
  defp where(%{"kind" => kind}) do
    agent = Process.get(:skein_agent_name)
    if agent && kind != "agent", do: "In #{agent}: ", else: ""
  end

  defp no_more(call) do
    """
    The program does something that the recording does not have, or not as often:
      #{describe(call)}
    If this is what you want, record the run again with 'skein trace --golden'.\
    """
  end

  defp raise_difference(table) do
    with [{:difference, message}] <- :ets.lookup(table, :difference),
         do: raise(ReplayError, message)
  end

  defp check_all_used(table) do
    unused =
      for {{_by, kind}, events} <- :ets.tab2list(table),
          kind in @must_be_used,
          event <- events,
          do: event

    if unused != [] do
      calls = unused |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&"  #{describe(elem(&1, 0))}")

      raise ReplayError, """
      The recording has more than the program did:
      #{Enum.join(calls, "\n")}
      If the program should no longer do this, record the run again with 'skein trace --golden'.
      If the test calls only a part of what was recorded, delete the rest from the file.\
      """
    end
  end

  defp differs?(field, event, call) do
    recorded = event[field]
    recorded != nil and is_map_key(call, field) and not same?(field, recorded, call[field])
  end

  # A person may write GET. The URL of a call is percent-encoded, and a person may
  # write it as the program does.
  defp same?("method", recorded, now), do: String.downcase(recorded) == to_string(now)
  defp same?("url", recorded, now), do: Http.encode_url(recorded) == now
  defp same?(_field, recorded, now), do: text(recorded) == text(now)

  # A GET has no body.
  defp text(nil), do: ""

  # The keys of a JSON object can come in another order each time the program is
  # started. Read and written again, they are in the same order.
  defp text(value) when is_binary(value),
    do: if(json?(value), do: value |> Jason.decode!() |> Jason.encode!(), else: value)

  defp text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json |> Jason.decode!() |> then(&if is_binary(&1), do: &1, else: text(json))
      {:error, _not_json} -> inspect(value)
    end
  end

  defp describe_difference(field, event, call) when field in @what_with do
    {recorded, now} = excerpts(text(event[field]), text(call[field]))
    name = if field == "system", do: "system prompt", else: String.replace(field, "_", " ")
    # The reason is part of the description of a step, and comes below.
    has = if field in ~w(reason error), do: ", with", else: " has"
    what = "#{call |> Map.delete(field) |> describe()}#{has} another #{name}"
    differs("#{what} than in the recording", recorded, now)
  end

  defp describe_difference(_field, event, call),
    do: differs("The program does something else here", describe(event), describe(call))

  defp differs(what, recorded, now) do
    """
    #{what}.
      recorded: #{recorded}
      now:      #{now}
    If this is what you want, record the run again with 'skein trace --golden'.\
    """
  end

  # Long texts are shown from just before the first difference.
  @excerpt 200
  defp excerpts(recorded, now) do
    from =
      if max(String.length(recorded), String.length(now)) <= @excerpt,
        do: 0,
        else: max(0, common_length(recorded, now) - 40)

    {excerpt(recorded, from), excerpt(now, from)}
  end

  defp common_length(one, other) do
    bytes = :binary.longest_common_prefix([one, other])

    case one |> binary_part(0, bytes) |> :unicode.characters_to_list() do
      # The texts differ in the middle of a character.
      {:incomplete, characters, _rest} -> length(characters)
      characters -> length(characters)
    end
  end

  defp excerpt(text, from) do
    part = String.slice(text, from, @excerpt)
    # JSON has quotes of its own, and is on one line.
    shown = if json?(text), do: part, else: inspect(part, printable_limit: :infinity)
    before = if from > 0, do: "... ", else: ""
    rest = if String.length(text) > from + @excerpt, do: " ...", else: ""
    before <> shown <> rest
  end

  defp json?(text), do: match?({:ok, json} when is_map(json) or is_list(json), Jason.decode(text))

  # What a person left out of a recording is left out here.
  defp describe(%{"kind" => "http"} = event), do: called(event, event["url"])

  defp describe(%{"kind" => "llm"} = event),
    do: called(event, event["model"] && "with model '#{event["model"]}'")

  defp describe(%{"kind" => "tool"} = event),
    do: called(%{event | "method" => "call"}, event["name"] && "of '#{event["name"]}'")

  defp describe(%{"kind" => "process", "method" => "run"} = event) do
    task = if event["task"], do: ~s(the task "#{event["task"]}"), else: "a task"
    error = if event["error"], do: ": #{Trace.error_text(event["error"])}"
    if event["outcome"] == "error", do: "#{task} crashed#{error}", else: "#{task} ended"
  end

  defp describe(%{"kind" => "process"} = event),
    do: called(event, event["task"] && ~s(of "#{event["task"]}"))

  defp describe(%{"kind" => "uuid"}), do: "uuid.new"
  defp describe(%{"kind" => "instant"}), do: "instant.now"
  defp describe(%{"kind" => "agent"} = event), do: Agent.describe_event(event)

  defp called(event, with_what) do
    call = "#{event["kind"]}.#{String.downcase(event["method"] || "*")}"
    if with_what, do: "#{call} #{with_what}", else: call
  end
end
