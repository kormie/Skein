defmodule Skein.CLI.ProjectFilesTest do
  @moduledoc """
  Every command that compiles a project refuses files that disagree. What counts as that
  is in `Skein.ProjectFilesTest`.
  """
  use ExUnit.Case, async: false

  alias Skein.CLI
  alias Skein.CLI.Mcp
  alias Skein.Runtime.Tool

  @moduletag :tmp_dir

  defp write(dir, files) do
    for {name, source} <- files do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
    end

    dir
  end

  defp shop(answer),
    do: """
    module ProjectShop {
      fn who() -> String { "#{answer}" }
      test "#{answer}" { assert who() == "#{answer}" }
    }
    """

  defp service(name, route),
    do: """
    module #{name} {
      capability http.in
      handler http GET "#{route}" (req) -> { respond.text(200, "#{name}") }
      test "#{name}" { assert 1 == 1 }
    }
    """

  defp notes(name, field),
    do: """
    module #{name} {
      capability store.table("notes", Note)
      type Note { id: String @primary #{field} }
      fn count() -> Int { List.length(store.notes.query({ })!) }
    }
    """

  defp tool(name, answer),
    do: """
    module #{name} {
      tool Project.Who {
        input { n: Int }
        output { who: String }
        implement { Ok({ who: "#{answer}" }) }
      }
    }
    """

  # What each command says about the files of a project, as `{file, code, message}`.
  defp refused(dir) do
    {:ok, built} = CLI.build([dir])
    {:ok, on_disk} = CLI.build([dir, "--output", Path.join(dir, "out")])
    {:ok, tested} = CLI.test_all([dir])
    assert {:error, {:compile_failed, not_started}} = CLI.run_config([dir])

    assert built.failed == not_started
    assert on_disk.failed == not_started
    assert tested.compile_failed == not_started

    errors = Enum.flat_map(not_started, & &1.errors)
    assert mcp(dir)["errors"] == errors |> Jason.encode!() |> Jason.decode!()

    for %{file: file, errors: errors} <- not_started, error <- errors do
      assert error.location.file == file
      {Path.relative_to(file, dir), error.code, error.message}
    end
  end

  defp mcp(path) do
    params = %{"name" => "skein_compile_check", "arguments" => %{"path" => path}}
    request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}
    {:reply, %{"result" => %{"content" => [%{"text" => text}]}}} = Mcp.handle_message(request)
    Jason.decode!(text)
  end

  test "two modules of one name: the first file is compiled, the second is refused",
       %{tmp_dir: tmp} do
    dir = write(tmp, [{"src/a.skein", shop("first")}, {"src/sub/b.skein", shop("second")}])

    assert [{"src/sub/b.skein", "E0011", message}] = refused(dir)
    assert message =~ "module 'ProjectShop'"
    assert message =~ "src/a.skein:1"
    assert message =~ "src/sub/b.skein"

    # The tests of the first file still run, and only those
    assert {:ok, %{passed: 1, total: 1, results: [%{description: "first"}]}} = CLI.test_all([dir])

    # On the disk is the first one too
    {:ok, %{modules: [module], beam_files: [beam]}} =
      CLI.build([dir, "--output", Path.join(dir, "out")])

    assert module.who() == "first"
    assert {:module, ^module} = :code.load_binary(module, ~c"#{beam}", File.read!(beam))
    assert module.who() == "first"
  end

  test "the input of a tool in another file", %{tmp_dir: tmp} do
    caller = """
    module ProjectCaller {
      capability tool.use(Project.Who)
      fn who() -> String { tool.call(Project.Who, { m: 1 })!.who }
    }
    """

    dir = write(tmp, [{"src/a.skein", caller}, {"src/b.skein", tool("ProjectTool", "me")}])

    assert refused(dir) == [
             {"src/a.skein", "E0020", "Tool 'Project.Who' input has no field 'm'"},
             {"src/a.skein", "E0020",
              "Missing required input field 'n' in the call to 'Project.Who'"}
           ]
  end

  test "one store table with two record types", %{tmp_dir: tmp} do
    dir =
      write(tmp, [
        {"src/a.skein", notes("ProjectA", "n: Int")},
        {"src/b.skein", notes("ProjectB", "text: String")},
        {"src/c.skein", service("ProjectC", "/c")}
      ])

    assert [{"src/b.skein", "E0043", message}] = refused(dir)
    assert message =~ "src/a.skein:2 and 'Note' in"
  end

  test "one tool in two modules", %{tmp_dir: tmp} do
    dir =
      write(tmp, [
        {"src/a.skein", tool("ProjectA", "a")},
        {"src/b.skein", tool("ProjectB", "b")},
        {"src/c.skein", service("ProjectC", "/c")}
      ])

    assert [{"src/b.skein", "E0011", _message}] = refused(dir)

    # The table of tools has the first one
    caps = [%{kind: "tool.use", params: ["Project.Who"]}]
    assert {:ok, %{who: "a"}} = Tool.call("Project.Who", %{n: 1}, caps)
  end

  test "one route in two modules", %{tmp_dir: tmp} do
    dir =
      write(tmp, [
        {"src/a.skein", service("ProjectA", "/users/:id")},
        {"src/b.skein", service("ProjectB", "/users/me")}
      ])

    assert [{"src/b.skein", "E0011", message}] = refused(dir)
    assert message =~ "'GET /users/me' in"
  end

  test "a file with both kinds of errors gets all of them", %{tmp_dir: tmp} do
    broken = String.replace(shop("second"), "who() ==", "nobody() ==")
    dir = write(tmp, [{"src/a.skein", shop("first")}, {"src/b.skein", broken}])

    {:ok, %{failed: [%{errors: errors}]}} = CLI.build([dir])
    assert ["E0011" | rest] = Enum.map(errors, & &1.code)
    assert "E0010" in rest
  end

  describe "a file in test/" do
    test "is compared with those in src/", %{tmp_dir: tmp} do
      dir = write(tmp, [{"src/a.skein", shop("first")}, {"test/a.skein", shop("second")}])

      assert {:ok, %{errors: 0}} = CLI.build([dir])
      assert {:ok, %{compile_failed: [%{file: file}]}} = CLI.test_all([dir])
      assert file == Path.join(dir, "test/a.skein")
      assert %{"ok" => false} = mcp(dir)

      # Also if only that file is asked for
      File.cd!(dir, fn ->
        assert {:ok, %{compile_errors: 1, total: 0}} = CLI.test_all(["test/a.skein"])
      end)
    end

    test "can have a route of its own, because nothing serves it with the others",
         %{tmp_dir: tmp} do
      dir =
        write(tmp, [
          {"src/a.skein", service("ProjectA", "/health")},
          {"test/a.skein", service("ProjectATest", "/health")}
        ])

      assert {:ok, %{compile_errors: 0, passed: 2}} = CLI.test_all([dir])
      assert %{"ok" => true} = mcp(dir)
    end
  end

  test "a file that is served alone answers for its routes alone", %{tmp_dir: tmp} do
    write(tmp, [
      {"src/a.skein", service("ProjectA", "/health")},
      {"src/b.skein", service("ProjectB", "/health")}
    ])

    File.cd!(tmp, fn ->
      assert {:ok, %{modules: [Skein.User.ProjectB]}} = CLI.run_config(["src/b.skein"])
      assert {:error, {:compile_failed, _}} = CLI.run_config(["."])
    end)
  end
end
