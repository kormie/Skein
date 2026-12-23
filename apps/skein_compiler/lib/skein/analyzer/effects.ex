defmodule Skein.Analyzer.Effects do
  @moduledoc """
  Finds what a piece of a program does: the effects it calls and the local
  functions it uses.

  The capability check, the unused-capability warning, the purity check and the
  scenario envelope check all ask here, so they cannot disagree about where an
  effect may hide. What each of them does with the answer is its own business.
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

  defp reached_inside(node), do: node |> AST.children() |> Enum.flat_map(&reached/1)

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
end
