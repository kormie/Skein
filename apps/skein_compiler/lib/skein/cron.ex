defmodule Skein.Cron do
  @moduledoc """
  Reads the cron expression of a `handler schedule`.

  The compiler and the runtime both use it, so an expression that compiles is one that the
  runtime takes.

  There are five fields: minute, hour, day of the month, month and weekday. Each is a list,
  with commas, of `*`, `n`, `a-b`, `*/n` or `a-b/n`. Weekday 0 and 7 are both Sunday.
  """

  @field_specs [
    {:minute, 0, 59},
    {:hour, 0, 23},
    {:day, 1, 31},
    {:month, 1, 12},
    {:weekday, 0, 7}
  ]

  @doc """
  Splits a cron expression into its five fields.

  ## Examples

      iex> Skein.Cron.parse("*/5 * * * *")
      {:ok, %{minute: "*/5", hour: "*", day: "*", month: "*", weekday: "*"}}

      iex> Skein.Cron.parse("bad")
      {:error, "Invalid cron expression: expected 5 space-separated fields"}
  """
  @spec parse(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse(expression) when is_binary(expression) do
    fields = String.split(expression, " ", trim: true)

    case fields do
      [minute, hour, day, month, weekday] ->
        {:ok,
         %{
           minute: minute,
           hour: hour,
           day: day,
           month: month,
           weekday: weekday
         }}

      _ ->
        {:error, "Invalid cron expression: expected 5 space-separated fields"}
    end
  end

  @doc """
  Reads a cron expression. Each field becomes `:any` for `*`, or the set of its numbers.
  A day of the month that none of the months has, such as `0 0 31 2 *`, is an error too.
  """
  @spec compile(String.t()) :: {:ok, map()} | {:error, String.t()}
  def compile(expression) when is_binary(expression) do
    with {:ok, fields} <- parse(expression) do
      @field_specs
      |> Enum.reduce_while({:ok, %{}}, fn {key, min, max}, {:ok, acc} ->
        case compile_field(Map.fetch!(fields, key), min, max) do
          {:ok, matcher} ->
            {:cont, {:ok, Map.put(acc, key, matcher)}}

          {:error, reason} ->
            {:halt, {:error, "Invalid cron field '#{key}': #{reason}"}}
        end
      end)
      |> case do
        {:ok, compiled} -> check_day_comes(normalize_weekday(compiled), fields)
        error -> error
      end
    end
  end

  # If a weekday is given too, one of the two is enough.
  defp check_day_comes(%{day: days, month: months, weekday: :any} = compiled, fields)
       when days != :any do
    months = if months == :any, do: 1..12, else: months

    # 2024 is a leap year
    if Enum.any?(months, &(Enum.min(days) <= Date.days_in_month(Date.new!(2024, &1, 1)))) do
      {:ok, compiled}
    else
      {:error,
       "Invalid cron expression: day '#{fields.day}' never comes in month '#{fields.month}'"}
    end
  end

  defp check_day_comes(compiled, _fields), do: {:ok, compiled}

  defp compile_field("*", _min, _max), do: {:ok, :any}

  defp compile_field(field, min, max) do
    field
    |> String.split(",")
    |> Enum.reduce_while({:ok, MapSet.new()}, fn term, {:ok, acc} ->
      case compile_term(term, min, max) do
        {:ok, values} -> {:cont, {:ok, MapSet.union(acc, values)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp compile_term(term, min, max) do
    {base, step} =
      case String.split(term, "/") do
        [base] -> {base, 1}
        [base, step] -> {base, step}
        _ -> {term, :invalid}
      end

    with {:ok, step} <- parse_step(step),
         {:ok, range_min, range_max} <- parse_base(base, min, max),
         :ok <- check_step_has_range(term, base, max) do
      {:ok, MapSet.new(range_min..range_max//1, & &1) |> step_filter(range_min, step)}
    end
  end

  defp parse_step(1), do: {:ok, 1}

  defp parse_step(step) when is_binary(step) do
    case Integer.parse(step) do
      {n, ""} when n >= 1 -> {:ok, n}
      _ -> {:error, "invalid step '#{step}'"}
    end
  end

  defp parse_step(:invalid), do: {:error, "too many '/' separators"}

  defp parse_base("*", min, max), do: {:ok, min, max}

  defp parse_base(base, min, max) do
    case String.split(base, "-") do
      [single] ->
        with {:ok, n} <- parse_field_int(single, min, max) do
          {:ok, n, n}
        end

      [from, to] ->
        with {:ok, from_n} <- parse_field_int(from, min, max),
             {:ok, to_n} <- parse_field_int(to, min, max) do
          if from_n <= to_n do
            {:ok, from_n, to_n}
          else
            {:error, "range '#{base}' is reversed"}
          end
        end

      _ ->
        {:error, "invalid range '#{base}'"}
    end
  end

  # Some programs with cron read `5/10` as "from 5 on", and here it would be 5 alone.
  defp check_step_has_range(term, base, max) do
    if base in [term, "*"] or String.contains?(base, "-") do
      :ok
    else
      range = String.replace(term, "/", "-#{max}/")
      {:error, "'#{term}' has a step without a range, write '#{range}'"}
    end
  end

  defp parse_field_int(value, min, max) do
    case Integer.parse(value) do
      {n, ""} when n >= min and n <= max -> {:ok, n}
      {n, ""} -> {:error, "value #{n} out of range #{min}-#{max}"}
      _ -> {:error, "'#{value}' is not a number"}
    end
  end

  defp step_filter(values, range_min, step) do
    MapSet.filter(values, fn n -> rem(n - range_min, step) == 0 end)
  end

  # Weekday 7 is Sunday, same as 0.
  defp normalize_weekday(%{weekday: :any} = compiled), do: compiled

  defp normalize_weekday(%{weekday: weekdays} = compiled) do
    normalized =
      if MapSet.member?(weekdays, 7) do
        weekdays |> MapSet.delete(7) |> MapSet.put(0)
      else
        weekdays
      end

    %{compiled | weekday: normalized}
  end
end
