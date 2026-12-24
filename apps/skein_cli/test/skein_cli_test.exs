defmodule Skein.CLITest do
  use ExUnit.Case, async: false

  alias Skein.CLI

  test "skein_lsp is available for the lsp subcommand" do
    assert Code.ensure_loaded?(SkeinLsp)
  end

  @fixtures_dir Path.expand("fixtures", __DIR__)

  setup do
    File.mkdir_p!(@fixtures_dir)

    # Write a simple .skein file for testing
    hello_path = Path.join(@fixtures_dir, "hello.skein")

    File.write!(hello_path, """
    module Hello {
      fn greet(name: String) -> String {
        "Hello, ${name}!"
      }

      fn add(a: Int, b: Int) -> Int {
        a + b
      }

      test "greet works" {
        assert greet("World") == "Hello, World!"
      }

      test "add works" {
        assert add(2, 3) == 5
      }
    }
    """)

    on_exit(fn ->
      File.rm_rf!(@fixtures_dir)
    end)

    %{hello_path: hello_path}
  end

  # The commands compile in different ways, and none of them may leave a part of a file
  # out without saying so.
  @tag :tmp_dir
  test "no command accepts a file with a second module in it", %{tmp_dir: project} do
    file = Path.join(project, "src/main.skein")
    File.mkdir_p!(Path.dirname(file))

    File.write!(file, """
    module Main {
      capability http.in
      handler http GET "/" (req) -> { respond.text(200, "hi") }
      test "t" { assert true }
    }

    module Second { fn a() -> Int { nope } }
    """)

    {:reply, reply} =
      Skein.CLI.Mcp.handle_message(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "skein_compile_check", "arguments" => %{"path" => project}}
      })

    [%{"text" => mcp_answer}] = reply["result"]["content"]
    assert %{"ok" => false, "errors" => [mcp_error]} = Jason.decode!(mcp_answer)

    assert {:error, [compiled]} = CLI.compile([file])
    assert {:ok, %{compiled: 0, failed: [%{errors: [built]}]}} = CLI.build([project])

    output = ["--output", Path.join(project, "beams")]
    assert {:ok, %{compiled: 0, failed: [%{errors: [written]}]}} = CLI.build([project | output])
    assert {:ok, %{total: 0, compile_failed: [%{errors: [tested]}]}} = CLI.test_all([project])
    assert {:error, {:compile_failed, [%{errors: [ran]}]}} = CLI.run_config([project])

    for error <- [mcp_error | Enum.map([compiled, built, written, tested, ran], &json/1)] do
      assert %{"code" => "E0001", "location" => %{"file" => ^file, "line" => 7}} = error
      assert error["message"] =~ "module 'Second' needs a file of its own"
    end
  end

  defp json(error), do: error |> Jason.encode!() |> Jason.decode!()

  describe "compile/1" do
    test "compiles a valid .skein file", %{hello_path: path} do
      assert {:ok, mod, []} = CLI.compile([path])
      assert mod.greet("Skein") == "Hello, Skein!"
    end

    test "surfaces analyzer warnings alongside the compiled module" do
      path = Path.join(@fixtures_dir, "warned.skein")

      File.write!(path, """
      module Warned {
        capability http.out("api.example.com")

        fn greet(name: String) -> String {
          "Hello, ${name}!"
        }
      }
      """)

      assert {:ok, mod, [warning]} = CLI.compile([path])
      assert mod.greet("Skein") == "Hello, Skein!"
      assert warning.code == "W0002"
    end

    test "returns structured errors for a file that fails to compile" do
      path = Path.join(@fixtures_dir, "broken.skein")

      File.write!(path, """
      module Broken {
        fn greet(name: String) -> String {
      """)

      assert {:error, [%Skein.Error{} | _]} = CLI.compile([path])
    end

    test "returns error for nonexistent file" do
      assert {:error, _} = CLI.compile(["nonexistent.skein"])
    end

    test "returns error with no arguments" do
      assert {:error, message} = CLI.compile([])
      assert message =~ "Usage"
    end
  end

  describe "test/1" do
    test "runs tests in a .skein file and reports results", %{hello_path: path} do
      assert {:ok, results} = CLI.test([path])
      assert results.total == 2
      assert results.passed == 2
      assert results.failed == 0
    end

    test "reports failing tests" do
      fail_path = Path.join(@fixtures_dir, "fail.skein")

      File.write!(fail_path, """
      module FailTest {
        fn add(a: Int, b: Int) -> Int { a + b }

        test "wrong assertion" {
          assert add(2, 3) == 99
        }
      }
      """)

      assert {:ok, results} = CLI.test([fail_path])
      assert results.total == 1
      assert results.passed == 0
      assert results.failed == 1
    end

    test "failing assertions report operands, expression, and location" do
      fail_path = Path.join(@fixtures_dir, "fail_rich.skein")

      File.write!(fail_path, """
      module FailRichTest {
        fn add(a: Int, b: Int) -> Int { a + b }

        test "wrong assertion" {
          assert add(2, 3) == 99
        }
      }
      """)

      assert {:ok, results} = CLI.test([fail_path])
      [failure] = Enum.filter(results.results, &(&1.status == :failed))

      assert failure.error =~ "add(2, 3) == 99"
      assert failure.error =~ "left:  5"
      assert failure.error =~ "right: 99"
      assert failure.location =~ "fail_rich.skein:5"
    end

    test "returns error with no arguments" do
      assert {:error, message} = CLI.test([])
      assert message =~ "Usage"
    end
  end
end
