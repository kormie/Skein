defmodule Skein.Lsp.Completions do
  @moduledoc """
  Provides code completion for Skein source files.

  Offers completions for:
  - Keywords and declaration starters
  - Built-in types
  - Effect namespaces and their methods
  - The fields of a request, and the parameters of its route
  - User-defined symbols from the current file's AST
  """

  alias GenLSP.Enumerations.CompletionItemKind

  alias GenLSP.Structures.{
    CompletionItem,
    Position
  }

  alias Skein.Analyzer.Requests
  alias Skein.EffectABI

  @doc """
  Returns completion items for the given position in source.
  """
  @spec complete(any() | nil, String.t(), Position.t()) :: [CompletionItem.t()]
  def complete(ast, source, %Position{line: line, character: character}) do
    prefix = prefix_at(source, line, character)
    context = context_at(source, line, character)

    items =
      cond do
        # After a dot — provide method completions
        context == :dot_access ->
          namespace = namespace_before_dot(source, line, character)

          store_table_completions(namespace, source) ++
            agent_completions(namespace, source) ++
            request_completions(source, line, character) ++
            effect_method_completions(namespace) ++ type_method_completions(namespace, ast)

        # After "@" — provide annotation completions
        String.starts_with?(prefix, "@") ->
          annotation_completions()

        # Inside a type position (after `:` or `->`)
        context == :type_position ->
          type_completions(ast)

        # General completions
        true ->
          keyword_completions(prefix) ++
            type_completions(ast) ++
            symbol_completions(ast, after_dot?(source, line, character)) ++
            effect_namespace_completions() ++
            snippet_completions(prefix)
      end

    items
    |> Enum.filter(fn item -> matches_prefix?(item.label, prefix) end)
    |> Enum.uniq_by(& &1.label)
  end

  # -- Keyword completions --

  defp keyword_completions(_prefix) do
    keywords = [
      {"module", "Module declaration", "keyword"},
      {"agent", "Agent declaration", "keyword"},
      {"fn", "Function declaration", "keyword"},
      {"let", "Variable binding", "keyword"},
      {"match", "Pattern match expression", "keyword"},
      {"type", "Type declaration", "keyword"},
      {"enum", "Enum declaration", "keyword"},
      {"handler", "Handler declaration", "keyword"},
      {"tool", "Tool declaration", "keyword"},
      {"capability", "Capability declaration", "keyword"},
      {"supervisor", "Supervisor declaration", "keyword"},
      {"test", "Test declaration", "keyword"},
      {"scenario", "Scenario test", "keyword"},
      {"golden", "Golden test", "keyword"},
      {"emit", "Emit an event", "keyword"},
      {"transition", "Phase transition", "keyword"},
      {"stop", "Stop the agent", "keyword"},
      {"from", "Names the trace file of a golden test", "keyword"},
      {"state", "Agent state block", "keyword"},
      {"on", "Agent event handler", "keyword"},
      {"true", "Boolean true", "constant"},
      {"false", "Boolean false", "constant"},
      {"given", "Scenario given block", "keyword"},
      {"expect", "Scenario expect block", "keyword"},
      {"assert", "Assertion", "keyword"},
      {"suspend", "Suspend the agent", "keyword"},
      {"idempotent", "Idempotent guard", "keyword"}
    ]

    Enum.map(keywords, fn {label, detail, kind} ->
      %CompletionItem{
        label: label,
        detail: detail,
        kind: item_kind(kind)
      }
    end)
  end

  # -- Type completions --

  defp type_completions(ast) do
    builtin_types() ++ user_type_completions(ast)
  end

  defp builtin_types do
    types = [
      {"Int", "64-bit signed integer"},
      {"Float", "64-bit IEEE 754 float"},
      {"String", "UTF-8 string"},
      {"Bool", "Boolean (true | false)"},
      {"Uuid", "UUID (RFC 4122)"},
      {"Instant", "UTC timestamp"},
      {"Duration", "Duration in whole seconds"},
      {"Email", "Validated email address"},
      {"Url", "Validated URL"},
      {"Option", "Optional value: Option[T] is Some(T) | None"},
      {"Result", "Result type: Result[T, E] is Ok(T) | Err(E)"},
      {"List", "Ordered collection: List[T]"},
      {"Map", "Key-value map: Map[K, V]"},
      {"Set", "Unique set: Set[T]"}
    ]

    Enum.map(types, fn {name, detail} ->
      %CompletionItem{
        label: name,
        detail: detail,
        kind: CompletionItemKind.type_parameter()
      }
    end)
  end

  defp user_type_completions(nil), do: []

  defp user_type_completions(%{__struct__: Skein.AST.Module} = mod) do
    (mod.declarations || [])
    |> Enum.flat_map(fn
      %{__struct__: Skein.AST.TypeDecl, name: name} ->
        [
          %CompletionItem{
            label: name,
            detail: "User type",
            kind: CompletionItemKind.struct()
          }
        ]

      %{__struct__: Skein.AST.EnumDecl, name: name} ->
        [
          %CompletionItem{
            label: name,
            detail: "Enum",
            kind: CompletionItemKind.enum()
          }
        ]

      _ ->
        []
    end)
  end

  defp user_type_completions(%{__struct__: Skein.AST.Agent} = agent) do
    phase_completions =
      case agent.phases do
        %{__struct__: Skein.AST.EnumDecl, name: name} ->
          [
            %CompletionItem{
              label: name,
              detail: "Phase enum",
              kind: CompletionItemKind.enum()
            }
          ]

        _ ->
          []
      end

    phase_completions
  end

  defp user_type_completions(_), do: []

  # -- Symbol completions (functions, variables) --

  defp symbol_completions(nil, _after_dot?), do: []

  defp symbol_completions(%{__struct__: Skein.AST.Module} = mod, _after_dot?) do
    (mod.declarations || [])
    |> Enum.flat_map(fn
      %{__struct__: Skein.AST.Fn, name: name, params: params, return_type: ret} ->
        param_str =
          (params || [])
          |> Enum.map(fn
            %{name: n} -> n
            _ -> "?"
          end)
          |> Enum.join(", ")

        [
          %CompletionItem{
            label: name,
            detail: "fn #{name}(#{param_str}) -> #{format_type(ret)}",
            kind: CompletionItemKind.function(),
            insert_text: "#{name}($1)"
          }
        ]

      _ ->
        []
    end)
  end

  defp symbol_completions(%{__struct__: Skein.AST.Agent} = agent, after_dot?) do
    fn_items =
      (agent.fns || [])
      |> Enum.map(fn f ->
        %CompletionItem{
          label: f.name,
          detail: "fn #{f.name}",
          kind: CompletionItemKind.function(),
          insert_text: "#{f.name}($1)"
        }
      end)

    state_items =
      (agent.state || [])
      |> Enum.map(fn
        %{name: name, type: type} ->
          %CompletionItem{
            label: name,
            detail: "state field: #{format_type(type)}",
            kind: CompletionItemKind.property(),
            insert_text: if(after_dot?, do: name, else: "state.#{name}")
          }

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)

    fn_items ++ state_items
  end

  defp symbol_completions(_, _), do: []

  # -- Effect namespace completions --

  defp effect_namespace_completions do
    namespaces = [
      {"llm", "LLM operations (chat, json, stream, embed)"},
      {"memory", "Key-value memory (get, put, delete, list)"},
      {"store", "In-memory record storage (get, put, delete, query)"},
      {"http", "HTTP client operations"},
      {"topic", "Pub/sub topic operations"},
      {"queue", "Message queue operations"},
      {"trace", "Trace annotations"},
      {"event", "Structured event logging"},
      {"process", "Process spawning"},
      {"timer", "Timer scheduling"},
      {"uuid", "New UUIDs"},
      {"instant", "The current time"},
      {"respond", "Response helpers (json, text, html)"}
    ]

    Enum.map(namespaces, fn {name, detail} ->
      %CompletionItem{
        label: name,
        detail: detail,
        kind: CompletionItemKind.module()
      }
    end)
  end

  # -- Effect method completions (after dot) --

  # Read from the text, because a program that ends in `store.` has no AST yet
  defp store_table_completions("store", source) do
    for [_, table] <- Regex.scan(~r/^\s*capability\s+store\.table\(\s*"([^"]+)"/m, source) do
      %CompletionItem{label: table, detail: "Store table", kind: CompletionItemKind.property()}
    end
  end

  defp store_table_completions(_namespace, _source), do: []

  # Read from the text for the same reason, but not from a comment. The signatures are
  # those of spec section 6.8
  defp agent_completions(name, source) do
    if source =~ ~r/^((?!--).)*\bagent\s+#{Regex.escape(name)}\s*\{/m do
      for {label, detail, params} <- [
            {"start", "Start an agent", "<the parameters of on start>"},
            {"resume", "Resume a suspended agent", "id: String, phase: Phase.<Name>"}
          ] do
        %CompletionItem{
          label: label,
          detail: detail,
          documentation: "#{name}.#{label}(#{params}) -> Result[String, String]",
          kind: CompletionItemKind.method()
        }
      end
    else
      []
    end
  end

  # This too is read from the text. The declaration that the cursor is in is the last one
  # that starts on a line above it. If that is a handler, its parameter is the request until
  # something else has the name.
  defp request_completions(source, line, character) do
    declaration =
      source
      |> String.split("\n")
      |> Enum.take(line + 1)
      |> List.update_at(-1, &String.slice(&1, 0, character))
      |> Enum.join("\n")
      |> String.split(
        ~r/\n\s*(?=(handler|fn|type|enum|tool|agent|supervisor|capability|test|scenario|golden)\s)/
      )
      |> List.last()

    with [head, route, request] <-
           Regex.run(~r/\Ahandler\s+http\s[^"\n]*"([^"]*)"\s*\(\s*(\w+)\s*\)/, declaration),
         body = String.replace_prefix(declaration, head, ""),
         [access, ^request | params] <- Regex.run(~r/\b(\w+)\.(params\.)?\s*\z/, body),
         false <- named_again?(request, String.replace_suffix(body, access, "")) do
      if params == [], do: request_fields(request), else: route_parameters(route)
    else
      _ -> []
    end
  end

  # By a `let` that is finished, or in the pattern of a match arm
  defp named_again?(name, text),
    do: text =~ ~r/\blet\s+#{name}\s*=\s*\S|\b#{name}\b[\w\s,()]*(\bif\b[^\n]*)?->/

  defp request_fields(request) do
    fields =
      for name <- Requests.fields(),
          do: %CompletionItem{
            label: name,
            detail: "Part of the request",
            kind: CompletionItemKind.field()
          }

    json = %CompletionItem{
      label: "json",
      detail: "Read the body as a type",
      documentation: "#{request}.json[T]() -> Result[T, JsonError]",
      kind: CompletionItemKind.method()
    }

    fields ++ [json]
  end

  defp route_parameters(route) do
    for name <- Requests.readable_parameters(route),
        do: %CompletionItem{
          label: name,
          detail: "Parameter of the route",
          kind: CompletionItemKind.field()
        }
  end

  defp effect_method_completions(namespace) do
    methods =
      case namespace do
        "llm" ->
          [
            {"chat", "Send a chat message to an LLM"},
            {"json", "Get structured JSON from LLM"},
            {"stream", "Stream tokens from LLM"},
            {"embed", "Get embedding vector from LLM"}
          ]

        "memory" ->
          [
            {"get", "Get a value from memory"},
            {"put", "Store a value in memory"},
            {"delete", "Delete a key from memory"},
            {"list", "List keys by prefix"}
          ]

        "store.<table>" ->
          [
            {"get", "Get a record by key"},
            {"put", "Insert or update a record"},
            {"delete", "Delete a record by key"},
            {"query", "Query records"}
          ]

        "respond" ->
          [
            {"json", "Respond with JSON"},
            {"text", "Respond with plain text"},
            {"html", "Respond with HTML"}
          ]

        "http" ->
          [
            {"get", "HTTP GET request"},
            {"post", "HTTP POST request"},
            {"put", "HTTP PUT request"},
            {"patch", "HTTP PATCH request"},
            {"delete", "HTTP DELETE request"}
          ]

        "topic" ->
          [{"publish", "Publish to topic"}]

        "queue" ->
          [{"publish", "Enqueue a message"}]

        "trace" ->
          [{"annotate", "Add trace annotation"}]

        "event" ->
          [{"log", "Log a structured event"}]

        "process" ->
          [{"spawn", "Spawn a supervised process"}]

        "timer" ->
          [
            {"after", "One-shot timer"},
            {"interval", "Recurring timer"},
            {"cancel", "Cancel a timer"}
          ]

        "tool" ->
          [
            {"call", "Call a tool"},
            {"list", "List the tools that may be called"},
            {"schema", "Get the schema of a tool"}
          ]

        "uuid" ->
          [{"new", "Make a new UUID"}]

        "instant" ->
          [{"now", "Read the clock"}]

        _ ->
          []
      end

    Enum.map(methods, fn {label, detail} ->
      %CompletionItem{
        label: label,
        detail: detail,
        documentation: signature(namespace, label),
        kind: CompletionItemKind.method()
      }
    end)
  end

  defp signature("respond", method), do: "respond.#{method}(status, body)"

  # The signatures that the compiler checks calls against
  defp signature(namespace, method) do
    entries =
      if namespace == "store.<table>",
        do: EffectABI.store_entries(),
        else: Enum.filter(EffectABI.entries(), &(&1.ns == namespace))

    Enum.find_value(entries, &(&1.method == method and Enum.join(&1.spec_lines, "\n")))
  end

  defp type_method_completions(_namespace, _ast), do: []

  # -- Annotation completions --

  defp annotation_completions do
    # The annotations that the compiler accepts (spec section 4.2)
    annotations = [
      {"@description", "Add a description to a field or tool"},
      {"@min", "Minimum value constraint"},
      {"@max", "Maximum value constraint"},
      {"@one_of", "Allowed values constraint"},
      {"@primary", "Mark field as primary key"},
      {"@unique", "Mark field as unique"},
      {"@default", "Default value for field"}
    ]

    Enum.map(annotations, fn {label, detail} ->
      %CompletionItem{
        label: label,
        detail: detail,
        kind: CompletionItemKind.property()
      }
    end)
  end

  # -- Snippet completions for common patterns --

  defp snippet_completions(_prefix) do
    [
      %CompletionItem{
        label: "handler http",
        detail: "HTTP handler template",
        kind: CompletionItemKind.snippet(),
        insert_text: "handler http ${1|GET,POST,PUT,PATCH,DELETE|} \"${2:/path}\" (${3:req}) -> {\n  $0\n}"
      },
      %CompletionItem{
        label: "on phase",
        detail: "Phase handler template",
        kind: CompletionItemKind.snippet(),
        insert_text: "on phase(Phase.${1:Name}) -> {\n  $0\n}"
      },
      %CompletionItem{
        label: "on start",
        detail: "Start handler template",
        kind: CompletionItemKind.snippet(),
        insert_text: "on start(${1:param}: ${2:String}) -> {\n  $0\n}"
      }
    ]
  end

  # -- Context detection --

  defp context_at(source, line_0, char_0) do
    lines = String.split(source, "\n")

    case Enum.at(lines, line_0) do
      nil ->
        :general

      line_text ->
        before = String.slice(line_text, 0, max(char_0, 0))
        trimmed = String.trim_trailing(before)

        cond do
          String.ends_with?(trimmed, ".") -> :dot_access
          Regex.match?(~r/:\s*$/, trimmed) -> :type_position
          Regex.match?(~r/->\s*$/, trimmed) -> :type_position
          true -> :general
        end
    end
  end

  defp namespace_before_dot(source, line_0, char_0) do
    lines = String.split(source, "\n")

    case Enum.at(lines, line_0) do
      nil ->
        ""

      line_text ->
        before = String.slice(line_text, 0, max(char_0, 0))

        case Regex.run(~r/\b(store\.)?(\w+)\.\s*$/, before) do
          [_, "store.", _table] -> "store.<table>"
          [_, "", namespace] -> namespace
          _ -> ""
        end
    end
  end

  # Whether the word that is being written comes after a dot, as in `state.co`
  defp after_dot?(source, line_0, char_0) do
    line_text = source |> String.split("\n") |> Enum.at(line_0, "")
    String.slice(line_text, 0, max(char_0, 0)) =~ ~r/\.\w*$/
  end

  defp prefix_at(source, line_0, char_0) do
    lines = String.split(source, "\n")

    case Enum.at(lines, line_0) do
      nil ->
        ""

      line_text ->
        before = String.slice(line_text, 0, max(char_0 + 1, 0))

        case Regex.run(~r/([@&]?[\w]*)$/, before) do
          [_, prefix] -> prefix
          _ -> ""
        end
    end
  end

  defp matches_prefix?(_label, ""), do: true

  defp matches_prefix?(label, prefix) do
    String.starts_with?(String.downcase(label), String.downcase(prefix))
  end

  defp item_kind("keyword"), do: CompletionItemKind.keyword()
  defp item_kind("constant"), do: CompletionItemKind.constant()
  defp item_kind(_), do: CompletionItemKind.text()

  defp format_type(nil), do: "?"
  defp format_type(%{__struct__: Skein.AST.TypeRef, name: name, params: []}), do: name

  defp format_type(%{__struct__: Skein.AST.TypeRef, name: name, params: params}) do
    inner = Enum.map_join(params, ", ", &format_type/1)
    "#{name}[#{inner}]"
  end

  defp format_type(name) when is_binary(name), do: name
  defp format_type(_), do: "?"
end
