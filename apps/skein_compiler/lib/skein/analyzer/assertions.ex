defmodule Skein.Analyzer.Assertions do
  @moduledoc """
  E0053: a Bool in a test that nothing checks.

  Only `assert` can make a test fail. A comparison without it computes `false`,
  throws it away, and the test passes. So a statement of a test may be a Bool only
  if it also does something: it calls an effect, or a function with an `assert`.
  """

  alias Skein.Analyzer
  alias Skein.Analyzer.Effects
  alias Skein.AST
  alias Skein.Error

  @message "Nothing checks this Bool, so the test passes even if it is false"

  @doc """
  The errors for the statements of one test. `functions` has the body of each
  function in the module, and `env` the variables that the body starts with.
  """
  @spec check(AST.Block.t(), %{String.t() => struct()}, map()) :: [Error.t()]
  def check(%AST.Block{expressions: statements} = body, functions, env) do
    for {statement, index} <- Enum.with_index(statements),
        not acts?(statement, functions),
        # The statements before it can bind variables that this one uses
        so_far = %{body | expressions: Enum.take(statements, index + 1)},
        match?({:bool, _errors}, Analyzer.infer_type(so_far, env)),
        do: unchecked_error(statement, env)
  end

  defp acts?(%AST.Assert{}, _functions), do: true
  # Its name is there for the statements that follow. W0001 reports an unused one.
  defp acts?(%AST.Let{}, _functions), do: true
  # Fails the test when there is no value
  defp acts?(%AST.UnaryOp{op: op}, _functions) when op in [:unwrap, :propagate], do: true

  defp acts?(%struct{} = statement, functions)
       when struct in [AST.Call, AST.Pipe, AST.Match, AST.Block] do
    Effects.reached_through(statement, functions) != [] or
      Enum.any?(
        [statement | Effects.functions_reached(statement, functions)],
        fn code -> Enum.any?(AST.walk(code), &match?(%AST.Assert{}, &1)) end
      )
  end

  # The value of an operator, a field or a variable, whatever was called to get it
  defp acts?(_statement, _functions), do: false

  # `assert` takes an expression, which a `match` and a block are not.
  defp unchecked_error(%struct{meta: meta}, env) when struct in [AST.Match, AST.Block] do
    %Error{
      code: "E0053",
      severity: :error,
      message: @message,
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: "Bind it to a name with 'let', and write 'assert' in front of the name"
    }
  end

  defp unchecked_error(statement, env) do
    start = start_of(statement)
    span = if not in_brackets?(start, env), do: Analyzer.span_from_meta(start, "")

    %Error{
      code: "E0053",
      severity: :error,
      message: @message,
      location: Analyzer.location_from_meta(start, env.file),
      fix_hint: "Write 'assert' in front of it",
      fix_code: "assert ",
      span: span,
      edit_kind: if(span, do: :insert_before),
      fix_changes: :code
    }
  end

  # The meta of an operator is at its sign, and that of a call at its bracket.
  defp start_of(%AST.BinaryOp{left: left}), do: start_of(left)
  defp start_of(%AST.Pipe{left: left}), do: start_of(left)
  defp start_of(%AST.Call{target: target}), do: start_of(target)
  defp start_of(%AST.FieldAccess{subject: subject}), do: start_of(subject)

  defp start_of(%AST.UnaryOp{op: op, operand: operand}) when op in [:unwrap, :propagate],
    do: start_of(operand)

  defp start_of(%{meta: meta}), do: meta

  # The syntax tree has no brackets, so the start is then after the first of them.
  defp in_brackets?(%{line: line, col: col}, env) do
    case env[:source_lines] do
      nil ->
        true

      lines ->
        (Enum.take(lines, line - 1) ++ [lines |> Enum.at(line - 1, "") |> String.slice(0, col - 1)])
        |> Enum.join("\n")
        |> String.trim_trailing()
        |> String.ends_with?("(")
    end
  end
end
