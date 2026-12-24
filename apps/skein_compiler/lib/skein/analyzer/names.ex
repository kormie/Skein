defmodule Skein.Analyzer.Names do
  @moduledoc """
  Names that the compiled program has no place for.

  - E0011: two parameters, two values in one pattern, or two values in `given` with
    one name. (Duplicate declarations are found by `Skein.Analyzer`.)
  - E0054: a function with a name that belongs to the compiler. Names that start with
    `__` are reserved as a whole, so a function that the compiler starts to generate
    later cannot break a program.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error

  @doc "Finds one name for two values, anywhere in these declarations."
  @spec check_duplicates([struct()], map()) :: [Error.t()]
  def check_duplicates(declarations, env) do
    for declaration <- declarations,
        node <- AST.walk(declaration),
        {names, message, hint} <- named_together(node),
        {name, meta} <- names -- Enum.uniq_by(names, &elem(&1, 0)) do
      %Error{
        code: "E0011",
        severity: :error,
        message: "Duplicate definition: " <> message.(name),
        location: Analyzer.location_from_meta(meta, env.file),
        fix_hint: hint
      }
    end
  end

  # The names that a node gives to values at the same moment.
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

  defp named_together(_node), do: []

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
