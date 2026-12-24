defmodule Skein.Runtime.UnifiedEventsTest do
  @moduledoc """
  Integration tests verifying the unified event architecture.

  Tests that Trace, EventStore.log, and Memory all write to the same
  EventStore.
  """
  use ExUnit.Case, async: false

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Memory
  alias Skein.Runtime.Trace

  @namespace "unified_test"
  @caps [%{kind: "memory.kv", params: ["unified_test"]}]

  setup do
    EventStore.clear()
    Memory.clear(@namespace)
    :ok
  end

  # ------------------------------------------------------------------
  # All events flow through one store
  # ------------------------------------------------------------------

  describe "unified event stream" do
    test "trace spans, user events, and memory changes all appear in one stream" do
      # Record a trace span
      Trace.record_span(%{kind: :http, method: :get, url: "/test"})

      # Log a user event
      EventStore.log(nil, "user.action", %{action: "click"}, [%{kind: "event.log", params: []}])

      # Perform a memory operation (produces both :memory effect span + :state_change)
      Memory.put(@namespace, "key1", "value1", @caps)

      # Add a trace annotation
      Trace.annotate("step", "done")

      events = EventStore.all()

      # Should have at least 4 events (http + user_event + memory effect + state_change + annotation)
      assert length(events) >= 4

      kinds = Enum.map(events, & &1.kind)
      assert :http in kinds
      assert :user_event in kinds
      assert :state_change in kinds
      assert :annotation in kinds
    end

    test "events are queryable by kind across the unified stream" do
      Trace.record_span(%{kind: :http, method: :get, url: "/a"})
      EventStore.log(nil, "login", %{}, [%{kind: "event.log", params: []}])
      Memory.put(@namespace, "k", "v", @caps)
      Trace.annotate("tag", "value")

      assert length(EventStore.query(kind: :http)) == 1
      assert length(EventStore.query(kind: :user_event)) == 1
      assert length(EventStore.query(kind: :state_change)) == 1
      assert length(EventStore.query(kind: :annotation)) == 1
    end

    test "snapshot captures full event stream in chronological order" do
      Trace.record_span(%{kind: :http, method: :get, url: "/first"})
      EventStore.log(nil, "middle", %{}, [%{kind: "event.log", params: []}])
      Memory.put(@namespace, "last", "v", @caps)

      snapshot = EventStore.snapshot()

      # Chronological — oldest first
      timestamps = Enum.map(snapshot, & &1.timestamp)
      assert timestamps == Enum.sort(timestamps, :asc)

      # Contains all event kinds
      kinds = Enum.map(snapshot, & &1.kind)
      assert :http in kinds
      assert :user_event in kinds
    end
  end
end
