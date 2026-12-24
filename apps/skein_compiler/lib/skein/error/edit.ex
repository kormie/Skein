defmodule Skein.Error.Edit do
  @moduledoc """
  Reference implementation for applying a machine-applicable fix
  (`span` + `edit_kind` + `fix_code`) to source text.

  This is the canonical semantics of `Skein.Error.edit_kind/0`; the LSP
  builds editor `TextEdit`s with the same meaning, and agents consuming
  `skein mcp` compile_check output can apply fixes the same way.

  It is also the canonical answer to which fixes a tool may apply by itself:
  those that change the code, and not those that change the rules (see
  `Skein.Error`).
  """

  alias Skein.Error

  @doc """
  Applies the error's fix to `source`.

  Returns one of:

    * `{:ok, new_source}`
    * `{:refused, :rules}` when the fix would change what the program may do.
      Pass `allow: :rules` once a person has approved that, or when the program
      is new and whoever runs the tool is also the author of its rules.
    * `{:refused, :unlabelled}` when the error does not say what its fix
      changes. No option lifts this: unknown does not mean harmless.
    * `:not_applicable` when the error carries no machine-applicable edit (no
      `edit_kind`, no usable span, or a missing `fix_code` for a kind that
      inserts or replaces text), or when `source` has a carriage return without
      a newline. The compiler counts that as the end of a line and this module
      does not, so the edit would land on the wrong line.
  """
  @spec apply_fix(String.t(), Error.t(), allow: :rules) ::
          {:ok, String.t()} | {:refused, :rules | :unlabelled} | :not_applicable
  def apply_fix(source, error, opts \\ [])

  def apply_fix(_source, %Error{edit_kind: nil}, _opts), do: :not_applicable

  def apply_fix(source, %Error{fix_changes: :code} = error, _opts), do: apply_edit(source, error)

  def apply_fix(source, %Error{fix_changes: :rules} = error, opts) do
    if opts[:allow] == :rules, do: apply_edit(source, error), else: {:refused, :rules}
  end

  def apply_fix(_source, %Error{}, _opts), do: {:refused, :unlabelled}

  defp apply_edit(source, %Error{edit_kind: kind, span: span} = error) when is_map(span) do
    lines = String.split(source, "\n")

    with false <- source =~ ~r/\r(?!\n)/,
         {:ok, new_lines} <- edit(lines, kind, span, error.fix_code) do
      {:ok, Enum.join(new_lines, "\n")}
    else
      _ -> :not_applicable
    end
  end

  defp apply_edit(_source, %Error{}), do: :not_applicable

  defp edit(lines, :replace, span, fix_code) when is_binary(fix_code) do
    replace_range(lines, span, fix_code)
  end

  defp edit(lines, :insert_before, %{start: start}, fix_code) when is_binary(fix_code) do
    insert_at(lines, start, fix_code)
  end

  defp edit(lines, :insert_after, %{end: stop}, fix_code) when is_binary(fix_code) do
    insert_at(lines, stop, fix_code)
  end

  defp edit(lines, :insert_line, %{start: %{line: line, col: col}}, fix_code)
       when is_binary(fix_code) do
    if line >= 1 and line <= length(lines) + 1 do
      new_line = String.duplicate(" ", max(col - 1, 0)) <> fix_code
      {:ok, List.insert_at(lines, line - 1, new_line)}
    else
      :error
    end
  end

  defp edit(lines, :delete_line, %{start: %{line: first}, end: %{line: last}}, _fix_code) do
    if first >= 1 and last >= first and first <= length(lines) do
      {kept, _} =
        lines
        |> Enum.with_index(1)
        |> Enum.split_with(fn {_text, index} -> index < first or index > last end)

      {:ok, Enum.map(kept, &elem(&1, 0))}
    else
      :error
    end
  end

  defp edit(_lines, _kind, _span, _fix_code), do: :error

  # Single-line replacement only: every replace-kind error the compiler
  # emits spans one line (identifiers, literals, single tokens).
  defp replace_range(lines, %{start: %{line: line, col: from}, end: %{line: line, col: to}}, text)
       when from >= 1 and to >= from do
    with line_text when is_binary(line_text) <- Enum.at(lines, line - 1),
         true <- to - 1 <= String.length(line_text) do
      head = String.slice(line_text, 0, from - 1)
      tail = String.slice(line_text, (to - 1)..-1//1) || ""
      {:ok, List.replace_at(lines, line - 1, head <> text <> tail)}
    else
      _ -> :error
    end
  end

  defp replace_range(_lines, _span, _text), do: :error

  defp insert_at(lines, %{line: line, col: col}, text) when line >= 1 and col >= 1 do
    case Enum.at(lines, line - 1) do
      nil ->
        :error

      line_text ->
        position = min(col - 1, String.length(line_text))
        head = String.slice(line_text, 0, position)
        tail = String.slice(line_text, position..-1//1) || ""
        {:ok, List.replace_at(lines, line - 1, head <> text <> tail)}
    end
  end

  defp insert_at(_lines, _position, _text), do: :error
end
