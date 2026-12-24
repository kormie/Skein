defmodule Skein.ReleaseCheckTest do
  @moduledoc """
  `scripts/check-release.sh` decides if a version may be tagged and published. A
  release needs the version in two `mix.exs` files and a dated changelog section, and
  no other file.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @script Path.expand("../../../scripts/check-release.sh", __DIR__)

  setup %{tmp_dir: tmp} do
    for folder <- ~w(scripts docs apps/skein_cli), do: File.mkdir_p!(Path.join(tmp, folder))
    File.cp!(@script, Path.join(tmp, "scripts/check-release.sh"))
    write(tmp, "mix.exs", ~s(  version: "2.3.0-rc.1",\n))
    write(tmp, "apps/skein_cli/mix.exs", ~s(  version: "2.3.0-rc.1",\n))
    write(tmp, "CHANGELOG.md", "# Changelog\n\n## v2.3.0-rc.1 (2030-01-31)\n\n- New.\n")
    :ok
  end

  defp write(tmp, file, text), do: File.write!(Path.join(tmp, file), text)

  defp check(tmp) do
    script = Path.join(tmp, "scripts/check-release.sh")
    # Without this, git would look for a repository in the folders above.
    env = [{"GIT_CEILING_DIRECTORIES", Path.dirname(tmp)}]
    System.cmd("bash", [script], env: env, stderr_to_stdout: true)
  end

  test "a matching version and a dated changelog section are enough", %{tmp_dir: tmp} do
    write(tmp, "README.md", "skein version  # prints skein 0.0.1\n")
    write(tmp, "docs/guide.md", "Skein 0.0.1 can do this too.\n")

    assert {output, 0} = check(tmp)
    assert output =~ "v2.3.0-rc.1"
  end

  test "two different versions are refused", %{tmp_dir: tmp} do
    write(tmp, "apps/skein_cli/mix.exs", ~s(  version: "2.2.0",\n))

    assert {output, 1} = check(tmp)
    assert output =~ "2.2.0"
  end

  test "a mix.exs without a version is refused", %{tmp_dir: tmp} do
    write(tmp, "mix.exs", "  deps: []\n")

    assert {output, 1} = check(tmp)
    assert output =~ "mix.exs"
  end

  test "a changelog section without a date is refused", %{tmp_dir: tmp} do
    write(tmp, "CHANGELOG.md", "# Changelog\n\n## v2.3.0-rc.1\n\n- New.\n")

    assert {output, 1} = check(tmp)
    assert output =~ "not dated"
  end

  test "a changelog without a section for the version is refused", %{tmp_dir: tmp} do
    # The final version is another one than its release candidate.
    write(tmp, "CHANGELOG.md", "# Changelog\n\n## Unreleased\n\n## v2.3.0 (2030-01-31)\n")

    assert {output, 1} = check(tmp)
    assert output =~ "no '## v2.3.0-rc.1"
  end
end
