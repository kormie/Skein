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
      _arguments \
        '--json[Machine-readable JSON output]' \
        '*:source file:_files -g "*.skein"'
      ;;
    new)
      _arguments \
        '--backend[LLM backend for skein.toml (default anthropic)]:backend:(anthropic bedrock openai_compatible test)' \
        '--no-agents[Skip generating AGENTS.md / CLAUDE.md]' \
        '--no-git[Skip git init (a .gitignore is always written)]' \
        '*:project directory:_directories'
      ;;
    build)
      _arguments \
        '--output[Write .beam files to directory]:output directory:_directories' \
        '--json[Machine-readable JSON output]' \
        '*:project directory:_directories'
      ;;
    test)
      _arguments \
        '*--allow-live[Let tests use a real effect]:effect:(http.out model uuid instant)' \
        '--env[Environment from skein.toml]:environment:' \
        '--json[Machine-readable JSON output]' \
        '*:project directory or file:_files -g "*.skein"'
      ;;
    run)
      _arguments \
        '--port[Server port (default 4000)]:port:' \
        '--no-persist[Do not store events]' \
        '--env[Environment from skein.toml]:environment:' \
        '*:project directory or file:_files -g "*.skein"'
      ;;
    agents)
      _directories
      ;;
    trace)
      _arguments \
        '--last[Number of events (default 10)]:count:' \
        '--kind[Only events of this kind]:kind:(http llm tool agent memory store queue topic schedule handler)' \
        '--run[Only one run]:path or id:' \
        '--golden[Save one run for a golden test]:file:_files -g "*.json"' \
        '--json[Machine-readable JSON output]' \
        '*:project directory:_directories'
      ;;
    completions)
      compadd zsh
      ;;
  esac
}

_skein "$@"
