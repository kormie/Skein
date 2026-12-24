defmodule Skein.CLI.DogfoodCorpusTest do
  @moduledoc """
  Compiles and runs the tests of two real programs that other repositories keep, so that a
  change to Skein is tried on more than our own examples. `conformance/dogfood/<name>/`
  has a small copy of each, and `conformance/dogfood.json` says of which commit:

  - `dungeon`, from kormie/skein-testing: HTTP, store, llm and tool.call, in scenarios
  - `fablepool`, from kormie/FablePool-skein: a larger program that is mostly plain code

  Each names how many tests it has. Otherwise a file that no longer compiles would take
  its tests with it, and the rest would pass.

  If a change to Skein breaks one of them for a good reason, change the program in its own
  repository, name the new commit in `dogfood.json`, and copy it here, all in the same
  pull request.
  """
  use ExUnit.Case, async: false

  alias Skein.CLI

  @corpus_dir Path.expand("../../../../conformance/dogfood", __DIR__)
  @pins_file Path.expand("../../../../conformance/dogfood.json", __DIR__)

  @pins @pins_file |> File.read!() |> Jason.decode!()

  setup do
    # `skein test` sets the model backend of the project, for the whole VM.
    previous_backend = Skein.Runtime.Llm.get_backend()
    on_exit(fn -> Skein.Runtime.Llm.set_backend(previous_backend) end)
    :ok
  end

  test "every pinned project has a checked-in corpus copy and vice versa" do
    pinned = @pins["projects"] |> Map.keys() |> Enum.sort()

    checked_in =
      @corpus_dir
      |> File.ls!()
      |> Enum.filter(&File.dir?(Path.join(@corpus_dir, &1)))
      |> Enum.sort()

    assert pinned == checked_in,
           "conformance/dogfood.json pins #{inspect(pinned)} but " <>
             "conformance/dogfood/ holds #{inspect(checked_in)} — keep them in sync"
  end

  for {name, pin} <- @pins["projects"] do
    @tag :dogfood
    @tag timeout: 120_000
    test "dogfood project runs green: #{name} (#{pin["repo"]})" do
      name = unquote(name)
      expected_tests = unquote(pin["expected_tests"])
      project_dir = Path.join(@corpus_dir, name)

      assert {:ok, result} = CLI.test_all([project_dir])

      if result.compile_failed != [] do
        details =
          Enum.map_join(result.compile_failed, "\n", fn %{file: file, errors: errors} ->
            rendered =
              Enum.map_join(errors, "\n", fn e ->
                "  #{e.code} #{e.location.file}:#{e.location.line}: #{e.message}"
              end)

            "#{file}:\n#{rendered}"
          end)

        flunk(
          "dogfood project '#{name}' no longer compiles against this revision " <>
            "(change the program, then the commit in dogfood.json and the copy):\n" <>
            details
        )
      end

      failed = Enum.filter(result.results, &(&1.status == :failed))

      assert failed == [],
             "dogfood project '#{name}' has failing tests:\n" <>
               Enum.map_join(failed, "\n", fn r ->
                 "  #{r.file} — #{r.name}: #{inspect(r[:error] || r)}"
               end)

      assert result.total == expected_tests,
             "dogfood project '#{name}' ran #{result.total} tests but the pin " <>
               "expects exactly #{expected_tests} — a file was skipped, or the copy " <>
               "is not the one that conformance/dogfood.json describes"
    end
  end
end
