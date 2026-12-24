defmodule Skein.CLI do
  @moduledoc """
  CLI entry point for Skein tooling.

  Provides commands for compiling, building, testing, running, and
  tracing Skein projects and source files.

  ## Commands

  - `compile` — Compile a single .skein file to BEAM bytecode
  - `new` — Scaffold a new Skein project
  - `build` — Compile all .skein files in a project
  - `test` — Compile and run tests in a single .skein file
  - `test_all` — Discover and run all tests across a project or in one file
  - `run` — Start a Skein service with HTTP handlers
  - `trace` — View the events that `run` recorded
  """

  alias Skein.AST
  alias Skein.CLI.AgentsMd
  alias Skein.Compiler
  alias Skein.Runtime.EventStore.{Persistence, SqliteBackend}
  alias Skein.Runtime.Replay

  # ------------------------------------------------------------------
  # compile — single file compilation
  # ------------------------------------------------------------------

  @doc """
  Compiles a .skein file to BEAM bytecode and loads the resulting module.

  Returns `{:ok, module, warnings}` on success (analyzer warnings are
  surfaced, not swallowed) or `{:error, reason}` on failure.
  """
  @spec compile([String.t()]) :: {:ok, module(), [Skein.Error.t()]} | {:error, term()}
  def compile([]) do
    {:error, "Usage: skein compile <file.skein>"}
  end

  def compile([path | _]) do
    # check_file runs the same pipeline without loading and is the only
    # API that reports warnings — compile_file discards them.
    case Compiler.check_file(path) do
      {:ok, %{errors: [], warnings: warnings}} ->
        case Compiler.compile_file(path) do
          {:module, mod} ->
            register_tools(mod)
            {:ok, mod, warnings}

          {:error, _} = err ->
            err
        end

      {:ok, %{errors: errors}} ->
        {:error, errors}

      {:error, _} = err ->
        err
    end
  end

  # Every CLI path that loads a compiled module registers its declared
  # tools so cross-module tool.call(...) resolves at runtime.
  defp register_tools(mod), do: Skein.Runtime.Tool.register_module(mod)

  # ------------------------------------------------------------------
  # new — project scaffolding
  # ------------------------------------------------------------------

  @new_usage "Usage: skein new <project-directory> [--backend <backend>] [--no-agents] [--no-git]"

  # The llm backends skein.toml accepts — keep in sync with the
  # Skein.CLI.Config.activate/1 clauses.
  @new_backends ~w(anthropic bedrock openai_compatible test)

  @doc """
  Scaffolds a new Skein project at the given directory path.

  Creates a project structure with:
  - `skein.toml` — project configuration (`--backend` selects the `[llm]`
    profile: `anthropic` (default), `openai_compatible`, or `test`)
  - `README.md` — project readme
  - `AGENTS.md` — Skein primer for coding agents (skip with `--no-agents`)
  - `CLAUDE.md` — one-line pointer to AGENTS.md
  - `src/main.skein` — example source file
  - `test/main_test.skein` — example test file

  Returns `{:ok, project_dir}` on success.
  """
  @spec new([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def new([]) do
    {:error, @new_usage}
  end

  def new(args) do
    with {:ok, positional, opts} <- parse_new_args(args, [], default_new_opts()),
         [project_dir | _] <- positional do
      do_new(project_dir, opts)
    else
      [] -> {:error, @new_usage}
      {:error, _} = err -> err
    end
  end

  defp default_new_opts, do: %{agents: true, git: true, backend: "anthropic"}

  defp parse_new_args([], positional, opts), do: {:ok, Enum.reverse(positional), opts}

  defp parse_new_args(["--no-agents" | rest], positional, opts),
    do: parse_new_args(rest, positional, %{opts | agents: false})

  defp parse_new_args(["--no-git" | rest], positional, opts),
    do: parse_new_args(rest, positional, %{opts | git: false})

  defp parse_new_args(["--backend=" <> backend | rest], positional, opts),
    do: parse_new_backend(backend, rest, positional, opts)

  defp parse_new_args(["--backend", backend | rest], positional, opts)
       when binary_part(backend, 0, 1) != "-",
       do: parse_new_backend(backend, rest, positional, opts)

  defp parse_new_args(["--backend" | _rest], _positional, _opts) do
    {:error, "--backend requires a value: #{Enum.join(@new_backends, ", ")}"}
  end

  defp parse_new_args(["-" <> _ = flag | _rest], _positional, _opts) do
    {:error, "Unknown option: #{flag} (run 'skein help' for usage)"}
  end

  defp parse_new_args([arg | rest], positional, opts),
    do: parse_new_args(rest, [arg | positional], opts)

  defp parse_new_backend(backend, rest, positional, opts) when backend in @new_backends do
    parse_new_args(rest, positional, %{opts | backend: backend})
  end

  defp parse_new_backend(backend, _rest, _positional, _opts) do
    {:error,
     "Unknown llm backend '#{backend}' for --backend " <>
       "(expected \"anthropic\", \"bedrock\", \"openai_compatible\", or \"test\")"}
  end

  defp do_new(project_dir, %{agents: write_agents_md?, git: git_init?, backend: backend}) do
    project_dir = Path.expand(project_dir)
    name = Path.basename(project_dir)

    if File.exists?(Path.join(project_dir, "skein.toml")) do
      {:error, "Project already exists at #{project_dir} — skein.toml already exists"}
    else
      File.mkdir_p!(project_dir)
      File.mkdir_p!(Path.join(project_dir, "src"))
      File.mkdir_p!(Path.join(project_dir, "test"))

      File.write!(Path.join(project_dir, "skein.toml"), skein_toml(name, backend))
      File.write!(Path.join(project_dir, "README.md"), readme(name))
      File.write!(Path.join(project_dir, "src/main.skein"), main_skein(name))
      File.write!(Path.join(project_dir, "test/main_test.skein"), main_test_skein(name))

      # Always written, even when init is skipped — still correct inside
      # a parent repo (keeps .beam/_build noise out of git status)
      File.write!(Path.join(project_dir, ".gitignore"), gitignore())

      # Linguist override so .skein renders with syntax highlighting on
      # GitHub instead of monochrome plain text, until Skein is recognized
      # natively (skein-testing#7).
      File.write!(Path.join(project_dir, ".gitattributes"), gitattributes())

      # Project-scoped MCP registration so MCP-aware agents pick up the
      # Skein server (spec lookup + compile_check) zero-config
      # (skein-testing#12).
      File.write!(Path.join(project_dir, ".mcp.json"), mcp_json())

      if write_agents_md? do
        File.write!(Path.join(project_dir, "AGENTS.md"), AgentsMd.render())
        File.write!(Path.join(project_dir, "CLAUDE.md"), AgentsMd.claude_md_pointer())
      end

      if git_init?, do: maybe_git_init(project_dir)

      {:ok, project_dir}
    end
  end

  # Mirrors cargo new: init by default, but never nest a repo inside an
  # existing work tree, and never fail the scaffold over a missing git.
  # No auto-commit — the first commit is the user's.
  defp maybe_git_init(project_dir) do
    case git_executable() do
      nil ->
        IO.puts("note: git not found on PATH — skipping git init (project scaffolded fine)")
        :ok

      git ->
        if inside_git_work_tree?(git, project_dir) do
          :ok
        else
          {_out, _status} = System.cmd(git, ["init", "--quiet"], cd: project_dir)
          :ok
        end
    end
  end

  # Overridable in tests via the :git_executable app env (:missing
  # simulates git being absent from PATH).
  defp git_executable do
    case Application.get_env(:skein_cli, :git_executable) do
      nil -> System.find_executable("git")
      :missing -> nil
      path when is_binary(path) -> path
    end
  end

  defp inside_git_work_tree?(git, dir) do
    case System.cmd(git, ["rev-parse", "--is-inside-work-tree"],
           cd: dir,
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out) == "true"
      _ -> false
    end
  end

  defp gitignore do
    """
    # skein build --output artifacts
    _build/
    build/
    *.beam

    # BEAM crash dumps
    erl_crash.dump

    # what `skein run` stores here, model prompts and responses included
    .skein/
    *.db
    *.db-shm
    *.db-wal

    .DS_Store
    """
  end

  # GitHub's syntax highlighting and language detection are driven by
  # github/linguist, which has no .skein entry yet, so .skein files render
  # as flat monochrome text. Aliasing to Rust (a close fit for Skein's
  # fn/let/match/-> surface) gives reasonable highlighting as a stopgap
  # until Skein is recognized natively. Remove this once that lands.
  defp gitattributes do
    """
    # Highlight .skein as Rust on GitHub until Skein is natively recognized.
    *.skein linguist-language=Rust
    """
  end

  # .mcp.json is the cross-tool convention (Claude Code and others read it):
  # committing it means every clone/session gets the Skein MCP server —
  # spec lookup, docs search, and compile_check — out of the box.
  defp mcp_json do
    """
    {
      "mcpServers": {
        "skein": {
          "command": "skein",
          "args": ["mcp"]
        }
      }
    }
    """
  end

  # ------------------------------------------------------------------
  # completions — shell completion scripts
  # ------------------------------------------------------------------

  @doc """
  Returns the shell completion script for the given shell.

  Install for zsh with: `skein completions zsh > ~/.zfunc/_skein`
  (and ensure `~/.zfunc` is on `fpath` before `compinit`).
  """
  @spec completions([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def completions(["zsh" | _]), do: {:ok, zsh_completions()}

  def completions([shell | _]),
    do: {:error, "Unsupported shell '#{shell}' — only zsh is supported (bash/fish planned)"}

  def completions([]), do: {:error, "Usage: skein completions zsh"}

  defp zsh_completions do
    """
    #compdef skein
    # zsh completions for skein. Generate and install with:
    #   mkdir -p ~/.zfunc && skein completions zsh > ~/.zfunc/_skein
    #   # in ~/.zshrc, before compinit: fpath=(~/.zfunc $fpath)

    _skein() {
      local -a commands
      commands=(
        'compile:Check one .skein file (writes nothing)'
        'new:Scaffold a new Skein project'
        'build:Compile all .skein files in a project'
        'test:Run the tests of a project or one file'
        'run:Start the service of a project or one file'
        'agents:Create or refresh AGENTS.md'
        'mcp:Start the MCP server (stdio, for coding agents)'
        'lsp:Start the language server (stdio, for editors)'
        'trace:Show the newest events that skein run stored'
        'completions:Print a shell completion script'
        'version:Print version'
        'help:Show help'
      )

      if (( CURRENT == 2 )); then
        _describe -t commands 'skein command' commands
        return
      fi

      case $words[2] in
        compile)
          _arguments \\
            '--json[Machine-readable JSON output]' \\
            '*:source file:_files -g "*.skein"'
          ;;
        new)
          _arguments \\
            '--backend[LLM backend for skein.toml (default anthropic)]:backend:(anthropic bedrock openai_compatible test)' \\
            '--no-agents[Skip generating AGENTS.md / CLAUDE.md]' \\
            '--no-git[Skip git init (a .gitignore is always written)]' \\
            '*:project directory:_directories'
          ;;
        build)
          _arguments \\
            '--output[Write .beam files to directory]:output directory:_directories' \\
            '--json[Machine-readable JSON output]' \\
            '*:project directory:_directories'
          ;;
        test)
          _arguments \\
            '*--allow-live[Let tests use a real effect]:effect:(http.out model uuid instant)' \\
            '--env[Environment from skein.toml]:environment:' \\
            '--json[Machine-readable JSON output]' \\
            '*:project directory or file:_files -g "*.skein"'
          ;;
        run)
          _arguments \\
            '--port[Server port (default 4000)]:port:' \\
            '--no-persist[Do not store events]' \\
            '--env[Environment from skein.toml]:environment:' \\
            '*:project directory or file:_files -g "*.skein"'
          ;;
        agents)
          _directories
          ;;
        trace)
          _arguments \\
            '--last[Number of events (default 10)]:count:' \\
            '--kind[Only events of this kind]:kind:(http llm tool agent memory store queue topic schedule handler)' \\
            '--run[Only one run]:path or id:' \\
            '--golden[Save one run for a golden test]:file:_files -g "*.json"' \\
            '--json[Machine-readable JSON output]' \\
            '*:project directory:_directories'
          ;;
        completions)
          compadd zsh
          ;;
      esac
    }

    _skein \"$@\"
    """
  end

  # ------------------------------------------------------------------
  # agents — create or refresh AGENTS.md in an existing project
  # ------------------------------------------------------------------

  @doc """
  Creates `AGENTS.md` in a project (default: current directory) or
  updates only the generated block of an existing one. User content
  outside the marker comments is preserved. Regeneration is idempotent
  for a given toolchain version.

  Returns `{:ok, %{path: path, action: :created | :updated}}`.
  """
  @spec agents([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def agents(args) do
    with {:ok, project_dir, _opts} <- parse_project_args(args, %{}) do
      project_dir = Path.expand(project_dir)

      if File.dir?(project_dir) do
        AgentsMd.upsert(project_dir)
      else
        {:error, "No such directory: #{project_dir}"}
      end
    end
  end

  defp skein_toml(name, backend) do
    """
    [project]
    name = "#{name}"
    version = "0.1.0"

    [build]
    src = "src"
    test = "test"

    """ <> llm_profile_toml(backend)
  end

  defp llm_profile_toml("anthropic") do
    """
    [llm]
    backend = "anthropic"

    # Serve llm.* calls from a local model server in dev
    # (SKEIN_ENV=dev skein test, or skein test --env dev):
    # [env.dev.llm]
    # backend = "openai_compatible"
    # base_url = "http://localhost:10240/v1"
    # model_map = { "claude-opus-4-8" = "your/local-model" }
    """
  end

  defp llm_profile_toml("bedrock") do
    """
    # Amazon Bedrock (Converse API). Requests are SigV4-signed with
    # credentials from the AWS env vars (AWS_ACCESS_KEY_ID, ...) or the
    # AWS credential chain: AWS_PROFILE files, IAM Identity Center /
    # SSO (aws sso login), EKS IRSA, ECS task roles, EC2 instance
    # metadata — cached and refreshed automatically.
    [llm]
    backend = "bedrock"
    region = "us-east-1"
    # Capabilities keep the canonical model name; map it to the Bedrock
    # model ID or inference profile that serves it:
    # model_map = { "claude-sonnet-4-6" = "global.anthropic.claude-sonnet-4-6" }
    """
  end

  defp llm_profile_toml("openai_compatible") do
    """
    # Serve llm.* calls from a local OpenAI-compatible model server
    # (oMLX, Ollama, LM Studio, llama.cpp, vLLM, ...).
    [llm]
    backend = "openai_compatible"
    base_url = "http://localhost:10240/v1"
    # api_key_env = "OMLX_API_KEY"    # most local servers need no key
    # model_map = { "claude-opus-4-8" = "your/local-model" }
    """
  end

  defp llm_profile_toml("test") do
    """
    # Deterministic built-in responses — no API key or model server needed.
    # Switch to "anthropic" (and set ANTHROPIC_API_KEY) for real traffic.
    [llm]
    backend = "test"
    """
  end

  defp readme(name) do
    module_name = module_name_from(name)

    """
    # #{name}

    A Skein service.

    ## Getting Started

    The project is scaffolded with a git repository (and a baseline
    `.gitignore`) — make the first commit when you're ready.

    ```bash
    # Build the project
    skein build

    # Run tests
    skein test

    # Start the service on port 4000
    skein run
    ```

    Then, in another terminal:

    ```bash
    curl http://localhost:4000/hello/World
    # {"greeting":"Hello, World!"}

    # See what the service did
    skein trace
    ```

    ## Testing

    Tests live next to the code they exercise: `src/main.skein` declares a
    `test` block inside the module, and `skein test` discovers and runs test
    blocks in both `src/` and `test/` (everything in `src/` is compiled and
    loaded before any test runs).

    Modules can't call each other's functions — tools are the one
    cross-module seam in Skein. `test/main_test.skein` exercises the
    `#{module_name}.Greet` tool that `src/main.skein` declares, the same way
    another service or agent would call it.
    """
  end

  defp main_skein(name) do
    module_name = module_name_from(name)

    """
    module #{module_name} {
      capability http.in

      fn hello(name: String) -> String {
        "Hello, ${name}!"
      }

      -- `skein run` serves this route: curl http://localhost:4000/hello/World
      handler http GET "/hello/:name" (req) -> {
        respond.json(200, { greeting: hello(req.params.name) })
      }

      -- Tools are how other modules and agents call into this one.
      tool #{module_name}.Greet {
        description: "Greet a person by name"

        input {
          name: String
        }

        output {
          greeting: String
        }

        implement {
          Ok({ greeting: hello(name) })
        }
      }

      -- Tests live with the code they exercise.
      test "hello returns greeting" {
        assert hello("World") == "Hello, World!"
      }
    }
    """
  end

  defp main_test_skein(name) do
    module_name = module_name_from(name)

    """
    -- Integration scenarios exercise src/ modules through their tools — the one
    -- cross-module seam in Skein. `skein test` compiles and loads everything in
    -- src/ before running these. Effects live in `scenario` (not `test`); a
    -- scenario declares the capability environment the tool may exercise. Greet
    -- is pure, so a bare `tool.use` envelope is enough.
    module #{module_name}Test {
      capability tool.use(#{module_name}.Greet)

      scenario "greets through the #{module_name}.Greet tool" {
        capability tool.use(#{module_name}.Greet) { }
        expect {
          let result = tool.call(#{module_name}.Greet, { name: "World" })!
          assert result.greeting == "Hello, World!"
        }
      }
    }
    """
  end

  # Project directory names like "my-app" or "my app" must still produce a
  # valid Skein module name (Macro.camelize only splits on underscores).
  defp module_name_from(name) do
    base =
      name
      |> String.replace(~r/[^A-Za-z0-9_]/, "_")
      |> Macro.camelize()

    if base =~ ~r/^[A-Z]/, do: base, else: "Skein#{base}"
  end

  # ------------------------------------------------------------------
  # build — compile all .skein files in a project
  # ------------------------------------------------------------------

  @doc """
  Compiles all `.skein` files in a project's `src/` directory tree.

  Walks `<project_dir>/src/` recursively, compiles each `.skein` file,
  and returns an aggregate result. Compilation errors in one file do not
  prevent other files from being compiled.

  Returns `{:ok, %{compiled: n, errors: n, modules: [...], failed: [...]}}`.
  """
  @spec build([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def build(args) do
    with {:ok, project_dir, opts} <- parse_project_args(args, build_flag_spec()) do
      project_dir = Path.expand(project_dir)
      output_dir = Keyword.get(opts, :output, nil)
      skein_files = discover_skein_files(project_dir, "src")

      if skein_files == [] do
        no_files_error(project_dir, ["src"])
      else
        if output_dir do
          build_to_disk(skein_files, output_dir)
        else
          build_in_memory(skein_files)
        end
      end
    end
  end

  defp build_in_memory(skein_files) do
    {compiled, failed} = compile_files(skein_files)

    {:ok,
     %{
       compiled: length(compiled),
       errors: length(failed),
       modules: Enum.map(compiled, fn {_file, mod} -> mod end),
       failed: failed
     }}
  end

  # Compiles and loads every file and registers its tools. A file that does not
  # compile does not stop the others.
  defp compile_files(files) do
    {compiled, failed} =
      files
      |> Enum.map(fn file -> {file, Compiler.compile_file(file)} end)
      |> Enum.split_with(&match?({_file, {:module, _mod}}, &1))

    compiled = Enum.map(compiled, fn {file, {:module, mod}} -> {file, mod} end)
    Enum.each(compiled, fn {_file, mod} -> register_tools(mod) end)

    {compiled, Enum.map(failed, fn {file, {:error, errors}} -> %{file: file, errors: errors} end)}
  end

  defp build_to_disk(skein_files, output_dir) do
    output_dir = Path.expand(output_dir)
    File.mkdir_p!(output_dir)

    {modules, beam_files, failed} =
      skein_files
      |> Enum.reduce({[], [], []}, fn file, {mods, beams, fails} ->
        case Compiler.compile_to_binary(file) do
          {:ok, compiled_modules} ->
            # Write one .beam per generated module — a source file with
            # nested agents produces several
            {new_mods, new_beams} =
              compiled_modules
              |> Enum.map(fn {module_name, beam_binary} ->
                beam_path = Path.join(output_dir, "#{module_name}.beam")
                File.write!(beam_path, beam_binary)

                # Also load into VM for immediate use
                :code.load_binary(module_name, ~c"#{beam_path}", beam_binary)
                register_tools(module_name)

                {module_name, beam_path}
              end)
              |> Enum.unzip()

            {Enum.reverse(new_mods) ++ mods, Enum.reverse(new_beams) ++ beams, fails}

          {:error, errors} ->
            {mods, beams, [%{file: file, errors: errors} | fails]}
        end
      end)

    {:ok,
     %{
       compiled: length(modules),
       errors: length(failed),
       modules: Enum.reverse(modules),
       beam_files: Enum.reverse(beam_files),
       failed: Enum.reverse(failed),
       output_dir: output_dir
     }}
  end

  defp build_flag_spec do
    %{"--output" => fn dir -> {:ok, {:output, dir}} end}
  end

  # ------------------------------------------------------------------
  # test (single file) — existing behavior
  # ------------------------------------------------------------------

  @doc """
  Compiles a .skein file and runs all test declarations within it.

  Returns `{:ok, %{total: n, passed: n, failed: n, results: [...]}}`.
  """
  @spec test([String.t()]) :: {:ok, map()} | {:error, term()}
  def test([]) do
    {:error, "Usage: skein test <file.skein>"}
  end

  def test([path | _]) do
    case compile([path]) do
      {:ok, mod, _warnings} ->
        run_tests_for_module(mod)

      {:error, _} = err ->
        err
    end
  end

  # ------------------------------------------------------------------
  # test_all — project-wide test runner
  # ------------------------------------------------------------------

  @doc """
  Discovers and runs all tests across a Skein project.

  Runs in two phases. First, every discovered `.skein` file — `src/`
  before `test/` — is compiled and loaded (registering any declared
  tools); files that fail to compile are tracked separately. Then tests
  run for the modules that compiled. This ordering lets a test in
  `test/` exercise anything provided by a `src/` module, most
  importantly `tool.call` to a tool declared there.

  Given a single `.skein` file instead of a project directory, only the tests of
  that file run. If the file is part of the project in the current directory, all
  of `src/` is still loaded first.

  Returns `{:ok, %{total: n, passed: n, failed: n, files: n, compile_errors: n,
  compile_failed: [...], results: [...]}}`. `compile_failed` carries the
  structured errors for each file that did not compile, so callers can
  surface them instead of silently skipping the file.
  """
  @spec test_all([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def test_all(args) do
    with {:ok, path, opts} <- parse_project_args(args, test_flag_spec()),
         {:ok, sources} <- find_sources(path, ["src", "test"]),
         {:ok, _llm} <- apply_env_profile(sources.project_dir, opts) do
      allow_live = Keyword.get_values(opts, :allow_live)

      # Phase 1: compile and load everything before any test runs
      {compiled, compile_failed} = compile_files(sources.load)

      # Phase 2: run tests for the modules that compiled. The recording of a golden
      # test is in the project, wherever the command was started.
      all_results =
        File.cd!(sources.project_dir, fn ->
          for {file, mod} <- compiled,
              file in sources.targets,
              result <- run_tests_for_file(mod, file, allow_live),
              do: result
        end)

      passed = Enum.count(all_results, &(&1.status == :passed))
      failed = Enum.count(all_results, &(&1.status == :failed))
      files_tested = all_results |> Enum.map(& &1.file) |> Enum.uniq() |> length()

      {:ok,
       %{
         total: length(all_results),
         passed: passed,
         failed: failed,
         files: files_tested,
         compile_errors: length(compile_failed),
         compile_failed: compile_failed,
         results: all_results
       }}
    end
  end

  # ------------------------------------------------------------------
  # run — start service locally
  # ------------------------------------------------------------------

  @doc """
  Compiles a Skein project and starts an HTTP server for any handlers found.

  Given a single `.skein` file instead of a project directory, only that file is
  served and the current directory is the project: its `skein.toml` applies and
  events go to its `.skein/`. If the file is part of that project, the rest of
  `src/` is loaded too, so the tools the file calls exist.

  The service starts only if every file compiles.

  The agents that a `supervisor` declares start before the HTTP server does (see
  `Skein.Runtime.SupervisorHost`). If one of them cannot start, neither does the
  service, unless that agent is `temporary`. If a supervisor gives up later, the service
  ends too, and `stop_reason/1` says why.

  Event persistence is enabled by default (#299): every EventStore append
  is also written to SQLite at `<project>/.skein/events.db`, and previously
  persisted events are reloaded on startup so a restarted service sees its
  history.

  Options:
  - `--port <n>` — Port to listen on (default: 4000)
  - `--no-persist` — Skip SQLite event persistence (in-memory log only)

  Prints the startup notices, then returns `{:ok, pid}` where `pid` is the server
  process. Errors are those of `run_config/1`.
  """
  @spec run([String.t()]) :: {:ok, pid()} | {:error, term()}
  def run(args) do
    with {:ok, config} <- run_config(args),
         :ok <- check_port(config.port),
         :ok <- maybe_enable_persistence(config) do
      Enum.each(config.notices, &IO.puts/1)

      with {:error, {:shutdown, {:supervisor_failed, message}}} <-
             Skein.Runtime.Server.start_link(modules: config.modules, port: config.port),
           do: {:error, message}
    end
  end

  @doc """
  Says why a service that was running has ended, given the exit reason of the process
  that `run/1` returned.
  """
  @spec stop_reason(term()) :: String.t()
  def stop_reason({:shutdown, {:supervisor_gave_up, message}}), do: message
  def stop_reason(reason), do: Exception.format_exit(reason)

  # Asked before anything starts, so that the answer is one sentence and not the
  # crash report of a half-started service.
  defp check_port(port) do
    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

      {:error, :eaddrinuse} ->
        {:error,
         "Port #{port} is already in use. Stop the program that uses it, " <>
           "or choose another port with --port <port>."}

      {:error, reason} ->
        {:error, "Cannot listen on port #{port}: #{:inet.format_error(reason)}."}
    end
  end

  defp maybe_enable_persistence(%{persist: false}), do: :ok

  defp maybe_enable_persistence(%{project_dir: project_dir}) do
    db_path = events_db_path(project_dir)

    case Persistence.enable(db_path) do
      :ok ->
        :ok

      {:error, reason} ->
        reason = if is_binary(reason), do: reason, else: inspect(reason)

        {:error,
         "Cannot store events in #{db_path}: #{reason}. " <>
           "Use --no-persist to run without storing them."}
    end
  end

  defp events_db_path(project_dir), do: Path.join([project_dir, ".skein", "events.db"])

  @doc """
  Parses run arguments and compiles the project, returning the config
  without starting the server. Useful for testing option parsing.

  Returns `{:ok, %{modules: mods, module: mod, port: n, project_dir: dir,
  persist: bool, notices: [text]}}`, `{:error, {:compile_failed, failed}}` with the
  same `failed` list as `build/1` when a file does not compile, or
  `{:error, message}`. `notices` are the things the person who starts the service
  should know: canned model answers, and what is stored where.
  """
  @spec run_config([String.t()]) ::
          {:ok, map()}
          | {:error, String.t()}
          | {:error, {:compile_failed, [%{file: String.t(), errors: term()}]}}
  def run_config(args) do
    with {:ok, path, opts} <- parse_project_args(args, run_flag_spec()),
         {:ok, sources} <- find_sources(path, ["src"]),
         {:ok, llm} <- apply_env_profile(sources.project_dir, opts),
         {:ok, modules} <- service_modules(sources, path) do
      persist = Keyword.get(opts, :persist, true)

      {:ok,
       %{
         modules: modules,
         module: hd(modules),
         port: Keyword.get(opts, :port, 4000),
         project_dir: sources.project_dir,
         persist: persist,
         notices: canned_model_notice(sources, llm) ++ stored_events_notice(sources, persist)
       }}
    end
  end

  # Every module with handlers OR supervisors is mounted: HTTP routes are merged
  # into one router, background (schedule/queue/topic) handlers register, and
  # declared supervision trees boot under the server.
  defp service_modules(sources, path) do
    case compile_files(sources.load) do
      {compiled, []} ->
        modules = for {file, mod} <- compiled, file in sources.targets, serves?(mod), do: mod
        if modules == [], do: nothing_to_serve_error(path), else: {:ok, modules}

      {_compiled, failed} ->
        {:error, {:compile_failed, failed}}
    end
  end

  defp serves?(mod) do
    (function_exported?(mod, :__handlers__, 0) and mod.__handlers__() != []) or
      (function_exported?(mod, :__supervisors__, 0) and mod.__supervisors__() != [])
  end

  defp nothing_to_serve_error(path) do
    {:error,
     """
     No handlers or supervisors found in #{Path.expand(path)}, so there is nothing to serve.
     Add a handler to a module, for example:

       capability http.in

       handler http GET "/hello" (req) -> {
         respond.text(200, "Hello!")
       }\
     """}
  end

  # Without a configured LLM the runtime answers model calls with fixed test text.
  # That is right for `skein test`, but from a running service it looks real.
  defp canned_model_notice(sources, :not_configured) do
    if Skein.Runtime.Llm.get_backend() == Skein.Runtime.Llm.TestBackend and
         Enum.any?(sources.load, &declares_model?/1) do
      [
        """
        Note: no LLM is configured, so every model call returns canned test text.
        To call a real model, add this to #{shown_path(sources, "skein.toml")} and set ANTHROPIC_API_KEY:

          [llm]
          backend = "anthropic"   # or "bedrock", "openai_compatible"
        """
      ]
    else
      []
    end
  end

  defp canned_model_notice(_sources, :configured), do: []

  # Compiled agents do not carry their capabilities, so this looks at the source.
  # The file has just been compiled, so it can be read and parsed.
  defp declares_model?(file) do
    {:ok, tokens} = file |> File.read!() |> Skein.Lexer.tokenize()
    {:ok, ast} = Skein.Parser.parse(tokens, file)

    # A module keeps its capabilities among its declarations, an agent in a list.
    top_level = [ast | Map.get(ast, :declarations, [])]

    in_agents =
      Enum.flat_map(top_level, &if(is_struct(&1, AST.Agent), do: &1.capabilities, else: []))

    Enum.any?(top_level ++ in_agents, &match?(%AST.Capability{kind: "model"}, &1))
  end

  defp stored_events_notice(_sources, false), do: []

  defp stored_events_notice(sources, true) do
    [
      "Events, with the prompts, answers and data in them, are stored as plain text in " <>
        "#{shown_path(sources, ".skein/events.db")}. Use --no-persist to store nothing."
    ]
  end

  defp shown_path(sources, name),
    do: sources.project_dir |> Path.join(name) |> Path.relative_to_cwd()

  defp run_flag_spec do
    Map.merge(env_flag_spec(), %{
      "--no-persist" => {:flag, {:persist, false}},
      "--port" => fn port_str ->
        case Integer.parse(port_str) do
          {port, ""} when port in 1..65535 ->
            {:ok, {:port, port}}

          _ ->
            {:error,
             "Invalid value for --port: '#{port_str}' (expected an integer from 1 to 65535)"}
        end
      end
    })
  end

  defp env_flag_spec do
    %{"--env" => fn env_name -> {:ok, {:env, env_name}} end}
  end

  # `skein test` flags: env profile selection plus the repeatable live-effect
  # escape hatch `--allow-live <effect>[:<scope>]` (#283). Each occurrence adds
  # an allow entry; an unknown effect is a structured parse error.
  defp test_flag_spec do
    Map.merge(env_flag_spec(), %{
      "--allow-live" => fn arg ->
        case Skein.Runtime.TestPolicy.parse_allow_live(arg) do
          {:ok, entry} -> {:ok, {:allow_live, entry}}
          {:error, _message} = error -> error
        end
      end
    })
  end

  # Resolves the active environment (--env flag, then SKEIN_ENV) and
  # activates the project's skein.toml LLM profile for it. Absent
  # config is fine, and the caller learns of it; a broken profile is a
  # structured error.
  defp apply_env_profile(project_dir, opts) do
    env = Keyword.get(opts, :env) || System.get_env("SKEIN_ENV")

    case Skein.CLI.Config.apply_llm_profile(project_dir, env) do
      {:ok, _description} -> {:ok, :configured}
      :noop -> {:ok, :not_configured}
      {:error, _message} = error -> error
    end
  end

  # ------------------------------------------------------------------
  # trace — view the events that a service recorded
  # ------------------------------------------------------------------

  @doc """
  Returns the newest events that a service recorded, newest first.

  `skein run` writes events to `<project>/.skein/events.db`. This reads that file,
  read-only, so it works while the service runs and after it has stopped. The
  project is the current directory unless a directory is given.

  Options:
  - `--last <n>` — Number of events to return (default: 10)
  - `--kind <kind>` — Only events of this kind (e.g., "http", "llm", "tool")
  - `--run <what>` — Only the newest run that this names: the path of a request, also
    with its method (`POST /notes`), the name of a queue, topic, task or agent, a cron
    expression, or the id of an agent or run. `--last` counts the events that are left
  - `--golden <file>` — Save a whole run to this file, for a golden test. It is the
    newest run that did something a test can replay, of those that `--run` names. A
    relative path is one in the project's directory, as in the test

  Each span is the recorded event plus `:target`, what was called (a URL, a route,
  a model, a table), and `:time`, the time of day in UTC, where the event has them.

  Returns `{:ok, %{spans: [...], count: n, kind: kind, kinds: [...]}}`, where `:kind`
  is the one that was asked for or `nil` and `:kinds` lists all that are recorded.
  With `--golden`, the spans are all those of the run, and `:golden` is the file.
  Returns `{:error, reason}` for malformed flags, for a project that has no
  database, and for a run that is not there or cannot be replayed.
  """
  @spec trace([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def trace(args) do
    with {:ok, project_dir, opts} <- parse_project_args(args, trace_flag_spec()),
         :ok <- check_golden_flags(opts) do
      db_path = events_db_path(Path.expand(project_dir))

      if File.regular?(db_path) do
        if opts[:golden],
          do: save_golden(db_path, project_dir, opts),
          else: read_trace(db_path, opts)
      else
        {:error,
         "No recorded events: there is no #{db_path}. If the project is somewhere else, " <>
           "name it: skein trace <project-dir>. Otherwise start the service with 'skein run' " <>
           "(without --no-persist), use it, then run 'skein trace' again."}
      end
    end
  end

  # Half a run is no recording.
  defp check_golden_flags(opts) do
    if opts[:golden] && (opts[:last] || opts[:kind]),
      do: {:error, "--golden saves a whole run. Leave out --last and --kind"},
      else: :ok
  end

  defp read_trace(db_path, opts) do
    with {:ok, run} <- find_run(db_path, opts[:run]),
         filters = [limit: Keyword.get(opts, :last, 10), kind: opts[:kind], run: run],
         {:ok, events} <- read_db(db_path, &SqliteBackend.read_recent(&1, filters)),
         {:ok, kinds} <- read_db(db_path, &SqliteBackend.kinds/1) do
      {:ok, spans(events) |> Map.merge(%{kind: opts[:kind], kinds: kinds})}
    end
  end

  defp save_golden(db_path, project_dir, opts) do
    file = golden_file(opts[:golden], project_dir)

    with {:ok, run} when run != nil <- golden_run(db_path, opts[:run]),
         filters = [limit: :infinity, run: run],
         {:ok, newest_first} <- read_db(db_path, &SqliteBackend.read_recent(&1, filters)),
         events = Enum.reverse(newest_first),
         :ok <- check_finished(events, run),
         recording = Replay.recording(events),
         :ok <- write_golden(file, Replay.to_json(recording)) do
      {:ok, spans(newest_first) |> Map.merge(%{golden: file, saved: length(recording)})}
    else
      {:ok, nil} ->
        {:error,
         "There is no run to save: no request called a model, a tool or another service, or " <>
           "started an agent or a task. Do something with the service that does, then try again."}

      {:error, _reason} = error ->
        error
    end
  end

  # `skein test` looks for it in the project, wherever it is started.
  defp golden_file(file, project_dir) do
    if Path.type(file) == :absolute,
      do: file,
      else: file |> Path.expand(project_dir) |> Path.relative_to_cwd()
  end

  defp golden_run(db_path, nil), do: read_db(db_path, &SqliteBackend.newest_run/1)

  defp golden_run(db_path, what) do
    with {:ok, nil} <- read_db(db_path, &SqliteBackend.find_run(&1, what, to_replay: true)),
         {:ok, _run} <- find_run(db_path, what) do
      {:error,
       "A golden test could replay nothing of '#{what}': it did not call a model, a tool or " <>
         "another service, and started no agent or task."}
    end
  end

  defp find_run(_db_path, nil), do: {:ok, nil}

  defp find_run(db_path, what) do
    with {:ok, nil} <- read_db(db_path, &SqliteBackend.find_run(&1, what)) do
      {:error,
       "No run is called '#{what}'. Give the path of a request as 'skein trace' shows it, such " <>
         "as '/notes' or 'POST /notes', the name of a queue, topic, task or agent, or the id " <>
         "of an agent."}
    end
  end

  # The answers would run out in the middle of it.
  defp check_finished(events, run) do
    case Replay.unfinished(events) do
      [] ->
        :ok

      parts ->
        {:error,
         "The run #{run} has not ended: #{Enum.join(parts, " and ")} was still at work when the " <>
           "last event was written. Wait for it, or choose another run with --run."}
    end
  end

  defp write_golden(file, json) do
    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(file, json) do
      :ok
    else
      {:error, reason} -> {:error, "Cannot write #{file}: #{:file.format_error(reason)}"}
    end
  end

  defp read_db(db_path, read) do
    with {:error, reason} <- read.(db_path), do: {:error, "Cannot read #{db_path}: #{reason}"}
  end

  defp spans(events) do
    spans = Enum.map(events, &(&1 |> put_target() |> put_time()))
    %{spans: spans, count: length(spans)}
  end

  # What was called, under the name each kind of event has for it.
  @target_keys ~w(url path model table name namespace queue topic cron task event key agent supervisor)

  defp put_target(event) do
    # Events read back from the database have atom keys only for the fields the
    # runtime knows; the others stay strings.
    fields = Map.new(event, fn {key, value} -> {to_string(key), value} end)

    case Enum.find_value(@target_keys, &fields[&1]) do
      nil -> event
      target -> Map.put(event, :target, target)
    end
  end

  defp put_time(%{wall_time: wall_time} = event) when is_integer(wall_time) do
    case DateTime.from_unix(wall_time, :microsecond) do
      {:ok, time} ->
        Map.put(event, :time, time |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601())

      {:error, _reason} ->
        event
    end
  end

  defp put_time(event), do: event

  # `--interactive` and `--no-tui` are accepted and change nothing: there is no
  # interactive front end yet.
  defp trace_flag_spec do
    %{
      "--last" => fn count ->
        case Integer.parse(count) do
          {count, ""} when count > 0 -> {:ok, {:last, count}}
          _ -> {:error, "Invalid value for --last: '#{count}' (expected a positive integer)"}
        end
      end,
      "--kind" => fn kind -> {:ok, {:kind, kind}} end,
      "--run" => fn what -> {:ok, {:run, what}} end,
      "--golden" => fn file -> {:ok, {:golden, file}} end,
      "--interactive" => {:flag, {:interactive, true}},
      "--no-tui" => {:flag, {:no_tui, true}}
    }
  end

  # ------------------------------------------------------------------
  # Shared helpers
  # ------------------------------------------------------------------

  # Parses "[project-dir] [flags]" argument lists. The first non-flag token
  # is the project directory (defaulting to "."); flags are looked up in
  # `flag_spec`, a map of flag name to a value-parser function. Unknown
  # flags are an error rather than being silently treated as a directory.
  defp parse_project_args(args, flag_spec) do
    do_parse_project_args(args, flag_spec, nil, [])
  end

  defp do_parse_project_args([], _spec, dir, opts), do: {:ok, dir || ".", Enum.reverse(opts)}

  defp do_parse_project_args([arg | rest], spec, dir, opts) do
    cond do
      Map.has_key?(spec, arg) ->
        case spec[arg] do
          # Boolean flag: consumes no value.
          {:flag, parsed} ->
            do_parse_project_args(rest, spec, dir, [parsed | opts])

          parse_value when is_function(parse_value, 1) ->
            case rest do
              [value | rest_after_value] ->
                with {:ok, parsed} <- parse_value.(value) do
                  do_parse_project_args(rest_after_value, spec, dir, [parsed | opts])
                end

              [] ->
                {:error, "Missing value for #{arg}"}
            end
        end

      String.starts_with?(arg, "-") ->
        {:error, "Unknown option: #{arg} (run 'skein help' for usage)"}

      dir == nil ->
        do_parse_project_args(rest, spec, arg, opts)

      true ->
        {:error, "Unexpected argument: #{arg}"}
    end
  end

  # Finds what `test` and `run` work on. A directory is a project. A single file
  # belongs to the current directory. If it lies in the src/ or test/ of that
  # directory it is part of the project there, and the rest of src/ is loaded with
  # it, because the file may call tools that src/ declares.
  #
  # `load` lists every file to compile, `targets` those to test or to serve.
  defp find_sources(path, subdirs) do
    cond do
      File.regular?(path) ->
        file = Path.expand(path)
        project_dir = File.cwd!()
        project_files = Enum.flat_map(["src", "test"], &discover_skein_files(project_dir, &1))
        others = if file in project_files, do: discover_skein_files(project_dir, "src"), else: []

        {:ok, %{project_dir: project_dir, load: Enum.uniq(others ++ [file]), targets: [file]}}

      Path.extname(path) == ".skein" and not File.dir?(path) ->
        {:error, "File not found: #{path}"}

      true ->
        project_dir = Path.expand(path)

        case Enum.flat_map(subdirs, &discover_skein_files(project_dir, &1)) do
          [] -> no_files_error(project_dir, subdirs)
          files -> {:ok, %{project_dir: project_dir, load: files, targets: files}}
        end
    end
  end

  # Reports that no sources were found, pointing at stray top-level .skein
  # files when that's the likely cause (projects keep sources in src/).
  defp no_files_error(project_dir, searched_subdirs) do
    searched = Enum.map_join(searched_subdirs, " or ", &(Path.join(project_dir, &1) <> "/"))
    root_files = project_dir |> Path.join("*.skein") |> Path.wildcard() |> Enum.sort()

    case root_files do
      [] ->
        {:error, "No .skein files found in #{searched}"}

      files ->
        names = Enum.map_join(files, ", ", &Path.basename/1)

        {:error,
         "No .skein files found in #{searched} - found #{names} in the project root. " <>
           "Skein projects keep sources in src/. A single file works too: skein compile, " <>
           "skein test and skein run take a .skein file."}
    end
  end

  defp discover_skein_files(project_dir, subdir) do
    dir = Path.join(project_dir, subdir)

    if File.dir?(dir) do
      dir
      |> Path.join("**/*.skein")
      |> Path.wildcard()
      |> Enum.sort()
    else
      []
    end
  end

  defp run_tests_for_module(mod, allow_live \\ []) do
    tests =
      if function_exported?(mod, :__tests__, 0) do
        mod.__tests__()
      else
        []
      end

    results = Enum.map(tests, &execute_test(mod, &1, allow_live))

    passed = Enum.count(results, &(&1.status == :passed))
    failed = Enum.count(results, &(&1.status == :failed))

    {:ok, %{total: length(results), passed: passed, failed: failed, results: results}}
  end

  defp run_tests_for_file(mod, file, allow_live) do
    tests =
      if function_exported?(mod, :__tests__, 0) do
        mod.__tests__()
      else
        []
      end

    Enum.map(tests, fn test_meta ->
      mod
      |> execute_test(test_meta, allow_live)
      |> Map.put(:file, file)
    end)
  end

  # Run one test/scenario/golden under the conservative test-runner policy
  # (#283): scenario-local store/memory/event state is reset first so it never
  # leaks between tests, and the body runs with deterministic uuid/instant
  # defaults and live http/llm blocked unless `--allow-live` opted in.
  defp execute_test(mod, %{description: desc, fn: test_fn} = test_meta, allow_live) do
    kind = Map.get(test_meta, :kind, :test)
    Skein.Runtime.TestPolicy.reset_scenario_state()

    try do
      Skein.Runtime.TestPolicy.with_policy([allow_live: allow_live], fn ->
        apply(mod, test_fn, [])
      end)

      %{description: desc, status: :passed, kind: kind}
    rescue
      e ->
        %{description: desc, status: :failed, kind: kind, error: Exception.message(e)}
        |> put_failure_location(e)
    after
      # An agent that waits for a person waits for ever, and one that works would
      # write its events into the next test.
      Skein.Runtime.AgentSupervisor.stop_all()
    end
  end

  # Structured assertion failures carry their own file:line — surface it
  # on the FAIL line so failures are locatable without print-debugging.
  defp put_failure_location(result, %Skein.Runtime.AssertionError{} = error) do
    case Skein.Runtime.AssertionError.location(error) do
      nil -> result
      location -> Map.put(result, :location, location)
    end
  end

  defp put_failure_location(result, _error), do: result
end
