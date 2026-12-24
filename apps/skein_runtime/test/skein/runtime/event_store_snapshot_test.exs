defmodule Skein.Runtime.EventStoreSnapshotTest do
  # Persistence is a global singleton (GenServer + Repo); never async.
  use ExUnit.Case, async: false

  @moduledoc """
  Pins what an event looks like after it was saved and read back: which of its keys and
  values are atoms again, and which stay strings (`Skein.Runtime.EventStore.Persistence`
  has the rule). Other programs read the saved events. The snapshot is this file, so if
  you meant a change, update the expected events here in the same commit.
  """

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.EventStore.Persistence

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "skein_event_snapshot_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    db_path = Path.join(tmp_dir, "events.db")

    Persistence.disable()
    EventStore.clear()

    on_exit(fn ->
      Persistence.disable()
      EventStore.clear()
      stop_repo()
      File.rm_rf!(tmp_dir)
    end)

    {:ok, db_path: db_path}
  end

  defp stop_repo do
    try do
      GenServer.stop(Skein.Runtime.Repo, :normal, 1000)
    catch
      :exit, _ -> :ok
    end
  end

  # Events as they are appended, and as they come back.
  @events [
    {:user_event,
     %{
       kind: :user_event,
       event: "player_joined",
       stream: "audit",
       data: %{"name" => "alice", "hp" => 100},
       wall_time: 1_760_000_000_000,
       url: "https://example.com"
     },
     %{
       # A key that the backend does not know stays a string
       "url" => "https://example.com",
       kind: :user_event,
       event: "player_joined",
       stream: "audit",
       data: %{"name" => "alice", "hp" => 100},
       wall_time: 1_760_000_000_000
     }},
    {:effect_span,
     %{
       kind: :llm,
       method: :chat,
       model: "claude-opus-4-8",
       duration_us: 1234,
       outcome: :ok
     },
     %{
       "model" => "claude-opus-4-8",
       kind: :llm,
       method: :chat,
       duration_us: 1234,
       outcome: :ok
     }},
    {:state_change,
     %{
       kind: :state_change,
       operation: :put,
       namespace: "sessions",
       key: "k1",
       value: "v1"
     },
     %{
       kind: :state_change,
       operation: :put,
       namespace: "sessions",
       key: "k1",
       value: "v1"
     }},
    {:annotation, %{kind: :annotation, key: "label", value: "checkout"},
     %{kind: :annotation, key: "label", value: "checkout"}},
    {:supervisor,
     %{kind: :supervisor, method: :gave_up, supervisor: "Main", reason: "It is over"},
     %{
       "supervisor" => "Main",
       "reason" => "It is over",
       kind: :supervisor,
       method: :gave_up
     }},
    {:nil_and_bool,
     %{kind: :user_event, event: "toggled", stream: "audit", data: nil, enabled: true},
     %{
       # nil and booleans do not become text
       "enabled" => true,
       kind: :user_event,
       event: "toggled",
       stream: "audit",
       data: nil
     }}
  ]

  test "events come back from the database as the snapshot says", %{db_path: db_path} do
    assert :ok = Persistence.enable(db_path)

    appended =
      for {name, event, _expected} <- @events do
        :ok = EventStore.append(event)
        {name, List.first(EventStore.recent(1))}
      end

    assert Persistence.flush() == :ok

    # What a restart does: the table is empty, and the same database is opened again.
    EventStore.clear()
    Persistence.disable()
    assert :ok = Persistence.enable(db_path)

    reloaded = EventStore.recent(length(@events))

    for {name, _event, expected} <- @events do
      {^name, original} = List.keyfind(appended, name, 0)

      found =
        Enum.find(reloaded, fn candidate ->
          Map.get(candidate, :id) == Map.get(original, :id)
        end)

      assert found, "#{name}: the event was not read back"

      # These two differ in each run. `:_key` is the key in the ETS table, and is not saved.
      assert Map.get(found, :id) == Map.get(original, :id)
      assert Map.get(found, :timestamp) == Map.get(original, :timestamp)

      normalized = Map.drop(found, [:id, :timestamp, :_key])

      # Every event also gets a wall-clock time when it is appended, unless it
      # brought its own. It comes back under an atom key with the same value.
      assert is_integer(original.wall_time)
      expected = Map.put_new(expected, :wall_time, original.wall_time)

      assert normalized == expected,
             "#{name}: the event comes back in another form. Programs read the saved " <>
               "events. If you meant the change, update the events here in the same commit"
    end
  end
end
