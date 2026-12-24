defmodule Skein.CLI.TestingPageTest do
  @moduledoc """
  The tests that the page about tests shows do what the page says: each module on it
  passes `skein test`, without a warning.
  """
  use ExUnit.Case, async: false

  alias Skein.CLI

  @page Path.expand("../../../../docs/site/src/content/docs/language/testing.md", __DIR__)
  @tmp_dir Path.expand("../../tmp/testing_page_test", __DIR__)

  setup do
    File.rm_rf!(@tmp_dir)
    File.mkdir_p!(@tmp_dir)
    on_exit(fn -> File.rm_rf!(@tmp_dir) end)
  end

  test "every module on the page passes its own tests" do
    modules =
      for [code] <-
            Regex.scan(~r/^```skein\n(module .*?)^```/ms, File.read!(@page),
              capture: :all_but_first
            ),
          # `FirstTenMinutesTest` types in the page's golden test, with its recording
          code =~ ~r/^\s*(test|scenario) "/m,
          do: code

    assert Enum.any?(modules, &(&1 =~ "implement(req: HttpRequest)")), "no stand-in on the page"

    for code <- modules do
      file = Path.join(@tmp_dir, "example.skein")
      File.write!(file, code)

      assert {:ok, %{warnings: []}} = Skein.Compiler.check_string(code)
      assert {:ok, %{failed: 0, passed: passed}} = CLI.test([file]), code
      assert passed > 0
    end
  end
end
