defmodule Skein.CLI.Usage do
  @moduledoc """
  The help text of the `skein` command.

  One table describes every command and its options. `skein help` and
  `skein <command> --help` are both printed from it, so they cannot disagree.
  """

  @json {"--json", ["Machine-readable JSON output"]}
  @env {"--env <name>", ["LLM profile from skein.toml (or set SKEIN_ENV)"]}

  @commands [
    %{
      name: "compile",
      args: "<file.skein>",
      about: "Check one .skein file (writes nothing)",
      options: [@json]
    },
    %{
      name: "new",
      args: "<project-dir>",
      about: "Scaffold a new Skein project",
      options: [
        {"--backend <name>",
         [
           "LLM backend in skein.toml: anthropic (default),",
           "bedrock, openai_compatible, test"
         ]},
        {"--no-agents", ["Skip generating AGENTS.md / CLAUDE.md"]},
        {"--no-git", ["Skip git init (a .gitignore is always written)"]}
      ]
    },
    %{
      name: "build",
      args: "[project-dir]",
      about: "Compile the files of a project (default: .)",
      options: [
        {"--output <dir>", ["Write .beam files to this directory", "(default: write nothing)"]},
        @json
      ]
    },
    %{
      name: "test",
      args: "[project-dir|file.skein]",
      about: "Test a project (default: .) or one file",
      options: [
        {"--allow-live <effect>",
         [
           "Let tests use a real effect, such as model or",
           "http.out:api.example.com (can be repeated)"
         ]},
        @env,
        @json
      ]
    },
    %{
      name: "run",
      args: "[project-dir|file.skein]",
      about: "Serve a project (default: .) or one file",
      options: [
        {"--port <port>", ["Server port (default: 4000)"]},
        {"--no-persist",
         [
           "Do not store events (default: all, with model",
           "prompts and responses, go to .skein/events.db)"
         ]},
        @env
      ]
    },
    %{
      name: "agents",
      args: "[project-dir]",
      about: "Create or refresh AGENTS.md (default: .)",
      options: []
    },
    %{
      name: "mcp",
      args: "",
      about: "Start the MCP server (stdio, for coding agents)",
      options: []
    },
    %{
      name: "lsp",
      args: "",
      about: "Start the language server (stdio, for editors)",
      options: []
    },
    %{
      name: "trace",
      args: "[project-dir]",
      about: "Show the newest events that skein run stored",
      options: [
        {"--last <n>", ["Number of events (default: 10)"]},
        {"--kind <kind>", ["Only this kind: handler, http, llm, agent, ..."]},
        {"--run <what>",
         [
           "Only one run: the path of a request, or an",
           "agent id (default: the events of all runs)"
         ]},
        {"--golden <file>",
         [
           "Save one run for a golden test",
           "(default: the newest, or the one of --run)"
         ]},
        @json
      ]
    },
    %{
      name: "completions",
      args: "zsh",
      about: "Print the zsh completion script",
      options: []
    },
    %{name: "version", args: "", about: "Print version", options: []},
    %{name: "help", args: "", about: "Show this help", options: []}
  ]

  @doc "The table: every command with its arguments, purpose and options."
  @spec commands() :: [
          %{
            name: String.t(),
            args: String.t(),
            about: String.t(),
            options: [{String.t(), [String.t()]}]
          }
        ]
  def commands, do: @commands

  @doc "The text of `skein help`: every command, then every option."
  @spec overview(String.t()) :: String.t()
  def overview(version) do
    commands = for command <- @commands, do: {signature(command), [command.about]}

    options =
      for command <- @commands, {flag, lines} <- command.options, flag != "--json" do
        {"#{command.name} #{flag}", lines}
      end

    json_commands = for command <- @commands, @json in command.options, do: command.name

    json =
      {"--json",
       [
         "JSON output in a versioned, documented envelope",
         "(#{Enum.join(json_commands, ", ")})"
       ]}

    """
    Skein #{version} — AI-native language for the BEAM

    Usage: skein <command> [options]
           skein <command> --help

    Commands:
    #{table(commands, 30)}

    Options:
    #{table(options ++ [json], 30)}
    """
  end

  @doc """
  The text of `skein <name> --help`, or `:error` when there is no such command.
  """
  @spec command(String.t()) :: {:ok, String.t()} | :error
  def command(name) do
    case Enum.find(@commands, &(&1.name == name)) do
      nil ->
        :error

      %{options: options} = command ->
        usage =
          "Usage: skein #{signature(command)}" <> if(options == [], do: "", else: " [options]")

        listed = if options == [], do: "", else: "\nOptions:\n#{table(options, 24)}\n"
        {:ok, "#{usage}\n\n#{command.about}\n#{listed}"}
    end
  end

  defp signature(%{name: name, args: ""}), do: name
  defp signature(%{name: name, args: args}), do: "#{name} #{args}"

  # Two columns. The first line of a description stands beside its entry, the
  # others below that line.
  defp table(rows, width) do
    Enum.map_join(rows, "\n", fn {entry, [first | more]} ->
      Enum.join(
        ["  " <> String.pad_trailing(entry, width) <> first] ++
          Enum.map(more, &(String.duplicate(" ", width + 2) <> &1)),
        "\n"
      )
    end)
  end
end
