---
title: VS Code Extension
description: Full language support for Skein in Visual Studio Code — syntax highlighting, diagnostics, completions, hover, go-to-definition, and more.
---

The Skein VS Code extension provides a complete editing experience powered by a Language Server Protocol (LSP) implementation built on top of the Skein compiler.

## Installation

### From a GitHub Release (easiest)

Every release ships a prebuilt `skein-vscode.vsix` — download it from the
[Releases page](https://github.com/kormie/Skein/releases) and install it with:

```bash
code --install-extension skein-vscode.vsix
```

(or in VS Code: **Extensions: Install from VSIX**).

### From Source

```bash
cd editors/vscode
npm install
npm run package   # bundles the extension and builds the .vsix via vsce
```

This writes `skein-lang-<version>.vsix` to `editors/vscode/`. Then in VS Code, use **Extensions: Install from VSIX** or run:

```bash
code --install-extension skein-lang-<version>.vsix
```

(A prebuilt `skein-vscode.vsix` is also attached to every [GitHub release](https://github.com/kormie/Skein/releases).)

### Requirements

- VS Code 1.80+
- For the language server, one of:
  - the standalone `skein` binary on your `PATH` — no Elixir needed
    (see the [Quickstart](/Skein/getting-started/quickstart/)), or
  - an Elixir/OTP checkout of the Skein repo (the extension runs `mix skein.lsp`)

Syntax highlighting and snippets work without the language server.

## Features

### Syntax Highlighting

The extension includes a comprehensive TextMate grammar with specialized scoping for all Skein constructs:

- **Declarations** — `module`, `agent`, `handler`, `tool`, `supervisor`, `type`, `enum`, `fn`
- **Agent constructs** — `on start`, `on phase`, `transition`, `stop`, `emit`
- **Handler types** — HTTP (with method + route), queue, schedule, topic
- **Effect operations** — `llm.chat`, `memory.put`, `store.users.get`, `respond.json`, etc.
- **String interpolation** — Full recursive highlighting inside `${...}`
- **Annotations** — `@description("...")`, `@min(0)`, `@primary`
- **Constants** — `true`, `false`, `Ok`, `Err`, `Some`, `None`

### Diagnostics

Real-time compiler errors and warnings appear as you type. The language server runs the full Skein compilation pipeline (lexer → parser → analyzer) and reports all errors with:

- Error codes (e.g., `E0001`, `E0020`, `E0012`)
- Source locations with underline highlights
- Fix hints explaining how to resolve the error

```skein
module Hello {
  fn greet() -> Result[HttpResponse, HttpError] {
    http.get("https://example.com")
    -- ^^^^^ [E0012] Capability 'http.out' required but not declared.
    -- Hint: Add a capability declaration to the module: capability http.out("example.com")
  }
}
```

### Document Symbols

The outline view shows the structure of your `.skein` files:

- Modules and agents (top-level)
- Functions with parameter signatures
- Handlers (HTTP, queue, schedule)
- Type and enum declarations with fields/variants
- State fields (for agents)
- Phase enum with variants
- Tests, scenarios, and golden tests

Use `Ctrl+Shift+O` (or `Cmd+Shift+O` on macOS) to jump to any symbol.

### Hover Information

Hover over any symbol to see its type information:

- **Functions** — Full signature with parameter types and return type
- **Types** — Field listing with types
- **Enums** — Variant listing
- **Phase variants** — Allowed transitions
- **Built-in types** — Description (e.g., "Built-in integer type, of any size")
- **State fields** — Type annotation

### Go-to-Definition

`Ctrl+Click` (or `F12`) on a function or type name to jump to its definition within the file.

### Code Completion

Context-aware completions triggered automatically or with `Ctrl+Space`:

| Context | Completions |
|---------|-------------|
| General | Keywords, types, user-defined symbols, effect namespaces |
| After `.` | Methods for the namespace (`llm.` → `chat`, `json`, `stream`), with their signatures |
| After `store.` | The tables that the file declares. After `store.users.`, the methods of a table |
| After the name of an agent | `start` and `resume` |
| After the parameter of an HTTP handler | The fields of the request, and `json`. After `req.params.`, the parameters of the route |
| After `@` | Annotation names (`@description`, `@min`, `@max`, etc.) |
| Type position | Built-in and user-defined types |

Supported effect namespaces: `llm`, `memory`, `store`, `http`, `topic`, `queue`, `trace`, `event`, `process`, `timer`, `tool`, `uuid`, `instant`, `respond`.

### Quickfix Code Actions

Diagnostics with a mechanical fix offer a one-click quickfix (the lightbulb, or `Ctrl+.`), built from the `fix_hint`/`fix_code` that every Skein error carries:

| Code | Diagnostic | Quickfix |
|------|-----------|----------|
| `E0001` | Missing token | Inserts the missing token, if the code goes on behind it |
| `E0001` | `:` or `=>` where `->` belongs, or `=` where `:` belongs | Writes the right one |
| `E0001`, `E0010` | A word of another language, such as `and`, `not`, `when`, `do` or `mut` | Writes what Skein has instead, or removes it |
| `E0024` | Misspelled type, or a name such as `int` or `Boolean` | Writes the name of the type |
| `E0001` | Comma between statements or between the arms of a `match` | Removes the comma |
| `E0001` | `req.json[T]` or `msg.json[T]` without `()` | Adds the `()` |
| `E0001` | Step of a pipe without its parentheses | Adds `()` |
| `E0001` | Phase written as `Phase.Done` in the list of another phase | Writes its name alone |
| `E0002` | String without its closing quote | Adds the quote at the end of the line where the string starts, if the program then parses and nothing on the line looks like code that comes after the string |
| `E0012` | Missing capability | Inserts the `capability ...` declaration line into the module or agent. If the target is computed there is no action, because you have to fill it in |
| `E0013` | Target not declared | Inserts a `capability ...` line for the host, model, topic, or queue in the call |
| `E0020` | Unknown field of a request or of its `params` | Replaces it with the closest real field |
| `E0020` | `assert` of a `Result` with a Bool in it | Writes `!` after it |
| `E0044` | Unknown capability kind | Replaces it with the closest real kind |
| `E0048` | Host written as a URL, or with a port or path | Replaces it with the host alone |
| `E0048` | Parameter of `uuid` or `instant` | Removes it |
| `E0052` | Stand-in or envelope in a scenario that no call uses | Writes the host, model, or tool that is called, if only one can be meant |
| `E0053` | Comparison or `Result` in a test that nothing checks | Writes `assert` in front of it, or `!` after it |
| `W0002` | Unused capability | Deletes the unused declaration, with its lines when nothing else is on them |
| `W0001` | Unused binding, but not of a result of `json` | Renames the binding to its underscore-prefixed form |
| `W0001` | `Result` in `given` that nothing uses | Writes `!` after it |

Diagnostics without an exact fix simply offer no action.

A quickfix that changes what the program is allowed to do, and not its code, says so in its title, for example `Change what the program may do: add capability http.out("api.stripe.com")`. It is not the preferred action, so **Auto Fix** (`Shift+Alt+.`) does not apply it. Check first that the rule is what is wrong. A typo in a host name shows the same error as a host that you forgot to declare.

### Semantic Tokens

Enhanced highlighting beyond TextMate grammar, powered by the Skein lexer. Provides accurate token classification for keywords, types, variables, operators, and more.

### Snippets

30+ snippets for common patterns. Type the prefix and press `Tab`:

| Prefix | Expands to |
|--------|-----------|
| `module` | Module scaffold |
| `agent` | Agent with state, phases, and start handler |
| `fn` | Function definition |
| `let` | Let binding |
| `match` | Match expression with arms |
| `handler http get` | HTTP GET handler |
| `handler http post` | HTTP POST handler |
| `handler queue` | Queue handler |
| `handler schedule` | Schedule handler |
| `tool` | Full tool declaration |
| `supervisor` | Supervisor declaration |
| `test` | Test with assert |
| `scenario` | Scenario with given/expect |
| `golden` | Golden trace test |
| `emit` | Emit event |
| `transition` | Phase transition |
| `respond` | JSON response |
| `llm.chat` | LLM chat call |
| `llm.json` | Structured LLM call |
| `memory.put` | Store to memory |
| `memory.get` | Read from memory |
| `capability` | Capability declaration (with choices) |
| `httpmodule` | Full HTTP module with health check |

## Configuration

| Setting | Default | Description |
|---------|---------|-------------|
| `skein.lsp.enabled` | `true` | Enable/disable the language server |
| `skein.lsp.serverCommand` | `"auto"` | `skein` (standalone binary), `mix` (compiler checkout), or `auto` (mix only inside the Skein repo) |
| `skein.lsp.skeinPath` | `"skein"` | Path to the `skein` binary |
| `skein.lsp.path` | `""` | Working directory for the server (defaults to workspace root) |
| `skein.lsp.mixCommand` | `"mix"` | Path to the `mix` executable (mix mode only) |
| `skein.trace.server` | `"off"` | LSP trace level: `off`, `messages`, `verbose` |

## Architecture

The extension has two components:

1. **VS Code Client** (TypeScript, `editors/vscode/src/extension.ts`) — Manages the editor integration and communicates with the language server over stdio
2. **Skein Language Server** (Elixir, `apps/skein_lsp/`) — An OTP application built with [GenLSP](https://github.com/elixir-tools/gen_lsp) that uses the Skein compiler for analysis

### Language Server Modules

| Module | Purpose |
|--------|---------|
| `Skein.Lsp.Server` | Main LSP server — request/notification handlers |
| `Skein.Lsp.Diagnostics` | Compiler error → LSP diagnostic conversion |
| `Skein.Lsp.Symbols` | AST → document symbol extraction |
| `Skein.Lsp.HoverProvider` | Symbol resolution, hover info, go-to-definition |
| `Skein.Lsp.Completions` | Context-aware completion engine |
| `Skein.Lsp.CodeActions` | Quickfix code actions from each error's `fix_hint`/`fix_code`, with a title that tells a fix to the rules from a fix to the code |
| `Skein.Lsp.SemanticTokens` | Lexer-based semantic token encoding |

### Starting the Language Server

By default the extension starts the language server via the standalone `skein` binary (`skein lsp`); `mix skein.lsp` is only used inside a checkout of the Skein compiler repo (see the `skein.lsp.serverCommand` setting). Either way it communicates over stdin/stdout:

```bash
# Start manually (for debugging)
skein lsp

# Inside a Skein compiler checkout
mix skein.lsp
```

The VS Code extension starts this automatically when a `.skein` file is opened.

## Troubleshooting

### Language server not starting

1. Ensure the `skein` binary is on your `PATH` (`skein version` should print a version), or — when using mix mode — that Elixir is installed and `mix` is on your `PATH`
2. Check the Output panel (**View > Output**, select "Skein Language Server"), or run **Skein: Show Language Server Output** from the command palette
3. Set `skein.trace.server` to `"verbose"` for detailed protocol logs
4. If VS Code was launched from the dock rather than a terminal, it may not see your shell's `PATH` — set `skein.lsp.skeinPath` to the binary's absolute path

### Diagnostics not appearing

1. Check that `skein.lsp.enabled` is `true`
2. Verify the file has a `.skein` extension
3. In mix mode, check `skein.lsp.path` points to a Skein compiler checkout
