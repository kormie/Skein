defmodule Skein.CodeGen.TextFormat do
  @moduledoc """
  Which text is a `Uuid`, `Instant`, `Duration`, `Email` or `Url` in JSON, by the name
  that the format has in a JSON Schema (`Skein.CodeGen.SchemaGen`).

  The compiler asks this about the value of a `@default`, and the runtime about a value
  from outside. So a default is always one that the program would accept.
  """

  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/

  @doc "Whether `text` has this format. Any text has a format that Skein does not use."
  @spec valid?(String.t(), String.t()) :: boolean()
  def valid?(text, "uuid"), do: text =~ @uuid
  def valid?(text, "date-time"), do: match?({:ok, _, _}, DateTime.from_iso8601(text))
  def valid?(text, "duration"), do: duration_seconds(text) != :error
  def valid?(text, "email"), do: text =~ ~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
  def valid?(text, "uri"), do: match?({:ok, %URI{scheme: "" <> _}}, URI.new(text))
  def valid?(_text, _other), do: true

  @doc """
  The number of seconds in an ISO 8601 duration such as `"PT30S"`.

  Months and years have no fixed length, so they are not a Duration. Neither is a
  fraction of a second.
  """
  @spec duration_seconds(String.t()) :: {:ok, integer()} | :error
  def duration_seconds(text) do
    case Duration.from_iso8601(text) do
      {:ok, %Duration{year: 0, month: 0, microsecond: {0, _}} = duration} ->
        days = duration.week * 7 + duration.day
        {:ok, ((days * 24 + duration.hour) * 60 + duration.minute) * 60 + duration.second}

      _ ->
        :error
    end
  end
end
