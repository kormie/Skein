defmodule Skein.Conformance.PositiveCorpusTest do
  @moduledoc """
  Every `*.skein` file under `conformance/positive/` is a program that must compile
  and load, not only pass the analyzer. If it has a `main/0`, that must run too.

  A new file is a new test. `codegen_soundness_property_test.exs` checks the same
  thing for generated programs.
  """
  use ExUnit.Case, async: true

  @fixtures_dir Path.join(__DIR__, "positive")
  @fixtures Path.wildcard(Path.join(@fixtures_dir, "*.skein"))

  test "the programs are found" do
    assert length(@fixtures) >= 6,
           "no programs in #{@fixtures_dir}"
  end

  for fixture <- @fixtures do
    name = Path.basename(fixture)

    @tag :conformance
    test "positive fixture compiles, loads, and runs: #{name}" do
      case Skein.Compiler.compile_file(unquote(fixture)) do
        {:module, mod} ->
          assert Code.ensure_loaded?(mod)

          if function_exported?(mod, :main, 0) do
            mod.main()
          end

        {:error, errors} ->
          flunk("""
          positive fixture #{unquote(name)} must compile and load, got:

          #{inspect(Enum.map(errors, &{&1.code, &1.message}), pretty: true)}
          """)
      end
    end
  end
end
