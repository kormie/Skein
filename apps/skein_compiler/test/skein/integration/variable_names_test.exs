defmodule Skein.Integration.VariableNamesTest do
  @moduledoc """
  The compiled program keeps the variables apart that the source keeps apart.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  # Two names of any form that the grammar allows for a variable. The second is often
  # the first with a small change, and is made different if they are the same.
  defp two_names do
    name =
      gen all(
            underscores <- member_of(["", "_", "__"]),
            first <- member_of(["a", "b"]),
            rest <- string([?a..?b, ?A..?B, ?_, ?1], max_length: 3)
          ) do
        underscores <> first <> rest
      end

    gen all(
          one <- name,
          other <-
            one_of([
              name,
              constant("_" <> one),
              constant(one <> "_"),
              constant(String.trim_leading(one, "_")),
              constant(String.downcase(one)),
              constant(String.replace(one, "_", ""))
            ])
        ) do
      {one, if(one == other, do: other <> "_", else: other)}
    end
  end

  property "two names are two values, however alike they are" do
    check all({one, other} <- two_names()) do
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

    assert {:module, module} = Compiler.compile_string(String.replace(source, "Alike", name)),
           source

    module
  end
end
