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
      {"SKEIN_ENV", nil},
      {"ANTHROPIC_API_KEY", nil}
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

  # The section "Golden Tests" of the docs, typed in as it is printed there. Only the
  # weather service and the model are other ones: a server of this test is both.
  test "a golden test, as the docs say: record, test, change", %{tmp_dir: tmp} do
    [_, section] = docs("language/testing.md") |> String.split("### Record, test, change")
    [section, _] = String.split(section, "### What a golden test checks")

    [program, golden] = snippets(section, "skein")
    [toml] = snippets(section, "toml")
    [start, save, run_test] = snippets(section, "bash")
    assert ["export ANTHROPIC_API_KEY=" <> _, "skein run weather.skein" | _] = lines(start)
    [saved, passed, failed] = snippets(section, "")
    [_, path] = Regex.run(~r{^curl http://localhost:4000(/\S+)$}m, section)
    [answer] = snippets(section, "json")
    [_, changed_prompt] = Regex.run(~r/Now change the system prompt to `("[^`]+")`/, section)

    fake = fake_services(Jason.decode!(answer)["advice"])
    here = &String.replace(&1, "https://api.open-meteo.com", "http://127.0.0.1:#{fake}")
    program = program |> here.() |> String.replace("api.open-meteo.com", "127.0.0.1")
    file = Path.join(tmp, "weather.skein")
    project_toml = Path.join(tmp, "skein.toml")
    http_port = free_port()

    File.write!(file, program)

    File.write!(project_toml, """
    [llm]
    backend = "openai_compatible"
    base_url = "http://127.0.0.1:#{fake}/v1"
    """)

    with_service(tmp, tmp, http_port, ["weather.skein"], fn ->
      assert get(http_port, path) == {200, String.trim(answer)}
      # Something else happens before the recording is made.
      assert {404, _} = get(http_port, "/advice")
    end)

    assert {output, 0} = skein(tmp, tmp, arguments_of(save))
    assert without_times(output) == without_times(here.(saved))

    assert received() == ["/v1/forecast", "/v1/chat/completions"]

    # From here on with the file of the docs, and without a key.
    File.write!(project_toml, toml)

    # The body of the module ends in the golden test.
    program = String.replace(program, ~r/}\n\z/, golden <> "}\n")
    File.write!(file, program)
    assert skein(tmp, tmp, arguments_of(run_test)) == {passed, 0}

    prompt = "\"Say in one sentence what to wear.\""
    assert program =~ prompt
    File.write!(file, String.replace(program, prompt, changed_prompt))
    assert {output, 1} = skein(tmp, tmp, arguments_of(run_test))
    assert output == failed

    # It asks nobody, whether it passes or fails.
    assert received() == []

    # The file has the story and nothing around it.
    recording = Path.join(tmp, "traces/toronto.json")

    assert [
             %{"kind" => "http", "status" => 200, "response_body" => weather},
             %{"kind" => "llm", "system" => "Say in one" <> _, "input" => input}
           ] = recording |> File.read!() |> Jason.decode!()

    assert Jason.decode!(weather) == Jason.decode!(input)

    for private <- ["wall_time", "duration_us", "user-agent", "base_url"],
        do: refute(File.read!(recording) =~ private)
  end

  # The same for an agent, with the example that the docs name.
  test "a golden test of an agent, as the docs say", %{tmp_dir: tmp} do
    [_, section] = docs("language/testing.md") |> String.split("### Agents in a golden test")
    [golden | _] = snippets(section, "skein")
    [_, details] = Regex.run(~r/details: "([^"]+)"/, golden)
    example = Path.expand("../../../../examples/refund_agent.skein", __DIR__) |> File.read!()

    fake = fake_services("approve")
    http_port = free_port()
    File.write!(Path.join(tmp, "refund_agent.skein"), example)

    File.write!(Path.join(tmp, "skein.toml"), """
    [llm]
    backend = "openai_compatible"
    base_url = "http://127.0.0.1:#{fake}/v1"
    """)

    printed =
      with_service(tmp, tmp, http_port, ["refund_agent.skein"], fn ->
        post = fn path, body ->
          url = ~c"http://127.0.0.1:#{http_port}#{path}"
          request = {url, [], ~c"application/json", Jason.encode!(body)}

          assert {:ok, {{_, 202, _}, _, body}} =
                   :httpc.request(:post, request, [], body_format: :binary)

          Jason.decode!(body)["id"]
        end

        id = post.("/refunds", %{id: "t-1", details: details})
        waits = wait_for_trace(tmp, ["--kind", "agent"], ~r/suspended in Review/)

        # What a person needs to know: what to approve, and under which id.
        assert waits =~ "Approve the refund for ticket t-1? (id #{id})"

        assert {_, 0} = skein(tmp, tmp, ~w(trace --golden traces/waiting.json))
        assert post.("/refunds/#{id}/approve", %{}) == id
        wait_for_trace(tmp, ["--kind", "agent"], ~r/RefundAgent finished in Refund/)
      end)

    assert printed =~ "RefundAgent suspended in Review: Approve the refund for ticket t-1?"
    assert {_, 0} = skein(tmp, tmp, ~w(trace --golden traces/refund.json --run RefundAgent))
    received()

    module = fn golden -> String.replace(example, ~r/}\n\z/, golden <> "}\n") end
    File.write!(Path.join(tmp, "refund_agent.skein"), module.(golden))

    assert {"Tests: 1 passed, 0 failed (1 total)\n", 0} =
             skein(tmp, tmp, ~w(test refund_agent.skein))

    # Before the approval, the story was another one.
    waiting = String.replace(golden, "refund.json", "waiting.json")
    File.write!(Path.join(tmp, "refund_agent.skein"), module.(waiting))
    assert {output, 1} = skein(tmp, tmp, ~w(test refund_agent.skein))
    assert output =~ "RefundAgent was resumed and went from Review to Refund"
    assert received() == []
  end

  defp docs(page) do
    "../../../../docs/site/src/content/docs"
    |> Path.expand(__DIR__)
    |> Path.join(page)
    |> File.read!()
  end

  defp snippets(text, language) do
    for [_, ^language, snippet] <- Regex.scan(~r/^```(\w*)\n(.*?)^```$/ms, text), do: snippet
  end

  defp lines(snippet), do: String.split(snippet, "\n", trim: true)

  defp arguments_of("skein " <> arguments), do: String.split(arguments)

  defp wait_for_trace(tmp, args, expected, attempts \\ 50) do
    {trace, _status} = skein(tmp, tmp, ["trace" | args])

    cond do
      trace =~ expected -> trace
      attempts == 0 -> flunk("never in the trace: #{inspect(expected)}\n#{trace}")
      true -> wait_for_trace(tmp, args, expected, attempts - 1)
    end
  end

  # A server on this computer that is the weather service, and a model that always gives
  # this answer. It tells the test about each request.
  defp fake_services(answer) do
    test = self()

    plug = fn conn, _opts ->
      send(test, {:received, conn.request_path})

      body =
        if conn.request_path == "/v1/chat/completions",
          do: %{choices: [%{message: %{content: answer}, finish_reason: "stop"}]},
          else: %{current: %{temperature_2m: -8.5, rain: 0.4}}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp received do
    receive do
      {:received, path} -> [path | received()]
    after
      0 -> []
    end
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
