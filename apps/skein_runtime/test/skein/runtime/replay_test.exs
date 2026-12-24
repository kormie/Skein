defmodule Skein.Runtime.ReplayTest do
  @moduledoc """
  Tests for the Skein replay engine used by golden trace tests.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Runtime.Replay
  alias Skein.Runtime.ReplayError

  @tmp_dir Path.expand("../../tmp/replay_test", __DIR__)

  setup do
    File.mkdir_p!(@tmp_dir)
    on_exit(fn -> File.rm_rf!(@tmp_dir) end)
    %{tmp_dir: @tmp_dir}
  end

  # ------------------------------------------------------------------
  # load_trace/1
  # ------------------------------------------------------------------

  describe "load_trace/1" do
    test "loads a valid JSON trace file", %{tmp_dir: tmp} do
      path = Path.join(tmp, "valid.json")

      File.write!(
        path,
        Jason.encode!([
          %{kind: "handler", method: "get", path: "/hello", status: 200}
        ])
      )

      spans = Replay.load_trace(path)
      assert is_list(spans)
      assert length(spans) == 1
      assert %{"kind" => "handler", "method" => "get"} = hd(spans)
    end

    test "loads an empty trace file", %{tmp_dir: tmp} do
      path = Path.join(tmp, "empty.json")
      File.write!(path, "[]")

      assert [] = Replay.load_trace(path)
    end

    test "loads a multi-span trace file", %{tmp_dir: tmp} do
      path = Path.join(tmp, "multi.json")

      File.write!(
        path,
        Jason.encode!([
          %{kind: "handler", method: "get", path: "/a"},
          %{kind: "llm", model: "gpt-4"},
          %{kind: "memory", operation: "put", key: "foo"}
        ])
      )

      spans = Replay.load_trace(path)
      assert length(spans) == 3
    end

    test "a file that is not there is an error that says where it looked and what to do" do
      error = assert_raise RuntimeError, fn -> Replay.load_trace("traces/none.json") end
      assert error.message =~ "There is no recording #{File.cwd!()}/traces/none.json."
      assert error.message =~ "'skein trace --golden traces/none.json'"
    end

    test "raises on invalid JSON", %{tmp_dir: tmp} do
      path = Path.join(tmp, "bad.json")
      File.write!(path, "{not valid json")
      assert_raise RuntimeError, ~r/#{path} is not JSON/, fn -> Replay.load_trace(path) end
    end

    test "raises when JSON is not an array of objects", %{tmp_dir: tmp} do
      path = Path.join(tmp, "object.json")

      for json <- [~s({"kind": "handler"}), ~s(["http"])] do
        File.write!(path, json)
        error = assert_raise RuntimeError, fn -> Replay.load_trace(path) end
        assert error.message =~ "must be a JSON array with one object for each event"
      end
    end
  end

  # ------------------------------------------------------------------
  # A recording that a person wrote or shortened
  # ------------------------------------------------------------------

  describe "load_trace/1 with a recording that a person wrote" do
    test "names the event that has a mistake", %{tmp_dir: tmp} do
      path = Path.join(tmp, "by_hand.json")

      for {event, mistake} <- [
            {%{url: 5}, "event 2 does not say which 'kind' it is"},
            {%{kind: "http", url: 5}, "the 'url' of event 2 is not text"},
            {%{kind: "llm", by: 1}, "the 'by' of event 2 is not text"},
            {%{kind: "agent", method: true}, "the 'method' of event 2 is not text"},
            {%{kind: "llm", sytem: "Be brief"},
             "event 2 has the field 'sytem', which a recorded 'llm' event cannot have. It can " <>
               "have: method, model, system, input, response, error, by"},
            {%{kind: "uuid", value: "u", vaule: nil},
             "event 2 has the field 'vaule', which a recorded 'uuid' event cannot have. It can " <>
               "have: value, by"},
            {%{kind: "htpp", url: "https://x.test/"},
             "event 2 has the kind 'htpp', which no event has. A golden test uses these: " <>
               "agent, http, instant, llm, process, tool, uuid"}
          ] do
        File.write!(path, Jason.encode!([%{kind: "uuid", value: "u"}, event]))
        error = assert_raise RuntimeError, fn -> Replay.load_trace(path) end
        assert error.message == "The recording #{path} has a mistake: #{mistake}"
      end
    end

    test "takes any JSON where the program can have any" do
      for event <- [
            %{"kind" => "tool", "input" => %{"a" => 1}, "error" => %{"type" => "NotFound"}},
            %{"kind" => "http", "request_body" => [1], "status" => 200, "method" => nil},
            %{"kind" => "agent", "method" => "crash", "error" => %{"type" => "Closed"}},
            %{"kind" => "handler", "url" => 5},
            # Older recordings had it.
            %{"kind" => "http", "duration_us" => 30_000_000}
          ] do
        path = Path.join(@tmp_dir, "any.json")
        File.write!(path, Jason.encode!([event]))
        assert Replay.load_trace(path) == [event]
      end
    end
  end

  describe "load_trace/1 and an event that a golden test does not compare" do
    test "takes each kind that the event log has, with any field", %{tmp_dir: tmp} do
      path = Path.join(tmp, "log.json")

      for kind <-
            ~w(handler queue topic schedule timer store memory state_change) ++
              ~w(idempotent annotation user_event supervisor) do
        File.write!(path, Jason.encode!([%{kind: kind, method: "x", anything: 1}]))
        assert [%{"kind" => ^kind}] = Replay.load_trace(path)
      end
    end
  end

  # One of each kind, with every field that a recording can have.
  @whole [
    %{
      "kind" => "http",
      "method" => "post",
      "url" => "https://x.test/a",
      "request_body" => "b",
      "status" => 200,
      "response_body" => "c"
    },
    %{
      "kind" => "llm",
      "method" => "chat",
      "model" => "m",
      "system" => "s",
      "input" => "i",
      "response" => "r"
    },
    %{
      "kind" => "tool",
      "method" => "call",
      "name" => "Find",
      "input" => %{"a" => 1},
      "response" => %{"b" => 2}
    },
    %{"kind" => "process", "method" => "spawn", "task" => "t", "instance_id" => "t1"},
    %{
      "kind" => "process",
      "method" => "run",
      "task" => "t",
      "instance_id" => "t1",
      "outcome" => "error",
      "error" => "e"
    }
    | for method <- ~w(start transition suspend resume idle stop crash) do
        %{
          "kind" => "agent",
          "method" => method,
          "agent" => "A",
          "instance_id" => "a1",
          "phase" => "P",
          "to" => "Q",
          "reason" => "r",
          "outcome" => if(method in ~w(start crash), do: "error", else: "ok"),
          "error" => if(method in ~w(start crash), do: %{"type" => "Closed"})
        }
      end
  ]

  # Of these a recording can have only one form.
  @needed %{"tool" => ~w(method), "process" => ~w(method instance_id)}

  property "a difference is told in words, whatever a person left out of the recording" do
    check all(
            event <- member_of(@whole),
            optional = Map.keys(event) -- ["kind" | Map.get(@needed, event["kind"], [])],
            left_out <- list_of(member_of(optional), max_length: length(optional)),
            compared <- member_of([nil | optional])
          ) do
      recorded = Map.drop(event, left_out)
      # The program does nothing, or the same call with one thing changed.
      now = if compared, do: Map.put(event, compared, "other")

      error =
        assert_raise ReplayError, fn ->
          Replay.with_replay([recorded], fn ->
            if now, do: Replay.next_event(String.to_atom(event["kind"]), now)
            # Where the changed field is not compared, there is no difference yet.
            if now, do: Replay.next_event(String.to_atom(event["kind"]), now)
          end)
        end

      refute error.message =~ ~r/function clause|nil|null|''|""|  +(of|with)/
      assert error.message =~ "skein trace --golden"
    end
  end

  property "what is recorded loads again, and a letter too many in a field is named" do
    # What the log has of every event, and a recording leaves out.
    logged = %{"id" => "1", "timestamp" => 1, "wall_time" => 1, "run" => "r", "duration_us" => 1}

    check all(
            events <- list_of(member_of(@whole), min_length: 1),
            index <- integer(0..(length(events) - 1)),
            event = Enum.at(events, index),
            field <- member_of(for {field, value} <- event, value != nil, do: field),
            field != "kind",
            letter <- string(?a..?z, length: 1)
          ) do
      path = Path.join(@tmp_dir, "recorded.json")
      recording = events |> Enum.map(&Map.merge(&1, logged)) |> Replay.recording()

      File.write!(path, Replay.to_json(recording))
      assert Replay.load_trace(path) == recording

      wrong =
        List.update_at(recording, index, fn event ->
          {value, event} = Map.pop!(event, field)
          Map.put(event, field <> letter, value)
        end)

      File.write!(path, Jason.encode!(wrong))
      error = assert_raise RuntimeError, fn -> Replay.load_trace(path) end
      assert error.message =~ "event #{index + 1} has the field '#{field <> letter}'"
    end
  end

  # ------------------------------------------------------------------
  # Recorded response injection
  # ------------------------------------------------------------------

  describe "start_replay/2 and with_replay/2" do
    test "injects recorded LLM responses via replay backend" do
      trace = [
        %{
          "kind" => "llm",
          "model" => "gpt-4",
          "input" => "What is 2+2?",
          "response" => "4"
        },
        %{
          "kind" => "llm",
          "model" => "gpt-4",
          "input" => "What is 3+3?",
          "response" => "6"
        }
      ]

      Replay.with_replay(trace, fn ->
        assert {:ok, {:ok, "4"}} = Replay.next_response(:llm)
        assert {:ok, {:ok, "6"}} = Replay.next_response(:llm)
      end)
    end

    test "injects recorded HTTP responses" do
      trace = [
        %{
          "kind" => "http",
          "method" => "GET",
          "url" => "https://api.example.com/data",
          "status" => 200,
          "response_body" => ~s({"ok": true})
        }
      ]

      Replay.with_replay(trace, fn ->
        assert {:ok, %{"status" => 200, "response_body" => ~s({"ok": true})}} =
                 Replay.next_response(:http)
      end)
    end

    test "replay state is process-scoped" do
      trace = [
        %{"kind" => "llm", "model" => "gpt-4", "response" => "hello"}
      ]

      Replay.with_replay(trace, fn ->
        # In another process, no replay state
        task =
          Task.async(fn ->
            Replay.next_response(:llm)
          end)

        assert :no_replay = Task.await(task)
        # In this process, it works
        assert {:ok, {:ok, "hello"}} = Replay.next_response(:llm)
      end)
    end

    test "replay cleans up after with_replay" do
      trace = [%{"kind" => "llm", "response" => "hi"}]

      Replay.with_replay(trace, fn ->
        assert {:ok, {:ok, "hi"}} = Replay.next_response(:llm)
      end)

      # After with_replay, no replay state
      assert :no_replay = Replay.next_response(:llm)
    end
  end

  # ------------------------------------------------------------------
  # active?/0
  # ------------------------------------------------------------------

  describe "active?/0" do
    test "is false outside a replay context" do
      refute Replay.active?()
    end

    test "is true inside with_replay, including for an empty trace" do
      Replay.with_replay([], fn ->
        assert Replay.active?()
      end)

      refute Replay.active?()
    end
  end

  # ------------------------------------------------------------------
  # next_response/2 (validated consumption)
  # ------------------------------------------------------------------

  describe "next_response/2" do
    test "returns the response when expected metadata matches" do
      trace = [%{"kind" => "llm", "method" => "chat", "model" => "m1", "response" => "hi"}]

      Replay.with_replay(trace, fn ->
        assert {:ok, {:ok, "hi"}} = Replay.next_response(:llm, %{model: "m1", method: :chat})
      end)
    end

    test "skips validation for keys the recorded event does not carry" do
      trace = [%{"kind" => "llm", "response" => "hi"}]

      Replay.with_replay(trace, fn ->
        assert {:ok, {:ok, "hi"}} = Replay.next_response(:llm, %{model: "m1", method: :chat})
      end)
    end

    test "raises when the program makes another call than the recorded one" do
      trace = [%{"kind" => "llm", "method" => "chat", "model" => "m1", "response" => "hi"}]

      assert_raise ReplayError,
                   ~r/recorded: llm.chat with model 'm1'\n  now:      llm.chat with model 'm2'/,
                   fn ->
                     Replay.with_replay(trace, fn ->
                       Replay.next_response(:llm, %{method: :chat, model: "m2"})
                     end)
                   end
    end

    test "compares methods case-insensitively" do
      trace = [
        %{
          "kind" => "http",
          "method" => "GET",
          "url" => "https://x.test/a",
          "status" => 200,
          "response_body" => "ok"
        }
      ]

      Replay.with_replay(trace, fn ->
        assert {:ok, %{"status" => 200, "response_body" => "ok"}} =
                 Replay.next_response(:http, %{method: :get, url: "https://x.test/a"})
      end)
    end

    test "raises when the recording has no more of them" do
      assert_raise ReplayError,
                   ~r/does not have, or not as often:\n  llm.chat with model 'm1'/,
                   fn ->
                     Replay.with_replay([], fn ->
                       Replay.next_response(:llm, %{method: :chat, model: "m1"})
                     end)
                   end
    end

    test "returns :no_replay outside a replay context" do
      assert :no_replay = Replay.next_response(:llm, %{model: "m1"})
    end
  end

  # ------------------------------------------------------------------
  # with_replay/2 event normalization
  # ------------------------------------------------------------------

  describe "with_replay/2 event normalization" do
    test "accepts atom-keyed events straight from the in-memory event store" do
      trace = [%{kind: :llm, method: :chat, model: "m1", response: "hello"}]

      Replay.with_replay(trace, fn ->
        assert {:ok, {:ok, "hello"}} = Replay.next_response(:llm, %{model: "m1", method: :chat})
      end)
    end

    test "extracts tool responses from recorded tool call events" do
      trace = [
        %{"kind" => "tool", "method" => "call", "name" => "echo", "response" => %{"x" => 1}}
      ]

      Replay.with_replay(trace, fn ->
        assert {:ok, {:ok, %{"x" => 1}}} = Replay.next_response(:tool, %{name: "echo"})
      end)
    end
  end
end
