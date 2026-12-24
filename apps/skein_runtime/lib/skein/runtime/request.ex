defmodule Skein.Runtime.Request do
  @moduledoc """
  Runs `req.json[T]` of a Skein program: reads the body of a request, or of a message, as
  JSON and checks it against the schema of `T`.
  """

  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.ValidationError

  @doc """
  Returns the body as a value of the type that `schema` describes, or
  `{:error, %Skein.Runtime.ValidationError{}}`.

  A message that a Skein program published can have a value as its body, and not JSON text.
  It is checked in the same way.
  """
  @spec json(term(), map()) ::
          {:ok, term()} | {:error, Skein.Runtime.ValidationError.t() | String.t()}
  def json(req, schema) when is_map_key(req, :body) or is_map_key(req, "body") do
    case body(req) do
      text when is_binary(text) -> decode_text(text, schema)
      value -> value |> JsonSchema.conform(schema) |> result()
    end
  end

  # A request always has a body, so this is a message
  def json(_message, _schema) do
    {:error,
     ValidationError.new([
       "the message has no field 'body', which msg.json reads. Publish { body: ... }, or use msg"
     ])}
  end

  # A request has atom keys, a message that a program published has strings.
  defp body(%{body: body}), do: body
  defp body(%{"body" => body}), do: body

  defp decode_text(text, schema) do
    case Jason.decode(text) do
      {:ok, parsed} ->
        if is_map(parsed) or not object?(schema),
          do: parsed |> JsonSchema.decode(schema) |> result(),
          else: {:error, ValidationError.new(["request body must be a JSON object"])}

      {:error, _decode_error} ->
        {:error, ValidationError.new(["request body is not valid JSON"])}
    end
  end

  # An enum with data is an object too. `T` may also be a list or a plain enum.
  defp object?(schema), do: schema["type"] == "object" or is_map_key(schema, "oneOf")

  defp result({:ok, decoded}), do: {:ok, decoded}
  defp result({:error, violations}), do: {:error, ValidationError.new(violations)}
end
