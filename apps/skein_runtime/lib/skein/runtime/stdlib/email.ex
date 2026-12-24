defmodule Skein.Runtime.Stdlib.Email do
  @moduledoc """
  Standard library functions for the Skein `Email` type.

  An `Email` is the text that somebody wrote. `parse` takes the same texts as JSON that is
  read into an `Email`, and changes nothing in them.
  """

  alias Skein.CodeGen.TextFormat

  @doc "Reads an email address from a text: `{:ok, email}` or `{:error, message}`."
  @spec parse(binary()) :: {:ok, binary()} | {:error, binary()}
  def parse(text) when is_binary(text) do
    if TextFormat.valid?(text, "email"),
      do: {:ok, text},
      else: {:error, "invalid email address: #{text}"}
  end

  @doc "The text of an email address."
  @spec to_string(binary()) :: binary()
  def to_string(email) when is_binary(email), do: email
end
