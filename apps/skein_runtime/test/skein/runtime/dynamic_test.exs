defmodule Skein.Runtime.DynamicTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Runtime.Dynamic

  defp message(fun), do: assert_raise(Dynamic.FieldError, fun).message

  property "a field is found whichever way its key is stored" do
    check all(
            name <- member_of(~w(id status amount body)a),
            value <- term(),
            as_text? <- boolean()
          ) do
      key = if as_text?, do: Atom.to_string(name), else: name
      assert Dynamic.field(%{key => value}, name) == value
    end
  end

  test "a field that holds null or false is there" do
    assert Dynamic.field(%{"id" => nil}, :id) == nil
    assert Dynamic.field(%{"ok" => false}, :ok) == false
  end

  test "a missing field is named, with the fields that are there" do
    assert message(fn -> Dynamic.field(%{"stauts" => 1, amount: 2}, :status) end) ==
             "There is no field 'status' in this value. Its fields are: amount, stauts."

    assert message(fn -> Dynamic.field(%{}, :id) end) ==
             "There is no field 'id' in this value. It has no fields."
  end

  test "a value with very many fields does not list them all" do
    big = Map.new(1..500, &{"key#{&1}", &1})
    assert message(fn -> Dynamic.field(big, :id) end) =~ ", and 480 more."
  end

  test "a value that has no fields says what it is" do
    for {value, described} <- [
          {"<html>", "text, not an object"},
          {4, "a number, not an object"},
          {true, "true or false, not an object"},
          {[%{"id" => 1}], "a list, not an object"},
          {nil, "null"},
          {:none, "None"},
          {{:some, %{id: 1}}, "an Option. Match on Some(value) first"},
          {{:ok, %{id: 1}}, "a Result. Match on it, or use '!' or '?'"},
          {:active, "not an object"}
        ] do
      assert message(fn -> Dynamic.field(value, :id) end) ==
               "Cannot read the field 'id': the value is #{described}."
    end
  end
end
