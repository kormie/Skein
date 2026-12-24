defmodule Skein.Analyzer.Purity do
  @moduledoc """
  The checks of `test` bodies and of the `implement` blocks in a scenario.

  - E0029: they have no effects, not even in a function that they call.
  - E0038 and E0020: an `implement` block has the parameters and the return type
    that its capability asks for, and a body of that type.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Capabilities
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.Error

  # ------------------------------------------------------------------
  # Pass 2g: `test` bodies and stand-ins have no effects (E0029)
  # ------------------------------------------------------------------

  @doc """
  Pass 2g: check that `test` bodies and scenario `implement` provider blocks
  are pure (E0029), following effects transitively through local fns.
  """
  @spec check_pure_contexts([struct()], map()) :: [Error.t()]
  def check_pure_contexts(declarations, env) do
    fns =
      declarations
      |> Enum.filter(&match?(%AST.Fn{}, &1))
      |> Map.new(fn %AST.Fn{name: name, body: body} -> {name, body} end)

    test_errors =
      declarations
      |> Enum.filter(&match?(%AST.Test{}, &1))
      |> Enum.flat_map(fn %AST.Test{body: body} ->
        body
        |> collect_effect_sites(fns, MapSet.new())
        |> Enum.map(&effect_in_test_error(&1, env))
      end)

    provider_errors =
      declarations
      |> Enum.filter(&match?(%AST.Scenario{}, &1))
      |> Enum.flat_map(fn %AST.Scenario{capabilities: caps} ->
        caps
        |> List.wrap()
        |> Enum.flat_map(&collect_implement_bodies/1)
        |> Enum.flat_map(fn body ->
          body
          |> collect_effect_sites(fns, MapSet.new())
          |> Enum.map(&effect_in_provider_error(&1, env))
        end)
      end)

    test_errors ++ provider_errors
  end

  # The `implement` blocks of a capability and of all capabilities inside it.
  defp collect_implement_bodies(%AST.Capability{implement: implement, nested: nested}) do
    own = if implement, do: [implement.body], else: []
    own ++ Enum.flat_map(nested || [], &collect_implement_bodies/1)
  end

  defp collect_implement_bodies(_), do: []

  # The effects that a piece of code has, itself or through the fns of the module that
  # it uses. `via` is the chain of those fns, [] for a direct effect, and `meta` is the
  # place in the piece itself. `visited` stops at a fn that calls itself. `trace` needs
  # no capability, so it is allowed.
  defp collect_effect_sites(node, fns, visited) do
    node
    |> Effects.reached()
    |> Enum.flat_map(fn
      {:effect, %{capability: nil}} -> []
      {:effect, %{name: name, meta: meta}} -> [{name, meta, []}]
      {:local_fn, name, meta} -> callee_effect_sites(name, meta, fns, visited)
    end)
  end

  defp callee_effect_sites(fname, meta, fns, visited) do
    case Map.get(fns, fname) do
      nil ->
        []

      body ->
        if MapSet.member?(visited, fname) do
          []
        else
          body
          |> collect_effect_sites(fns, MapSet.put(visited, fname))
          |> Enum.map(fn {label, _inner_meta, via} -> {label, meta, [fname | via]} end)
        end
    end
  end

  defp effect_in_test_error({label, meta, via}, env) do
    %Error{
      code: "E0029",
      severity: :error,
      message:
        "Effect '#{label}' is not allowed in a 'test'; 'test' is for pure unit tests — use a 'scenario'" <>
          Effects.via(via),
      location: Analyzer.location_from_meta(meta, env.file),
      context: nil,
      fix_hint:
        "Move this effectful check into a 'scenario', where effects are declared " <>
          "and controlled — assertions go inside its expect block",
      fix_code: "scenario \"...\" { expect { ... } }",
      fix_changes: :code
    }
  end

  defp effect_in_provider_error({label, meta, via}, env) do
    %Error{
      code: "E0029",
      severity: :error,
      message:
        "Effect '#{label}' is not allowed in an 'implement' provider block; providers must be pure" <>
          Effects.via(via),
      location: Analyzer.location_from_meta(meta, env.file),
      context: nil,
      fix_hint: "Return a value directly; a provider replaces an effect and cannot perform one",
      fix_code: nil
    }
  end

  # ------------------------------------------------------------------
  # Pass 2h: Scenario provider contracts
  #
  # The runtime calls a stand-in itself, so its capability decides what it takes and
  # gives. Only the capabilities in this table ever ask for one, and an `implement`
  # block under another would never run.
  # ------------------------------------------------------------------

  @provider_contracts Skein.EffectABI.provider_contracts()

  @doc """
  Pass 2h: checks the signature (E0038) and the body (E0020) of every `implement` block
  in a scenario.
  """
  @spec check_provider_contracts([struct()], map()) :: [Error.t()]
  def check_provider_contracts(declarations, env) do
    declarations
    |> Enum.filter(&match?(%AST.Scenario{}, &1))
    |> Enum.flat_map(fn %AST.Scenario{capabilities: caps} ->
      caps |> List.wrap() |> Enum.flat_map(&check_envelope_providers(&1, env))
    end)
  end

  defp check_envelope_providers(
         %AST.Capability{kind: kind, implement: implement, nested: nested},
         env
       ) do
    own = if implement, do: check_provider(kind, implement, env), else: []
    own ++ Enum.flat_map(nested || [], &check_envelope_providers(&1, env))
  end

  defp check_envelope_providers(_, _env), do: []

  defp check_provider(kind, %AST.CapabilityImplement{} = implement, env) do
    case Map.get(@provider_contracts, kind) do
      nil ->
        # A capability that does not exist at all has been reported (E0044)
        if Capabilities.known_kind?(kind),
          do: [unsupported_provider_error(kind, implement, env)],
          else: []

      contract ->
        provider_signature_errors(kind, contract, implement, env) ++
          provider_body_errors(implement, env)
    end
  end

  defp provider_signature_errors(kind, contract, %AST.CapabilityImplement{} = implement, env) do
    declared_params =
      Enum.map(implement.params, fn %AST.Field{type: type} ->
        Analyzer.resolve_type(type, env.types)
      end)

    declared_return = Analyzer.resolve_type(implement.return_type, env.types)

    contract_params = Enum.map(contract.params, &Analyzer.normalize_enum_refs(&1, env))
    contract_return = Analyzer.normalize_enum_refs(contract.return, env)

    if length(declared_params) == length(contract_params) and
         Enum.all?(
           Enum.zip([declared_return | declared_params], [contract_return | contract_params]),
           fn {declared, contract} -> Analyzer.same_type?(declared, contract) end
         ) do
      []
    else
      [
        %Error{
          code: "E0038",
          severity: :error,
          message:
            "Provider for capability '#{kind}' must be '#{contract.signature}', got 'implement(#{format_provider_params(implement.params, env)}) -> #{Analyzer.format_type(declared_return)}'",
          location: Analyzer.location_from_meta(implement.meta, env.file),
          context: "the runtime invokes the provider with exactly this contract",
          fix_hint: "Match the provider contract for '#{kind}' exactly",
          fix_code: contract.signature,
          fix_changes: :code
        }
      ]
    end
  end

  defp unsupported_provider_error(kind, %AST.CapabilityImplement{meta: meta}, env) do
    supported = @provider_contracts |> Map.keys() |> Enum.sort() |> Enum.join(", ")

    %Error{
      code: "E0038",
      severity: :error,
      message: "Capability '#{kind}' does not support an 'implement' provider",
      location: Analyzer.location_from_meta(meta, env.file),
      context: "no runtime resolution point exists for '#{kind}', so this provider would be dead",
      fix_hint:
        "Providers exist for: #{supported}. Other effects are controlled by replay or the test-runner default policy",
      fix_code: nil
    }
  end

  # The body of a stand-in is checked like that of a fn: its parameters are in scope,
  # and it must have the declared return type.
  defp provider_body_errors(
         %AST.CapabilityImplement{params: params, return_type: ret, body: body, meta: meta},
         env
       ) do
    declared_return = Analyzer.resolve_type(ret, env.types)

    vars =
      Map.new(params, fn %AST.Field{name: name, type: type} ->
        {name, Analyzer.resolve_type(type, env.types)}
      end)

    body_env = %{env | variables: vars, current_fn_return_type: declared_return}
    {actual_return, errors} = Analyzer.infer_type(body, body_env)

    return_errors =
      if Analyzer.types_compatible?(actual_return, declared_return) do
        Analyzer.boundary_type_errors(actual_return, declared_return, meta, env)
      else
        [
          %Error{
            code: "E0020",
            severity: :error,
            message:
              "Provider return type mismatch: expected #{Analyzer.format_type(declared_return)}, got #{Analyzer.format_type(actual_return)}",
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint: "Make the provider body produce #{Analyzer.format_type(declared_return)}",
            fix_code: nil
          }
        ]
      end

    errors ++ return_errors
  end

  defp format_provider_params(params, env) do
    params
    |> Enum.map(fn %AST.Field{name: name, type: type} ->
      "#{name}: #{Analyzer.format_type(Analyzer.resolve_type(type, env.types))}"
    end)
    |> Enum.join(", ")
  end
end
