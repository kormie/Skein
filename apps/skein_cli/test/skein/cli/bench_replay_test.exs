defmodule Skein.CLI.BenchReplayTest do
  use ExUnit.Case, async: true

  alias Skein.CLI.Bench

  @moduledoc """
  Compiles the recorded answers of a model in `conformance/writability` again. When they
  were recorded, every task ended in a program that compiles. If one does not any more,
  the language or its diagnostics have changed: repair that, or record again with
  `mix skein.bench -- --live` in the same pull request and say how the numbers changed.
  """

  @recordings Path.expand("../../../../../conformance/writability/recordings.json", __DIR__)

  test "every recorded task still converges to green" do
    assert {:ok, report} = Bench.run_replay(@recordings)

    assert report.summary.failed == [],
           "recorded tasks no longer converge: #{inspect(report.summary.non_converged_codes)}"

    assert report.summary.tasks == length(Skein.CLI.Bench.Tasks.suite())
  end

  test "the published numbers hold, with and without automatic changes to the rules" do
    assert {:ok, report} = Bench.run_replay(@recordings)

    # The documentation gives both numbers. The task that needs a rule changed for
    # it calls a tool that it did not declare.
    assert report.summary.green == 12
    assert report.summary.green_without_rule_changes == 11

    assert [{"scenario_providers", ["E0012"]}] =
             for(
               task <- report.tasks,
               codes = Enum.flat_map(task.iterations_detail, & &1.rule_changes),
               codes != [],
               do: {task.id, codes}
             )
  end

  test "the recorded quality bar holds: most tasks compile first-try" do
    assert {:ok, report} = Bench.run_replay(@recordings)

    # In the recorded run it was 9 of 12.
    assert report.summary.first_try_rate >= 0.5,
           "first-try rate collapsed to #{report.summary.first_try_rate}"
  end
end
