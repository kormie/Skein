defmodule Skein.Runtime.Dynamic do
  @moduledoc """
  Reading a field of a value whose type the compiler does not know.

  A record has atom keys, and data that came in as JSON has string keys. The
  compiler reads a declared record directly. For anything else, such as the body
  of a response, `value.id` compiles to `field(value, :id)`, which finds the
  field whichever way it is stored.
  """

  defmodule FieldError do
    @moduledoc "Raised when a value does not have the field that a program reads."
    defexception [:message]
  end

  # A body can have any number of keys. Enough to spot a wrong name.
  @names_shown 20

  @doc "Returns the field `name` of `value`, or raises `FieldError`."
  @spec field(term(), atom()) :: term()
  def field(%{} = value, name) when is_atom(name) do
    with :error <- Map.fetch(value, name),
         :error <- Map.fetch(value, Atom.to_string(name)) do
      raise FieldError, "There is no field '#{name}' in this value. #{present(value)}"
    else
      {:ok, found} -> found
    end
  end

  def field(value, name) when is_atom(name) do
    raise FieldError, "Cannot read the field '#{name}': the value is #{describe(value)}."
  end

  defp present(value) do
    names =
      value |> Map.keys() |> List.delete(:__struct__) |> Enum.map(&key_text/1) |> Enum.sort()

    case Enum.split(names, @names_shown) do
      {[], []} -> "It has no fields."
      {shown, []} -> "Its fields are: #{Enum.join(shown, ", ")}."
      {shown, rest} -> "Its fields are: #{Enum.join(shown, ", ")}, and #{length(rest)} more."
    end
  end

  defp key_text(key) when is_atom(key) or is_binary(key), do: to_string(key)
  defp key_text(key), do: inspect(key)

  defp describe(value) when is_binary(value), do: "text, not an object"
  defp describe(value) when is_number(value), do: "a number, not an object"
  defp describe(value) when is_boolean(value), do: "true or false, not an object"
  defp describe(value) when is_list(value), do: "a list, not an object"
  defp describe(nil), do: "null"
  defp describe(:none), do: "None"
  defp describe({:some, _}), do: "an Option. Match on Some(value) first"

  defp describe({tag, _}) when tag in [:ok, :error],
    do: "a Result. Match on it, or use '!' or '?'"

  defp describe(_value), do: "not an object"
end
