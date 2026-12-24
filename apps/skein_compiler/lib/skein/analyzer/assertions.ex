defmodule Skein.Analyzer.Assertions do
  @moduledoc """
  E0053: a Bool or a Result in a test that nothing checks.

  A comparison without `assert` computes `false`, throws it away, and the test passes. A
  call without `!` or `?` does the same with an `Err`. So no statement of a test is a Bool
  or a Result, in the arms of a `match` either. A call to a function that can only give
  `true` is accepted: that is how a function ends that has asserts of its own.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error
  alias Skein.Lexer

  @doc """
  The errors for the statements of one test. `functions` has the body of each
  function in the module, and `env` the variables that the body starts with.
  """
  @spec check(AST.Block.t(), %{String.t() => struct()}, map()) :: [Error.t()]
  def check(%AST.Block{} = body, functions, env) do
    body
    |> unchecked(false, & &1, %{functions: functions, env: env})
    |> Enum.map(fn {type, statement} -> unchecked_error(type, statement, env) end)
  end

  # The Bools and Results in a piece of the test that nothing checks. `used?` is whether
  # something uses the value of the piece. `in_test` gives the test up to another piece in
  # the same place, whose type can then be inferred with the names it uses.
  defp unchecked(%AST.Block{expressions: statements} = block, used?, in_test, context) do
    last = length(statements) - 1

    for {statement, index} <- Enum.with_index(statements),
        before = Enum.take(statements, index),
        here = &in_test.(%{block | expressions: before ++ [&1]}),
        found <- unchecked(statement, used? and index == last, here, context),
        do: found
  end

  defp unchecked(%AST.Match{subject: subject, arms: arms} = match, used?, in_test, context) do
    in_arms =
      for arm <- arms,
          here = &in_test.(%{match | arms: [%{arm | body: &1}]}),
          found <- unchecked(arm.body, used?, here, context),
          do: found

    unchecked(subject, true, in_test, context) ++ in_arms
  end

  # W0001 reports a name that nothing uses
  defp unchecked(%AST.Let{value: value}, _used?, in_test, context),
    do: unchecked(value, true, in_test, context)

  defp unchecked(value, used?, in_test, %{functions: functions, env: env} = context) do
    # Each part is used, but a `match` in it can have statements of its own
    in_parts = Enum.flat_map(AST.children(value), &unchecked(&1, true, in_test, context))

    with false <- used? or checks_itself?(value, functions),
         {type, _errors} <- Analyzer.infer_type(in_test.(value), env),
         true <- type == :bool or match?({:result, _ok, _err}, type) do
      [{type, value} | in_parts]
    else
      _ -> in_parts
    end
  end

  defp checks_itself?(%AST.Assert{}, _functions), do: true
  defp checks_itself?(%AST.Pipe{right: call}, functions), do: checks_itself?(call, functions)

  # A call back to the function gives what its other calls give
  defp checks_itself?(%AST.Call{target: %AST.Identifier{name: name}}, functions)
       when is_map_key(functions, name),
       do: only_true?(functions[name], %{functions | name => %AST.BoolLit{value: true}})

  defp checks_itself?(_statement, _functions), do: false

  defp only_true?(%AST.BoolLit{value: value}, _functions), do: value

  defp only_true?(%AST.Block{expressions: [_ | _] = statements}, functions),
    do: statements |> List.last() |> only_true?(functions)

  defp only_true?(%AST.Match{arms: arms}, functions),
    do: Enum.all?(arms, &only_true?(&1.body, functions))

  defp only_true?(value, functions), do: checks_itself?(value, functions)

  defp unchecked_error({:result, _ok, _err}, statement, env) do
    add_bang(
      %Error{
        code: "E0053",
        severity: :error,
        message: "Nothing looks at this Result, so the test passes even if it is an Err",
        location: Analyzer.location_from_meta(start_of(statement), env.file)
      },
      statement,
      "and an Err fails the test. If an Err is fine here, write 'let _ = ' in front of it",
      env
    )
  end

  defp unchecked_error(:bool, statement, env) do
    start = start_of(statement)
    span = if not in_brackets?(start, env), do: Analyzer.span_from_meta(start, "")

    %Error{
      code: "E0053",
      severity: :error,
      message: "Nothing checks this Bool, so the test passes even if it is false",
      location: Analyzer.location_from_meta(start, env.file),
      fix_hint: "Write 'assert' in front of it",
      fix_code: "assert ",
      span: span,
      edit_kind: if(span, do: :insert_before),
      fix_changes: :code
    }
  end

  @doc """
  Adds the fix to an error about a value that is a Result: a `!` after it. `result` goes on
  with the sentence, and says what the `!` does.
  """
  @spec add_bang(Error.t(), struct(), String.t(), map()) :: Error.t()
  def add_bang(error, %AST.Block{expressions: [_ | _] = expressions}, result, env),
    do: add_bang(error, List.last(expressions), result, env)

  # After its `}` the parser takes no `!`.
  def add_bang(error, %AST.Match{}, result, _env),
    do: %{error | fix_hint: "Write '!' after the value of each arm, #{result}"}

  def add_bang(error, value, result, env) do
    span =
      with %{} = stop <- end_of(value, env), do: %{start: position(start_of(value)), end: stop}

    %{
      error
      | fix_hint: "Write '!' after it, #{result}",
        fix_code: "!",
        span: span,
        edit_kind: if(span, do: :insert_after),
        fix_changes: :code
    }
  end

  defp position(meta), do: Map.take(meta, [:line, :col])

  # Only these can be a Result. In brackets, this is the end of what is in them, and a `!`
  # means the same there.
  defp end_of(%AST.Pipe{right: call}, env), do: end_of(call, env)
  defp end_of(%AST.Identifier{name: name, meta: meta}, _env), do: end_of_text(meta, name)
  defp end_of(%AST.FieldAccess{field: name, meta: meta}, _env), do: end_of_text(meta, name)
  defp end_of(%AST.UnaryOp{meta: meta}, _env), do: end_of_text(meta, "!")

  defp end_of(%AST.Call{meta: %{line: line, col: col}}, %{source_lines: [_ | _] = lines}) do
    with {:ok, tokens} <- lines |> Enum.join("\n") |> Lexer.tokenize(),
         [{:lparen, _} | _] = tokens <- Enum.drop_while(tokens, &(elem(&1, 1) != {line, col})),
         do: closing_bracket(tokens, 0),
         else: (_ -> nil)
  end

  defp end_of(_value, _env), do: nil

  defp end_of_text(meta, text),
    do: meta |> position() |> Map.update!(:col, &(&1 + String.length(text)))

  defp closing_bracket([{:rparen, {line, col}} | _], 1), do: %{line: line, col: col + 1}
  defp closing_bracket([{:rparen, _} | rest], open), do: closing_bracket(rest, open - 1)
  defp closing_bracket([{:lparen, _} | rest], open), do: closing_bracket(rest, open + 1)
  defp closing_bracket([_ | rest], open), do: closing_bracket(rest, open)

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
        (Enum.take(lines, line - 1) ++
           [lines |> Enum.at(line - 1, "") |> String.slice(0, col - 1)])
        |> Enum.join("\n")
        |> String.trim_trailing()
        |> String.ends_with?("(")
    end
  end
end
