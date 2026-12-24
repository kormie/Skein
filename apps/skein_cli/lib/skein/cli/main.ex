defmodule Skein.CLI.Main do
  @moduledoc """
  Application entry point for the Skein CLI binary.

  When running as a Burrito-wrapped standalone binary, this module
  reads command-line arguments via `Burrito.Util.Args.argv/0` and
  dispatches to the appropriate `Skein.CLI` command. When running
  under Mix (development), it starts normally without dispatching
  since Mix aliases handle command routing.
  """

  use Application

  alias Skein.CLI.Usage

  @impl true
  def start(_type, _args) do
    children = []
    opts = [strategy: :one_for_one, name: Skein.CLI.Supervisor]

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      if release?() do
        args = Burrito.Util.Args.argv()
        dispatch(args)
      end

      {:ok, pid}
    end
  end

  # Mix is not loaded in releases — this distinguishes dev from Burrito binary
  defp release? do
    not Code.ensure_loaded?(Mix)
  end

  @doc """
  Dispatches CLI arguments to the appropriate Skein.CLI command.

  This is the main routing function that maps subcommands to their
  handler functions.

  `--help` (or `-h`) anywhere after a command prints the usage of that command
  and does nothing else. A `--` right after the command is dropped, so that
  `mix skein.test -- my-app` means the same as `mix skein.test my-app`.
  """
  @spec dispatch([String.t()]) :: no_return()
  def dispatch([command | rest]) do
    rest = with ["--" | rest] <- rest, do: rest

    with true <- Enum.any?(rest, &(&1 in ["--help", "-h"])),
         {:ok, text} <- Usage.command(command) do
      IO.write(text)
      System.halt(0)
    else
      _ -> dispatch_command([command | rest])
    end
  end

  def dispatch([]), do: dispatch_command(["help"])

  defp dispatch_command(["compile" | rest]) do
    {json?, rest} = take_json_flag(rest)
    result = Skein.CLI.compile(rest)

    if json? do
      emit_json(Skein.CLI.Json.compile(result))
    else
      render_compile(result)
    end
  end

  defp dispatch_command(["new" | rest]) do
    case Skein.CLI.new(rest) do
      {:ok, dir} ->
        IO.puts("Created project at #{dir}")
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "Error: #{format_error(reason)}")
        System.halt(1)
    end
  end

  defp dispatch_command(["build" | rest]) do
    {json?, rest} = take_json_flag(rest)
    result = Skein.CLI.build(rest)

    if json? do
      emit_json(Skein.CLI.Json.build(result))
    else
      render_build(result)
    end
  end

  defp dispatch_command(["test" | rest]) do
    {json?, rest} = take_json_flag(rest)
    # Standard output is for the result. Warnings and crash reports go next to it. The line
    # that an agent waits for a person is left out, because in a test nobody has to act on it.
    log_to_stderr()
    Logger.configure(level: :warning)
    result = Skein.CLI.test_all(rest)

    if json? do
      emit_json(Skein.CLI.Json.test(result))
    else
      render_test(result)
    end
  end

  defp dispatch_command(["run" | rest]) do
    # The server is linked to this process, which has to outlive it to say why it ended.
    Process.flag(:trap_exit, true)

    case Skein.CLI.run(rest) do
      {:ok, server} ->
        receive do: ({:EXIT, ^server, reason} -> service_ended(reason))

      {:error, {:compile_failed, failed}} ->
        print_diagnostics(failed)
        IO.puts(:stderr, "The service was not started, because these files do not compile.")
        System.halt(1)

      {:error, reason} ->
        IO.puts(:stderr, "Error: #{format_error(reason)}")
        System.halt(1)
    end
  end

  defp dispatch_command(["trace" | rest]) do
    {json?, rest} = take_json_flag(rest)
    result = Skein.CLI.trace(rest)

    if json? do
      emit_json(Skein.CLI.Json.trace(result))
    else
      render_trace(result)
    end
  end

  defp dispatch_command(["agents" | rest]) do
    case Skein.CLI.agents(rest) do
      {:ok, %{path: path, action: :created}} ->
        IO.puts("Created #{path}")
        System.halt(0)

      {:ok, %{path: path, action: :updated}} ->
        IO.puts("Updated generated block in #{path}")
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "Error: #{format_error(reason)}")
        System.halt(1)
    end
  end

  defp dispatch_command(["mcp" | _]) do
    # The MCP server owns stdout — route logging to stderr so JSON-RPC
    # frames stay clean (same as the lsp subcommand).
    log_to_stderr()

    Skein.CLI.Mcp.serve()
    System.halt(0)
  end

  defp dispatch_command(["lsp" | _]) do
    # The LSP owns stdout — route logging to stderr so protocol frames
    # stay clean.
    log_to_stderr()

    {:ok, _pid} = SkeinLsp.start()
    Process.sleep(:infinity)
  end

  defp dispatch_command(["completions" | rest]) do
    case Skein.CLI.completions(rest) do
      {:ok, script} ->
        IO.puts(script)
        System.halt(0)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  defp dispatch_command([version | _]) when version in ["version", "--version", "-v"] do
    IO.puts("skein #{version()}")
    System.halt(0)
  end

  defp dispatch_command([help | _]) when help in ["help", "--help", "-h"] do
    print_usage()
    System.halt(0)
  end

  defp dispatch_command([unknown | _]) do
    IO.puts(:stderr, "Unknown command: #{unknown}\n")
    print_usage()
    System.halt(1)
  end

  # ------------------------------------------------------------------
  # Output: plain (default) vs --json (#284)
  # ------------------------------------------------------------------

  defp log_to_stderr do
    :logger.remove_handler(:default)

    :logger.add_handler(:default, :logger_std_h, %{
      config: %{type: :standard_error},
      formatter: Logger.default_formatter()
    })
  end

  # `--json` is presentation only: it never reaches the Skein.CLI command
  # functions (which return structured results regardless), so the same result
  # renders as either plain text or a versioned JSON envelope. The flag may
  # appear anywhere in the command's argument list.
  defp take_json_flag(args) do
    {json_flags, rest} = Enum.split_with(args, &(&1 == "--json"))
    {json_flags != [], rest}
  end

  # Write the JSON envelope to stdout and exit with the envelope's success
  # signal mirrored into the process exit code (0 when ok, 1 otherwise).
  defp emit_json(%{ok: ok?} = envelope) do
    IO.write(Skein.CLI.Json.encode(envelope))
    System.halt(if(ok?, do: 0, else: 1))
  end

  defp render_compile({:ok, mod, warnings}) do
    for w <- warnings do
      IO.puts(:stderr, "Warning: #{format_error(w)}")
    end

    IO.puts("Checked #{inspect(mod)}, wrote nothing.")
    System.halt(0)
  end

  defp render_compile({:error, reason}) do
    IO.puts(:stderr, "Error: #{format_error(reason)}")
    System.halt(1)
  end

  defp render_build({:ok, result}) do
    IO.write(Skein.CLI.Render.build(result))

    if result.errors > 0 do
      print_diagnostics(result.failed)
      System.halt(1)
    else
      System.halt(0)
    end
  end

  defp render_build({:error, reason}) do
    IO.puts(:stderr, "Error: #{format_error(reason)}")
    System.halt(1)
  end

  # The log and the recorded events have the details, so they are written first.
  defp service_ended(reason) do
    Skein.Runtime.EventStore.Persistence.flush()
    Logger.flush()
    IO.puts(:stderr, "Error: the service has stopped. #{Skein.CLI.stop_reason(reason)}")
    System.halt(1)
  end

  defp print_diagnostics(failed) do
    Enum.each(failed, &IO.puts(:stderr, format_error(&1.errors)))
  end

  defp render_test({:ok, result}) do
    IO.puts("Tests: #{result.passed} passed, #{result.failed} failed (#{result.total} total)")

    for r <- result.results, r.status == :failed do
      location =
        case Map.get(r, :location) do
          nil -> ""
          loc -> " (#{loc})"
        end

      # The rest of a longer message is indented, so that it stays with its test.
      error = r |> Map.get(:error, "unknown") |> String.replace("\n", "\n    ")
      IO.puts(:stderr, "  FAIL: #{r.description}#{location} — #{error}")
    end

    if result.compile_errors > 0 do
      IO.puts(:stderr, "#{result.compile_errors} file(s) failed to compile and were not tested:")

      print_diagnostics(result.compile_failed)
    end

    if result.failed > 0 or result.compile_errors > 0 do
      System.halt(1)
    else
      System.halt(0)
    end
  end

  defp render_test({:error, reason}) do
    IO.puts(:stderr, "Error: #{format_error(reason)}")
    System.halt(1)
  end

  defp render_trace({:ok, result}) do
    # Plain, byte-stable rendering through the pure framework-neutral
    # renderer (#284). MCP/LSP/non-TTY output never routes through a TUI.
    IO.write(Skein.CLI.Render.trace(result))
    System.halt(0)
  end

  defp render_trace({:error, reason}) do
    IO.puts(:stderr, "Error: #{format_error(reason)}")
    System.halt(1)
  end

  defp print_usage, do: IO.puts(usage_text())

  @doc """
  The skein help text. Public so the completion drift test can assert
  every listed subcommand appears in the generated completion script.
  """
  @spec usage_text() :: String.t()
  def usage_text, do: Usage.overview(version())

  defp version do
    Application.spec(:skein_cli, :vsn) |> to_string()
  end

  defp format_error(reason) when is_binary(reason), do: reason

  defp format_error(reason) when is_list(reason),
    do: Enum.map_join(reason, "\n", &format_error/1)

  defp format_error(%{message: _, location: %{file: _, line: _}} = error),
    do: Skein.CLI.Render.diagnostic(error)

  defp format_error(reason), do: inspect(reason)
end
