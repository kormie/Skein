defmodule Skein.Analyzer.Effects do
  @moduledoc """
  Finds what a piece of a program does: the effects it calls and the local
  functions it uses.

  The capability check, the warnings about unused capabilities and values, the
  purity check and the check of scenarios all ask here, so they cannot disagree
  about where an effect may hide. What each of them does with the answer is its own
  business.
  Reaching every corner of the program is the job of `Skein.AST.children/1`.
  """

  alias Skein.AST

  @effect_namespaces Skein.EffectABI.effect_namespaces()
  @effect_methods Skein.EffectABI.effect_methods()
  @store_methods Skein.EffectABI.store_methods()

  @typedoc """
  A call to an effect.

  - `:name` is the call as written, `"http.get"` or `"store.users.put"`.
  - `:capability` is the kind it needs, or `nil` when it needs none (`trace`).
  - `:table` is set for `store.<table>.<method>` only.
  - `:args` are the arguments in the order the effect receives them, with a
    piped value in first place.
  """
  @type effect :: %{
          name: String.t(),
          namespace: String.t(),
          method: String.t(),
          table: String.t() | nil,
          capability: String.t() | nil,
          args: [AST.expr()],
          meta: AST.meta()
        }

  @typedoc """
  One thing a body reaches: an effect it calls, or a local function it uses. A
  `&name` reference counts, because whoever receives it can call it.
  """
  @type reached :: {:effect, effect()} | {:local_fn, String.t(), AST.meta()}

  @doc """
  Every effect call and local function use in a node, in source order.

  Local functions are named, not followed. A check that needs to know what a
  helper does looks the name up and asks again.
  """
  @spec reached(struct()) :: [reached()]
  # `x |> f(y)` runs `f(x, y)`.
  def reached(%AST.Pipe{left: left, right: %AST.Call{args: args} = call}),
    do: reached(%{call | args: [left | args]})

  def reached(%AST.Call{} = call), do: called(call) ++ reached_inside(call)
  def reached(%AST.FnRef{name: name, meta: meta}), do: [{:local_fn, name, meta}]

  # An annotation describes a schema. Nothing written in it ever runs.
  def reached(%AST.Annotation{}), do: []
  def reached(node), do: reached_inside(node)

  @doc "Every effect call in a node, in source order. Local functions are not followed."
  @spec effects(struct()) :: [effect()]
  def effects(node), do: for({:effect, effect} <- reached(node), do: effect)

  @doc """
  Every effect that a node can cause, in its own code or in the local functions it
  uses, however many calls away. `functions` has the body of each by name. An agent
  that is there too, as `{:agent, name}`, is followed where the code starts or
  resumes it.

  Each effect comes with the calls that lead to it, `[]` when the node calls it
  itself. A function counts once, where it is used first.
  """
  @spec reached_through(struct(), %{(String.t() | {:agent, String.t()}) => struct()}) ::
          [{effect(), [String.t()]}]
  def reached_through(node, functions) do
    {effects, _followed} = follow(node, functions, [], MapSet.new())
    effects
  end

  # `followed` holds bodies and not names: an agent and its module may each have a
  # function of one name.
  defp follow(node, functions, via, followed) do
    node
    |> reached()
    |> Enum.flat_map_reduce(followed, fn
      {:effect, effect}, followed ->
        {inside, followed} = follow_agent(effect, functions, via, followed)
        {[{effect, Enum.reverse(via)} | inside], followed}

      {:local_fn, name, _meta}, followed ->
        body = functions[name]

        if body != nil and body not in followed,
          do: follow(body, functions, [name | via], MapSet.put(followed, body)),
          else: {[], followed}
    end)
  end

  defp follow_agent(effect, functions, via, followed) do
    agent = functions[{:agent, effect.namespace}]

    if agent != nil and agent not in followed do
      functions =
        for %AST.Fn{name: name, body: body} <- agent.fns, into: functions, do: {name, body}

      Enum.flat_map_reduce(
        agent.handlers,
        MapSet.put(followed, agent),
        &follow(&1, functions, [effect.name | via], &2)
      )
    else
      {[], followed}
    end
  end

  @doc """
  How a message names the functions that lead to an effect. Empty for `[]`.
  """
  @spec via([String.t()]) :: String.t()
  def via([]), do: ""
  def via(functions), do: " (reached via #{Enum.join(functions, " -> ")})"

  defp reached_inside(node), do: node |> AST.children() |> Enum.flat_map(&reached/1)

  # An agent runs in a process of its own, so it needs what `process.spawn` needs.
  defp called(%AST.Call{agent: %{name: name, action: action}, args: args, meta: meta}) do
    [
      {:effect,
       %{
         name: "#{name}.#{action}",
         namespace: name,
         method: "#{action}",
         table: nil,
         capability: "process.spawn",
         args: args,
         meta: meta
       }}
    ]
  end

  defp called(%AST.Call{target: %AST.Identifier{name: name}, meta: meta}),
    do: [{:local_fn, name, meta}]

  defp called(%AST.Call{
         target: %AST.FieldAccess{
           subject: %AST.FieldAccess{subject: %AST.Identifier{name: "store"}, field: table},
           field: method
         },
         args: args,
         meta: meta
       })
       when method in @store_methods do
    [
      {:effect,
       %{
         name: "store.#{table}.#{method}",
         namespace: "store",
         method: method,
         table: table,
         capability: "store.table",
         args: args,
         meta: meta
       }}
    ]
  end

  defp called(%AST.Call{
         target: %AST.FieldAccess{subject: %AST.Identifier{name: namespace}, field: method},
         args: args,
         meta: meta
       })
       when is_map_key(@effect_namespaces, namespace) do
    if method in Map.fetch!(@effect_methods, namespace) do
      [
        {:effect,
         %{
           name: "#{namespace}.#{method}",
           namespace: namespace,
           method: method,
           table: nil,
           capability: Map.fetch!(@effect_namespaces, namespace),
           args: args,
           meta: meta
         }}
      ]
    else
      # Not an effect Skein has. Type checking reports the unknown method.
      []
    end
  end

  # A stdlib call, `req.json[T]`, `respond.json(...)`, and so on.
  defp called(%AST.Call{}), do: []

  # ------------------------------------------------------------------
  # Targets
  # ------------------------------------------------------------------

  # capability kind => what its parameter names
  @targets %{
    "http.out" => "host",
    "model" => "model",
    "topic.publish" => "topic",
    "queue.publish" => "queue"
  }

  @doc """
  The word for what a capability of this kind is limited to (`"host"`,
  `"model"`, ...), or `nil` when its calls name no target.
  """
  @spec target_word(String.t() | nil) :: String.t() | nil
  def target_word(capability), do: Map.get(@targets, capability)

  @doc """
  The target of an effect call, when the call itself spells it out.

  - `{:written, target}`: this is the target, whatever happens when the program
    runs.
  - `:no_host`: the URL is an HTTP target that can never have a host.
  - `:unknown`: only the running program knows, or the effect has no target.

  A string with `${...}` in it is a written target only for a URL whose host
  ends before the first `${`: `"https://a.example/${path}"` always goes to
  `a.example`, but `"https://a.example${x}"` goes wherever `x` says.
  """
  @spec written_target(effect()) :: {:written, String.t()} | :no_host | :unknown
  def written_target(%{capability: capability, args: [%AST.StringLit{segments: segments} | _]})
      when is_map_key(@targets, capability) do
    case {capability, segments} do
      {"http.out", segments} -> url_target(segments)
      {_kind, []} -> {:written, ""}
      {_kind, [{:literal, text}]} -> {:written, text}
      {_kind, _interpolated} -> :unknown
    end
  end

  def written_target(_effect), do: :unknown

  defp url_target([]), do: url_host("")
  defp url_target([{:literal, url}]), do: url_host(url)

  defp url_target([{:literal, start} | _interpolated]) do
    # Text after `scheme://host` can still change the host, until a `/`, `?` or
    # `#` ends it. A start that is not even the beginning of `scheme://host`
    # ("api.example/", "/path/") never gets one.
    host_still_open? = start =~ ~r"\A([a-z][a-z0-9+.-]*(:|\z))?(/(/[^/?#]*)?)?\z"i

    if host_still_open?, do: :unknown, else: url_host(start)
  end

  defp url_target(_starts_with_interpolation), do: :unknown

  @doc """
  Whether a target in a call is the one a capability of this kind declares. The
  letters A to Z are the same in upper and lower case in a host, and in nothing
  else. `Skein.Runtime.Capability.same_host?/2` compares the same way.
  """
  @spec same_target?(String.t(), String.t(), String.t()) :: boolean()
  def same_target?("http.out", called, declared),
    do: String.downcase(called, :ascii) == String.downcase(declared, :ascii)

  def same_target?(_capability, called, declared), do: called == declared

  # The same reading of the URL as `Skein.Runtime.Capability.extract_host/1`.
  defp url_host(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> {:written, host}
      _ -> :no_host
    end
  end
end
