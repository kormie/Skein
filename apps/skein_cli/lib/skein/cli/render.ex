defmodule Skein.CLI.Render do
  @moduledoc """
  Turns the results of commands into text. The functions print nothing and do not ask what
  kind of terminal there is, so the same result always gives the same text.
  """

  alias Skein.Runtime.Agent

  @doc """
  Renders a trace result (`%{spans: [span], count: n}`) to plain text.

  Each span is a map carrying any of `:time`, `:kind`, `:method`, `:target` (or
  `:url`), `:status`, `:outcome`, and `:duration_us` (string or atom keys both
  accepted). Missing fields are simply omitted, so every EventStore kind renders
  without crashing. The output ends with a trailing newline.

  What an agent did is a sentence (`Skein.Runtime.Agent.describe_event/1`).

  A result without spans can say why: `:kinds` lists the kinds that are recorded,
  and `:kind` is the one that was asked for. A result with `:golden` says what was
  saved to that file.
  """
  @spec trace(%{
          required(:spans) => [map()],
          required(:count) => non_neg_integer(),
          optional(:kind) => String.t() | nil,
          optional(:kinds) => [String.t()],
          optional(:golden) => String.t(),
          optional(:saved) => pos_integer()
        }) :: String.t()
  def trace(%{golden: file, saved: saved, spans: spans}) do
    """
    Saved this run to #{file}. A golden test needs #{saved} of its #{count(length(spans), "event")}:
    #{spans |> Enum.reverse() |> Enum.map_join("\n", &trace_line/1)}
    The file holds prompts, answers and data as plain text. Read it before you commit it.
    """
  end

  def trace(%{spans: [], kinds: []}) do
    "No events are recorded yet. Send the service a request, then run 'skein trace' again.\n"
  end

  def trace(%{spans: [], kinds: kinds, kind: kind}) when is_binary(kind) do
    "No events of kind '#{kind}'. The recorded kinds are: #{Enum.join(kinds, ", ")}.\n"
  end

  def trace(%{spans: spans, count: count}) do
    header = "Traces (#{count}):"
    lines = Enum.map(spans, &trace_line/1)
    Enum.join([header | lines], "\n") <> "\n"
  end

  @doc """
  Renders a `Skein.CLI.build/1` result to one line that says what was written.

  When files did not compile the line ends with a colon, and the diagnostics
  follow it.
  """
  @spec build(map()) :: String.t()
  def build(result) do
    written =
      case result do
        %{output_dir: dir, beam_files: files} ->
          "Wrote #{count(length(files), ".beam file")} to #{dir}."

        %{compiled: compiled} ->
          "Checked #{count(compiled, "module")}, wrote nothing."
      end

    next =
      cond do
        result.errors > 0 -> " #{count(result.errors, "file")} did not compile:"
        is_map_key(result, :output_dir) -> ""
        true -> " Use --output <dir> to write .beam files."
      end

    written <> next <> "\n"
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp trace_line(span) do
    what =
      case to_text(field(span, :kind)) do
        "agent" -> [Agent.describe_event(span)]
        "supervisor" -> [to_text(field(span, :reason))]
        _an_effect -> call(span)
      end

    parts = [to_text(field(span, :time)), bracket(field(span, :kind)) | what]
    "  " <> (parts |> Enum.reject(&(&1 == nil)) |> Enum.join(" "))
  end

  defp call(span) do
    [
      to_text(field(span, :method)),
      to_text(field(span, :target) || field(span, :url)),
      status_arrow(field(span, :status)),
      outcome(to_text(field(span, :outcome)), field(span, :error)),
      duration(field(span, :duration_us))
    ]
  end

  # What the error of a model or a tool holds besides its name can be a whole answer.
  defp outcome("error", %{"type" => name}), do: "error: #{name}"
  defp outcome("error", why) when is_binary(why), do: "error: #{one_line(why)}"
  defp outcome(outcome, _error), do: outcome

  defp one_line(text) do
    line = text |> String.split() |> Enum.join(" ")
    if String.length(line) > 200, do: String.slice(line, 0, 200) <> "...", else: line
  end

  defp bracket(nil), do: "[?]"
  defp bracket(value), do: "[#{to_text(value)}]"

  defp status_arrow(nil), do: nil
  defp status_arrow(status), do: "-> #{to_text(status)}"

  defp duration(nil), do: nil

  defp duration(us) when is_integer(us) or is_float(us) do
    ms = Float.round(us / 1000, 1)
    "(#{:erlang.float_to_binary(ms, decimals: 1)}ms)"
  end

  defp duration(_), do: nil

  @doc """
  Renders a compiler diagnostic: where and what, the hint, and a note when the fix or
  the hint changes the rules of the program and not its code. A syntax error
  has no note: a declaration that is not finished is not a rule yet.
  """
  @spec diagnostic(map()) :: String.t()
  def diagnostic(%{message: message, location: %{file: file, line: line}} = diagnostic) do
    ["#{file}:#{line}: #{message}" | hint(diagnostic) ++ rules_note(diagnostic)]
    |> Enum.join("\n  ")
  end

  defp hint(%{fix_hint: hint}) when is_binary(hint) and hint != "", do: ["hint: #{hint}"]
  defp hint(_diagnostic), do: []

  # Quotes the fix, because the hint may be about something else: for a forbidden
  # phase change the hint repairs the code and only the fix widens the graph.
  defp rules_note(%{code: code, fix_changes: :rules, fix_code: fix_code})
       when code not in ["E0001", "E0002"] do
    [
      "note: #{name_fix(fix_code)} changes what the program is allowed to do, " <>
        "not the code. Get it approved first."
    ]
  end

  defp rules_note(_diagnostic), do: []

  # Only the hint tells what to do, and it may repair the code as well
  defp name_fix(nil), do: "a change to a capability or a phase"
  defp name_fix(""), do: "removing this"

  defp name_fix(fix_code) do
    case String.split(fix_code, "\n", parts: 2) do
      [line] -> "`#{line}`"
      [first, _rest] -> "`#{first} ...`"
    end
  end

  # Span maps may use atom or string keys depending on origin (live vs replayed
  # from JSON); accept both.
  defp field(span, key) when is_map(span) do
    case Map.get(span, key) do
      nil -> Map.get(span, Atom.to_string(key))
      value -> value
    end
  end

  defp to_text(nil), do: nil
  defp to_text(value) when is_binary(value), do: value
  defp to_text(value) when is_atom(value), do: Atom.to_string(value)
  defp to_text(value) when is_integer(value), do: Integer.to_string(value)
  defp to_text(value), do: inspect(value)
end
