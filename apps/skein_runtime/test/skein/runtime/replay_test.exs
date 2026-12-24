defmodule Skein.Runtime.ReplayTest do
  @moduledoc """
  Tests for the Skein replay engine used by golden trace tests.
  """
  use ExUnit.Case, async: true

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
