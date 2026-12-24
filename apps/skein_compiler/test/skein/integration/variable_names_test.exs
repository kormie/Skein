defmodule Skein.Integration.VariableNamesTest do
  @moduledoc """
  The compiled program keeps the variables apart that the source keeps apart.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  # Every name that the grammar allows for a variable, close to one another.
  defp name do
    gen all(
          name <- string([?a..?c, ?A..?B, ?_, ?1], min_length: 1, max_length: 4),
          name =~ ~r/^[a-z_]/ and name != "_" and String.trim(name, "_") != ""
        ) do
      name
    end
  end

  property "two names are two values, however alike they are" do
    check all(one <- name(), other <- name(), one != other) do
      source = """
      module Alike {
        type Pair { x: Int y: Int }
        enum Two { Of(x: Int, y: Int) }
        fn params(#{one}: Int, #{other}: Int) -> Int { #{one} * 10 + #{other} }
        fn rebound(#{one}: Int) -> Int { let #{other} = 2 #{one} * 10 + #{other} }
        fn matched() -> Int { match Two.Of(1, 2) { Of(#{one}, #{other}) -> #{one} * 10 + #{other} } }
      }
      """

      module = module_for(source)
      assert {module.params(1, 2), module.rebound(1), module.matched()} == {12, 12, 12}
    end
  end

  defp module_for(source) do
    # A module of its own for each run, so that none replaces another
    name = "Alike#{System.unique_integer([:positive])}"
    assert {:module, module} = Compiler.compile_string(String.replace(source, "Alike", name)), source
    module
  end
end
