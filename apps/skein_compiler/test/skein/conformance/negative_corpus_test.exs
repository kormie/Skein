defmodule Skein.Conformance.NegativeCorpusTest do
  @moduledoc """
  Every `*.skein` file under `conformance/negative/` is a program that the compiler
  must refuse. A header line says with which error codes:

      -- expect: E0020
      -- expect: E0020, E0022

  The program must get exactly those codes and no others. Every error must have its
  code, severity, message and location, and must encode to JSON. Its `fix_code` is
  Skein or nil, never a `//` placeholder.

  A new file with an `expect:` header is a new test.
  """
  use ExUnit.Case, async: true

  @fixtures_dir Path.join(__DIR__, "negative")

  defp expected_codes(source) do
    Regex.scan(~r/--\s*expect:\s*([A-Z0-9, ]+)/, source)
    |> Enum.flat_map(fn [_, codes] ->
      codes |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end)
    |> Enum.uniq()
  end

  @fixtures Path.wildcard(Path.join(@fixtures_dir, "*.skein"))

  test "the programs are found" do
    assert length(@fixtures) >= 8,
           "no programs in #{@fixtures_dir}"
  end

  for fixture <- @fixtures do
    name = Path.basename(fixture)

    @tag :conformance
    test "negative fixture rejected: #{name}" do
      source = File.read!(unquote(fixture))
      expected = expected_codes(source)

      assert expected != [],
             "fixture #{unquote(name)} is missing an `-- expect: <CODE>` header"

      {:ok, %{errors: errors}} = Skein.Compiler.check_file(unquote(fixture))
      codes = errors |> Enum.map(& &1.code) |> Enum.uniq() |> Enum.sort()

      assert errors != [],
             "fixture #{unquote(name)} was expected to FAIL to compile, but it was accepted"

      assert codes == Enum.sort(expected),
             "fixture #{unquote(name)} must emit exactly #{Enum.join(expected, ", ")}, " <>
               "got: #{Enum.join(codes, ", ")} — update the `-- expect:` header if the " <>
               "new diagnostic set is intentional"

      for error <- errors do
        assert is_binary(error.code) and error.code =~ ~r/\A[EW]\d{4}\z/,
               "fixture #{unquote(name)}: malformed diagnostic code #{inspect(error.code)}"

        assert error.severity in [:error, :warning]
        assert is_binary(error.message) and error.message != ""

        assert %{file: _, line: line, col: col} = error.location
        assert is_integer(line) and line >= 1
        assert is_integer(col) and col >= 1

        refute is_binary(error.fix_code) and error.fix_code =~ ~r|\A\s*//|,
               "fixture #{unquote(name)}: placeholder fix_code #{inspect(error.fix_code)}"

        assert {:ok, _} = Jason.encode(error),
               "fixture #{unquote(name)}: diagnostic not JSON-serializable"
      end
    end
  end
end
