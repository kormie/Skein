defmodule Skein.Analyzer.Names do
  @moduledoc """
  Names that the compiled program has no place for.

  - E0011: one name for two things where there is room for one, such as two
    parameters, two fields of a type or two handlers for one phase. One of them would
    be lost without a word. (Duplicate declarations are found by `Skein.Analyzer`.)
  - E0057: a handler that nothing can start, because its cron expression is wrong or no
    request has its route as a path.
  - E0054: a function with a name that belongs to the compiler. Names that start with
    `__` are reserved as a whole, so a function that the compiler starts to generate
    later cannot break a program.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Capabilities
  alias Skein.AST
  alias Skein.Error

  @doc "Finds one name for two things, anywhere in these declarations."
  @spec check_duplicates([struct()], map()) :: [Error.t()]
  def check_duplicates(declarations, env) do
    for declaration <- declarations,
        node <- AST.walk(declaration),
        {names, message, hint} <- named_together(node),
        {name, meta} <- names -- Enum.uniq_by(names, &elem(&1, 0)) do
      duplicate_error(message.(name), hint, meta, env)
    end
  end

  @doc """
  Finds HTTP handlers that never run, because one above them answers all their
  requests.

  The first handler that fits a request answers it. So `/users/:name` never runs
  below `/users/:id`, and neither does `/users/me`.
  """
  @spec check_routes([struct()], map()) :: [Error.t()]
  def check_routes(declarations, env) do
    handlers = for %AST.Handler{source: "http"} = handler <- declarations, do: handler

    for {handler, index} <- Enum.with_index(handlers),
        first = Enum.find(Enum.take(handlers, index), &answers_all?(&1, handler)) do
      hint =
        if answers_all?(handler, first),
          do: "Delete one of the two handlers, or give it another path",
          else: "Move this handler above the one on line #{first.meta.line}"

      duplicate_error(
        "'#{request(handler)}' never runs, because '#{request(first)}' on line " <>
          "#{first.meta.line} answers its requests",
        hint,
        handler.meta,
        env
      )
    end
  end

  @doc "The requests of an HTTP handler, as an error shows them."
  @spec request(AST.Handler.t()) :: String.t()
  def request(%AST.Handler{method: method, route: route}),
    do: "#{String.upcase(method)} #{route}"

  @doc "Does `one` answer every request that `other` can answer?"
  @spec answers_all?(AST.Handler.t(), AST.Handler.t()) :: boolean()
  def answers_all?(%AST.Handler{} = one, %AST.Handler{} = other) do
    one_path = route_segments(one.route)
    other_path = route_segments(other.route)

    one.method == other.method and length(one_path) == length(other_path) and
      Enum.all?(Enum.zip(one_path, other_path), fn
        {":" <> _parameter, _any} -> true
        {segment, other_segment} -> segment == other_segment
      end)
  end

  # As `Skein.Runtime.Handler` splits a path: slashes at the ends do not count
  defp route_segments(route), do: String.split(route, "/", trim: true)

  @doc "Finds handlers with a cron expression or a route that the runtime can never match."
  @spec check_triggers([struct()], map()) :: [Error.t()]
  def check_triggers(declarations, env) do
    for %AST.Handler{} = handler <- declarations,
        {message, hint, fix_code} <- [never_matches(handler)] do
      %Error{
        code: "E0057",
        severity: :error,
        message: message,
        location: Analyzer.location_from_meta(handler.meta, env.file),
        fix_hint: hint,
        fix_code: fix_code,
        fix_changes: if(fix_code, do: :code)
      }
    end
  end

  defp never_matches(%AST.Handler{source: "schedule", route: cron}) do
    with {:error, reason} <- Skein.Cron.compile(cron) do
      {"#{reason}. This handler would never run",
       "Write five fields: minute, hour, day of the month, month and weekday, " <>
         "such as \"30 9 * * 1-5\" for 9:30 from Monday to Friday", nil}
    end
  end

  defp never_matches(%AST.Handler{source: "http", route: route}) do
    if encode_for_path(route) != route do
      [before_query | _] = String.split(route, ["?", "#"])
      path = before_query |> String.trim() |> encode_for_path()
      path = Capabilities.quoted(if path == "", do: "/", else: path)

      {"The path of a request has no white space, control characters, '?' or '#' in it, " <>
         "so the route #{inspect(route)} is wrong",
       "Write the path alone, as it is in a request: #{path}", path}
    end
  end

  # A queue or a topic can have any name
  defp never_matches(_handler), do: nil

  # White space and control characters cannot be in the first line of a request, and '?'
  # and '#' end the path in it. The server takes every other character.
  defp encode_for_path(text) do
    Regex.replace(~r/[\x00-\x20\x7F?#]/, text, &URI.encode(&1, fn _character -> false end))
  end

  defp duplicate_error(message, hint, meta, env) do
    %Error{
      code: "E0011",
      severity: :error,
      message: "Duplicate definition: " <> message,
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: hint
    }
  end

  # The names in a node that have to differ, each with its place.
  defp named_together(%struct{params: params})
       when struct in [AST.Fn, AST.AgentHandler, AST.CapabilityImplement] do
    [
      {for(%AST.Field{name: name, meta: meta} <- params, do: {name, meta}),
       &"parameter '#{&1}' is already defined", "Rename one of the two parameters, or remove it"}
    ]
  end

  defp named_together(%AST.MatchArm{pattern: pattern}) do
    [
      {for(
         %AST.Identifier{name: <<first, _::binary>> = name, meta: meta} <- AST.walk(pattern),
         # A capital letter starts the name of a variant
         first not in ?A..?Z,
         do: {name, meta}
       ), &"'#{&1}' is already the name of a value in this pattern",
       "Use another name, or '_' for a value that you do not need. To ask if two values " <>
         "are equal, name both and add a guard: 'if a == b'"}
    ]
  end

  defp named_together(%AST.Scenario{given_vars: given}) do
    [
      {for({name, %{meta: meta}} <- given, do: {name, meta}),
       &"'#{&1}' is already defined in 'given'", "Rename one of the two values, or remove it"}
    ]
  end

  defp named_together(%AST.TypeDecl{name: type, fields: fields}),
    do: [declared_fields(fields, "type '#{type}'")]

  defp named_together(%AST.ToolDecl{name: tool, input: input, output: output}) do
    [
      declared_fields(input, "the input of tool '#{tool}'"),
      declared_fields(output, "the output of tool '#{tool}'")
    ]
  end

  defp named_together(%AST.Agent{name: agent, state: state, handlers: handlers}) do
    [
      declared_fields(state, "the state of agent '#{agent}'"),
      {for(%AST.AgentHandler{meta: meta} = handler <- handlers, do: {event(handler), meta}),
       &"'#{&1}' is already defined in agent '#{agent}'",
       "Put both in one handler, or delete one of them"}
    ]
  end

  defp named_together(%AST.Field{name: field, annotations: annotations}) do
    [
      {for(%AST.Annotation{name: name, meta: meta} <- annotations, do: {"@" <> name, meta}),
       &"'#{&1}' is already given for field '#{field}'", "Keep one of the two"}
    ]
  end

  defp named_together(%AST.Handler{source: "http", route: route, meta: meta}) do
    [
      {for(":" <> _ = parameter <- route_segments(route), do: {parameter, meta}),
       &"parameter '#{&1}' is already defined in route '#{route}'",
       "Give each parameter of the route its own name"}
    ]
  end

  defp named_together(%AST.RecordLit{type_name: type, fields: fields}),
    do: [given_fields(fields, &"field '#{&1}' is already given in this '#{type}'")]

  defp named_together(%AST.Emit{event_name: event, fields: fields}),
    do: [given_fields(fields, &"field '#{&1}' is already given in event '#{event}'")]

  defp named_together(%AST.MapLit{entries: entries}),
    do: [given_fields(entries, &"key '#{&1}' is already given in this map")]

  defp named_together(_node), do: []

  defp declared_fields(fields, owner) do
    {for(%AST.Field{name: name, meta: meta} <- fields, do: {name, meta}),
     &"field '#{&1}' is already defined in #{owner}",
     "Rename one of the two fields, or remove it"}
  end

  defp given_fields(fields, message),
    do: {for({name, value} <- fields, do: {name, value.meta}), message, "Keep one of the two"}

  defp event(%AST.AgentHandler{kind: :start}), do: "on start"
  defp event(%AST.AgentHandler{kind: :phase, phase: phase}), do: "on phase(Phase.#{phase})"

  @doc """
  Finds functions with a name that is taken. `in_agent?` is true for the functions
  of an agent and for those that an agent gets from its module.
  """
  @spec check_reserved([struct()], boolean(), map()) :: [Error.t()]
  def check_reserved(declarations, in_agent?, env) do
    for %AST.Fn{name: name, meta: meta} <- declarations,
        reason = reserved(name, in_agent?) do
      %Error{
        code: "E0054",
        severity: :error,
        message: "A function cannot have the name '#{name}': #{reason}",
        location: Analyzer.location_from_meta(meta, env.file),
        fix_hint: "Choose another name" <> suggestion(name)
      }
    end
  end

  defp reserved("__" <> _rest, _in_agent?), do: "names that start with '__' are for the compiler"
  defp reserved("module_info", _in_agent?), do: "every compiled module already has one"
  defp reserved("start_link", true), do: "every agent already has one"
  defp reserved(_name, _in_agent?), do: nil

  defp suggestion("__" <> _rest = name) do
    case String.trim(name, "_") do
      <<first, _::binary>> = free when first in ?a..?z -> ", such as '#{free}'"
      _ -> ""
    end
  end

  defp suggestion(_name), do: ""
end
