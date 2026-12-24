defmodule Skein.Snapshots.DiagnosticsSnapshotTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Compares the error codes with the snapshot `conformance/snapshots/diagnostics.json`,
  so that a change to them is made on purpose: the table in spec §7 (code, category
  and severity, not the meaning), the fields of an error, the edit kinds, and what a
  fix may change. Every code must also be on the errors page of the site.
  """

  @snapshot Path.expand("../../../../../conformance/snapshots/diagnostics.json", __DIR__)
  @spec_path Path.expand("../../../../../docs/SKEIN_SPEC.md", __DIR__)
  @errors_page Path.expand(
                 "../../../../../docs/site/src/content/docs/compiler/errors.md",
                 __DIR__
               )

  defp snapshot, do: @snapshot |> File.read!() |> Jason.decode!()

  defp spec_rows do
    Regex.scan(~r/^\| (E\d{4}|W\d{4}) \| ([^|]+) \| ([^|]+) \|/m, File.read!(@spec_path))
    |> Map.new(fn [_, code, category, severity] ->
      {code, %{"category" => String.trim(category), "severity" => String.trim(severity)}}
    end)
  end

  test "the codes, categories and severities in spec §7 match the snapshot" do
    assert spec_rows() == snapshot()["codes"],
           "the table in spec §7 differs from conformance/snapshots/diagnostics.json. " <>
             "Tools and people look codes up, so do not reuse or renumber one. " <>
             "If you meant the change, update the snapshot in the same commit"
  end

  test "no code is missing from the snapshot" do
    codes = Map.keys(snapshot()["codes"])

    errors = codes |> Enum.filter(&String.starts_with?(&1, "E")) |> Enum.sort()
    warnings = codes |> Enum.filter(&String.starts_with?(&1, "W")) |> Enum.sort()

    expected_errors =
      Enum.map(
        [1, 2, 3] ++ Enum.to_list(10..17) ++ Enum.to_list(20..48) ++ Enum.to_list(52..55) ++ [57],
        fn n ->
          "E" <> String.pad_leading(Integer.to_string(n), 4, "0")
        end
      )

    assert errors == expected_errors
    assert warnings == ["W0001", "W0002", "W0003", "W0004", "W0009"]
  end

  test "the fields of an error match the snapshot" do
    fields =
      %Skein.Error{}
      |> Map.from_struct()
      |> Map.keys()
      |> Enum.map(&Atom.to_string/1)
      |> Enum.sort()

    assert fields == snapshot()["error_fields"],
           "the fields of Skein.Error differ from conformance/snapshots/diagnostics.json. " <>
             "Programs read them as JSON. If you meant the change, update the snapshot " <>
             "in the same commit"
  end

  test "the edit kinds match the snapshot" do
    kinds = Skein.Error.edit_kinds() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
    assert kinds == snapshot()["edit_kinds"]
  end

  test "what a fix may change matches the snapshot" do
    labels = Skein.Error.fix_changes() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
    assert labels == snapshot()["fix_changes"]
  end

  test "every code is on the errors page of the site" do
    errors_page = File.read!(@errors_page)

    missing =
      snapshot()["codes"]
      |> Map.keys()
      |> Enum.reject(&String.contains?(errors_page, &1))

    assert missing == [],
           "docs/site/src/content/docs/compiler/errors.md lacks these codes: " <>
             inspect(missing)
  end
end
