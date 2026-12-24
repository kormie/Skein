defmodule Skein.Snapshots.EffectAbiSnapshotTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Compares the list of effects with the snapshot `conformance/snapshots/effect_abi.json`,
  so that a change to it is made on purpose: the signature of every effect and store
  method, the signatures of `implement` blocks, and the error enums.

  Two other tests compare the same list with something else: `effect_abi_test.exs` with
  the signatures in spec §6, and `effect_abi_matrix_test.exs` in the runtime with what
  the runtime returns.

  To write a new snapshot, run this with SNAPSHOT_REGEN=1 and read the diff.
  """

  alias Skein.EffectABI

  @snapshot Path.expand("../../../../../conformance/snapshots/effect_abi.json", __DIR__)

  defp current do
    %{
      "entries" =>
        Enum.map(EffectABI.entries(), fn e ->
          %{
            "ns" => e.ns,
            "method" => e.method,
            "capability" => e.capability,
            "scoped" => e.scoped && Atom.to_string(e.scoped),
            "params" =>
              Enum.map(e.params, fn p ->
                %{"name" => p.name, "type" => inspect(p.type), "optional" => p.optional}
              end),
            "named_args" => e.named_args,
            "return" => inspect(e.return),
            "dispatch" => Atom.to_string(e.dispatch),
            "spec_lines" => e.spec_lines
          }
        end),
      "store_entries" =>
        Enum.map(EffectABI.store_entries(), fn e ->
          %{"method" => e.method, "return" => inspect(e.return), "spec_lines" => e.spec_lines}
        end),
      "provider_contracts" =>
        Map.new(EffectABI.provider_contracts(), fn {kind, contract} ->
          {kind, %{"signature" => contract.signature}}
        end),
      "error_enums" =>
        Map.new(EffectABI.error_enums(), fn {enum, variants} ->
          {enum,
           Enum.map(variants, fn v ->
             %{
               "name" => v.name,
               "fields" =>
                 Enum.map(v.fields, fn {field, type} ->
                   %{"name" => field, "type" => inspect(type)}
                 end)
             }
           end)}
        end)
    }
  end

  test "the list of effects matches the snapshot" do
    current = current() |> Jason.encode!() |> Jason.decode!()
    saved = @snapshot |> File.read!() |> Jason.decode!() |> Map.delete("comment")

    if System.get_env("SNAPSHOT_REGEN") == "1" do
      comment = @snapshot |> File.read!() |> Jason.decode!() |> Map.get("comment")

      File.write!(
        @snapshot,
        Jason.encode!(Map.put(current(), "comment", comment), pretty: true) <> "\n"
      )

      flunk("wrote #{@snapshot}. Read the diff before you commit it")
    else
      assert current == saved,
             "the list of effects differs from conformance/snapshots/effect_abi.json. " <>
               "If you meant the change, run this test with SNAPSHOT_REGEN=1, read the " <>
               "diff and commit the snapshot with the change"
    end
  end
end
