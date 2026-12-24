defmodule Skein.CLI.FirstTenMinutesTest do
  @moduledoc """
  What a newcomer types, in order, each command in an operating system process of
  its own. `skein trace` and `skein run` share only a file, so a test inside one
  VM cannot show that the one sees what the other did.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  # Starts the CLI the way the binary does: any directory, no Mix project.
  # In a test build :propcheck is started too, and it wants a file to write to.
  @start """
  Application.put_env(:propcheck, :counter_examples, System.fetch_env!("SKEIN_TEST_CTEX"), persistent: true)
  {:ok, _} = Application.ensure_all_started(:skein_cli)
  Skein.CLI.Main.dispatch(System.argv())
  """

  defp elixir, do: Path.expand("../../bin/elixir", :code.lib_dir(:elixir))

  defp arguments(args),
    do: ["-pa", Path.join(Mix.Project.build_path(), "lib/*/ebin"), "-e", @start, "--" | args]

  defp environment(dir) do
    erl_dir = Path.join(:code.root_dir(), "bin")

    [
      {"PATH", "#{erl_dir}:#{System.get_env("PATH")}"},
      {"SKEIN_TEST_CTEX", Path.join(dir, "propcheck.ctex")},
      {"SKEIN_ENV", nil}
    ]
  end

  defp start(dir, tmp, args) do
    env =
      for {name, value} <- environment(tmp) do
        {to_charlist(name), if(value, do: to_charlist(value), else: false)}
      end

    port =
      Port.open({:spawn_executable, elixir()}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: dir,
        env: env,
        args: arguments(args)
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  # Runs `skein <args>` in `dir`. Returns what it printed and its exit status.
  defp skein(dir, tmp, args) do
    dir |> start(tmp, args) |> collect_output("")
  end

  # Runs `skein run <args>`, calls `fun` once the service listens, then stops it.
  # Returns everything that the service printed.
  defp with_service(dir, tmp, http_port, args, fun) do
    {port, os_pid} = service = start(dir, tmp, ["run", "--port", "#{http_port}" | args])

    try do
      wait_until_listening(http_port, port, "")
      fun.()
    after
      System.cmd("kill", ["#{os_pid}"], stderr_to_stdout: true)
    end

    {printed, _status} = collect_output(service, "")
    printed
  end

  defp wait_until_listening(http_port, port, output, attempts \\ 300) do
    case :gen_tcp.connect(~c"127.0.0.1", http_port, [], 200) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        # Hand back what was read while waiting.
        if output != "", do: send(self(), {port, {:data, output}})

      {:error, _reason} when attempts > 0 ->
        receive do
          {^port, {:data, data}} ->
            wait_until_listening(http_port, port, output <> data, attempts - 1)

          {^port, {:exit_status, status}} ->
            flunk("skein run stopped with status #{status}:\n#{output}")
        after
          100 -> wait_until_listening(http_port, port, output, attempts - 1)
        end

      {:error, reason} ->
        flunk("the service does not listen (#{inspect(reason)}):\n#{output}")
    end
  end

  # A command that should end and does not, such as a `skein run` that should have
  # refused to start, is killed, so that it does not outlive the test.
  defp collect_output({port, os_pid} = process, output) do
    receive do
      {^port, {:data, data}} -> collect_output(process, output <> data)
      {^port, {:exit_status, status}} -> {output, status}
    after
      60_000 ->
        System.cmd("kill", ["-KILL", "#{os_pid}"], stderr_to_stdout: true)
        flunk("skein did not stop:\n#{output}")
    end
  end

  defp get(http_port, path) do
    {:ok, {{_, status, _}, _headers, body}} =
      :httpc.request(:get, {~c"http://127.0.0.1:#{http_port}#{path}", []}, [],
        body_format: :binary
      )

    {status, body}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  test "new, build, test, run, a request, trace", %{tmp_dir: tmp} do
    assert {"Created project at " <> _, 0} = skein(tmp, tmp, ["new", "my-app", "--no-git"])
    project = Path.join(tmp, "my-app")

    assert {built, 0} = skein(project, tmp, ["build"])
    assert built =~ "wrote nothing"
    assert built =~ "--output"
    assert {"Tests: 2 passed, 0 failed (2 total)\n", 0} = skein(project, tmp, ["test"])
    # What `mix skein.test -- my-app` hands over.
    assert {"Tests: 2 passed" <> _, 0} = skein(tmp, tmp, ["test", "--", "my-app"])

    assert {nothing_yet, 1} = skein(project, tmp, ["trace"])
    assert nothing_yet =~ "skein run"

    http_port = free_port()

    printed =
      with_service(project, tmp, http_port, [], fn ->
        assert get(http_port, "/hello/World") == {200, ~s({"greeting":"Hello, World!"})}

        assert {while_running, 0} = skein(project, tmp, ["trace"])
        assert while_running =~ ~r/\[handler\] get \/hello\/World ok/
      end)

    assert printed =~ "--no-persist"
    refute printed =~ "INSERT INTO"
    refute printed =~ "canned"

    with_service(project, tmp, http_port, [], fn ->
      assert {200, _} = get(http_port, "/hello/Again")
    end)

    assert {after_two_runs, 0} = skein(project, tmp, ["trace"])

    assert [["/hello/Again"], ["/hello/World"]] =
             Regex.scan(~r{/hello/\w+}, after_two_runs)

    File.write!(Path.join(project, "src/broken.skein"), """
    module Broken {
      fn oops() -> Int { nope(1) }
    }
    """)

    assert {build_output, 1} = skein(project, tmp, ["build"])
    assert {run_output, 1} = skein(project, tmp, ["run", "--port", "#{http_port}"])
    [_summary | diagnostics] = String.split(build_output, "\n", trim: true)
    assert Enum.any?(diagnostics, &(&1 =~ "nope"))

    assert Enum.take(String.split(run_output, "\n", trim: true), length(diagnostics)) ==
             diagnostics
  end

  test "one file on its own, and its model calls are said to be canned", %{tmp_dir: tmp} do
    example = Path.expand("../../../../examples/skein_assistant.skein", __DIR__)
    http_port = free_port()

    printed =
      with_service(tmp, tmp, http_port, [example], fn ->
        url = ~c"http://127.0.0.1:#{http_port}/ask/s1"
        body = ~s({"question":"a private question"})
        request = {url, [], ~c"application/json", body}
        assert {:ok, {{_, 200, _}, _, _}} = :httpc.request(:post, request, [], [])
      end)

    assert printed =~ "no LLM is configured"
    refute printed =~ "a private question"

    assert {trace, 0} = skein(tmp, tmp, ["trace", "--kind", "llm"])
    assert trace =~ "[llm] chat claude-opus-4-8 ok"
  end

  test "the model demo on the front page of the docs", %{tmp_dir: tmp} do
    [_, demo] =
      "../../../../docs/site/src/content/docs/index.mdx"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> String.split("## LLM Demo")

    [_, source] = Regex.run(~r/```skein\n(.*?)```/s, demo)
    [_, args] = Regex.run(~r/^skein run (.+)$/m, demo)
    [_, path] = Regex.run(~r{^curl http://localhost:4000(/\S+)$}m, demo)
    [_, trace_args] = Regex.run(~r/^skein (trace .+)$/m, demo)
    [shown_trace] = Regex.run(~r/^Traces .*?(?=```)/ms, demo)

    File.write!(Path.join(tmp, "demo.skein"), source)
    http_port = free_port()

    with_service(tmp, tmp, http_port, String.split(args), fn ->
      assert {200, _} = get(http_port, path)
    end)

    assert {trace, 0} = skein(tmp, tmp, String.split(trace_args))
    assert without_times(trace) == without_times(shown_trace)
  end

  test "a service that loses its agents says in one line why, and ends", %{tmp_dir: tmp} do
    # So many events that some still wait to be stored when the service ends.
    emits = String.duplicate("emit Tried { region: state.region }\n", 200)

    File.write!(Path.join(tmp, "refunds.skein"), """
    module Refunds {
      supervisor Main {
        child Payer { region: "eu" }
        max_restarts: 2 per 10s
      }

      agent Payer {
        state { region: String }
        enum Phase { Paying -> [] }
        on start(region: String) -> { transition(Phase.Paying) }
        on phase(Phase.Paying) -> {
          #{emits}
          Err("the card service of ${state.region} is closed")
        }
      }
    }
    """)

    run = ["run", "refunds.skein", "--port", "#{free_port()}"]
    assert {printed, 1} = skein(tmp, tmp, run)

    assert errors(printed) == [
             "Error: the service has stopped. Supervisor 'Main' gave up: it had to restart its " <>
               "agents more than 2 times in 10 seconds. The last error was in 'Payer': " <>
               "the card service of eu is closed"
           ]

    # What led to it is there to read afterwards.
    assert {trace, 0} = skein(tmp, tmp, ["trace", "--kind", "supervisor"])
    assert [gave_up | before] = String.split(trace, "\n", trim: true) |> tl()
    assert gave_up =~ "[supervisor] gave_up Payer Supervisor 'Main' gave up"
    assert length(before) == 6
    assert hd(before) =~ "[supervisor] child_ended Payer the card service of eu is closed"
  end

  test "a service whose agent cannot start does not start either", %{tmp_dir: tmp} do
    File.write!(Path.join(tmp, "refunds.skein"), """
    module Refunds {
      supervisor Main { child Payer { region: "mars" } }
      agent Payer { on start(region: String) -> { Err("no such region: ${region}") } }
    }
    """)

    assert {printed, 1} = skein(tmp, tmp, ["run", "refunds.skein", "--port", "#{free_port()}"])

    assert errors(printed) ==
             ["Error: Supervisor 'Main' could not start 'Payer': no such region: mars"]

    refute printed =~ "Bandit"
  end

  defp errors(printed) do
    printed |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "Error"))
  end

  defp without_times(trace), do: Regex.replace(~r/\S+Z |\(\S+ms\)/, trace, "")

  test "--help after any command prints its usage and does nothing else", %{tmp_dir: tmp} do
    assert {usage, 0} = skein(tmp, tmp, ["new", "should-not-exist", "--help"])
    assert usage =~ "Usage: skein new <project-dir>"
    refute File.exists?(Path.join(tmp, "should-not-exist"))

    # This one would otherwise wait for input for ever.
    assert {"Usage: skein lsp\n" <> _, 0} = skein(tmp, tmp, ["lsp", "--help"])
    assert {"Skein " <> _, 0} = skein(tmp, tmp, ["--help"])
    assert {"skein " <> _, 0} = skein(tmp, tmp, ["--version"])
  end
end
