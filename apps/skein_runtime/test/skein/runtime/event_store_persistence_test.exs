defmodule Skein.Runtime.EventStore.PersistenceTest do
  @moduledoc """
  Restart-durability tests for the opt-in EventStore SQLite persistence
  (`Skein.Runtime.EventStore.Persistence`, issue #299 / roadmap C6).

  Events flow through the ORDINARY `EventStore.append/1` / `EventStore.log/4`
  path; persistence is an async side channel enabled by `Persistence.enable/1`
  (which `skein run` calls by default). A restart is simulated by wiping the
  ETS log (`EventStore.clear/0`) and re-enabling persistence against the same
  database file.

  ## Pinned persisted-and-reloaded event shape

  Persisted events round-trip through JSON (`SqliteBackend`), so a reloaded
  event is NOT bit-identical to the original:

  - keys in the backend's known metadata set (`id`, `kind`, `timestamp`,
    `event`, `stream`, `data`, `method`, `operation`, `namespace`, `key`,
    `value`, `order`, `outcome`, `duration_us`, `wall_time`) come back as
    atom keys; all other keys come back as STRING keys (e.g. `"url"`)
  - `kind`/`method`/`operation`/`outcome` values are re-atomized; all other
    atom values come back as strings (`nil`/booleans are preserved as JSON
    null/booleans)
  - nested map data keeps its JSON shape: string keys throughout
  - `id`, `timestamp` and `wall_time` are the original values assigned at
    append time
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.EventStore.Persistence
  alias Skein.Runtime.EventStore.SqliteBackend
  alias Skein.Runtime.Replay

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "skein_event_persistence_#{System.unique_integer([:positive])}"
      )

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

  describe "disabled by default" do
    test "ordinary append never touches the database", %{db_path: db_path} do
      :ok = EventStore.append(%{kind: :user_event, event: "login", data: "alice"})

      refute Persistence.enabled?()
      assert Persistence.flush() == :ok
      refute File.exists?(db_path)
    end
  end

  describe "enable/1 + ordinary append path" do
    test "events survive a simulated restart (ETS wipe + fresh enable)", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)
      assert Persistence.enabled?()

      :ok =
        EventStore.append(%{
          kind: :user_event,
          event: "login",
          stream: "audit",
          data: %{"user" => "alice"}
        })

      :ok = EventStore.append(%{kind: :effect, method: :get, url: "/api"})

      assert :ok = Persistence.flush()
      assert File.exists?(db_path)

      # Simulate restart: ETS log wiped, persistence re-enabled fresh.
      Persistence.disable()
      EventStore.clear()
      assert EventStore.count() == 0

      assert :ok = Persistence.enable(db_path)
      assert EventStore.count() == 2

      # Round-tripped user event: known keys re-atomized, kind re-atomized,
      # data keeps its JSON string keys.
      [user_event] = EventStore.query(kind: :user_event)
      assert user_event.kind == :user_event
      assert user_event.event == "login"
      assert user_event.stream == "audit"
      assert user_event.data == %{"user" => "alice"}
      assert is_binary(user_event.id)
      assert is_integer(user_event.timestamp)

      # Round-tripped effect: method value re-atomized; unknown keys
      # ("url") come back as STRING keys — pinned honestly.
      [effect] = EventStore.query(kind: :effect)
      assert effect.method == :get
      refute Map.has_key?(effect, :url)
      assert effect["url"] == "/api"
    end

    test "event.log path is persisted with its stream label", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      capabilities = [%{kind: "event.log", params: ["audit"]}]

      assert {:ok, "user.signup"} =
               EventStore.log("audit", "user.signup", %{"plan" => "pro"}, capabilities)

      assert :ok = Persistence.flush()

      Persistence.disable()
      EventStore.clear()
      assert :ok = Persistence.enable(db_path)

      [event] = EventStore.query(kind: :user_event)
      assert event.event == "user.signup"
      assert event.stream == "audit"
      assert event.data == %{"plan" => "pro"}
      assert is_integer(event.wall_time)
    end

    test "reloaded events keep their original id and timestamp", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      :ok = EventStore.append(%{kind: :user_event, event: "once", data: nil})
      assert :ok = Persistence.flush()

      [original] = EventStore.query(kind: :user_event)

      Persistence.disable()
      EventStore.clear()
      assert :ok = Persistence.enable(db_path)

      [reloaded] = EventStore.query(kind: :user_event)
      assert reloaded.id == original.id
      assert reloaded.timestamp == original.timestamp
      assert reloaded.data == nil
    end

    test "enable is idempotent — re-enabling does not duplicate events", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      :ok = EventStore.append(%{kind: :user_event, event: "one", data: 1})
      :ok = EventStore.append(%{kind: :user_event, event: "two", data: 2})
      assert :ok = Persistence.flush()

      # Enabling again while the ETS log is still populated must not
      # duplicate: the reload is deduplicated by event id.
      assert :ok = Persistence.enable(db_path)
      assert EventStore.count() == 2

      Persistence.disable()
      assert :ok = Persistence.enable(db_path)
      assert EventStore.count() == 2
    end
  end

  describe "eviction vs. durability" do
    test "ETS stays bounded while SQLite keeps everything", %{db_path: db_path} do
      original = Application.get_env(:skein_runtime, :event_store_max_events)
      Application.put_env(:skein_runtime, :event_store_max_events, 5)

      on_exit(fn ->
        case original do
          nil -> Application.delete_env(:skein_runtime, :event_store_max_events)
          value -> Application.put_env(:skein_runtime, :event_store_max_events, value)
        end
      end)

      assert :ok = Persistence.enable(db_path)

      for i <- 1..12 do
        :ok = EventStore.append(%{kind: :user_event, event: "e#{i}", data: i})
      end

      assert :ok = Persistence.flush()

      # ETS is bounded to the configured maximum...
      assert EventStore.count() == 5

      # ...while SQLite retained the full history.
      assert length(SqliteBackend.load_all()) == 12
    end
  end

  describe "several runs in one database" do
    # Monotonic time starts again near the same value in every VM, so a row of an
    # earlier run can carry a larger timestamp than anything this VM will ever make.
    defp event_of_earlier_run(name, timestamp) do
      %{id: "earlier-#{name}", kind: :user_event, event: name, timestamp: timestamp}
    end

    defp far_future, do: System.monotonic_time(:microsecond) + 1_000_000_000_000

    test "an earlier run's events sort before this run's events", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)
      SqliteBackend.persist(event_of_earlier_run("old", far_future()))
      Persistence.disable()

      assert :ok = Persistence.enable(db_path)
      :ok = EventStore.append(%{kind: :user_event, event: "new"})

      assert Enum.map(EventStore.recent(2), & &1.event) == ["new", "old"]
      assert Enum.map(EventStore.all(), & &1.event) == ["new", "old"]
      assert Enum.map(EventStore.snapshot(), & &1.event) == ["old", "new"]
    end

    test "a full log drops the earlier run's events first", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)
      for n <- 1..3, do: SqliteBackend.persist(event_of_earlier_run("old#{n}", far_future() + n))
      Persistence.disable()
      assert :ok = Persistence.enable(db_path)

      Application.put_env(:skein_runtime, :event_store_max_events, 3)
      on_exit(fn -> Application.delete_env(:skein_runtime, :event_store_max_events) end)

      :ok = EventStore.append(%{kind: :user_event, event: "new1"})
      :ok = EventStore.append(%{kind: :user_event, event: "new2"})

      assert Enum.map(EventStore.all(), & &1.event) == ["new2", "new1", "old3"]
    end

    property "every reader returns the order in which events were written", %{db_path: db_path} do
      check all(
              runs <- list_of(list_of(integer(), min_length: 1, max_length: 4), max_length: 5),
              limit <- integer(1..25),
              max_runs: 40
            ) do
        assert :ok = Persistence.enable(db_path)
        SqliteBackend.clear()
        EventStore.clear()

        written =
          for {timestamps, run} <- Enum.with_index(runs),
              {timestamp, n} <- Enum.with_index(Enum.sort(timestamps)) do
            name = "#{run}.#{n}"
            SqliteBackend.persist(event_of_earlier_run(name, timestamp))
            name
          end

        Persistence.disable()
        assert :ok = Persistence.enable(db_path)

        newest_first = Enum.reverse(written)
        assert Enum.map(EventStore.all(), & &1.event) == newest_first
        assert {:ok, events} = SqliteBackend.read_recent(db_path, limit: limit)
        assert Enum.map(events, & &1.event) == Enum.take(newest_first, limit)
      end
    end
  end

  describe "wall-clock time" do
    test "every event carries it, and it survives a restart", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)
      before = System.system_time(:microsecond)
      :ok = EventStore.append(%{kind: :http, method: :get, url: "/a"})
      [event] = EventStore.recent(1)
      assert event.wall_time in before..System.system_time(:microsecond)

      assert :ok = Persistence.flush()
      Persistence.disable()
      EventStore.clear()
      assert :ok = Persistence.enable(db_path)
      assert [%{wall_time: reloaded}] = EventStore.recent(1)
      assert reloaded == event.wall_time
    end
  end

  test "writing events puts no SQL in the log", %{db_path: db_path} do
    log =
      capture_log(fn ->
        assert :ok = Persistence.enable(db_path)
        :ok = EventStore.append(%{kind: :llm, method: :chat, input: "a private prompt"})
        assert :ok = Persistence.flush()
        assert [%{kind: :llm}] = SqliteBackend.load_all()
      end)

    refute log =~ "a private prompt"
    refute log =~ "skein_events"
  end

  describe "a value that JSON has no form for" do
    test "is stored: enum values with data, optional fields, sets", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      stored = [
        {{:b, "card 4111"}, ["b", "card 4111"]},
        {{:some, "x"}, "x"},
        {%{name: "Ada", nick: {:some, "a"}, age: :none}, %{"name" => "Ada", "nick" => "a"}},
        {MapSet.new([1, 2]), [1, 2]},
        {%{at: ~U[2026-01-15 09:30:12Z]}, %{"at" => "2026-01-15T09:30:12Z"}}
      ]

      log =
        capture_log(fn ->
          for {value, _json} <- stored do
            :ok = EventStore.append(%{kind: :user_event, event: "e", data: value})
          end

          assert :ok = Persistence.flush()
        end)

      refute log =~ "4111"
      assert Enum.map(SqliteBackend.load_all(), & &1.data) == Enum.map(stored, &elem(&1, 1))
    end

    property "never costs the event", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      check all(data <- one_of([term(), constant(self()), constant(&Enum.map/2), binary()])) do
        :ok = EventStore.append(%{kind: :user_event, event: "e", data: %{data => 1, v: data}})
        [%{id: id}] = EventStore.recent(1)
        assert :ok = Persistence.flush()
        assert {:ok, [%{id: ^id}]} = SqliteBackend.read_recent(db_path, limit: 1)
      end
    end
  end

  describe "SqliteBackend.newest_run/1" do
    # Every field that decides it. The names are those that the runtime writes.
    defp event_of_a_run do
      gen all(
            kind <-
              member_of(
                ~w(http llm tool uuid instant agent process handler store memory queue timer)a
              ),
            method <- member_of(~w(get call chat start resume stop spawn run register publish)a),
            rest <-
              fixed_map(%{
                instance_id: member_of([nil, "a1"]),
                in_tool: member_of([nil, nil, "Orders.Find"]),
                not_sent: member_of([nil, nil, true]),
                outcome: member_of([nil, :ok, :error])
              })
          ) do
        rest
        |> Map.reject(&match?({_field, nil}, &1))
        |> Map.merge(%{kind: kind, method: method, run: "r1"})
      end
    end

    property "finds a run if a golden test can replay something of it", %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      check all(event <- event_of_a_run(), max_runs: 300) do
        SqliteBackend.clear()
        SqliteBackend.persist(Map.merge(event, %{id: "1", timestamp: 1}))

        expected = if Replay.recording([event]) != [], do: "r1"
        assert SqliteBackend.newest_run(db_path) == {:ok, expected}
      end
    end
  end

  describe "SqliteBackend.read_recent/2" do
    setup %{db_path: db_path} do
      assert :ok = Persistence.enable(db_path)

      for n <- 1..4 do
        kind = if rem(n, 2) == 0, do: :llm, else: :http
        :ok = EventStore.append(%{kind: kind, method: :get, n: n})
      end

      assert :ok = Persistence.flush()
      :ok
    end

    defp numbers({:ok, events}), do: Enum.map(events, & &1["n"])

    test "returns the newest events first, up to the limit", %{db_path: db_path} do
      assert numbers(SqliteBackend.read_recent(db_path, limit: 3)) == [4, 3, 2]
    end

    test "counts the limit after the kind filter", %{db_path: db_path} do
      assert numbers(SqliteBackend.read_recent(db_path, limit: 2, kind: "http")) == [3, 1]
      assert numbers(SqliteBackend.read_recent(db_path, limit: 2, kind: "no_such_kind")) == []
    end

    test "a limit that is larger than any SQLite integer returns everything",
         %{db_path: db_path} do
      limit = 99_999_999_999_999_999_999
      assert numbers(SqliteBackend.read_recent(db_path, limit: limit)) == [4, 3, 2, 1]
    end

    test "SqliteBackend.kinds/1 lists the kinds that the file holds", %{db_path: db_path} do
      assert SqliteBackend.kinds(db_path) == {:ok, ["http", "llm"]}
      SqliteBackend.clear()
      assert SqliteBackend.kinds(db_path) == {:ok, []}
    end

    test "reads while the service still has the database open, and sees later events",
         %{db_path: db_path} do
      assert length(numbers(SqliteBackend.read_recent(db_path, limit: 10))) == 4
      :ok = EventStore.append(%{kind: :http, method: :get, n: 5})
      assert :ok = Persistence.flush()
      assert hd(numbers(SqliteBackend.read_recent(db_path, limit: 10))) == 5
    end

    test "reads after the service has stopped", %{db_path: db_path} do
      Persistence.disable()
      stop_repo()
      assert numbers(SqliteBackend.read_recent(db_path, limit: 10)) == [4, 3, 2, 1]
    end

    test "a missing file is an error and is not created", %{db_path: db_path} do
      missing = Path.join(Path.dirname(db_path), "nothing.db")
      assert {:error, message} = SqliteBackend.read_recent(missing, limit: 10)
      assert is_binary(message)
      refute File.exists?(missing)
    end

    test "a file that is not an event database is an error", %{db_path: db_path} do
      other = Path.join(Path.dirname(db_path), "other.db")
      File.write!(other, "this is a plain text file, not a database, and it is long enough")
      assert {:error, message} = SqliteBackend.read_recent(other, limit: 10)
      assert is_binary(message)
    end
  end
end
