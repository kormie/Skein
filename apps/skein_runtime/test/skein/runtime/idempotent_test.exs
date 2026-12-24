defmodule Skein.Runtime.IdempotentTest do
  use ExUnit.Case, async: false

  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Idempotent

  setup do
    Idempotent.reset_all()
    :ok
  end

  describe "check!/1" do
    test "returns :ok for new key" do
      assert :ok = Idempotent.check!("new-key-1")
    end

    test "throws {:idempotent_skip} for duplicate key" do
      assert :ok = Idempotent.check!("dup-key")

      assert catch_throw(Idempotent.check!("dup-key")) == {:idempotent_skip}
    end

    test "different keys are independent" do
      assert :ok = Idempotent.check!("key-a")
      assert :ok = Idempotent.check!("key-b")
      assert :ok = Idempotent.check!("key-c")

      assert catch_throw(Idempotent.check!("key-a")) == {:idempotent_skip}
      assert catch_throw(Idempotent.check!("key-b")) == {:idempotent_skip}
    end
  end

  test "a run that is skipped says so in the event log, and one that goes on does not" do
    EventStore.clear()
    Idempotent.check!("logged")
    assert EventStore.all() == []

    catch_throw(Idempotent.check!("logged"))
    assert [%{kind: :idempotent, method: :skip, key: "logged"}] = EventStore.all()
  end

  describe "run/2" do
    test "a run that succeeds keeps its keys" do
      assert Idempotent.run(fn -> Idempotent.check!("a") && :done end, &(&1 == :done)) == :done
      assert Idempotent.processed?("a")
      assert catch_throw(Idempotent.check!("a")) == {:idempotent_skip}
    end

    test "a run that fails gives its keys back, and only those" do
      Idempotent.check!("before")

      for fail <- [fn -> raise "no" end, fn -> throw(:no) end, fn -> exit(:no) end, fn -> :no end] do
        run = fn ->
          Idempotent.check!("a")
          Idempotent.check!("b")
          fail.()
        end

        try do
          assert Idempotent.run(run, &(&1 != :no)) == :no
        catch
          kind, _reason -> assert kind in [:error, :throw, :exit]
        end

        refute Idempotent.processed?("a")
        refute Idempotent.processed?("b")
      end

      assert Idempotent.processed?("before")
    end

    test "a crash leaves a run as it was" do
      crash = fn ->
        try do
          Idempotent.run(fn -> String.to_integer("x") end)
        catch
          kind, reason -> {kind, reason, __STACKTRACE__}
        end
      end

      assert {:error, :badarg, [{:erlang, :binary_to_integer, ["x"], _} | _]} = crash.()
    end

    # The second key was processed, but nobody did the work of the first one.
    test "a run that is skipped at its second key gives the first back" do
      Idempotent.check!("b")

      skipped = fn ->
        Idempotent.check!("a")
        Idempotent.check!("b")
      end

      assert catch_throw(Idempotent.run(skipped)) == {:idempotent_skip}
      refute Idempotent.processed?("a")
      assert Idempotent.processed?("b")

      assert Idempotent.run(fn -> Idempotent.check!("a") end) == :ok
      assert Idempotent.processed?("a")
    end

    test "a run may ask for the same key twice" do
      twice = fn ->
        Idempotent.check!("a")
        Idempotent.check!("a")
        :done
      end

      assert Idempotent.run(twice, &(&1 != :done)) == :done
      refute Idempotent.processed?("a")

      assert Idempotent.run(twice) == :done
      assert catch_throw(Idempotent.run(twice)) == {:idempotent_skip}
    end

    # Four processes go through the same keys in the same order. One that is behind
    # catches up, because it is turned away at once, so all the time they meet at the
    # next key. A gap between looking at a key and taking it shows as a second winner.
    test "of the runs that meet at a key exactly one gets it" do
      keys = for n <- 1..20_000, do: "key-#{n}"

      # Keys that nobody had before, and keys that a killed run left behind.
      for leave <- [fn -> Idempotent.reset_all() end, fn -> claim_and_die(keys) end] do
        leave.()

        winners =
          1..4
          |> Enum.map(fn _ -> Task.async(fn -> Enum.filter(keys, &wins?/1) end) end)
          |> Task.await_many(30_000)
          |> Enum.concat()
          |> Enum.frequencies()

        assert Enum.reject(keys, &(winners[&1] == 1)) == []
      end
    end

    test "a key is not processed before its run ends" do
      Idempotent.run(fn ->
        Idempotent.check!("a")
        refute Idempotent.processed?("a")
      end)

      assert Idempotent.processed?("a")
    end

    test "a key that expires during its run does not come back when the run ends" do
      Application.put_env(:skein_runtime, :idempotent_ttl_ms, 1)

      Idempotent.run(
        fn ->
          Idempotent.check!("a")
          Process.sleep(5)
          # Another run takes the key over, and succeeds.
          Task.await(Task.async(fn -> Idempotent.run(fn -> Idempotent.check!("a") end) end))
          Application.put_env(:skein_runtime, :idempotent_ttl_ms, :infinity)
          :failed
        end,
        &(&1 != :failed)
      )

      assert Idempotent.processed?("a")
    after
      Application.delete_env(:skein_runtime, :idempotent_ttl_ms)
    end
  end

  describe "processed?/1" do
    test "returns false for unseen key" do
      refute Idempotent.processed?("unseen")
    end

    test "returns true after check!" do
      Idempotent.check!("seen-key")
      assert Idempotent.processed?("seen-key")
    end
  end

  describe "clear/1" do
    test "allows reprocessing after clear" do
      Idempotent.check!("clear-me")
      assert Idempotent.processed?("clear-me")

      Idempotent.clear("clear-me")
      refute Idempotent.processed?("clear-me")

      # Should succeed again
      assert :ok = Idempotent.check!("clear-me")
    end
  end

  describe "reset_all/0" do
    test "clears all keys" do
      Idempotent.check!("r1")
      Idempotent.check!("r2")
      Idempotent.check!("r3")

      Idempotent.reset_all()

      refute Idempotent.processed?("r1")
      refute Idempotent.processed?("r2")
      refute Idempotent.processed?("r3")
    end
  end

  describe "TTL expiry" do
    test "expired keys are treated as new" do
      # Set a very short TTL for testing
      Application.put_env(:skein_runtime, :idempotent_ttl_ms, 1)

      Idempotent.check!("ttl-key")
      # Wait for expiry
      Process.sleep(5)

      # Should be treated as new
      assert :ok = Idempotent.check!("ttl-key")
    after
      Application.delete_env(:skein_runtime, :idempotent_ttl_ms)
    end
  end

  describe "sweep_expired/0" do
    test "removes expired keys" do
      Application.put_env(:skein_runtime, :idempotent_ttl_ms, 1)

      Idempotent.check!("sweep-1")
      Idempotent.check!("sweep-2")
      Process.sleep(5)

      removed = Idempotent.sweep_expired()
      assert removed >= 2
    after
      Application.delete_env(:skein_runtime, :idempotent_ttl_ms)
    end

    test "does not remove unexpired keys" do
      # Default TTL is 1 hour, so these won't expire
      Idempotent.check!("fresh-1")
      Idempotent.check!("fresh-2")

      removed = Idempotent.sweep_expired()
      assert removed == 0
      assert Idempotent.processed?("fresh-1")
    end

    test "removes nothing when keys never expire" do
      Application.put_env(:skein_runtime, :idempotent_ttl_ms, :infinity)
      Idempotent.check!("for-ever")

      assert Idempotent.sweep_expired() == 0
      assert Idempotent.processed?("for-ever")
    after
      Application.delete_env(:skein_runtime, :idempotent_ttl_ms)
    end
  end

  describe "periodic sweep" do
    setup do
      Application.put_env(:skein_runtime, :idempotent_ttl_ms, 1)
      on_exit(fn -> Application.delete_env(:skein_runtime, :idempotent_ttl_ms) end)
    end

    test "the runtime application runs the sweeper" do
      children = Supervisor.which_children(SkeinRuntime.Supervisor)

      assert Enum.any?(children, fn {id, _pid, _type, _modules} -> id == Idempotent end)
    end

    test "keys that nobody checks again leave the table" do
      for n <- 1..100, do: Idempotent.check!("one-off-#{n}")

      start_supervised!({Idempotent, name: nil, sweep_every_ms: 5})

      assert eventually(fn -> :ets.info(:skein_idempotent_keys, :size) == 0 end)
    end
  end

  defp wins?(key) do
    Idempotent.run(fn -> Idempotent.check!(key) end) == :ok
  rescue
    Idempotent.InProgressError -> false
  catch
    {:idempotent_skip} -> false
  end

  defp claim_and_die(keys) do
    Idempotent.reset_all()

    {pid, monitor} =
      spawn_monitor(fn ->
        Idempotent.run(fn ->
          Enum.each(keys, &Idempotent.check!/1)
          Process.exit(self(), :kill)
        end)
      end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000
  end

  defp eventually(check, attempts \\ 100) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(5)
        eventually(check, attempts - 1)
    end
  end
end
