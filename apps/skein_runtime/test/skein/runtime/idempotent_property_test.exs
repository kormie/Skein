defmodule Skein.Runtime.IdempotentPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Runtime.Idempotent

  setup do
    Idempotent.reset_all()
    :ok
  end

  property "check! returns :ok for any unique key on first call" do
    check all(key <- string(:alphanumeric, min_length: 1, max_length: 100)) do
      Idempotent.reset_all()
      assert :ok = Idempotent.check!(key)
    end
  end

  property "check! throws for any key that was already processed" do
    check all(key <- string(:alphanumeric, min_length: 1, max_length: 100)) do
      Idempotent.reset_all()
      Idempotent.check!(key)
      assert catch_throw(Idempotent.check!(key)) == {:idempotent_skip}
    end
  end

  property "distinct keys never interfere with each other" do
    check all(
            keys <-
              uniq_list_of(string(:alphanumeric, min_length: 1, max_length: 50),
                min_length: 1,
                max_length: 20
              )
          ) do
      Idempotent.reset_all()

      # All first calls should succeed
      for key <- keys do
        assert :ok = Idempotent.check!(key)
      end

      # All second calls should skip
      for key <- keys do
        assert catch_throw(Idempotent.check!(key)) == {:idempotent_skip}
      end
    end
  end

  property "clear allows reprocessing of any key" do
    check all(key <- string(:alphanumeric, min_length: 1, max_length: 100)) do
      Idempotent.reset_all()
      Idempotent.check!(key)
      Idempotent.clear(key)
      assert :ok = Idempotent.check!(key)
    end
  end

  property "processed? returns true iff key has been checked" do
    check all(key <- string(:alphanumeric, min_length: 1, max_length: 100)) do
      Idempotent.reset_all()
      refute Idempotent.processed?(key)
      Idempotent.check!(key)
      assert Idempotent.processed?(key)
    end
  end

  # Runs with one key, all at once. `ends` says how each of them ends if it gets
  # the key.
  property "of all the runs with a key at most one succeeds, and no two overlap" do
    check all(ends <- list_of(member_of([:ok, :fail, :crash]), min_length: 1, max_length: 12)) do
      Idempotent.reset_all()
      busy = :counters.new(1, [])

      outcomes =
        ends
        |> Task.async_stream(&attempt(&1, busy), max_concurrency: 12, ordered: false)
        |> Enum.map(fn {:ok, outcome} -> outcome end)

      succeeded = Enum.count(outcomes, &(&1 == :ok))

      refute :overlap in outcomes
      assert succeeded <= 1
      assert Idempotent.processed?("key") == (succeeded == 1)
      # Nobody was told that the work was done if it was not.
      assert succeeded == 1 or :skipped not in outcomes
      # Somebody always got the key.
      assert Enum.any?(outcomes, &(&1 in [:ok, :fail, :crash]))
      assert attempt(:ok, busy) == if(succeeded == 1, do: :skipped, else: :ok)
    end
  end

  defp attempt(ending, busy) do
    Idempotent.run(
      fn ->
        Idempotent.check!("key")
        :counters.add(busy, 1, 1)
        alone? = :counters.get(busy, 1) == 1
        Process.sleep(Enum.random(0..1))
        :counters.sub(busy, 1, 1)

        cond do
          not alone? -> :overlap
          ending == :crash -> raise "crash"
          true -> ending
        end
      end,
      &(&1 == :ok)
    )
  rescue
    Idempotent.InProgressError -> :turned_away
    RuntimeError -> :crash
  catch
    {:idempotent_skip} -> :skipped
  end
end
