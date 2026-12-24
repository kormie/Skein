defmodule Skein.CLI.SurfaceSnapshotTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Compares what the `skein` command prints and reads with the snapshots in
  `conformance/snapshots/`, so that a change to it is made on purpose: the help text and
  the zsh completions, which together have every command and flag, the versions of the
  `--json` output, and the keys of `[llm]` in `skein.toml`.

  To write new snapshots of the two texts, run this with SNAPSHOT_REGEN=1 and read the
  diff. `cli_surface.json` is edited by hand.
  """

  alias Skein.CLI.Json

  @usage Path.expand("../../../../conformance/snapshots/cli_usage.txt", __DIR__)
  @completions Path.expand("../../../../conformance/snapshots/cli_completions.zsh", __DIR__)
  @surface Path.expand("../../../../conformance/snapshots/cli_surface.json", __DIR__)

  defp check_text(snapshot, current, label) do
    if System.get_env("SNAPSHOT_REGEN") == "1" do
      File.write!(snapshot, current)
      flunk("wrote #{snapshot}. Read the diff before you commit it")
    else
      assert current == File.read!(snapshot),
             "#{label} differs from conformance/snapshots/#{Path.basename(snapshot)}. " <>
               "If you meant the change, run this test with SNAPSHOT_REGEN=1, read the " <>
               "diff and commit the snapshot with the change"
    end
  end

  test "the help text matches the snapshot" do
    # The version number changes with each release, and the snapshot should not.
    normalized =
      Regex.replace(
        ~r/\ASkein \S+ —/,
        Skein.CLI.Main.usage_text(),
        "Skein <version> —"
      )

    check_text(@usage, normalized, "the help text")
  end

  test "the zsh completions match the snapshot" do
    {:ok, script} = Skein.CLI.completions(["zsh"])
    check_text(@completions, script, "the zsh completions script")
  end

  defp surface, do: @surface |> File.read!() |> Jason.decode!()

  test "the versions of the --json output match the snapshot" do
    built = [
      Json.trace({:error, "x"}),
      Json.test({:error, "x"}),
      Json.compile({:error, "x"}),
      Json.build({:error, "x"})
    ]

    schemas = built |> Enum.map(& &1.schema) |> Enum.sort()
    assert schemas == surface()["json_schemas"]

    # Another key in the envelope needs a new version.
    for envelope <- built do
      assert envelope |> Map.keys() |> Enum.sort() == [:data, :ok, :schema]
    end
  end

  test "the [llm] keys in the snapshot are read" do
    toml = """
    [llm]
    backend = "openai_compatible"
    base_url = "https://llm.example.com/v1"
    api_key_env = "EXAMPLE_KEY"
    model_map = { "declared" = "served" }
    region = "us-east-1"
    """

    {:ok, parsed} = Skein.CLI.Config.parse(toml)
    profile = Skein.CLI.Config.llm_profile(parsed, nil)

    assert profile |> Map.keys() |> Enum.sort() == surface()["llm_profile_keys"]
  end

  test "an unknown key in skein.toml is not an error" do
    toml = """
    [project]
    name = "demo"
    some_other_key = "value"

    [totally_unknown_table]
    other = 42
    """

    assert {:ok, _parsed} = Skein.CLI.Config.parse(toml)
  end

  test "the completions have the values of skein new --backend in the snapshot" do
    {:ok, script} = Skein.CLI.completions(["zsh"])

    for backend <- surface()["new_backends"] do
      assert script =~ backend,
             "the completions script lacks the --backend value #{backend}"
    end
  end
end
