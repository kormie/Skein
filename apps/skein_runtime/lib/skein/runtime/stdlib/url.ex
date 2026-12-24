defmodule Skein.Runtime.Stdlib.Url do
  @moduledoc """
  Standard library functions for the Skein `Url` type.

  A `Url` is the text that somebody wrote. `parse` takes the same texts as JSON that is read
  into a `Url`: a URL with its scheme, such as `https://example.com`. It changes nothing in
  them.
  """

  alias Skein.CodeGen.TextFormat

  @doc "Reads a URL from a text: `{:ok, url}` or `{:error, message}`."
  @spec parse(binary()) :: {:ok, binary()} | {:error, binary()}
  def parse(text) when is_binary(text) do
    if TextFormat.valid?(text, "uri"), do: {:ok, text}, else: {:error, "invalid URL: #{text}"}
  end

  @doc "The text of a URL."
  @spec to_string(binary()) :: binary()
  def to_string(url) when is_binary(url), do: url
end
