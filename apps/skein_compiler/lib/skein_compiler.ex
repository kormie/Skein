defmodule Skein.Compiler do
  @moduledoc """
  Main entry point for the Skein compiler.

  Orchestrates the compilation pipeline:
  Source (.skein) -> Lexer -> Parser -> Analyzer -> CodeGen -> BEAM bytecode
  """

  alias Skein.Lexer
  alias Skein.Parser
  alias Skein.Analyzer
  alias Skein.Analyzer.Project
  alias Skein.CodeGen.CoreErlang

  @spec compile_file(String.t()) ::
          {:module, module()} | {:error, [Skein.Error.t()] | String.t()}
  def compile_file(path) do
    with {:ok, source} <- read_source(path),
         {:ok, tokens} <- tag_errors(Lexer.tokenize(source), path),
         {:ok, ast} <- Parser.parse(tokens, path),
         {:ok, annotated_ast} <- normalize_analyze(Analyzer.analyze(ast, source_text: source)),
         {:ok, modules} <- CoreErlang.generate(annotated_ast) do
      load_modules(modules, ~c"#{path}")
    end
  end

  @spec compile_string(String.t()) :: {:module, module()} | {:error, [Skein.Error.t()]}
  def compile_string(source) do
    with {:ok, tokens} <- Lexer.tokenize(source),
         {:ok, ast} <- Parser.parse(tokens),
         {:ok, annotated_ast} <- normalize_analyze(Analyzer.analyze(ast, source_text: source)),
         {:ok, modules} <- CoreErlang.generate(annotated_ast) do
      load_modules(modules, ~c"nofile")
    end
  end

  @doc """
  Compiles a .skein file and returns the named BEAM binaries without
  loading them into the VM. Used by `skein build --output` to write
  .beam files to disk. The primary module is first; agents nested in
  the module follow.
  """
  @spec compile_to_binary(String.t()) ::
          {:ok, [{module(), binary()}]} | {:error, [Skein.Error.t()] | String.t()}
  def compile_to_binary(path) do
    with {:ok, source} <- read_source(path),
         {:ok, tokens} <- tag_errors(Lexer.tokenize(source), path),
         {:ok, ast} <- Parser.parse(tokens, path),
         {:ok, annotated_ast} <- normalize_analyze(Analyzer.analyze(ast, source_text: source)),
         {:ok, modules} <- CoreErlang.generate(annotated_ast) do
      {:ok, modules}
    end
  end

  # Loads every module and returns the name of the first, which is the module
  # that the file declares. Its agents follow.
  defp load_modules([{primary_name, _} | _] = modules, source_id) do
    Enum.reduce_while(modules, {:module, primary_name}, fn {name, binary}, acc ->
      case :code.load_binary(name, source_id, binary) do
        {:module, _} -> {:cont, acc}
        {:error, reason} -> {:halt, {:error, "Failed to load #{name}: #{inspect(reason)}"}}
      end
    end)
  end

  @doc """
  Checks a .skein file through the full pipeline (without loading it)
  and returns both errors and warnings, split by severity.

  `compile_file/1` drops the warnings. The MCP `skein_compile_check` tool
  needs them, because `skein test` prints them too.

  Returns `{:ok, %{errors: [...], warnings: [...]}}` for anything the
  pipeline could parse far enough to diagnose, or `{:error, message}`
  for unreadable paths.
  """
  @spec check_file(String.t()) ::
          {:ok, %{errors: [Skein.Error.t()], warnings: [Skein.Error.t()]}}
          | {:error, String.t()}
  def check_file(path) do
    with {:ok, source} <- read_source(path) do
      check_source(source, path)
    end
  end

  @doc """
  Checks a Skein source string through the full pipeline (without loading
  it) and returns both errors and warnings, like `check_file/1`.
  Diagnostics have `path` as their file.
  """
  @spec check_string(String.t(), String.t()) ::
          {:ok, %{errors: [Skein.Error.t()], warnings: [Skein.Error.t()]}}
  def check_string(source, path \\ "nofile") do
    check_source(source, path)
  end

  @doc """
  Compares the files of a project with each other, in the order in which they will be
  loaded. The other functions look at one file, and cannot see that two of them have a
  module of one name, or disagree in another way (`Skein.Analyzer.Project` lists them).

  `served` are the files whose HTTP handlers one server will answer for.

  An error is at its place in the later of the two files. Do not load that file: it would
  take the place of the other one. A file that cannot be read or parsed is left out,
  because `compile_file/1` says what is wrong with it.
  """
  @spec check_project([String.t()], [String.t()]) :: [Skein.Error.t()]
  def check_project(paths, served) do
    files =
      for path <- paths,
          {:ok, source} <- [read_source(path)],
          {:ok, tokens} <- [Lexer.tokenize(source)],
          {:ok, program} <- [Parser.parse(tokens, path)],
          do: {path, program}

    Project.check(files, served)
  end

  defp check_source(source, path) do
    with {:ok, tokens} <- tag_errors(Lexer.tokenize(source), path),
         {:ok, ast} <- Parser.parse(tokens, path) do
      case Analyzer.analyze(ast, source_text: source) do
        {:error, mixed} ->
          {hard_errors, warnings} = Enum.split_with(mixed, &(&1.severity == :error))
          {:ok, %{errors: hard_errors, warnings: warnings}}

        analyzed ->
          {annotated_ast, warnings} =
            case analyzed do
              {:ok, annotated_ast} -> {annotated_ast, []}
              {:ok, annotated_ast, warnings} -> {annotated_ast, warnings}
            end

          case CoreErlang.generate(annotated_ast) do
            {:ok, _modules} -> {:ok, %{errors: [], warnings: warnings}}
            {:error, errors} -> {:ok, %{errors: errors, warnings: warnings}}
          end
      end
    else
      # The lexer and the parser return a list of errors, which is the result
      # of the check. A file that cannot be read stays {:error, message}.
      {:error, errors} when is_list(errors) ->
        {hard_errors, warnings} = Enum.split_with(errors, &(&1.severity == :error))
        {:ok, %{errors: hard_errors, warnings: warnings}}

      {:error, message} ->
        {:error, message}
    end
  end

  defp normalize_analyze({:ok, ast, _warnings}), do: {:ok, ast}
  defp normalize_analyze(other), do: other

  # Read a source file, translating POSIX errors into readable messages
  defp read_source(path) do
    case File.read(path) do
      {:ok, source} ->
        {:ok, source}

      {:error, :enoent} ->
        {:error, "File not found: #{path}"}

      {:error, :eisdir} ->
        {:error,
         "#{path} is a directory - pass a .skein file, or use 'skein build #{path}' to compile a project"}

      {:error, posix} ->
        {:error, "Cannot read #{path}: #{:file.format_error(posix)}"}
    end
  end

  # Lexer errors carry file: "unknown" — stamp them with the real path
  defp tag_errors({:error, errors}, path) when is_list(errors) do
    {:error, Enum.map(errors, &put_in(&1.location.file, path))}
  end

  defp tag_errors(other, _path), do: other
end
