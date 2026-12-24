defmodule Skein.Runtime.TimerPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Runtime.Timer

  setup do
    on_exit(fn -> Timer.reset_all() end)
  end

  # Helper to call Timer.after/4 (reserved word in Elixir)
  defp timer_after(group \\ nil, delay_ms, callback, caps) do
    apply(Timer, :after, [group, delay_ms, callback, caps])
  end

  property "after always returns {:ok, string_ref}" do
    check all(delay <- integer(100..1000)) do
      Timer.reset_all()
      Process.sleep(50)

      {:ok, ref} = timer_after(delay, fn -> :ok end, [%{kind: "timer", params: []}])
      assert is_binary(ref)
      assert byte_size(ref) > 0
    end
  end

  property "interval always returns {:ok, string_ref}" do
    check all(interval <- integer(100..1000)) do
      Timer.reset_all()
      Process.sleep(50)

      {:ok, ref} = Timer.interval(nil, interval, fn -> :ok end, [%{kind: "timer", params: []}])
      assert is_binary(ref)
      assert byte_size(ref) > 0
    end
  end

  property "a time that a timer cannot wait is an Err that says so, and never a crash" do
    any_time = one_of([integer(-10..10), integer(-(10 ** 30)..(10 ** 30)), member_of([10 ** 12])])
    all_groups = [%{kind: "timer", params: []}]

    check all(ms <- any_time, work <- member_of([[], [fn -> :ok end]])) do
      for {name, least} <- [after: 0, interval: 1] do
        result = apply(Timer, name, [nil, ms, "task"] ++ work ++ [all_groups])

        if ms in least..(10 ** 12) do
          assert {:ok, ref} = result
          assert {:ok, ^ref} = Timer.cancel(nil, ref, all_groups)
        else
          assert {:error, message} = result
          assert message =~ "timer.#{name}"
          assert message =~ "from #{least} to"
          assert message =~ "got #{ms}"
        end
      end
    end
  end

  property "all timer refs are unique" do
    check all(count <- integer(2..10)) do
      Timer.reset_all()
      Process.sleep(50)

      refs =
        for _ <- 1..count do
          {:ok, ref} = timer_after(5000, fn -> :ok end, [%{kind: "timer", params: []}])
          ref
        end

      assert length(Enum.uniq(refs)) == count
    end
  end

  property "cancel always returns :ok regardless of ref" do
    check all(ref <- string(:alphanumeric, min_length: 1, max_length: 32)) do
      assert {:ok, ^ref} = Timer.cancel(nil, ref, [%{kind: "timer", params: []}])
    end
  end
end
