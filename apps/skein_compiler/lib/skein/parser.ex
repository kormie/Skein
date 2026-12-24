defmodule Skein.Parser do
  @moduledoc """
  Recursive descent parser for Skein.

  Turns a list of tokens into an AST. It stops at the first error and reports that
  one.

  ## Operator Precedence (lowest to highest)

  1. Pipe:        `|>`, with a call on its right
  2. Logical OR:  `||`
  3. Logical AND: `&&`
  4. Equality:    `==`, `!=`
  5. Comparison:  `<`, `>`, `<=`, `>=`
  6. Additive:    `+`, `-`
  7. Multiplicative: `*`, `/`
  8. Unary:       `!`, postfix `!`, postfix `?`
  9. Call / Field: `f(...)`, `x.y`
  """

  alias Skein.AST
  alias Skein.Error

  @reserved Enum.map(Skein.Lexer.keywords(), &String.to_atom/1)

  # The reserved words that no value has as its name, and those of them that are called
  @no_value Skein.Lexer.keywords() -- ["true", "false"]
  @called %{
    stop: "stop()",
    suspend: "suspend(reason)",
    transition: "transition(Phase.Name)",
    idempotent: "idempotent(key)"
  }

  @can_be_missing "What can be missing has the type "

  @arrow_of_arm "An arm of a match has a '->': match value { pattern -> value }. "
  @no_lambda "Skein has no functions without a name: declare a fn in the module and pass &name"

  # The first words of declarations in other languages: what to write in Skein, and its form
  @other_declarations (for {words, hint, fix_code} <- [
                             {~w(def defp function func fun),
                              "A function starts with 'fn': fn name(param: Type) -> Type { ... }",
                              "fn name(param: Type) -> Type { ... }"},
                             {~w(struct class record interface),
                              "A record is declared with 'type': type Name { field: Type }",
                              "type Name { field: Type }"},
                             {~w(let const var val),
                              "A module has no variables. A fn without parameters can give the " <>
                                "value: fn limit() -> Int { 5 }", "fn name() -> Type { ... }"},
                             {~w(async pub public private export static),
                              "Remove this word. Every fn is private to its module, and every " <>
                                "call waits for its result", nil},
                             {~w(import use require include from),
                              "Remove this line. The effects and the standard library are always " <>
                                "there, and another module is reached through its tools", nil}
                           ],
                           word <- words,
                           into: %{} do
                         {word, {hint, fix_code}}
                       end)

  # Words that stand between values or before them in other languages, and what Skein has
  # there. An error of the parser says so if the program is right with it.
  @misplaced_words %{
    "and" => {"Write '&&'", "&&"},
    "or" => {"Write '||'", "||"},
    "not" => {"Write '!' in front of the value", "!"},
    "when" => {"A guard starts with 'if': pattern if condition -> value", "if"},
    "do" => {"A block has braces: write '{' here, and '}' in the place of 'end'", "{"},
    "end" => {"A block has braces: write '}' here", "}"},
    "case" => {"Remove the word: an arm of a match starts with its pattern", ""},
    "mut" => {"Remove the word: no name gets a second value", ""},
    "with" => {"Remove the word: the '{' comes right after the value", ""}
  }

  @type tokens :: [tuple()]
  @type parse_result :: {:ok, AST.Module.t()} | {:error, [Error.t()]}

  @spec parse(tokens()) :: parse_result()
  def parse(tokens) do
    parse(tokens, "unknown")
  end

  @spec parse(tokens(), String.t()) :: parse_result()
  def parse(tokens, file) do
    with {:error, [%Error{code: "E0001"} = error]} <- parse_file(tokens, file),
         do: {:error, [checked(error, tokens, file)]}
  end

  defp parse_file(tokens, file) do
    register_line_initial_tokens(tokens)

    parsed =
      case tokens do
        [{:agent, _} | _] -> parse_agent(tokens, file)
        _ -> parse_module(tokens, file)
      end

    with {:ok, ast, rest} <- parsed,
         :ok <- expect_end_of_file(rest, ast, file),
         do: {:ok, ast}
  end

  # An edit can be made without asking only if the program goes on behind it. In
  # `fn f(n: Int = 5)` the parser wants a ')', but not in front of the '='.
  defp checked(error, tokens, file) do
    cond do
      misplaced = misplaced_word_error(error, tokens, file) ->
        misplaced

      foreign = foreign_word_error(error, tokens) ->
        foreign

      error.fix_hint == nil ->
        %{error | fix_hint: sign_hint(tokens, error.location)}

      better =
          other_sign_error(error, tokens) || no_parentheses_error(error, tokens) ||
            no_names_error(error, tokens) ->
        better

      error.edit_kind == nil ->
        error

      goes_on?(error, tokens, file) and not before_foreign_word?(error, tokens) ->
        # A word needs a space, or it becomes a part of the name behind it
        if error.edit_kind == :insert_before and error.fix_code =~ ~r/\w$/,
          do: Map.update!(error, :fix_code, &(&1 <> " ")),
          else: error

      true ->
        {_before, rest} = split_at(tokens, error.location)

        hint =
          if error.edit_kind == :insert_before,
            do:
              "A '#{error.fix_code}' belongs here, and #{describe_token(rest)} cannot follow it",
            else: error.fix_hint

        changes = if error.fix_changes == :rules, do: :rules
        %{error | fix_hint: hint, fix_code: nil, edit_kind: nil, fix_changes: changes}
    end
  end

  # In `match not a {` the parser stops at the `a`, and in `match a and b {` at the word. So
  # the word is there or right before, and with its replacement the parser gets further.
  defp misplaced_word_error(error, tokens, file) do
    {before, [stopped_at | _]} = split_at(tokens, error.location)

    Enum.find_value([stopped_at | Enum.take(before, -1)], fn
      {:ident, {line, col}, word} when is_map_key(@misplaced_words, word) ->
        {hint, right} = @misplaced_words[word]

        replaced = %{
          error
          | message: "'#{word}' is not a Skein construct",
            location: %{file: file, line: line, col: col},
            fix_hint: hint,
            fix_code: right,
            span: Error.span(line, col, String.length(word)),
            edit_kind: :replace,
            fix_changes: if(error.fix_changes == :rules, do: :rules, else: :code)
        }

        case parse_file(edited(tokens, replaced), file) do
          {:error, [%Error{location: %{line: next_line, col: next_col}} | _]} ->
            next = {next_line, next_col}
            if next > token_position(stopped_at) or next < {line, col}, do: replaced

          {:ok, _ast} ->
            replaced
        end

      _other_token ->
        nil
    end)
  end

  # In `0 -> return "none"` and `case count {` the parser takes the word for a variable, and
  # stops only later, on that line or the next one. A variable has no other value right
  # behind it. The first such word is the one to repair: `switch` before the `case` in it.
  defp foreign_word_error(%Error{location: %{file: file} = location} = error, tokens) do
    {before, rest} = split_at(tokens, location)
    here = Enum.at(rest, 0)
    lines = Enum.map(before, &elem(token_position(&1), 0)) |> Enum.uniq() |> Enum.take(-2)

    lines =
      if List.last(lines) == elem(token_position(here), 0),
        do: lines,
        else: Enum.take(lines, -1)

    [nil | before]
    |> Enum.zip_with(before, &{&1, &2})
    |> Enum.zip(Enum.drop(before, 1) ++ [here])
    |> Enum.find_value(fn
      {{previous, {:ident, {line, col} = at, word}}, next} ->
        hint = line in lines && Skein.Analyzer.other_word_hint(word)

        # In `{ end Int }` only the ':' is missing, and in `else "small"` the '->' of an arm
        lacks_sign? =
          next == here and
            (error.fix_code in [":", "("] or (word == "else" and error.fix_code == "->"))

        if hint && match?({^line, _}, token_position(next)) && starts_value?(next, word) &&
             not name_place?(previous, at, word, lacks_sign?) && not declares?(tokens, word) do
          {:error, [error]} =
            single_error(at, file, %Error{
              code: "E0010",
              message: "'#{word}' is not a Skein construct",
              fix_hint: hint,
              span: Error.span(line, col, String.length(word))
            })

          error
        end

      _other_token ->
        nil
    end)
  end

  # `fn print(`, `&print`, `order.new`, the `if` of a guard behind its pattern, or a name that
  # only lacks the token behind it, as in `{ end Int }`
  defp name_place?({kind, _}, _at, _word, _) when kind in [:fn, :let, :dot, :ampersand], do: true
  defp name_place?(_previous, _at, _word, true), do: true

  defp name_place?(previous, {line, _}, "if", _) when previous != nil,
    do:
      match?({^line, _}, token_position(previous)) and
        elem(previous, 0) not in [:lbrace, :lparen, :comma, :arrow, :eq]

  defp name_place?(_previous, _at, _word, _), do: false

  # Whether the file has the name for something of its own: a function, a parameter, a `let`
  # or a pattern, as in `Some(name)` and `name -> value`
  defp declares?(tokens, name) do
    tokens
    |> Enum.chunk_every(3, 1)
    |> Enum.any?(fn
      [{kind, _}, {:ident, _, ^name} | _] when kind in [:fn, :let] ->
        true

      [{:ident, _, ^name}, {kind, _} | _] when kind in [:colon, :arrow] ->
        true

      [{:ident, _, ^name}, {:ident, _, "if"} | _] ->
        true

      [{before, _}, {:ident, _, ^name}, {behind, _}] when before in [:lparen, :comma] ->
        behind in [:rparen, :comma]

      _other ->
        false
    end)
  end

  # What can stand right behind such a word. A '(' makes a call of any other one, and the
  # analyzer reports that.
  defp starts_value?({:lparen, _}, word), do: word in ~w(switch case if while for unless)

  defp starts_value?(token, _word),
    do:
      elem(token, 0) in [
        :ident,
        :upper_ident,
        :string,
        :int,
        :float,
        true,
        false,
        :transition,
        :stop,
        :suspend,
        :emit,
        :tool,
        :match,
        :lbrace,
        :lbracket,
        :bang,
        :ampersand
      ]

  @no_value_here "Write an expression here"
  @no_atoms "Skein has no atoms and no tuples. A function that can fail gives Ok(value) or " <>
              "Err(reason), and a match on it has an arm for each"
  @variant_dot "A variant has a dot after its enum, as in Status.Open"
  @choice "To choose between two values, write match condition { true -> a false -> b }. A ':' " <>
            "stands only after the name of a field, a parameter or an argument"

  # What is meant with a sign that starts no value depends on what stands around it
  defp sign_hint(tokens, location) do
    {before, [{sign, {line, col}} | behind]} = split_at(tokens, location)
    here = Enum.filter(before, &match?({^line, _}, token_position(&1)))
    previous = List.last(here)

    opened? =
      previous == nil or elem(previous, 0) in [:lbrace, :lparen, :lbracket, :comma, :eq, :arrow]

    next = List.first(behind)
    next_here? = next != nil and match?({^line, _}, token_position(next))

    case sign do
      :colon ->
        cond do
          match?({:colon, {^line, _}}, next) and match?({:rparen, _}, previous) ->
            "Write '->' here, and not '::'"

          match?({:colon, {^line, _}}, next) ->
            @variant_dot

          opened? and match?({:ident, _, _}, next) ->
            @no_atoms

          Enum.any?(here, &match?({:question, _}, &1)) ->
            @choice

          next_here? and match?({:ident, _, _}, next) and token_position(next) == {line, col + 1} ->
            @no_atoms

          true ->
            @choice
        end

      :gt when previous == {:lt, {line, col - 1}} ->
        "Texts are joined with interpolation: \"${a}${b}\". To compare two values, write '!='"

      :plus when previous == {:plus, {line, col - 1}} ->
        # `a++` and `++a`, or `a ++ b`, where `b` can be on the next line
        one_more? =
          case Enum.at(here, -2) do
            nil -> true
            {:ident, {_, from}, name} -> from + String.length(name) == col - 1 and not next_here?
            _ -> false
          end

        if one_more? or next == nil or elem(next, 0) in [:rbrace, :rparen, :comma],
          do: "No name gets a second value. Write value + 1 where you need it",
          else:
            "Lists are joined with List.concat(a, b), and texts with interpolation: " <>
              "\"${a}${b}\""

      :pipe_single ->
        # Behind a `(` nothing can be the left side of an 'or'. At the start of a line it can.
        starts_lambda? =
          case previous do
            nil ->
              match?(
                [{:ident, _, _}, {kind, _} | _] when kind in [:pipe_single, :comma],
                behind
              )

            {:colon, _} ->
              true

            _ ->
              opened?
          end

        if starts_lambda?,
          do: @no_lambda,
          else:
            "Write '||' for 'or', and '|>' to hand a value to a function. Lists are joined " <>
              "with List.concat(a, b)"

      _ ->
        @no_value_here
    end
  end

  # Signs that the parser can meet in many places, where the hint for the place says nothing
  # about them
  defp other_sign_error(error, tokens) do
    {before, rest} = split_at(tokens, error.location)

    hint =
      case {List.last(before), rest} do
        # `{ status: Status::Open }`, `Err(LlmError::Timeout)` and `transition(Phase::Done)`
        {{:upper_ident, {line, _}, _}, [{:colon, {line, col}}, {:colon, {line, next}} | _]}
        when next == col + 1 ->
          @variant_dot

        {_, [{:upper_ident, {line, _}, _}, {:colon, {line, col}}, {:colon, {line, next}} | _]}
        when next == col + 1 ->
          @variant_dot

        # `{ group: adult ? "yes" : "no" }`
        {{:question, {line, _}}, [{_, {line, _}, _}, {:colon, {line, _}} | _]} ->
          @choice

        _ ->
          option_hint(error, before)
      end

    if hint, do: %{error | fix_hint: hint, fix_code: nil, edit_kind: nil, fix_changes: nil}
  end

  # Only the field of a record can be left out. No program can write `Some(value)`, so a fn
  # that gives an Option, or takes one, would lead nowhere.
  defp option_hint(%Error{fix_hint: @can_be_missing <> _}, before) do
    type? =
      &(elem(&1, 0) in [:ident, :upper_ident, :lbracket, :lbracket_after_value, :rbracket] or
          elem(&1, 0) in [:comma, :pipe_single])

    case before |> Enum.reverse() |> Enum.drop_while(type?) do
      [{:arrow, _} | _] ->
        "A fn that may have no value gives a Result, as in -> Result[String, String], with " <>
          "Ok(value) or Err(reason)"

      behind_type ->
        if match?({{:lparen, _}, _, [{:ident, _, _} | _]}, opened_by(behind_type)),
          do: "A call gives every argument, so a parameter has a plain type, as in name: String"
    end
  end

  defp option_hint(_error, _before), do: nil

  # The bracket that is still open at the end of these tokens, which are in reverse order:
  # that bracket, the tokens in it, and those before it
  defp opened_by(reversed, inside \\ [], depth \\ 0)
  defp opened_by([], _inside, _depth), do: nil

  defp opened_by([token | before], inside, depth) do
    case elem(token, 0) do
      closing when closing in [:rparen, :rbrace, :rbracket] ->
        opened_by(before, [token | inside], depth + 1)

      opening when opening in [:lparen, :lbrace, :lbracket, :lbracket_after_value] ->
        if depth == 0,
          do: {token, inside, before},
          else: opened_by(before, [token | inside], depth - 1)

      _ ->
        opened_by(before, [token | inside], depth)
    end
  end

  # `List.take names, 2`
  defp no_parentheses_error(error, tokens) do
    {before, [comma | behind]} = split_at(tokens, error.location)

    with {"", {:comma, {line, _}}} <- {error.fix_code, comma},
         false <- match?([{:ident, _, _}, {:colon, _} | _], behind),
         {_brace, block, _outside} <- opened_by(Enum.reverse(before)),
         here = Enum.filter(block, &match?({^line, _}, token_position(&1))),
         call when call != nil <- name_before_value(here) do
      %{
        error
        | fix_hint: "Write the call with its parentheses, as in #{call}(arg1, arg2)",
          fix_code: nil,
          edit_kind: nil,
          fix_changes: nil
      }
    else
      _ -> nil
    end
  end

  # The `List.take` of `List.take names`, and nothing for the guard in `n if n > 2`
  defp name_before_value([{_, _, module}, {:dot, _}, {:ident, _, name}, value | rest]) do
    if argument?(value),
      do: "#{module}.#{name}",
      else: name_before_value([value | rest])
  end

  defp name_before_value([{:ident, _, name}, value | rest]) do
    if name != "assert" and argument?(value),
      do: name,
      else: name_before_value([value | rest])
  end

  defp name_before_value([_token | rest]), do: name_before_value(rest)
  defp name_before_value([]), do: nil

  defp argument?({kind, _, value}),
    do: kind in [:ident, :upper_ident, :string, :int, :float] and value != "if"

  defp argument?(_token), do: false

  # `{a, b}` or `{ name, age: 5 }` where a value stands. Without the comma the first is a
  # block that gives `b`, and nobody would see that `a` is lost. So this never has an edit.
  defp no_names_error(error, tokens) do
    {before, [comma | behind]} = split_at(tokens, error.location)

    with {"", {:comma, {line, _}}} <- {error.fix_code, comma},
         {{:lbrace, _} = brace, [_ | _] = block, outside} <- opened_by(Enum.reverse(before)),
         first when first != nil <- value_before_comma(block, brace, outside, line),
         others when others != nil <- elements(behind) do
      names = Enum.map([first | others], &name_of_value/1)
      shown = Enum.reject(names, &(&1 in [nil, :has_name]))
      pairs = Enum.map_join(shown, ", ", fn {name, value} -> "#{name}: #{value}" end)
      values = Enum.map_join(shown, ", ", &elem(&1, 1))

      {message, hint} =
        cond do
          match?([{:match, _} | _], outside) ->
            {"There are no tuples",
             "A match takes one value. Match on the first one, and in its arms on the second"}

          :has_name in names and shown != [] ->
            {"A field has a name and a value", "Write #{pairs}, and not only #{values}"}

          :has_name in names ->
            {"A field has a name and a value",
             "Write the name in front of each value: name: value"}

          nil in names ->
            {"There are no tuples",
             "Give each value a name, as in { id: id, name: name }. A list has brackets: [id, name]"}

          true ->
            {"There are no tuples",
             "Give each value a name: { #{pairs} }. A list has brackets: [#{values}]"}
        end

      %{
        error
        | message: message,
          fix_hint: hint,
          fix_code: nil,
          edit_kind: nil,
          fix_changes: nil
      }
    else
      _ -> nil
    end
  end

  # What can stand in front of the `{` of a value on its line
  @before_value [
    :lbrace,
    :lparen,
    :lbracket,
    :comma,
    :colon,
    :eq,
    :arrow,
    :match,
    :eq_eq,
    :neq
  ]

  # The first of the values, or nil if the `{` before the comma opens a block of code. There
  # a name or a number alone in front of a comma would do nothing, as in `total, count` on
  # the last line of a fn. So it is meant as a part of a value too.
  defp value_before_comma(block, {_, {brace_line, _}}, outside, line) do
    here = Enum.filter(block, &match?({^line, _}, token_position(&1)))
    previous = List.first(outside)

    value? =
      previous == nil or elem(previous, 0) in @before_value or
        elem(token_position(previous), 0) < brace_line

    cond do
      match?([{kind, _, _}] when kind in [:string, :int, :float], here) -> here
      match?({_, _}, name_of_value(here)) -> here
      Enum.any?(block, &(elem(&1, 0) in [:let, :arrow, :eq])) -> nil
      value? and brace_line == line -> block
      true -> nil
    end
  end

  # The parts between the commas, up to the '}'. A ')' in front of it belongs to a call that
  # lacks its '(', as in `respond.json200, "ok")`.
  defp elements(tokens, parts \\ [[]], depth \\ 0)
  defp elements([], _parts, _depth), do: nil

  defp elements([token | rest], [part | others] = parts, depth) do
    kind = elem(token, 0)

    cond do
      depth == 0 and kind == :rbrace ->
        for part <- Enum.reverse(parts), part != [], do: Enum.reverse(part)

      depth == 0 and kind in [:rparen, :rbracket] ->
        nil

      depth == 0 and kind == :comma ->
        elements(rest, [[] | parts], depth)

      kind in [:rparen, :rbrace, :rbracket] ->
        elements(rest, [[token | part] | others], depth - 1)

      kind in [:lparen, :lbrace, :lbracket, :lbracket_after_value] ->
        elements(rest, [[token | part] | others], depth + 1)

      true ->
        elements(rest, [[token | part] | others], depth)
    end
  end

  # `name` and `user.name` can get the name `name`
  defp name_of_value([{_, _, name}, {:colon, _} | _]) when is_binary(name), do: :has_name
  defp name_of_value([{:ident, _, name}]), do: {name, name}

  defp name_of_value([{:ident, _, _}, {:dot, _} | _] = path) do
    parts = path |> Enum.chunk_every(2) |> Enum.map(&hd/1)
    dots = path |> Enum.drop(1) |> Enum.take_every(2)

    if Enum.all?(parts, &match?({:ident, _, _}, &1)) and Enum.all?(dots, &match?({:dot, _}, &1)) and
         length(parts) == length(dots) + 1,
       do: {elem(List.last(parts), 2), Enum.map_join(parts, ".", &elem(&1, 2))}
  end

  defp name_of_value(_tokens), do: nil

  # After the edit, the rest of the line has to be right, or lack only such edits. A name
  # fits nearly everywhere, so it is not enough that the parser gets past the next token.
  defp goes_on?(%Error{location: %{line: line, col: col}} = error, tokens, file) do
    tokens_then = edited(tokens, error)

    case parse_file(tokens_then, file) do
      {:ok, _ast} ->
        true

      {:error, [%Error{location: %{line: next_line, col: next_col}} = next | _]} ->
        cond do
          match?({_before, [{:eof, _}]}, split_at(tokens, error.location)) ->
            true

          # The parser has read a whole declaration, and something else is missing in it.
          # That is no reason against the ':' after `description`, but any other token may
          # have led the parser past the place where that part stands.
          {next_line, next_col} < {line, col} ->
            error.edit_kind == :insert_after

          next_line == line ->
            next_col > col and checked(next, tokens_then, file).edit_kind != nil

          true ->
            true
        end
    end
  end

  # No token is missing here, but a word is wrong: `let x as 5`, `-> Int returns {` and
  # `{ n: 7 mod 2 }`, where the parser wants a ':' after `mod`.
  defp before_foreign_word?(%Error{edit_kind: :insert_before} = error, tokens) do
    {before, rest} = split_at(tokens, error.location)

    case {error.fix_code, Enum.take(before, -2), rest} do
      {_, _, [{:ident, {line, _}, _word}, {_, {line, _}, _value} | _]} ->
        true

      {":", [value, {:ident, {line, _}, _word}], _} ->
        match?({^line, _}, token_position(value)) and
          elem(value, 0) not in [:lbrace, :lparen, :comma]

      {missing, _, [_word, {kind, _} | _]} ->
        token_text(kind) == missing

      _ ->
        false
    end
  end

  defp before_foreign_word?(_replacement, _tokens), do: false

  # The tokens of the program after the edit of the error
  defp edited(tokens, %Error{span: span} = error) do
    {from, to} =
      case error.edit_kind do
        :insert_before -> {span.start, span.start}
        :insert_after -> {span.end, span.end}
        :replace -> {span.start, span.end}
      end

    {before, _} = split_at(tokens, from)
    {_, rest} = split_at(tokens, to)
    {:ok, new} = Skein.Lexer.tokenize(error.fix_code)

    before ++
      for(token <- new, elem(token, 0) != :eof, do: put_elem(token, 1, {from.line, from.col})) ++
      rest
  end

  # The tokens before a place, and the rest
  defp split_at(tokens, %{line: line, col: col}),
    do: Enum.split_while(tokens, &(token_position(&1) < {line, col}))

  # A file holds one module or one agent, so nothing may follow it. Without this check
  # the rest of the file would be left out, and nobody would know.
  defp expect_end_of_file([{:eof, _}], _ast, _file), do: :ok

  defp expect_end_of_file([{kind, at}, {:upper_ident, _, name} | _] = tokens, ast, file)
       when kind in [:module, :agent] do
    into_module =
      if kind == :agent and is_struct(ast, AST.Module), do: ", or into #{shown_name(ast)}"

    single_error(at, file, %Error{
      code: "E0001",
      message:
        "A file holds one module or one agent, and this one already has #{shown_name(ast)}, " <>
          "so #{kind} '#{name}' needs a file of its own",
      fix_hint: "Move #{kind} '#{name}' to another file#{into_module}",
      span: token_span(tokens)
    })
  end

  defp expect_end_of_file([token | _] = tokens, ast, file) do
    single_error(token_location(tokens), file, %Error{
      code: "E0001",
      message: "The file goes on with #{shown_token(token)} after the end of #{shown_name(ast)}",
      fix_hint:
        "If this belongs to #{shown_name(ast)}, a '}' before it is one too many. If not, " <>
          "remove it, or make it a comment with '--'",
      span: token_span(tokens)
    })
  end

  defp shown_name(%AST.Module{name: name}), do: "module '#{name}'"
  defp shown_name(%AST.Agent{name: name}), do: "agent '#{name}'"

  defp shown_token({kind, _at, name}) when kind in [:ident, :upper_ident], do: "'#{name}'"
  defp shown_token({kind, _at, _value}) when kind in [:int, :float], do: "a number"
  defp shown_token({:string, _at, _segments}), do: "a string"
  defp shown_token({kind, _at}), do: "'#{token_text(kind)}'"

  # ------------------------------------------------------------------
  # Tokens at the start of a line (spec §3.12)
  #
  # An expression can go on over a line break, except in four places: a call `(`, a type
  # argument `[`, and the operators `!` and `?` after an expression. At the start of a
  # line these belong to the next expression. `parse/2` notes which tokens are first on
  # their line.
  # ------------------------------------------------------------------

  defp register_line_initial_tokens(tokens) do
    {set, _} =
      Enum.reduce(tokens, {MapSet.new(), 0}, fn token, {set, prev_line} ->
        {line, col} = token_position(token)

        if line > prev_line do
          {MapSet.put(set, {line, col}), line}
        else
          {set, prev_line}
        end
      end)

    Process.put(:skein_parser_line_initial, set)
  end

  defp token_position({_, {line, col}}), do: {line, col}
  defp token_position({_, {line, col}, _}), do: {line, col}

  defp line_initial?({line, col}) do
    case Process.get(:skein_parser_line_initial) do
      %MapSet{} = set -> MapSet.member?(set, {line, col})
      _ -> false
    end
  end

  # ------------------------------------------------------------------
  # Module
  # ------------------------------------------------------------------

  defp parse_module([{:module, {line, col}} | rest], file) do
    with {:ok, name, rest} <- expect_upper_ident(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, declarations, rest} <- parse_declarations(rest, file, []),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      ast = %AST.Module{
        name: name,
        capabilities: [],
        declarations: declarations,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, ast, rest}
    end
  end

  defp parse_module([{:upper_ident, _, _} | _] = tokens, file), do: expect(:module, tokens, file)

  defp parse_module(tokens, file) do
    form = "module Name { ... }"

    {hint, fix_code} =
      case other_declaration(tokens) do
        {hint, nil} -> {hint, nil}
        _ -> {"A file holds one module or one agent, and all code is in it: #{form}", form}
      end

    single_error(token_location(tokens), file, %Error{
      code: "E0001",
      message: "Expected 'module', got #{describe_token(tokens)}",
      fix_hint: hint,
      fix_code: fix_code,
      span: token_span(tokens),
      fix_changes: if(fix_code, do: :code)
    })
  end

  # ------------------------------------------------------------------
  # Agent
  # ------------------------------------------------------------------

  defp parse_agent([{:agent, {line, col}} | rest], file) do
    with {:ok, name, rest} <- expect_upper_ident(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, agent_parts, rest} <-
           parse_agent_body(rest, file, %{
             capabilities: [],
             state: nil,
             phases: nil,
             handlers: [],
             fns: []
           }),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      ast = %AST.Agent{
        name: name,
        capabilities: agent_parts.capabilities,
        state: agent_parts.state || [],
        phases: agent_parts.phases,
        handlers: agent_parts.handlers,
        fns: agent_parts.fns,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, ast, rest}
    end
  end

  defp parse_agent_body([{:rbrace, _} | _] = tokens, _file, acc) do
    {:ok, acc, tokens}
  end

  defp parse_agent_body([{:eof, _} | _] = tokens, _file, acc) do
    {:ok, acc, tokens}
  end

  defp parse_agent_body([{:capability, _} | _] = tokens, file, acc) do
    case parse_capability(tokens, file) do
      {:ok, cap, rest} ->
        parse_agent_body(rest, file, %{acc | capabilities: acc.capabilities ++ [cap]})

      {:error, _} = error ->
        error
    end
  end

  defp parse_agent_body([{:ident, at, "state"} | rest], file, acc) do
    # A field of the state has the name of a parameter, which cannot be a reserved word
    with :ok <- once(acc.state, "state", "agent", at, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, fields, rest} <- parse_fields(rest, file, [], &expect_lower_ident/2),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      state_fields =
        Enum.map(fields, fn field ->
          %{field | meta: Map.put(field.meta, :file, file)}
        end)

      parse_agent_body(rest, file, %{acc | state: state_fields})
    end
  end

  defp parse_agent_body([{:enum, at}, {:upper_ident, _, "Phase"} | _] = tokens, file, acc) do
    with :ok <- once(acc.phases, "enum Phase", "agent", at, file),
         {:ok, enum_decl, rest} <- parse_enum_decl(tokens, file, :agent) do
      parse_agent_body(rest, file, %{acc | phases: enum_decl})
    else
      {:error, _} = error -> fix_changes_rules(error)
    end
  end

  defp parse_agent_body([{:on, _} | _] = tokens, file, acc) do
    case parse_agent_handler(tokens, file) do
      {:ok, handler, rest} ->
        parse_agent_body(rest, file, %{acc | handlers: acc.handlers ++ [handler]})

      {:error, _} = error ->
        error
    end
  end

  defp parse_agent_body([{:fn, _} | _] = tokens, file, acc) do
    case parse_fn(tokens, file) do
      {:ok, fn_decl, rest} ->
        parse_agent_body(rest, file, %{acc | fns: acc.fns ++ [fn_decl]})

      {:error, _} = error ->
        error
    end
  end

  defp parse_agent_body(tokens, file, _acc) do
    single_error(token_location(tokens), file, %Error{
      code: "E0001",
      message:
        "Expected a part of an agent (capability, state, enum Phase, on, fn), got " <>
          describe_token(tokens),
      fix_hint:
        "An agent holds capabilities, one 'state', one 'enum Phase', 'on' handlers and " <>
          "functions. Any other declaration goes into a module, next to the agent",
      span: token_span(tokens)
    })
  end

  # Parse agent event handler: on start(...) -> { ... } or on phase(Phase.X) -> { ... }
  defp parse_agent_handler([{:on, {line, col}} | rest], file) do
    case rest do
      [{:ident, _, "start"}, {:lparen, _} | rest2] ->
        # on start(params...) -> { ... }
        with {:ok, params, rest3} <- parse_params(rest2, file),
             {:ok, _rparen, rest3} <- expect(:rparen, rest3, file),
             {:ok, _arrow, rest3} <- expect(:arrow, rest3, file),
             {:ok, body, rest3} <- parse_block(rest3, file) do
          handler = %AST.AgentHandler{
            kind: :start,
            phase: nil,
            params: params,
            body: body,
            meta: %{line: line, col: col, file: file}
          }

          {:ok, handler, rest3}
        end

      [{:ident, _, "phase"}, {:lparen, _} | rest2] ->
        # on phase(Phase.VariantName) -> { ... }
        with {:ok, phase_ref, rest3} <- parse_phase_ref(rest2, file),
             {:ok, _rparen, rest3} <- expect(:rparen, rest3, file),
             {:ok, _arrow, rest3} <- expect(:arrow, rest3, file),
             {:ok, body, rest3} <- parse_block(rest3, file) do
          handler = %AST.AgentHandler{
            kind: :phase,
            phase: phase_ref,
            params: [],
            body: body,
            meta: %{line: line, col: col, file: file}
          }

          {:ok, handler, rest3}
        end

      [{:ident, at, "start"}, {next, _} | _] when next in [:arrow, :lbrace] ->
        missing_token_after_error("start", "()", at, file)

      [{:ident, _, "start"} | rest2] ->
        expect(:lparen, rest2, file)

      [{:ident, at, "phase"} | rest2] ->
        phase_without_parentheses_error(at, rest2, file)

      _ ->
        unexpected_token_error(rest, file, "'start' or 'phase' after 'on'")
    end
  end

  # `on phase Phase.Review -> {`, on one line: the fix puts the parentheses in.
  defp phase_without_parentheses_error(
         {line, col} = at,
         [
           {:upper_ident, _, "Phase"},
           {:dot, _},
           {:upper_ident, {line, name_col}, name},
           {next, _} | _
         ],
         file
       )
       when next in [:arrow, :lbrace] do
    single_error(at, file, %Error{
      code: "E0001",
      message: "'on phase' needs its phase in parentheses",
      fix_hint: "Write: on phase(Phase.#{name})",
      fix_code: "(Phase.#{name})",
      span: %{
        start: %{line: line, col: col + String.length("phase")},
        end: %{line: line, col: name_col + String.length(name)}
      },
      edit_kind: :replace,
      fix_changes: :code
    })
  end

  defp phase_without_parentheses_error(at, _tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "'on phase' needs its phase in parentheses",
      fix_hint: "Write: on phase(Phase.Name), with the name of the phase",
      fix_code: "on phase(Phase.Name)",
      fix_changes: :code
    })
  end

  # Parse Phase.VariantName reference
  defp parse_phase_ref(
         [{:upper_ident, _, "Phase"}, {:dot, _}, {:upper_ident, _, variant} | rest],
         _file
       ) do
    {:ok, variant, rest}
  end

  defp parse_phase_ref(tokens, file) do
    unexpected_token_error(tokens, file, "a phase reference (Phase.VariantName)")
  end

  # ------------------------------------------------------------------
  # Declarations (inside module body)
  # ------------------------------------------------------------------

  defp parse_declarations([{:rbrace, _} | _] = tokens, _file, acc) do
    {:ok, Enum.reverse(acc), tokens}
  end

  defp parse_declarations([{:eof, _} | _] = tokens, _file, acc) do
    {:ok, Enum.reverse(acc), tokens}
  end

  defp parse_declarations(tokens, file, acc) do
    case parse_declaration(tokens, file) do
      {:ok, decl, rest} ->
        parse_declarations(rest, file, [decl | acc])

      {:error, _} = error ->
        error
    end
  end

  defp parse_declaration([{:fn, _} | _] = tokens, file) do
    parse_fn(tokens, file)
  end

  defp parse_declaration([{:type, _} | _] = tokens, file) do
    parse_type_decl(tokens, file)
  end

  defp parse_declaration([{:enum, _} | _] = tokens, file) do
    parse_enum_decl(tokens, file, :module)
  end

  defp parse_declaration([{:capability, _} | _] = tokens, file) do
    parse_capability(tokens, file)
  end

  defp parse_declaration([{:handler, _} | _] = tokens, file) do
    parse_handler(tokens, file)
  end

  defp parse_declaration([{:tool, _} | _] = tokens, file) do
    parse_tool_decl(tokens, file)
  end

  defp parse_declaration([{:test, _} | _] = tokens, file) do
    parse_test_decl(tokens, file)
  end

  defp parse_declaration([{:scenario, _} | _] = tokens, file) do
    parse_scenario_decl(tokens, file)
  end

  defp parse_declaration([{:golden, _} | _] = tokens, file) do
    parse_golden_decl(tokens, file)
  end

  defp parse_declaration([{:supervisor, _} | _] = tokens, file) do
    parse_supervisor(tokens, file)
  end

  defp parse_declaration([{:agent, _} | _] = tokens, file) do
    parse_agent(tokens, file)
  end

  defp parse_declaration(tokens, file) do
    {hint, fix_code} =
      other_declaration(tokens) ||
        {"Begin with one of these words, or put the code into a fn", "fn name() -> Type { ... }"}

    single_error(token_location(tokens), file, %Error{
      code: "E0001",
      message:
        "Expected a declaration (fn, type, enum, capability, handler, tool, test, scenario, " <>
          "golden, supervisor, agent), got #{describe_token(tokens)}",
      fix_hint: hint,
      fix_code: fix_code,
      span: token_span(tokens),
      fix_changes: if(fix_code, do: :code)
    })
  end

  defp other_declaration([{:ident, _, word} | _]), do: @other_declarations[word]
  defp other_declaration([{word, _} | _]), do: @other_declarations[Atom.to_string(word)]
  defp other_declaration(_tokens), do: nil

  # ------------------------------------------------------------------
  # Capability declaration
  # ------------------------------------------------------------------

  defp parse_capability([{:capability, {line, col}} | rest], file) do
    case parse_dotted_ident(rest, file) do
      {:ok, kind, kind_span, rest} ->
        case rest do
          [{:lparen, _} | rest2] ->
            case parse_capability_params(rest2, file, []) do
              {:ok, params, {end_line, end_col}, rest3} ->
                params =
                  if kind == "tool.use",
                    do: Enum.map(params, &AST.to_tool_ref/1),
                    else: params

                cap = %AST.Capability{
                  kind: kind,
                  params: params,
                  meta: %{line: line, col: col, file: file},
                  kind_span: kind_span,
                  span: %{
                    start: %{line: line, col: col},
                    end: %{line: end_line, col: end_col + 1}
                  }
                }

                {:ok, cap, rest3}

              {:error, _} = error ->
                fix_changes_rules(error)
            end

          # `capability http.out "api.example.com"`
          [{token, at, value} | _] when token in [:string, :upper_ident] ->
            target = if match?([literal: _], value), do: inspect(value[:literal]), else: "..."

            single_error(at, file, %Error{
              code: "E0001",
              message: "The target of a capability is written in parentheses",
              fix_hint: "Write capability #{kind}(#{target})",
              fix_code: "capability #{kind}(#{target})",
              fix_changes: :rules
            })

          _ ->
            cap = %AST.Capability{
              kind: kind,
              params: [],
              meta: %{line: line, col: col, file: file},
              kind_span: kind_span,
              span: %{kind_span | start: %{line: line, col: col}}
            }

            {:ok, cap, rest}
        end

      {:error, _} = error ->
        fix_changes_rules(error)
    end
  end

  # Also returns the position of the closing bracket
  defp parse_capability_params([{:rparen, position} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), position, rest}
  end

  defp parse_capability_params([{:comma, _} | rest], file, acc) do
    parse_capability_params(rest, file, acc)
  end

  defp parse_capability_params(tokens, file, acc) do
    case parse_expression(tokens, file) do
      {:ok, expr, rest} ->
        parse_capability_params(rest, file, [expr | acc])

      {:error, _} = error ->
        error
    end
  end

  # Returns the dotted name and the source span it covers.
  defp parse_dotted_ident([{:ident, {line, col}, name} | rest], _file) do
    parse_dotted_ident_rest(rest, name, Error.span(line, col, String.length(name)))
  end

  # Handle keywords that can appear as capability kind prefixes (e.g., "tool.use")
  defp parse_dotted_ident([{:tool, {line, col}} | rest], _file) do
    parse_dotted_ident_rest(rest, "tool", Error.span(line, col, String.length("tool")))
  end

  defp parse_dotted_ident(tokens, file) do
    unexpected_token_error(tokens, file, "a capability kind (e.g., http.out)")
  end

  defp parse_dotted_ident_rest([{:dot, _}, {:ident, {line, col}, part} | rest], acc, span) do
    span = %{span | end: %{line: line, col: col + String.length(part)}}
    parse_dotted_ident_rest(rest, acc <> "." <> part, span)
  end

  defp parse_dotted_ident_rest(rest, acc, span) do
    {:ok, acc, span, rest}
  end

  # ------------------------------------------------------------------
  # Handler declaration
  # handler http GET "/path/:param" (req) -> { ... }
  # ------------------------------------------------------------------

  @http_methods ~w(GET POST PUT PATCH DELETE)

  defp parse_handler([{:handler, {line, col}} | rest], file) do
    with {:ok, source, rest} <- expect_lower_ident(rest, file) do
      case source do
        "http" ->
          parse_http_handler(rest, file, line, col)

        "queue" ->
          parse_queue_handler(rest, file, line, col)

        "schedule" ->
          parse_schedule_handler(rest, file, line, col)

        "topic" ->
          parse_topic_handler(rest, file, line, col)

        _ ->
          {:error,
           [
             %Error{
               code: "E0001",
               severity: :error,
               message:
                 "Unknown handler source '#{source}', expected 'http', 'queue', 'schedule', or 'topic'",
               location: %{file: file, line: line, col: col},
               fix_hint: "Use 'http', 'queue', 'schedule', or 'topic'",
               fix_code: "handler http GET \"/path\" (req) -> { ... }",
               fix_changes: :code
             }
           ]}
      end
    end
  end

  # handler http METHOD "/path" (param) -> { body }
  defp parse_http_handler(rest, file, line, col) do
    with {:ok, method, rest} <- expect_http_method(rest, file),
         {:ok, route, rest} <- parse_fixed_text(rest, file, "A route", "a route string"),
         {:ok, _lparen, rest} <- expect(:lparen, rest, file),
         {:ok, param, rest} <- expect_lower_ident(rest, file),
         {:ok, _rparen, rest} <- expect(:rparen, rest, file),
         {:ok, _arrow, rest} <- expect(:arrow, rest, file),
         {:ok, body, rest} <- parse_block(rest, file) do
      handler = %AST.Handler{
        source: "http",
        method: method,
        route: route,
        param: param,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, handler, rest}
    end
  end

  # handler queue "queue-name" (param) -> { body }
  defp parse_queue_handler(rest, file, line, col) do
    with {:ok, queue_name, rest} <-
           parse_fixed_text(rest, file, "The name of a queue", "a queue name string"),
         {:ok, _lparen, rest} <- expect(:lparen, rest, file),
         {:ok, param, rest} <- expect_lower_ident(rest, file),
         {:ok, _rparen, rest} <- expect(:rparen, rest, file),
         {:ok, _arrow, rest} <- expect(:arrow, rest, file),
         {:ok, body, rest} <- parse_block(rest, file) do
      handler = %AST.Handler{
        source: "queue",
        method: nil,
        route: queue_name,
        param: param,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, handler, rest}
    end
  end

  # handler schedule "cron-expr" () -> { body }
  defp parse_schedule_handler(rest, file, line, col) do
    with {:ok, cron_expr, rest} <-
           parse_fixed_text(rest, file, "The time of a schedule", "a cron string"),
         {:ok, _lparen, rest} <- expect(:lparen, rest, file) do
      # Schedule handlers may have an empty param list or a single param
      case rest do
        [{:rparen, _} | rest2] ->
          with {:ok, _arrow, rest3} <- expect(:arrow, rest2, file),
               {:ok, body, rest3} <- parse_block(rest3, file) do
            handler = %AST.Handler{
              source: "schedule",
              method: nil,
              route: cron_expr,
              param: nil,
              body: body,
              meta: %{line: line, col: col, file: file}
            }

            {:ok, handler, rest3}
          end

        _ ->
          with {:ok, param, rest2} <- expect_lower_ident(rest, file),
               {:ok, _rparen, rest2} <- expect(:rparen, rest2, file),
               {:ok, _arrow, rest2} <- expect(:arrow, rest2, file),
               {:ok, body, rest2} <- parse_block(rest2, file) do
            handler = %AST.Handler{
              source: "schedule",
              method: nil,
              route: cron_expr,
              param: param,
              body: body,
              meta: %{line: line, col: col, file: file}
            }

            {:ok, handler, rest2}
          end
      end
    end
  end

  # handler topic "topic-name" (param) -> { body }
  defp parse_topic_handler(rest, file, line, col) do
    with {:ok, topic_name, rest} <-
           parse_fixed_text(rest, file, "The name of a topic", "a topic name string"),
         {:ok, _lparen, rest} <- expect(:lparen, rest, file),
         {:ok, param, rest} <- expect_lower_ident(rest, file),
         {:ok, _rparen, rest} <- expect(:rparen, rest, file),
         {:ok, _arrow, rest} <- expect(:arrow, rest, file),
         {:ok, body, rest} <- parse_block(rest, file) do
      handler = %AST.Handler{
        source: "topic",
        method: nil,
        route: topic_name,
        param: param,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, handler, rest}
    end
  end

  defp expect_http_method([{:upper_ident, _, name} | rest], _file)
       when name in @http_methods do
    {:ok, String.downcase(name), rest}
  end

  defp expect_http_method(tokens, file) do
    unexpected_token_error(tokens, file, "an HTTP method (GET, POST, PUT, PATCH, DELETE)")
  end

  # ------------------------------------------------------------------
  # Tool declaration
  # tool DottedName { description: "..." input { ... } output { ... } errors { ... } implement { ... } }
  # ------------------------------------------------------------------

  defp parse_tool_decl([{:tool, {line, col}} | rest], file) do
    with {:ok, name, rest} <- parse_tool_name(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, tool_parts, rest} <-
           parse_tool_body(rest, file, %{
             description: nil,
             input: nil,
             output: nil,
             errors: nil,
             implement: nil
           }),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      cond do
        tool_parts.input == nil ->
          {:error,
           [
             %Error{
               code: "E0001",
               severity: :error,
               message: "Tool '#{name}' is missing required 'input' block",
               location: %{file: file, line: line, col: col},
               fix_hint: "Add an input block: input { field: Type }",
               fix_code: "input { field: Type }",
               fix_changes: :code
             }
           ]}

        tool_parts.output == nil ->
          {:error,
           [
             %Error{
               code: "E0001",
               severity: :error,
               message: "Tool '#{name}' is missing required 'output' block",
               location: %{file: file, line: line, col: col},
               fix_hint: "Add an output block: output { field: Type }",
               fix_code: "output { field: Type }",
               fix_changes: :code
             }
           ]}

        tool_parts.implement == nil ->
          {:error,
           [
             %Error{
               code: "E0001",
               severity: :error,
               message: "Tool '#{name}' is missing required 'implement' block",
               location: %{file: file, line: line, col: col},
               fix_hint: "Add an implement block: implement { ... }",
               fix_code: "implement { ... }",
               fix_changes: :code
             }
           ]}

        true ->
          tool = %AST.ToolDecl{
            name: name,
            description: tool_parts.description,
            input: tool_parts.input,
            output: tool_parts.output,
            errors: tool_parts.errors || [],
            implement: tool_parts.implement,
            meta: %{line: line, col: col, file: file}
          }

          {:ok, tool, rest}
      end
    end
  end

  # Parse dotted tool name: UpperIdent ("." UpperIdent)*
  defp parse_tool_name([{:upper_ident, _, name} | rest], file) do
    parse_tool_name_rest(rest, file, name)
  end

  defp parse_tool_name(tokens, file) do
    unexpected_token_error(
      tokens,
      file,
      "a tool name (e.g., CreateRefund or Stripe.CreateRefund)"
    )
  end

  defp parse_tool_name_rest([{:dot, _}, {:upper_ident, _, part} | rest], file, acc) do
    parse_tool_name_rest(rest, file, acc <> "." <> part)
  end

  defp parse_tool_name_rest(rest, _file, acc) do
    {:ok, acc, rest}
  end

  # Parse tool body: description, input, output, errors, implement blocks
  defp parse_tool_body([{:rbrace, _} | _] = tokens, _file, acc) do
    {:ok, acc, tokens}
  end

  defp parse_tool_body([{:eof, _} | _] = tokens, _file, acc) do
    {:ok, acc, tokens}
  end

  defp parse_tool_body([{:ident, at, "description"}, {:colon, _} | rest], file, acc) do
    with :ok <- once(acc.description, "description", "tool", at, file),
         {:ok, description, rest} <-
           parse_fixed_text(rest, file, "The description of a tool", "a description string") do
      parse_tool_body(rest, file, %{acc | description: description})
    end
  end

  defp parse_tool_body([{:ident, at, "input"}, {:lbrace, _} | rest], file, acc) do
    with :ok <- once(acc.input, "input", "tool", at, file),
         {:ok, fields, rest} <- parse_fields(rest, file, []),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      parse_tool_body(rest, file, %{acc | input: fields})
    end
  end

  defp parse_tool_body([{:ident, at, "output"}, {:lbrace, _} | rest], file, acc) do
    with :ok <- once(acc.output, "output", "tool", at, file),
         {:ok, fields, rest} <- parse_fields(rest, file, []),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      parse_tool_body(rest, file, %{acc | output: fields})
    end
  end

  defp parse_tool_body([{:ident, at, "errors"}, {:lbrace, _} | rest], file, acc) do
    with :ok <- once(acc.errors, "errors", "tool", at, file),
         {:ok, names, rest} <- parse_error_names(rest, file, []) do
      parse_tool_body(rest, file, %{acc | errors: names})
    end
  end

  defp parse_tool_body([{:implement, _}, {:colon, at} | _], file, _acc),
    do: colon_before_brace_error("implement", at, file)

  defp parse_tool_body([{:implement, at} | rest], file, acc) do
    with :ok <- once(acc.implement, "implement", "tool", at, file),
         {:ok, block, rest} <- parse_block(rest, file) do
      parse_tool_body(rest, file, %{acc | implement: block})
    end
  end

  # Rules about approval or rate limits in a tool are something that people ask for, and
  # nothing would enforce them, so this says more than "unexpected token".
  defp parse_tool_body([{:ident, {line, col}, "policy"} | _], file, _acc) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Tool 'policy' blocks are not part of the language",
         location: %{file: file, line: line, col: col},
         fix_hint:
           "Delete the policy block. Tool sections are: description, input, output, errors, implement",
         fix_code: nil
       }
     ]}
  end

  # A section with a token missing after its name. The error says which token.
  defp parse_tool_body([{:ident, {line, col}, "description"} | _], file, _acc) do
    missing_token_after_error("description", ":", {line, col}, file)
  end

  defp parse_tool_body([{:ident, _, section}, {:colon, at} | _], file, _acc)
       when section in ["input", "output", "errors"],
       do: colon_before_brace_error(section, at, file)

  defp parse_tool_body([{:ident, {line, col}, section} | _], file, _acc)
       when section in ["input", "output", "errors"] do
    missing_token_after_error(section, "{", {line, col}, file)
  end

  defp parse_tool_body(tokens, file, _acc) do
    unexpected_token_error(
      tokens,
      file,
      "a tool section (description, input, output, errors, implement)"
    )
  end

  defp colon_before_brace_error(section, {line, col} = at, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected '{', got ':'",
      fix_hint: "Remove the ':': the '{' comes right after '#{section}'",
      fix_code: "",
      span: Error.span(line, col, 1),
      edit_kind: :replace,
      fix_changes: :code
    })
  end

  # Parse error names: UpperIdent ("," UpperIdent)* "}"
  defp parse_error_names([{:rbrace, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_error_names([{:comma, _} | rest], file, acc) do
    parse_error_names(rest, file, acc)
  end

  defp parse_error_names([{:upper_ident, _, name} | rest], file, acc) do
    parse_error_names(rest, file, [name | acc])
  end

  defp parse_error_names(tokens, file, _acc) do
    unexpected_token_error(tokens, file, "an error type name")
  end

  # ------------------------------------------------------------------
  # Test declaration
  # test "description" { body }
  # ------------------------------------------------------------------

  defp parse_test_decl([{:test, {line, col}} | rest], file) do
    with {:ok, description, rest} <-
           parse_fixed_text(rest, file, "The name of a test", "a test description string"),
         {:ok, body, rest} <- parse_block(rest, file) do
      test_node = %AST.Test{
        description: description,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, test_node, rest}
    end
  end

  # A text that is there before the program runs, so no value can be in it.
  defp parse_fixed_text([{:string, {line, col}, segments} | rest], file, what, _expected) do
    if List.keymember?(segments, :interpolation, 0) do
      {:error,
       [
         %Error{
           code: "E0001",
           severity: :error,
           message: "#{what} is a fixed text and cannot hold a value with '${...}'",
           location: %{file: file, line: line, col: col},
           fix_hint: "Write the text itself, or '\\${' for these two signs",
           fix_code: nil
         }
       ]}
    else
      {:ok, Enum.map_join(segments, fn {:literal, text} -> text end), rest}
    end
  end

  defp parse_fixed_text(tokens, file, _what, expected),
    do: unexpected_token_error(tokens, file, expected)

  # ------------------------------------------------------------------
  # Scenario declaration
  # scenario "description" { given { k: v, ... } expect { assertions } }
  # ------------------------------------------------------------------

  defp parse_scenario_decl([{:scenario, {line, col}} | rest], file) do
    with {:ok, description, rest} <-
           parse_fixed_text(rest, file, "The name of a test", "a scenario description string"),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, items, rest} <-
           parse_scenario_items(rest, file, %{capabilities: [], given_vars: [], expect_body: nil}),
         :ok <- require_expect_block(items.expect_body, {line, col}, file) do
      scenario = %AST.Scenario{
        description: description,
        capabilities: Enum.reverse(items.capabilities),
        given_vars: items.given_vars,
        expect_body: items.expect_body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, scenario, rest}
    end
  end

  defp require_expect_block(%AST.Block{}, _position, _file), do: :ok

  defp require_expect_block(nil, {line, col}, file) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "This scenario has no 'expect' block, so it checks nothing",
         location: %{file: file, line: line, col: col},
         fix_hint: "Add an 'expect' block with what must be true",
         fix_code: "expect { assert ... }",
         fix_changes: :code
       }
     ]}
  end

  # scenario_item = capability_envelope | given_block | expect_block
  # Items may appear in any order; the closing '}' ends the scenario.
  defp parse_scenario_items([{:rbrace, _} | rest], _file, acc) do
    {:ok, acc, rest}
  end

  defp parse_scenario_items([{:capability, _} | _] = tokens, file, acc) do
    with {:ok, cap, rest} <- parse_scenario_capability(tokens, file) do
      parse_scenario_items(rest, file, %{acc | capabilities: [cap | acc.capabilities]})
    end
  end

  defp parse_scenario_items([{:ident, _, "given"} | _] = tokens, file, acc) do
    with {:ok, given_vars, rest} <- parse_given_block(tokens, file) do
      parse_scenario_items(rest, file, %{acc | given_vars: acc.given_vars ++ given_vars})
    end
  end

  defp parse_scenario_items([{:ident, {line, col}, "expect"} | _], file, %{expect_body: %{}}) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "This scenario has a second 'expect' block",
         location: %{file: file, line: line, col: col},
         fix_hint: "Move its assertions into the first one: a scenario has one 'expect' block",
         fix_code: nil
       }
     ]}
  end

  defp parse_scenario_items([{:ident, _, "expect"} | _] = tokens, file, acc) do
    with {:ok, expect_body, rest} <- parse_expect_block(tokens, file) do
      parse_scenario_items(rest, file, %{acc | expect_body: expect_body})
    end
  end

  # In a `test` the assertions are not in a block, so people write them like that here
  # too. The error sends them to `expect`.
  defp parse_scenario_items(tokens, file, _acc) do
    {line, col} = token_location(tokens)

    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message:
           "Expected a 'capability' envelope, 'given', or 'expect', got #{describe_token(tokens)}",
         location: %{file: file, line: line, col: col},
         fix_hint:
           "Scenario bodies hold capability envelopes, 'given' seeds, and one " <>
             "'expect' block — assertions go inside expect { assert ... }",
         fix_code: "expect { ... }",
         span: token_span(tokens),
         fix_changes: :code
       }
     ]}
  end

  # A scenario capability may open a nested envelope: `capability K(args) { ... }`
  # whose body holds nested capabilities and/or a single `implement` block.
  defp parse_scenario_capability(tokens, file) do
    with {:ok, %AST.Capability{} = cap, rest} <- parse_capability(tokens, file) do
      case rest do
        [{:ident, {l, c}, "via"} | _] ->
          via_not_supported_error(l, c, file)

        [{:lbrace, _} | rest2] ->
          with {:ok, nested, implement, rest3} <-
                 parse_envelope_body(rest2, file, [], nil) do
            {:ok, %{cap | nested: Enum.reverse(nested), implement: implement}, rest3}
          end

        _ ->
          {:ok, %{cap | nested: [], implement: nil}, rest}
      end
    end
  end

  # Body of a capability envelope: nested `capability` declarations and at most
  # one `implement` provider block, in any order, until the closing '}'.
  defp parse_envelope_body([{:rbrace, _} | rest], _file, nested, implement) do
    {:ok, nested, implement, rest}
  end

  defp parse_envelope_body([{:capability, _} | _] = tokens, file, nested, implement) do
    with {:ok, cap, rest} <- parse_scenario_capability(tokens, file) do
      parse_envelope_body(rest, file, [cap | nested], implement)
    end
  end

  defp parse_envelope_body([{:implement, {line, col}} | _], file, _nested, implement)
       when implement != nil do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "A capability envelope may contain at most one 'implement' block",
         location: %{file: file, line: line, col: col},
         context: nil,
         fix_hint: "Remove the duplicate 'implement' block",
         fix_code: "implement(...) -> Type { ... }",
         fix_changes: :code
       }
     ]}
  end

  defp parse_envelope_body([{:implement, _} | _] = tokens, file, nested, nil) do
    with {:ok, impl, rest} <- parse_capability_implement(tokens, file) do
      parse_envelope_body(rest, file, nested, impl)
    end
  end

  defp parse_envelope_body(tokens, file, _nested, _implement) do
    unexpected_token_error(tokens, file, "a nested 'capability' or an 'implement' block")
  end

  # implement(params) -> ReturnType { body }
  defp parse_capability_implement([{:implement, {line, col}} | rest], file) do
    with {:ok, _lparen, rest} <- expect(:lparen, rest, file),
         {:ok, params, rest} <- parse_params(rest, file),
         {:ok, _rparen, rest} <- expect(:rparen, rest, file),
         {:ok, _arrow, rest} <- expect(:arrow, rest, file),
         {:ok, return_type, rest} <- parse_type_expr(rest, file),
         {:ok, body, rest} <- parse_block(rest, file) do
      impl = %AST.CapabilityImplement{
        params: params,
        return_type: return_type,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, impl, rest}
    end
  end

  defp via_not_supported_error(line, col, file) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message:
           "'via' is not a Skein construct; scenarios control effects with a nested capability envelope, not 'via'",
         location: %{file: file, line: line, col: col},
         context: nil,
         fix_hint:
           "Replace the 'via' binding with a nested capability envelope and an 'implement' block",
         fix_code:
           "capability http.out(\"host\") {\n  implement(req: HttpRequest) -> Result[HttpResponse, HttpError] { ... }\n}",
         fix_changes: :rules
       }
     ]}
  end

  # Parse given { key: expr, key: expr, ... }
  defp parse_given_block([{:ident, _, "given"}, {:lbrace, _} | rest], file) do
    parse_given_vars(rest, file, [])
  end

  defp parse_given_block(tokens, file) do
    unexpected_token_error(tokens, file, "'given'")
  end

  defp parse_given_vars([{:rbrace, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_given_vars([{:comma, _} | rest], file, acc) do
    parse_given_vars(rest, file, acc)
  end

  defp parse_given_vars(tokens, file, acc) do
    with {:ok, name, rest} <- expect_lower_ident(tokens, file),
         {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, value, rest} <- parse_expression(rest, file) do
      parse_given_vars(rest, file, [{name, value} | acc])
    end
  end

  # Parse expect { assert expr, assert expr, ... }
  defp parse_expect_block([{:ident, _, "expect"}, {:lbrace, _} | rest], file) do
    case parse_block_body(rest, file, []) do
      {:ok, exprs, rest2} ->
        block = %AST.Block{
          expressions: exprs,
          meta: meta_from_tokens(rest, file)
        }

        {:ok, block, rest2}

      {:error, _} = error ->
        error
    end
  end

  defp parse_expect_block(tokens, file) do
    unexpected_token_error(tokens, file, "'expect'")
  end

  # ------------------------------------------------------------------
  # Golden declaration
  # golden "description" from trace "file" { body }
  # ------------------------------------------------------------------

  defp parse_golden_decl([{:golden, {line, col}} | rest], file) do
    with {:ok, description, rest} <-
           parse_fixed_text(rest, file, "The name of a test", "a golden test description string"),
         {:ok, _from, rest} <- expect_ident_value(rest, file, "from"),
         {:ok, _trace, rest} <- expect_ident_value(rest, file, "trace"),
         {:ok, trace_file, rest} <-
           parse_fixed_text(rest, file, "The name of a trace file", "a trace file string"),
         {:ok, body, rest} <- parse_block(rest, file) do
      golden = %AST.Golden{
        description: description,
        trace_file: trace_file,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, golden, rest}
    end
  end

  # Expect a specific identifier value (for parsing contextual keywords like "from", "trace")
  defp expect_ident_value([{:ident, _, value} | rest], _file, value) do
    {:ok, value, rest}
  end

  defp expect_ident_value(tokens, file, expected) do
    unexpected_token_error(tokens, file, "'#{expected}'")
  end

  # ------------------------------------------------------------------
  # Function declaration
  # ------------------------------------------------------------------

  defp parse_fn([{:fn, {line, col}} | rest], file) do
    with {:ok, name, rest} <- expect_lower_ident(rest, file),
         {:ok, _lparen, rest} <- expect(:lparen, rest, file),
         {:ok, params, rest} <- parse_params(rest, file),
         {:ok, _rparen, rest} <- expect(:rparen, rest, file),
         :ok <- expect_return_type(name, rest, file),
         {:ok, _arrow, rest} <- expect(:arrow, rest, file),
         {:ok, return_type, rest} <- parse_type_expr(rest, file),
         {:ok, body, rest} <- parse_block(rest, file) do
      fn_node = %AST.Fn{
        name: name,
        params: params,
        return_type: return_type,
        body: body,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, fn_node, rest}
    end
  end

  # ------------------------------------------------------------------
  # Parameters
  # ------------------------------------------------------------------

  defp expect_return_type(name, [{:lbrace, at} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected '->' and the type that '#{name}' gives, got '{'",
      fix_hint: "Write the type of the last expression before the '{': -> Type",
      fix_code: "-> Type",
      span: token_span(tokens),
      fix_changes: :code
    })
  end

  defp expect_return_type(_name, _tokens, _file), do: :ok

  defp parse_params([{:rparen, _} | _] = tokens, _file) do
    {:ok, [], tokens}
  end

  defp parse_params(tokens, file) do
    parse_params_list(tokens, file, [])
  end

  defp parse_params_list(tokens, file, acc) do
    with :ok <- expect_name_before_type(tokens, file),
         {:ok, name, rest} <- expect_lower_ident(tokens, file),
         {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, type, rest} <- parse_type_expr(rest, file) do
      param = %AST.Field{
        name: name,
        type: type,
        annotations: [],
        meta: meta_from_tokens(tokens, file)
      }

      case rest do
        [{:comma, _} | rest2] ->
          parse_params_list(rest2, file, [param | acc])

        [{:eq, at} | _] ->
          single_error(at, file, %Error{
            code: "E0001",
            message: "The parameter '#{name}' cannot have a default value",
            fix_hint: "Remove the '=' and the value after it. Every call gives all arguments",
            span: token_span(rest)
          })

        _ ->
          {:ok, Enum.reverse([param | acc]), rest}
      end
    end
  end

  # ------------------------------------------------------------------
  # Type expressions
  # ------------------------------------------------------------------

  # `type T { a: b: Int }`: the type is missing, and this is the name of the next field
  defp parse_type_expr([{:ident, _, _}, {:colon, _} | _] = tokens, file),
    do: unexpected_token_error(tokens, file, "a type name")

  # No type starts with a small letter. The analyzer knows all types, so it says which one is
  # meant (E0024).
  defp parse_type_expr([{kind, {line, col}, name} | rest], file)
       when kind in [:upper_ident, :ident] do
    # Check for parameterized type: Type[A, B]. For the lexer `list` in `list[Int]` is a value.
    case rest do
      [{bracket, _} | rest2] when bracket in [:lbracket, :lbracket_after_value] ->
        case parse_type_params(rest2, file, []) do
          {:ok, params, rest3} ->
            type = %AST.TypeRef{
              name: name,
              params: params,
              meta: %{line: line, col: col, file: file}
            }

            end_of_type(type, rest3, file)

          {:error, _} = error ->
            error
        end

      [{:lt, at} | _] ->
        single_error(at, file, %Error{
          code: "E0001",
          message: "Expected '[' after the type '#{name}', got '<'",
          fix_hint: "Write [ and ] around the types in it, as in List[Int], and not < and >",
          span: token_span(rest)
        })

      _ ->
        type = %AST.TypeRef{
          name: name,
          params: [],
          meta: %{line: line, col: col, file: file}
        }

        end_of_type(type, rest, file)
    end
  end

  defp parse_type_expr(tokens, file) do
    unexpected_token_error(tokens, file, "a type name")
  end

  @nothing ~w(null nil undefined none None)

  # Other languages have `String?`, `String | null` and `String | Int`
  defp end_of_type(type, [{sign, at} | behind] = rest, file)
       when sign in [:question, :pipe_single] do
    text = type_text(type)

    can_be_missing =
      case behind do
        _ when sign == :question -> text
        [{_, _, other} | _] when text in @nothing -> other
        [{_, _, other} | _] when other in @nothing -> text
        _ -> nil
      end

    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected the end of the type '#{text}', got '#{token_text(sign)}'",
      fix_hint:
        if(can_be_missing,
          do: @can_be_missing <> "Option[#{can_be_missing}]",
          else:
            "What can be several things is an enum, as in enum Name { Open Paid(at: Instant) }"
        ),
      span: token_span(rest)
    })
  end

  defp end_of_type(type, rest, _file), do: {:ok, type, rest}

  # `String[]` is a list in other languages, so do not read it as String
  defp parse_type_params([{:rbracket, {line, col}} | _rest], file, []) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "There is no type between '[' and ']'",
         location: %{file: file, line: line, col: col},
         fix_hint:
           "Write the type, as in 'List[String]' for a list of texts, or delete the brackets"
       }
     ]}
  end

  defp parse_type_params([{:rbracket, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_type_params([{:comma, _} | rest], file, acc) do
    parse_type_params(rest, file, acc)
  end

  defp parse_type_params(tokens, file, acc) do
    case parse_type_expr(tokens, file) do
      {:ok, type, rest} -> parse_type_params(rest, file, [type | acc])
      {:error, _} = error -> error
    end
  end

  # ------------------------------------------------------------------
  # Type declaration
  # ------------------------------------------------------------------

  defp parse_type_decl([{:type, {line, col}} | rest], file) do
    with {:ok, name, rest} <- expect_upper_ident(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, fields, rest} <- parse_fields(rest, file, []),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      type_decl = %AST.TypeDecl{
        name: name,
        fields: fields,
        constraints: [],
        meta: %{line: line, col: col, file: file}
      }

      {:ok, type_decl, rest}
    end
  end

  defp parse_fields(tokens, file, acc, expect_name \\ &expect_field_name/2)

  defp parse_fields([{:rbrace, _} | _] = tokens, _file, acc, _expect_name) do
    {:ok, Enum.reverse(acc), tokens}
  end

  defp parse_fields(tokens, file, acc, expect_name) do
    with :ok <- expect_name_before_type(tokens, file),
         {:ok, name, rest} <- expect_name.(tokens, file),
         {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, type, rest} <- parse_type_expr(rest, file),
         {:ok, annotations, rest} <- parse_annotations(rest, file) do
      field = %AST.Field{
        name: name,
        type: type,
        annotations: annotations,
        meta: meta_from_tokens(tokens, file)
      }

      rest |> skip_comma() |> parse_fields(file, [field | acc], expect_name)
    end
  end

  defp parse_annotations([{:at, _}, {:ident, position, name} | rest], file),
    do: parse_annotation(name, position, rest, file)

  # A keyword can be the name of an annotation, as in `@description`
  defp parse_annotations([{:at, _}, {keyword, position} | rest], file)
       when keyword in [:description, :input, :output, :errors, :implement],
       do: parse_annotation(Atom.to_string(keyword), position, rest, file)

  defp parse_annotations(tokens, _file), do: {:ok, [], tokens}

  defp parse_annotation(name, {line, col}, rest, file) do
    with {:ok, value, rest} <- parse_annotation_value(rest, file),
         {:ok, more, rest} <- parse_annotations(rest, file) do
      annotation = %AST.Annotation{
        name: name,
        value: value,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, [annotation | more], rest}
    end
  end

  defp parse_annotation_value([{:lparen, _} | rest], file) do
    with {:ok, value, rest} <- parse_expression(rest, file),
         {:ok, _rparen, rest} <- expect(:rparen, rest, file) do
      {:ok, value, rest}
    end
  end

  defp parse_annotation_value(tokens, _file), do: {:ok, nil, tokens}

  # ------------------------------------------------------------------
  # Enum declaration
  # ------------------------------------------------------------------

  # `owner` is what the enum is in. In an agent it is `enum Phase`, the only one with arrows.
  defp parse_enum_decl([{:enum, {line, col}} | rest], file, owner) do
    with {:ok, name, rest} <- expect_upper_ident(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, variants, rest} <- parse_variants(rest, file, owner, []),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      enum_decl = %AST.EnumDecl{
        name: name,
        variants: variants,
        transitions: [],
        meta: %{line: line, col: col, file: file}
      }

      {:ok, enum_decl, rest}
    end
  end

  defp parse_variants([{:rbrace, _} | _] = tokens, _file, _owner, acc) do
    {:ok, Enum.reverse(acc), tokens}
  end

  defp parse_variants([{:upper_ident, {line, col}, name} | rest], file, owner, acc) do
    with {:ok, transitions, rest} <- parse_optional_transitions(rest, file, owner),
         {:ok, fields, rest} <- parse_optional_variant_fields(rest, file) do
      variant = %AST.Variant{
        name: name,
        fields: fields,
        transitions: transitions,
        meta: %{line: line, col: col, file: file}
      }

      rest |> skip_comma() |> parse_variants(file, owner, [variant | acc])
    end
  end

  defp parse_variants([{:arrow, at} | _] = tokens, file, :module, [_ | _]) do
    single_error(at, file, %Error{
      code: "E0001",
      message:
        "This arrow has no meaning: only the phases of an agent have arrows, and this is " <>
          "not the 'enum Phase' of an agent",
      fix_hint:
        "Remove the arrow and its list. If these are the phases of an agent, move them " <>
          "into the agent, as its 'enum Phase'",
      fix_changes: :rules,
      span: token_span(tokens)
    })
  end

  defp parse_variants(tokens, file, _owner, _acc) do
    unexpected_token_error(tokens, file, "a variant name")
  end

  defp parse_optional_transitions([{:arrow, _} | rest], file, :agent) do
    with {:ok, _lbracket, rest} <- expect(:lbracket, rest, file),
         do: parse_transition_targets(rest, file, [])
  end

  defp parse_optional_transitions([{sign, _} | _] = tokens, file, :agent)
       when sign in [:colon, :eq],
       do: expect(:arrow, tokens, file)

  defp parse_optional_transitions(rest, _file, _owner), do: {:ok, [], rest}

  defp parse_transition_targets([{:rbracket, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_transition_targets([{:comma, _} | rest], file, acc) do
    parse_transition_targets(rest, file, acc)
  end

  # The next phase begins here, or the enum ends, so the list should have ended before.
  defp parse_transition_targets([{:upper_ident, _, _name}, {:arrow, _} | _] = tokens, file, _acc),
    do: expect(:rbracket, tokens, file)

  defp parse_transition_targets([{token, _} | _] = tokens, file, _acc)
       when token in [:rbrace, :eof],
       do: expect(:rbracket, tokens, file)

  # As it is written in `transition(Phase.Done)`
  defp parse_transition_targets(
         [{:upper_ident, {line, col}, "Phase"}, {:dot, _}, {:upper_ident, {line, at}, name} | _],
         file,
         _acc
       ) do
    single_error({line, col}, file, %Error{
      code: "E0001",
      message: "A list of phases has their names alone, and not 'Phase.#{name}'",
      fix_hint: "Write '#{name}'",
      fix_code: name,
      span: Error.span(line, col, at - col + String.length(name)),
      edit_kind: :replace,
      fix_changes: :rules
    })
  end

  defp parse_transition_targets([{:upper_ident, _, name} | rest], file, acc) do
    parse_transition_targets(rest, file, [name | acc])
  end

  defp parse_transition_targets(tokens, file, _acc) do
    single_error(token_location(tokens), file, %Error{
      code: "E0001",
      message: "Expected the name of a phase or ']', got #{describe_token(tokens)}",
      fix_hint: "Write the names of phases, with commas: [Review, Done]",
      span: token_span(tokens)
    })
  end

  defp parse_optional_variant_fields([{:lparen, _} | rest], file),
    do: parse_variant_fields(rest, file, [])

  defp parse_optional_variant_fields(tokens, _file), do: {:ok, [], tokens}

  defp parse_variant_fields([{:rparen, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_variant_fields([{:comma, _} | rest], file, acc) do
    parse_variant_fields(rest, file, acc)
  end

  defp parse_variant_fields(tokens, file, acc) do
    with {:ok, name, rest} <- expect_lower_ident(tokens, file),
         {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, type, rest} <- parse_type_expr(rest, file),
         {:ok, annotations, rest} <- parse_annotations(rest, file) do
      field = %AST.Field{
        name: name,
        type: type,
        annotations: annotations,
        meta: meta_from_tokens(tokens, file)
      }

      parse_variant_fields(rest, file, [field | acc])
    end
  end

  # ------------------------------------------------------------------
  # Supervisor declaration
  # ------------------------------------------------------------------

  defp parse_supervisor([{:supervisor, {line, col}} | rest], file) do
    with {:ok, name, rest} <- expect_upper_ident(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, children, strategy, max_restarts, rest} <-
           parse_supervisor_body(rest, file, [], nil, nil),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      {max_restarts, max_restarts_span} = max_restarts || {nil, nil}

      supervisor = %AST.Supervisor{
        name: name,
        children: children,
        strategy: strategy,
        max_restarts: max_restarts,
        max_restarts_span: max_restarts_span,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, supervisor, rest}
    end
  end

  # Parse the body of a supervisor: children, strategy, max_restarts (in any order).
  # The last two are nil until they are read. `max_restarts` is then
  # `{{count, period}, span}`.
  defp parse_supervisor_body([{:rbrace, _} | _] = tokens, _file, children, strategy, max_restarts) do
    {:ok, Enum.reverse(children), strategy, max_restarts, tokens}
  end

  defp parse_supervisor_body(
         [{:ident, _, "child"} | _] = tokens,
         file,
         children,
         strategy,
         max_restarts
       ) do
    case parse_child_decl(tokens, file) do
      {:ok, child, rest} ->
        parse_supervisor_body(rest, file, [child | children], strategy, max_restarts)

      {:error, _} = error ->
        error
    end
  end

  defp parse_supervisor_body(
         [{:ident, at, "strategy"}, {:colon, _} | _],
         file,
         _children,
         strategy,
         _max_restarts
       )
       when strategy != nil,
       do: given_twice_error("strategy", "supervisor", at, file)

  defp parse_supervisor_body(
         [{:ident, at, "max_restarts"}, {:colon, _} | _],
         file,
         _children,
         _strategy,
         max_restarts
       )
       when max_restarts != nil,
       do: given_twice_error("max_restarts", "supervisor", at, file)

  defp parse_supervisor_body(
         [{:ident, _, "strategy"}, {:colon, _}, {:ident, _, strategy_name} | rest],
         file,
         children,
         _strategy,
         max_restarts
       )
       when strategy_name in ["one_for_one", "one_for_all", "rest_for_one"] do
    strategy = String.to_atom(strategy_name)
    parse_supervisor_body(rest, file, children, strategy, max_restarts)
  end

  # max_restarts: N per Ns. The analyzer says that a negative number is wrong (E0041).
  defp parse_supervisor_body(
         [{:ident, _, "max_restarts"}, {:colon, _} | rest],
         file,
         children,
         strategy,
         _max_restarts
       ) do
    with {:ok, count, [{:ident, _, "per"} | after_per]} <- signed_int(rest),
         {:ok, period, [{:ident, {end_line, s_col}, "s"} | after_s]} <- signed_int(after_per) do
      {line, col} = token_location(rest)
      span = %{start: %{line: line, col: col}, end: %{line: end_line, col: s_col + 1}}
      parse_supervisor_body(after_s, file, children, strategy, {{count, period}, span})
    else
      _ -> unexpected_token_error(rest, file, "'N per Ns' (e.g., 3 per 60s)", "3 per 60s")
    end
  end

  # An entry with a wrong or missing token after its name. The error says which token.
  defp parse_supervisor_body(
         [{:ident, _, "strategy"}, {:colon, _} | rest],
         file,
         _children,
         _strategy,
         _max_restarts
       ) do
    strategy_error(rest, file)
  end

  defp parse_supervisor_body(
         [{:ident, {line, col}, "strategy"} | _],
         file,
         _children,
         _strategy,
         _max_restarts
       ) do
    missing_token_after_error("strategy", ":", {line, col}, file)
  end

  defp parse_supervisor_body(
         [{:ident, {line, col}, "max_restarts"} | _],
         file,
         _children,
         _strategy,
         _max_restarts
       ) do
    missing_token_after_error("max_restarts", ":", {line, col}, file)
  end

  defp parse_supervisor_body(tokens, file, _children, _strategy, _max_restarts) do
    unexpected_token_error(
      tokens,
      file,
      "a supervisor body element (child, strategy:, max_restarts:)"
    )
  end

  defp signed_int([{:minus, _}, {:int, _, number} | rest]), do: {:ok, -number, rest}
  defp signed_int([{:int, _, number} | rest]), do: {:ok, number, rest}
  defp signed_int(_tokens), do: :error

  # A word that begins the next entry is no wrong strategy: the strategy is missing.
  defp strategy_error([{:ident, _, name} | _] = tokens, file)
       when name in ["child", "max_restarts"],
       do: missing_strategy_error(tokens, file)

  defp strategy_error([{:ident, _, "strategy"}, {:colon, _} | _] = tokens, file),
    do: missing_strategy_error(tokens, file)

  defp strategy_error([{kind, {line, col}, word} | _], file)
       when kind in [:ident, :upper_ident] do
    {:error,
     [
       %Error{
         code: "E0040",
         severity: :error,
         message:
           "Invalid supervisor strategy '#{word}', expected one_for_one, one_for_all, or rest_for_one",
         location: %{file: file, line: line, col: col},
         fix_hint: "Use one of: one_for_one, one_for_all, rest_for_one",
         fix_code: "one_for_one",
         span: Error.span(line, col, String.length(word)),
         edit_kind: :replace,
         fix_changes: :code
       }
     ]}
  end

  defp strategy_error(tokens, file), do: missing_strategy_error(tokens, file)

  defp missing_strategy_error(tokens, file) do
    unexpected_token_error(
      tokens,
      file,
      "a supervisor strategy (one_for_one, one_for_all, rest_for_one)",
      "one_for_one"
    )
  end

  @restart_policies ~w(permanent transient temporary)

  # Parse a child declaration: child Agent, or child Agent { name: value }
  defp parse_child_decl([{:ident, {line, col}, "child"} | rest], file) do
    with :ok <- expect_no_module(rest, file),
         {:ok, target, rest} <- expect_upper_ident(rest, file),
         :ok <- expect_no_parentheses(target, rest, file),
         {:ok, options, restart, rest} <- parse_child_block(rest, file) do
      child = %AST.Child{
        target: target,
        options: options,
        restart: restart,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, child, rest}
    end
  end

  # `child Billing.Clerk`: an agent of another module.
  defp expect_no_module(
         [{:upper_ident, at, module}, {:dot, _}, {:upper_ident, _, agent} | _],
         file
       ) do
    single_error(at, file, %Error{
      code: "E0047",
      message: "'#{module}.#{agent}' cannot be a child: a child is an agent of the same module",
      fix_hint:
        "If this module declares the agent, write: child #{agent}. If '#{module}' does, " <>
          "move the supervisor to that module"
    })
  end

  defp expect_no_module(_tokens, _file), do: :ok

  # `child AgentPool(Clerk)`: a pool of agents that are started on demand.
  defp expect_no_parentheses(
         target,
         [{:lparen, at}, {:upper_ident, _, agent}, {next, _} | _],
         file
       )
       when next in [:rparen, :comma] do
    more = if next == :comma, do: ", ...", else: ""

    single_error(at, file, %Error{
      code: "E0047",
      message:
        "'#{target}(#{agent}#{more})' cannot be a child: a supervisor starts one agent per child",
      fix_hint:
        "To start an agent for each request, call #{agent}.start(...) in the handler. A " <>
          "child is an agent that starts with the service: child #{agent}"
    })
  end

  defp expect_no_parentheses(target, [{:lparen, at} | rest], file) do
    example = if match?([{:rparen, _} | _], rest), do: "", else: " { name: value }"

    single_error(at, file, %Error{
      code: "E0001",
      message: "The options of a child are written in braces, not in parentheses",
      fix_hint: "Write: child #{target}#{example}"
    })
  end

  defp expect_no_parentheses(_target, _tokens, _file), do: :ok

  # For a part that a declaration has once. `part` is what was read for it so far.
  # A second one is refused, for it would replace the first one without a word.
  defp once(nil, _name, _owner, _at, _file), do: :ok

  defp once(_part, name, owner, at, file) do
    hint = "Put both in one '#{name}', or delete one of them"
    given_twice_error(name, owner, at, file, hint)
  end

  # There is no fix: only the author knows which of the two is right.
  defp given_twice_error(name, owner, at, file, hint \\ "Keep one of the two") do
    single_error(at, file, %Error{
      code: "E0001",
      message: "'#{name}' is given twice for this #{owner}",
      fix_hint: hint
    })
  end

  defp single_error({line, col}, file, error) do
    {:error,
     [
       %{
         error
         | severity: :error,
           location: %{file: file, line: line, col: col},
           span: error.span || Error.point(line, col)
       }
     ]}
  end

  defp parse_child_block([{:lbrace, _} | rest], file),
    do: parse_child_options(rest, file, [], nil)

  defp parse_child_block(rest, _file), do: {:ok, [], nil, rest}

  defp parse_child_options([{:rbrace, _} | rest], _file, options, restart),
    do: {:ok, Enum.reverse(options), restart, rest}

  defp parse_child_options([{:comma, _} | rest], file, options, restart),
    do: parse_child_options(rest, file, options, restart)

  defp parse_child_options([{:ident, at, "restart"}, {:colon, _} | _], file, _options, restart)
       when restart != nil,
       do: given_twice_error("restart", "child", at, file)

  defp parse_child_options(
         [{:ident, _, "restart"}, {:colon, _}, {:ident, _, policy} | rest],
         file,
         options,
         nil
       )
       when policy in @restart_policies do
    parse_child_options(rest, file, options, String.to_atom(policy))
  end

  defp parse_child_options([{:ident, _, "restart"}, {:colon, _} | rest], file, _options, nil) do
    expected = "a restart policy (#{Enum.join(@restart_policies, ", ")})"
    unexpected_token_error(rest, file, expected, "transient")
  end

  defp parse_child_options([{:ident, {line, col}, name} | rest], file, options, restart) do
    with {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, value, rest} <- parse_expression(rest, file) do
      meta = %{line: line, col: col, file: file}
      option = %AST.NamedArg{name: name, value: value, meta: meta}
      parse_child_options(rest, file, [option | options], restart)
    end
  end

  defp parse_child_options(tokens, file, _options, _restart),
    do: unexpected_token_error(tokens, file, "an option of the child (name: value)")

  # ------------------------------------------------------------------
  # Block: { expr1 expr2 ... exprN }
  # ------------------------------------------------------------------

  defp parse_block([{:lbrace, {line, col}} | rest], file) do
    case parse_block_body(rest, file, []) do
      {:ok, exprs, rest} ->
        block = %AST.Block{
          expressions: exprs,
          meta: %{line: line, col: col, file: file}
        }

        {:ok, block, rest}

      {:error, _} = error ->
        error
    end
  end

  defp parse_block(tokens, file) do
    unexpected_token_error(tokens, file, "'{'")
  end

  defp parse_block_body([{:rbrace, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_block_body([{:eof, {line, col}} | _], file, _acc) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Unexpected end of file, expected '}'",
         location: %{file: file, line: line, col: col},
         fix_hint: "Add a closing '}'",
         fix_code: "}",
         fix_changes: :code
       }
     ]}
  end

  defp parse_block_body([{:comma, position} | _], file, [_ | _]),
    do: comma_in_code_error("statements", position, file)

  defp parse_block_body(tokens, file, acc) do
    case parse_expression(tokens, file) do
      {:ok, expr, rest} ->
        parse_block_body(rest, file, [expr | acc])

      {:error, _} = error ->
        error
    end
  end

  # ------------------------------------------------------------------
  # Expressions — Pratt-style precedence climbing
  # ------------------------------------------------------------------

  defp parse_expression(tokens, file) do
    case parse_let_or_match_or_pipe(tokens, file) do
      {:ok, _expr, _rest} = result -> result
      {:error, _} = error -> error
    end
  end

  defp parse_let_or_match_or_pipe([{:let, _} | _] = tokens, file) do
    parse_let(tokens, file)
  end

  defp parse_let_or_match_or_pipe([{:match, _} | _] = tokens, file) do
    parse_match(tokens, file)
  end

  # Emit expression: emit EventName { field: value, ... }
  defp parse_let_or_match_or_pipe(
         [{:emit, {line, col}}, {:upper_ident, _, event_name} | rest],
         file
       ) do
    case rest do
      [{:lbrace, _} | rest2] ->
        case parse_emit_fields(rest2, file, []) do
          {:ok, fields, rest3} ->
            emit = %AST.Emit{
              event_name: event_name,
              fields: fields,
              meta: %{line: line, col: col, file: file}
            }

            {:ok, emit, rest3}

          {:error, _} = error ->
            error
        end

      _ ->
        # emit with no fields
        emit = %AST.Emit{
          event_name: event_name,
          fields: [],
          meta: %{line: line, col: col, file: file}
        }

        {:ok, emit, rest}
    end
  end

  # Assert expression: assert expr
  defp parse_let_or_match_or_pipe([{:ident, {line, col}, "assert"} | rest], file) do
    case parse_pipe_expr(rest, file) do
      {:ok, expr, rest2} ->
        assert_node = %AST.Assert{
          expr: expr,
          meta: %{line: line, col: col, file: file}
        }

        {:ok, assert_node, rest2}

      {:error, _} = error ->
        error
    end
  end

  defp parse_let_or_match_or_pipe(tokens, file) do
    parse_pipe_expr(tokens, file)
  end

  # ------------------------------------------------------------------
  # Let binding
  # ------------------------------------------------------------------

  defp parse_let([{:let, {line, col}} | rest], file) do
    name_meta =
      case rest do
        [{:ident, {name_line, name_col}, _} | _] ->
          %{line: name_line, col: name_col, file: file}

        _ ->
          nil
      end

    with {:ok, name, rest} <- expect_lower_ident(rest, file),
         {:ok, _eq, rest} <- expect(:eq, rest, file),
         {:ok, value, rest} <- parse_expression(rest, file) do
      let_node = %AST.Let{
        name: name,
        type: nil,
        value: value,
        meta: %{line: line, col: col, file: file},
        name_meta: name_meta
      }

      {:ok, let_node, rest}
    end
  end

  # ------------------------------------------------------------------
  # Match expression
  # ------------------------------------------------------------------

  defp parse_match([{:match, {line, col}} | rest], file) do
    with {:ok, subject, rest} <- parse_pipe_expr(rest, file),
         {:ok, _lbrace, rest} <- expect(:lbrace, rest, file),
         {:ok, arms, rest} <- parse_match_arms(rest, file, []),
         {:ok, _rbrace, rest} <- expect(:rbrace, rest, file) do
      match_node = %AST.Match{
        subject: subject,
        arms: arms,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, match_node, rest}
    end
  end

  defp parse_match_arms([{:rbrace, _} | _] = tokens, _file, acc) do
    {:ok, Enum.reverse(acc), tokens}
  end

  defp parse_match_arms([{:comma, position} | _], file, [_ | _]),
    do: comma_in_code_error("the arms of a 'match'", position, file)

  defp parse_match_arms(tokens, file, acc) do
    case parse_match_arm(tokens, file) do
      {:ok, arm, rest} ->
        parse_match_arms(rest, file, [arm | acc])

      {:error, _} = error ->
        error
    end
  end

  defp parse_match_arm(tokens, file) do
    with {:ok, pattern, rest} <- parse_pattern(tokens, file),
         {:ok, guard, rest} <- parse_optional_guard(rest, file),
         {:ok, _arrow, rest} <- expect(:arrow, rest, file),
         {:ok, body, rest} <- parse_expression(rest, file) do
      arm = %AST.MatchArm{
        pattern: pattern,
        guard: guard,
        body: body,
        meta: meta_from_tokens(tokens, file)
      }

      {:ok, arm, rest}
    end
  end

  # Optional guard between the arm pattern and its arrow: `pattern if expr ->`.
  # `if` is contextual — it only introduces a guard in this position.
  defp parse_optional_guard([{:ident, _, "if"} | rest], file) do
    parse_pipe_expr(rest, file)
  end

  defp parse_optional_guard(tokens, _file), do: {:ok, nil, tokens}

  # ------------------------------------------------------------------
  # Patterns (for match arms)
  # ------------------------------------------------------------------

  defp parse_pattern([{true, {line, col}} | rest], file) do
    {:ok, %AST.BoolLit{value: true, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_pattern([{false, {line, col}} | rest], file) do
    {:ok, %AST.BoolLit{value: false, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_pattern([{:ident, {line, col}, "_"} | rest], file) do
    {:ok, %AST.Wildcard{meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_pattern([{:ident, {line, col}, name} | rest], file) do
    {:ok, %AST.Identifier{name: name, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_pattern([{:upper_ident, {line, col}, name} | rest], file) do
    # Enum variant pattern: Variant or Variant(fields...)
    # Also handles dotted: Enum.Variant
    {full_name, rest} =
      case rest do
        [{:dot, _}, {:upper_ident, _, sub} | rest2] ->
          {name <> "." <> sub, rest2}

        _ ->
          {name, rest}
      end

    case rest do
      [{:lparen, _} | rest2] ->
        case parse_pattern_args(rest2, file, []) do
          {:ok, args, rest3} ->
            variant = %AST.Call{
              target: %AST.Identifier{name: full_name, meta: %{line: line, col: col, file: file}},
              args: args,
              meta: %{line: line, col: col, file: file}
            }

            {:ok, variant, rest3}

          {:error, _} = error ->
            error
        end

      _ ->
        {:ok, %AST.Identifier{name: full_name, meta: %{line: line, col: col, file: file}}, rest}
    end
  end

  defp parse_pattern([{:int, {line, col}, value} | rest], file) do
    {:ok, %AST.IntLit{value: value, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_pattern([{:string, {line, col}, segments} | rest], file) do
    {:ok,
     %AST.StringLit{
       segments: normalize_string_segments(segments, file),
       meta: %{line: line, col: col, file: file}
     }, rest}
  end

  defp parse_pattern([{:lbracket, at} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected a pattern, got '['",
      fix_hint: "A list has no pattern. Match on List.first(list), which is Some(first) or None",
      span: token_span(tokens)
    })
  end

  defp parse_pattern([{:colon, at}, {:ident, _, _} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected a pattern, got ':'",
      fix_hint: @no_atoms,
      span: token_span(tokens)
    })
  end

  defp parse_pattern([{:lbrace, at} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected a pattern, got '{'",
      fix_hint:
        "A record and a map have no pattern, and there are no tuples. " <>
          "A match on a Result has the arms Ok(value) and Err(reason)",
      span: token_span(tokens)
    })
  end

  defp parse_pattern(tokens, file) do
    unexpected_token_error(tokens, file, "a pattern")
  end

  defp parse_pattern_args([{:rparen, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_pattern_args([{:comma, _} | rest], file, acc) do
    parse_pattern_args(rest, file, acc)
  end

  defp parse_pattern_args(tokens, file, acc) do
    case parse_pattern(tokens, file) do
      {:ok, pattern, rest} ->
        parse_pattern_args(rest, file, [pattern | acc])

      {:error, _} = error ->
        error
    end
  end

  # ------------------------------------------------------------------
  # Pipe expression: expr |> call |> call ...
  # ------------------------------------------------------------------

  defp parse_pipe_expr(tokens, file) do
    with {:ok, left, rest} <- parse_or_expr(tokens, file), do: parse_pipe_steps(left, rest, file)
  end

  # A `!` or `?` after the call belongs to the whole pipe, so that a chain reads from left
  # to right: `text |> parse()! |> save()!`.
  defp parse_pipe_steps(left, [{:pipe, {line, col}} | rest], file) do
    with {:ok, call, rest} <- parse_piped_call(rest, file),
         pipe = %AST.Pipe{left: left, right: call, meta: %{line: line, col: col, file: file}},
         {:ok, piped, rest} <- parse_unwrap_suffix(pipe, rest, file),
         :ok <- expect_no_operator(rest, file) do
      parse_pipe_steps(piped, rest, file)
    end
  end

  defp parse_pipe_steps(left, rest, _file), do: {:ok, left, rest}

  defp parse_piped_call([{sign, _} | _] = tokens, file) when sign in [:bang, :minus],
    do: not_a_call_error(nil, tokens, file)

  defp parse_piped_call(tokens, file) do
    case parse_postfix_expr(tokens, file) do
      {:ok, %AST.Call{}, _rest} = call -> call
      {:ok, other, _rest} -> not_a_call_error(other, tokens, file)
      {:error, _} = error -> error
    end
  end

  defp not_a_call_error(right, tokens, file) do
    error =
      case {right, dotted_name(right)} do
        {%AST.FnRef{name: name}, _} ->
          uncalled_function("&" <> name, name)

        {%{meta: %{line: line, col: col}}, name} when is_binary(name) ->
          last = name |> String.split(".") |> List.last()

          %{
            uncalled_function(name, name)
            | fix_code: "()",
              span: Error.span(line, col, String.length(last)),
              edit_kind: :insert_after,
              fix_changes: :code
          }

        _ ->
          %Error{
            code: "E0001",
            message: "The right side of '|>' has to be a call",
            fix_hint:
              "Write a call, such as 'String.trim()'. To go on with the result of a pipe, " <>
                "put the pipe in parentheses"
          }
      end

    single_error(token_location(tokens), file, error)
  end

  defp uncalled_function(written, name) do
    %Error{
      code: "E0001",
      message: "The right side of '|>' has to be a call, and '#{written}' is not one",
      fix_hint: "Write '#{name}()'. The value on the left is its first argument"
    }
  end

  # `inc` or `String.trim`, and nil for what is not a name
  defp dotted_name(%AST.Identifier{name: name}), do: name

  defp dotted_name(%AST.FieldAccess{subject: subject, field: field}) do
    if name = dotted_name(subject), do: "#{name}.#{field}"
  end

  defp dotted_name(_not_a_name), do: nil

  @binary_operators [:or_or, :and_and, :eq_eq, :neq, :lt, :gt, :lte, :gte] ++
                      [:plus, :minus, :star, :slash]

  # `|>` binds loosest of all, so an operator here would be a part of the right side, which
  # is a call and nothing else.
  defp expect_no_operator([{operator, at} | _] = tokens, file)
       when operator in @binary_operators do
    text = token_text(operator)

    single_error(at, file, %Error{
      code: "E0001",
      message: "'#{text}' cannot follow the call on the right of a '|>'",
      fix_hint:
        "To go on with the result, put the pipe in parentheses: (value |> f()) #{text} ...",
      span: token_span(tokens)
    })
  end

  defp expect_no_operator(_tokens, _file), do: :ok

  # ------------------------------------------------------------------
  # Logical OR: ||
  # ------------------------------------------------------------------

  defp parse_or_expr(tokens, file) do
    case parse_and_expr(tokens, file) do
      {:ok, left, [{:or_or, {line, col}} | rest]} ->
        parse_binary_rhs(rest, file, :or_or, left, line, col, &parse_and_expr/2, &parse_or_rhs/6)

      other ->
        other
    end
  end

  defp parse_or_rhs(tokens, file, left, _line, _col, _parse_lower) do
    case tokens do
      [{:or_or, {line2, col2}} | rest] ->
        parse_binary_rhs(
          rest,
          file,
          :or_or,
          left,
          line2,
          col2,
          &parse_and_expr/2,
          &parse_or_rhs/6
        )

      _ ->
        {:ok, left, tokens}
    end
  end

  # ------------------------------------------------------------------
  # Logical AND: &&
  # ------------------------------------------------------------------

  defp parse_and_expr(tokens, file) do
    case parse_equality_expr(tokens, file) do
      {:ok, left, [{:and_and, {line, col}} | rest]} ->
        parse_binary_rhs(
          rest,
          file,
          :and_and,
          left,
          line,
          col,
          &parse_equality_expr/2,
          &parse_and_rhs/6
        )

      other ->
        other
    end
  end

  defp parse_and_rhs(tokens, file, left, _line, _col, _parse_lower) do
    case tokens do
      [{:and_and, {line2, col2}} | rest] ->
        parse_binary_rhs(
          rest,
          file,
          :and_and,
          left,
          line2,
          col2,
          &parse_equality_expr/2,
          &parse_and_rhs/6
        )

      _ ->
        {:ok, left, tokens}
    end
  end

  # ------------------------------------------------------------------
  # Equality: ==, !=
  # ------------------------------------------------------------------

  defp parse_equality_expr(tokens, file) do
    case parse_comparison_expr(tokens, file) do
      {:ok, left, [{op, {line, col}} | rest]} when op in [:eq_eq, :neq] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line,
          col,
          &parse_comparison_expr/2,
          &parse_equality_rhs/6
        )

      other ->
        other
    end
  end

  defp parse_equality_rhs(tokens, file, left, _line, _col, _parse_lower) do
    case tokens do
      [{op, {line2, col2}} | rest] when op in [:eq_eq, :neq] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line2,
          col2,
          &parse_comparison_expr/2,
          &parse_equality_rhs/6
        )

      _ ->
        {:ok, left, tokens}
    end
  end

  # ------------------------------------------------------------------
  # Comparison: <, >, <=, >=
  # ------------------------------------------------------------------

  defp parse_comparison_expr(tokens, file) do
    case parse_additive_expr(tokens, file) do
      {:ok, left, [{op, {line, col}} | rest]} when op in [:lt, :gt, :lte, :gte] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line,
          col,
          &parse_additive_expr/2,
          &parse_comparison_rhs/6
        )

      other ->
        other
    end
  end

  defp parse_comparison_rhs(tokens, file, left, _line, _col, _parse_lower) do
    case tokens do
      [{op, {line2, col2}} | rest] when op in [:lt, :gt, :lte, :gte] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line2,
          col2,
          &parse_additive_expr/2,
          &parse_comparison_rhs/6
        )

      _ ->
        {:ok, left, tokens}
    end
  end

  # ------------------------------------------------------------------
  # Additive: +, -
  # ------------------------------------------------------------------

  defp parse_additive_expr(tokens, file) do
    case parse_multiplicative_expr(tokens, file) do
      {:ok, left, [{op, {line, col}} | rest]} when op in [:plus, :minus] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line,
          col,
          &parse_multiplicative_expr/2,
          &parse_additive_rhs/6
        )

      other ->
        other
    end
  end

  defp parse_additive_rhs(tokens, file, left, _line, _col, _parse_lower) do
    case tokens do
      [{op, {line2, col2}} | rest] when op in [:plus, :minus] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line2,
          col2,
          &parse_multiplicative_expr/2,
          &parse_additive_rhs/6
        )

      _ ->
        {:ok, left, tokens}
    end
  end

  # ------------------------------------------------------------------
  # Multiplicative: *, /
  # ------------------------------------------------------------------

  defp parse_multiplicative_expr(tokens, file) do
    case parse_unary_expr(tokens, file) do
      {:ok, left, [{op, {line, col}} | rest]} when op in [:star, :slash] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line,
          col,
          &parse_unary_expr/2,
          &parse_multiplicative_rhs/6
        )

      other ->
        other
    end
  end

  defp parse_multiplicative_rhs(tokens, file, left, _line, _col, _parse_lower) do
    case tokens do
      [{op, {line2, col2}} | rest] when op in [:star, :slash] ->
        parse_binary_rhs(
          rest,
          file,
          op,
          left,
          line2,
          col2,
          &parse_unary_expr/2,
          &parse_multiplicative_rhs/6
        )

      _ ->
        {:ok, left, tokens}
    end
  end

  defp parse_binary_rhs(tokens, file, op, left, line, col, parse_lower, continue) do
    case parse_lower.(tokens, file) do
      {:ok, right, rest} ->
        op_atom = op_to_atom(op)

        node = %AST.BinaryOp{
          op: op_atom,
          left: left,
          right: right,
          meta: %{line: line, col: col, file: file}
        }

        continue.(rest, file, node, line, col, parse_lower)

      {:error, _} = error ->
        error
    end
  end

  # ------------------------------------------------------------------
  # Unary: prefix ! and -, postfix ! and ?
  # ------------------------------------------------------------------

  defp parse_unary_expr([{:bang, {line, col}} | rest], file) do
    case parse_unary_expr(rest, file) do
      {:ok, operand, rest} ->
        node = %AST.UnaryOp{
          op: :not,
          operand: operand,
          meta: %{line: line, col: col, file: file}
        }

        {:ok, node, rest}

      {:error, _} = error ->
        error
    end
  end

  # Prefix minus (arithmetic negation): binds tighter than binary
  # arithmetic, so `-2 + 3` is `(-2) + 3` and `-x.field` is `-(x.field)`.
  defp parse_unary_expr([{:minus, {line, col}} | rest], file) do
    case parse_unary_expr(rest, file) do
      {:ok, operand, rest} ->
        node = %AST.UnaryOp{
          op: :negate,
          operand: operand,
          meta: %{line: line, col: col, file: file}
        }

        {:ok, node, rest}

      {:error, _} = error ->
        error
    end
  end

  defp parse_unary_expr(tokens, file) do
    case parse_postfix_expr(tokens, file) do
      {:ok, expr, rest} -> parse_unwrap_suffix(expr, rest, file)
      {:error, _} = error -> error
    end
  end

  # Postfix `!` (unwrap) and `?` (propagate) belong to the expression before them, and
  # the chain can go on after them: `get(id)!.name`.
  defp parse_unwrap_suffix(expr, [{:bang, {line, col}} | rest] = tokens, file) do
    # On a new line, `!` is the "not" of the next expression (spec §3.12).
    if line_initial?({line, col}) do
      {:ok, expr, tokens}
    else
      node = %AST.UnaryOp{
        op: :unwrap,
        operand: expr,
        meta: %{line: line, col: col, file: file}
      }

      case parse_postfix_chain(node, rest, file) do
        {:ok, chained, rest2} -> parse_unwrap_suffix(chained, rest2, file)
        {:error, _} = error -> error
      end
    end
  end

  defp parse_unwrap_suffix(expr, [{:question, {line, col}} | rest] = tokens, file) do
    # As for `!` (spec §3.12).
    if line_initial?({line, col}) do
      {:ok, expr, tokens}
    else
      node = %AST.UnaryOp{
        op: :propagate,
        operand: expr,
        meta: %{line: line, col: col, file: file}
      }

      case parse_postfix_chain(node, rest, file) do
        {:ok, chained, rest2} -> parse_unwrap_suffix(chained, rest2, file)
        {:error, _} = error -> error
      end
    end
  end

  defp parse_unwrap_suffix(expr, tokens, _file), do: {:ok, expr, tokens}

  # ------------------------------------------------------------------
  # Postfix: call f(...), field access x.y
  # ------------------------------------------------------------------

  # `req.json`, `msg.json` or `llm.json`
  defguardp is_json(expr)
            when is_struct(expr, AST.FieldAccess) and expr.field == "json" and
                   is_struct(expr.subject, AST.Identifier)

  defp parse_postfix_expr(tokens, file) do
    case parse_primary(tokens, file) do
      {:ok, expr, rest} ->
        parse_postfix_chain(expr, rest, file)

      {:error, _} = error ->
        error
    end
  end

  # `method!(args)` and `method?(args)`, as in Elixir. In Skein the sign comes after the
  # call, `method(args)!`, and the error says so. On a new line, `!` and `?` belong to
  # the next expression, and so does a `(` on the line after them (spec §3.12).
  defp parse_postfix_chain(
         expr,
         [{:bang, {bline, bcol}}, {:lparen, {bline, _}} | _] = tokens,
         file
       ) do
    if line_initial?({bline, bcol}) do
      {:ok, expr, tokens}
    else
      removed_prefix_unwrap_error(expr, "!", {bline, bcol}, file)
    end
  end

  defp parse_postfix_chain(
         expr,
         [{:question, {qline, qcol}}, {:lparen, {qline, _}} | _] = tokens,
         file
       ) do
    if line_initial?({qline, qcol}) do
      {:ok, expr, tokens}
    else
      removed_prefix_unwrap_error(expr, "?", {qline, qcol}, file)
    end
  end

  defp parse_postfix_chain(expr, [{:lparen, {line, _col}} | _] = tokens, file) do
    # On a new line, `(` opens a group in the next expression (spec §3.12). The meta of
    # a name or a field is at its last token, so its line is where the call has to be.
    if same_line_call_target?(expr, line) do
      parse_call_continuation(expr, tokens, file)
    else
      {:ok, expr, tokens}
    end
  end

  defp parse_postfix_chain(expr, [{:dot, _}, {:ident, {line, col}, field_name} | rest], file) do
    field = %AST.FieldAccess{
      subject: expr,
      field: field_name,
      meta: %{line: line, col: col, file: file}
    }

    parse_postfix_chain(field, rest, file)
  end

  defp parse_postfix_chain(expr, [{:dot, _}, {:upper_ident, {line, col}, name} | rest], file) do
    # Phase.Analyze, String.trim and so on
    field = %AST.FieldAccess{
      subject: expr,
      field: name,
      meta: %{line: line, col: col, file: file}
    }

    parse_postfix_chain(field, rest, file)
  end

  # After a dot, a reserved word is a name like any other, as in the text `${req.params.type}`:
  # the route has a `:type`. On a new line it starts the next expression.
  defp parse_postfix_chain(expr, [{:dot, _}, {word, {line, col}} | rest] = tokens, file)
       when word in @reserved do
    if line_initial?({line, col}) do
      {:ok, expr, tokens}
    else
      field = %AST.FieldAccess{
        subject: expr,
        field: Atom.to_string(word),
        meta: %{line: line, col: col, file: file}
      }

      parse_postfix_chain(field, rest, file)
    end
  end

  # The lexer cannot tell `List[0]` from a type
  defp parse_postfix_chain(
         %AST.Identifier{name: name, meta: %{line: line, col: name_col}} = expr,
         [{:lbracket, {line, col} = at} | rest],
         file
       )
       when col == name_col + byte_size(name) do
    parse_postfix_chain(expr, [{:lbracket_after_value, at} | rest], file)
  end

  # A call with a type: expr[T](args...), as in llm.json[T](...). On a new line, `[`
  # starts a list, which is the next expression (spec §3.12).
  defp parse_postfix_chain(expr, [{:lbracket, {bl, bc}}, {kind, _, _} | _] = tokens, file)
       when kind == :upper_ident or (kind == :ident and is_json(expr)) do
    if line_initial?({bl, bc}) do
      {:ok, expr, tokens}
    else
      parse_type_param_postfix(expr, tokens, file)
    end
  end

  defp parse_postfix_chain(expr, [{:lbracket_after_value, at} | rest] = tokens, file) do
    typed_call? =
      match?({:ok, _type, [{:rbracket, _}, {:lparen, _} | _]}, parse_type_expr(rest, file))

    cond do
      typed_call? -> parse_type_param_postfix(expr, tokens, file)
      not is_json(expr) -> bracket_after_value_error(expr, rest, at, file)
      match?([{:upper_ident, _, _} | _], rest) -> parse_type_param_postfix(expr, tokens, file)
      true -> json_without_type_error(expr, rest, at, file)
    end
  end

  defp parse_postfix_chain(expr, rest, _file) do
    {:ok, expr, rest}
  end

  # As the start of a list the bracket would begin the next expression, and
  # `req.headers["host"]` would be all the headers. So it is an error (spec §3.12).
  defp bracket_after_value_error(expr, rest, {line, col}, file) do
    value = source_text(expr) || "value"
    {hint, fix_code} = instead_of_bracket(value, key_in_bracket(rest, file))
    message = "Skein has no '#{value}[...]': '[' cannot stand directly behind a value"

    {:error, [bracket_error(message, hint, fix_code, {line, col}, file)]}
  end

  # `req.json["name"]`, as if `json` were the body and not a function that reads it
  defp json_without_type_error(%AST.FieldAccess{subject: %{name: name}}, rest, at, file) do
    call = if name == "llm", do: "llm.json[T](model, system, input)", else: "#{name}.json[T]()"

    hint =
      with %AST.StringLit{segments: [{:literal, field}]} <- key_in_bracket(rest, file),
           true <- field_name?(field) do
        "Write #{call} with a type in the place of T that has the field '#{field}'. The field " <>
          "is read from what that gives, as in body.#{field}"
      else
        _ -> "Write #{call} with a type in the place of T, or with Json for any JSON"
      end

    message = "'#{name}.json[...]' has a type in its brackets, and nothing else"
    {:error, [bracket_error(message, hint, call, at, file)]}
  end

  defp key_in_bracket(rest, file) do
    case parse_expression(rest, file) do
      {:ok, key, [{:rbracket, _} | _]} -> key
      _ -> nil
    end
  end

  defp bracket_error(message, hint, fix_code, {line, col}, file) do
    %Error{
      code: "E0001",
      severity: :error,
      message: message,
      location: %{file: file, line: line, col: col},
      fix_hint: hint,
      fix_code: fix_code,
      fix_changes: if(fix_code, do: :code),
      span: Error.span(line, col, 1)
    }
  end

  # What to write in the place of `value[key]`, and how it looks if that is certain
  defp instead_of_bracket(_value, nil),
    do: {"If a list starts here, put a space or a line break in front of it", nil}

  defp instead_of_bracket(value, %AST.StringLit{segments: [{:literal, name}]} = key) do
    text = source_text(key)
    call = "Map.get(#{value}, #{text || "key"})"
    hint = "A map is read with #{call}, which gives an Option"

    if field_name?(name),
      do: {"#{hint}. A field of a record is #{value}.#{name}", nil},
      else: {hint, if(text, do: call)}
  end

  defp instead_of_bracket(value, key) do
    text = source_text(key) || "key"
    from_map = "Map.get(#{value}, #{text})"

    case key do
      %AST.IntLit{value: 0} ->
        {both_ways("list", "List.first(#{value})", "map", from_map), nil}

      %AST.IntLit{} ->
        from_list = "List.first(List.drop(#{value}, #{text}))"
        {both_ways("list", from_list, "map", from_map), nil}

      %AST.UnaryOp{op: :negate, operand: %AST.IntLit{value: 1}} ->
        {both_ways("list", "List.last(#{value})", "map", from_map), nil}

      %AST.UnaryOp{op: :negate, operand: %AST.IntLit{value: from_end}} when from_end > 1 ->
        from_list = "List.first(List.drop(List.reverse(#{value}), #{from_end - 1}))"
        {both_ways("list", from_list, "map", from_map), nil}

      # A variant, which can be a key but not a number
      %AST.FieldAccess{field: <<c, _::binary>>} when c in ?A..?Z ->
        {"A map is read with #{from_map}, which gives an Option", from_map}

      _ ->
        from_list = "List.first(List.drop(#{value}, #{text}))"
        {both_ways("map", from_map, "list", from_list), nil}
    end
  end

  defp field_name?(text), do: text =~ ~r/\A[a-z_][A-Za-z0-9_]*\z/

  defp both_ways(one, read_one, other, read_other),
    do:
      "A #{one} is read with #{read_one}, and a #{other} with #{read_other}. Both give an Option"

  # A short expression as the program has it. nil for one that is longer than a hint can hold.
  defp source_text(%AST.Identifier{name: name}), do: name
  defp source_text(%AST.IntLit{value: value}), do: Integer.to_string(value)

  defp source_text(%AST.StringLit{segments: [{:literal, text}]}) do
    escaped =
      text
      |> String.replace(["\\", "\""], &("\\" <> &1))
      |> String.replace("\n", "\\n")
      |> String.replace("\t", "\\t")
      |> String.replace("${", "\\${")

    # A program has no other escapes
    if not (escaped =~ ~r/[[:cntrl:]]/), do: ~s("#{escaped}")
  end

  defp source_text(%AST.FieldAccess{subject: subject, field: field}),
    do: if(text = source_text(subject), do: "#{text}.#{field}")

  defp source_text(%AST.UnaryOp{op: :negate, operand: %AST.IntLit{} = number}),
    do: "-#{source_text(number)}"

  defp source_text(_expr), do: nil

  defp parse_type_param_postfix(expr, tokens, file) do
    [_lbracket | rest] = tokens

    case parse_type_expr(rest, file) do
      {:ok, type_ref, [{:rbracket, {rb_line, _}}, {:lparen, {line, col}} | rest2]}
      when rb_line == line ->
        case parse_args(rest2, file, []) do
          {:ok, args, rest3} ->
            call = %AST.Call{
              target: expr,
              args: maybe_convert_tool_ref_arg(expr, args),
              type_param: type_ref,
              meta: %{line: line, col: col, file: file}
            }

            parse_postfix_chain(call, rest3, file)

          {:error, _} = error ->
            error
        end

      {:ok, type_ref, [{:rbracket, at} | _]} when is_json(expr) ->
        uncalled_json_error(expr, type_ref, at, file)

      # The analyzer says that this takes no type (E0056)
      {:ok, type_ref, [{:rbracket, {line, col}} | rest2]} ->
        call = %AST.Call{
          target: expr,
          args: [],
          type_param: type_ref,
          meta: %{line: line, col: col, file: file}
        }

        parse_postfix_chain(call, rest2, file)

      other ->
        # After `.json` this can only be a type, so say what is wrong with it. After
        # anything else it may be no type at all, and then the chain stops.
        if match?(%AST.FieldAccess{field: "json"}, expr),
          do: with({:ok, _type, rest} <- other, do: expect(:rbracket, rest, file)),
          else: {:ok, expr, tokens}
    end
  end

  # `req.json[T]` looks as if it checks the body, so without its parentheses it is an error.
  # One that was read as a call would have a result that nobody looks at.
  defp uncalled_json_error(%AST.FieldAccess{subject: %{name: name}}, type, {line, col}, file) do
    call = "#{name}.json[#{type_text(type)}]"

    error = %Error{
      code: "E0001",
      message: "'#{call}' without '()' is not a call",
      fix_hint: "Write #{call}()",
      fix_code: "()",
      span: Error.span(line, col, 1),
      edit_kind: :insert_after,
      fix_changes: :code
    }

    # What goes into the parentheses of a model call is not known
    error =
      if name == "llm",
        do: %{
          error
          | fix_hint: "Write #{call}(model, system, input)",
            fix_code: nil,
            edit_kind: nil,
            fix_changes: nil
        },
        else: error

    single_error({line, col}, file, error)
  end

  defp type_text(%AST.TypeRef{name: name, params: []}), do: name

  defp type_text(%AST.TypeRef{name: name, params: params}),
    do: "#{name}[#{Enum.map_join(params, ", ", &type_text/1)}]"

  # Only a name or a chain of fields can be called. After anything else, a `(` opens a
  # group in the next expression.
  defp same_line_call_target?(%AST.Identifier{meta: %{line: target_line}}, line),
    do: target_line == line

  defp same_line_call_target?(%AST.FieldAccess{meta: %{line: target_line}}, line),
    do: target_line == line

  defp same_line_call_target?(_expr, _line), do: false

  defp parse_call_continuation(expr, [{:lparen, {line, col}} | rest], file) do
    case parse_args(rest, file, []) do
      {:ok, args, rest} ->
        args = maybe_convert_tool_ref_arg(expr, args)

        call = %AST.Call{
          target: expr,
          args: args,
          meta: %{line: line, col: col, file: file}
        }

        parse_postfix_chain(call, rest, file)

      {:error, _} = error ->
        error
    end
  end

  defp removed_prefix_unwrap_error(expr, op_text, {line, col}, file) do
    method =
      case expr do
        %AST.FieldAccess{field: field} -> field
        %AST.Identifier{name: name} -> name
        _ -> "method"
      end

    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message:
           "'#{method}#{op_text}(...)' is not valid Skein — write '#{method}(...)#{op_text}'",
         location: %{file: file, line: line, col: col},
         fix_hint: "'#{op_text}' comes after the closing paren: it unwraps the call's result",
         fix_code: nil
       }
     ]}
  end

  # ------------------------------------------------------------------
  # Call arguments
  # ------------------------------------------------------------------

  defp parse_args([{:rparen, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_args([{:comma, _} | rest], file, acc) do
    parse_args(rest, file, acc)
  end

  # Named argument: `name: expr`. The two-token lookahead (ident then
  # colon) is unambiguous — no expression can start that way.
  defp parse_args([{:ident, {line, col}, name}, {:colon, _} | rest], file, acc) do
    case parse_expression(rest, file) do
      {:ok, value, rest2} ->
        named = %AST.NamedArg{
          name: name,
          value: value,
          meta: %{line: line, col: col, file: file}
        }

        parse_args(rest2, file, [named | acc])

      {:error, _} = error ->
        error
    end
  end

  # `x => x + 1`
  defp parse_args([{:ident, _, _}, {:eq, {line, col}}, {:gt, {line, next}} | _], file, _)
       when next == col + 1 do
    single_error({line, col}, file, %Error{
      code: "E0001",
      message: "Expected an argument, got '=>'",
      fix_hint: "The name of an argument has a ':', as in id: value. " <> @no_lambda,
      span: Error.span(line, col, 2)
    })
  end

  defp parse_args([{:ident, _, _}, {:eq, _} | _] = [_name | rest], file, _acc),
    do: expect(:colon, rest, file)

  defp parse_args(tokens, file, acc) do
    case parse_expression(tokens, file) do
      {:ok, expr, rest} ->
        parse_args(rest, file, [expr | acc])

      {:error, _} = error ->
        error
    end
  end

  # ------------------------------------------------------------------
  # Primary expressions (atoms)
  # ------------------------------------------------------------------

  defp parse_primary([{:int, {line, col}, value} | rest], file) do
    {:ok, %AST.IntLit{value: value, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{:float, {line, col}, value} | rest], file) do
    {:ok, %AST.FloatLit{value: value, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{true, {line, col}} | rest], file) do
    {:ok, %AST.BoolLit{value: true, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{false, {line, col}} | rest], file) do
    {:ok, %AST.BoolLit{value: false, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{:string, {line, col}, segments} | rest], file) do
    case Enum.find_value(segments, &reserved_name/1) do
      nil ->
        text = %AST.StringLit{
          segments: normalize_string_segments(segments, file),
          meta: %{line: line, col: col, file: file}
        }

        {:ok, text, rest}

      {word, at} ->
        reserved_word_error(word, at, file)
    end
  end

  defp parse_primary([{:ident, {line, col}, name} | rest], file) do
    {:ok, %AST.Identifier{name: name, meta: %{line: line, col: col, file: file}}, rest}
  end

  # Record literal: TypeName { field: expr, ... }, or TypeName {}. The brace is that of
  # a record if it is empty or `name:` follows, or `name =`, which is an error. So
  # `match Upper { arm -> ... }` stays a match.
  defp parse_primary(
         [{:upper_ident, {line, col}, name}, {:lbrace, _}, {:rbrace, _} | rest],
         file
       ) do
    record = %AST.RecordLit{
      type_name: name,
      fields: [],
      meta: %{line: line, col: col, file: file}
    }

    {:ok, record, rest}
  end

  defp parse_primary(
         [{:upper_ident, {line, col}, name}, {:lbrace, _}, _, {sign, _} | _] =
           [_upper, _lbrace | after_brace],
         file
       )
       when sign in [:colon, :eq] do
    case parse_map_entries(after_brace, file, []) do
      {:ok, fields, rest} ->
        record = %AST.RecordLit{
          type_name: name,
          fields: fields,
          meta: %{line: line, col: col, file: file}
        }

        {:ok, record, rest}

      {:error, _} = error ->
        error
    end
  end

  defp parse_primary([{:upper_ident, {line, col}, name} | rest], file) do
    {:ok, %AST.Identifier{name: name, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{:ampersand, {line, col}}, {:ident, _, name} | rest], file) do
    {:ok, %AST.FnRef{name: name, meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{:lparen, _} | rest] = tokens, file) do
    # Parenthesized expression
    if parameters?(rest) do
      no_lambda(tokens, file)
    else
      case parse_expression(rest, file) do
        {:ok, expr, [{:rparen, _} | rest2]} ->
          {:ok, expr, rest2}

        {:ok, _expr, rest2} ->
          unexpected_token_error(rest2, file, "')'")

        {:error, _} = error ->
          error
      end
    end
  end

  # List literal: [expr, expr, ...]
  defp parse_primary([{:lbracket, {line, col}} | rest], file) do
    case parse_list_elements(rest, file, []) do
      {:ok, elements, rest} ->
        list = %AST.ListLit{
          elements: elements,
          meta: %{line: line, col: col, file: file}
        }

        {:ok, list, rest}

      {:error, _} = error ->
        error
    end
  end

  # Behind something that takes no brackets at all, such as the `}` of a `match`
  defp parse_primary([{:lbracket_after_value, at} | rest], file),
    do: bracket_after_value_error(nil, rest, at, file)

  # tool as primary expression (for tool.call, tool.list, tool.schema)
  defp parse_primary([{:tool, {line, col}} | [{:dot, _} | _] = rest], file) do
    {:ok, %AST.Identifier{name: "tool", meta: %{line: line, col: col, file: file}}, rest}
  end

  # Map literal or block as primary expression
  # Disambiguate: { name: ... } is a map literal, { expr ... } is a block. No expression
  # has a ':' after its first token, so what stands before it is meant as a name.
  defp parse_primary([{:lbrace, _}, _, {:colon, _} | _] = tokens, file) do
    parse_map_literal(tokens, file)
  end

  # Empty braces: treat as empty map literal
  defp parse_primary([{:lbrace, {line, col}}, {:rbrace, _} | rest], file) do
    {:ok, %AST.MapLit{entries: [], meta: %{line: line, col: col, file: file}}, rest}
  end

  # Block as primary expression (fallback)
  defp parse_primary([{:lbrace, _} | _] = tokens, file) do
    parse_block(tokens, file)
  end

  # transition(Phase.VariantName)
  defp parse_primary([{:transition, {line, col}}, {:lparen, _} | rest], file) do
    with {:ok, rest} <- skip_argument_name("phase", "transition", rest, file),
         {:ok, phase_ref, rest2} <- parse_phase_ref(rest, file),
         {:ok, _rparen, rest2} <- expect(:rparen, rest2, file) do
      transition = %AST.Transition{
        phase: phase_ref,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, transition, rest2}
    end
  end

  # stop()
  defp parse_primary([{:stop, {line, col}}, {:lparen, _}, {:rparen, _} | rest], file) do
    {:ok, %AST.Stop{meta: %{line: line, col: col, file: file}}, rest}
  end

  defp parse_primary([{:stop, at}, {:lparen, _} | _], file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "stop() takes no arguments",
      fix_hint: "Write: stop(). To record why the agent stops, put an emit before it",
      fix_code: "stop()",
      fix_changes: :code
    })
  end

  # suspend(reason_expr)
  defp parse_primary([{:suspend, {line, col}}, {:lparen, _} | rest], file) do
    with {:ok, rest} <- skip_argument_name("reason", "suspend", rest, file),
         {:ok, reason, rest2} <- parse_expression(rest, file),
         {:ok, _rparen, rest2} <- expect(:rparen, rest2, file) do
      suspend = %AST.Suspend{
        reason: reason,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, suspend, rest2}
    end
  end

  # idempotent(key_expr)
  defp parse_primary([{:idempotent, {line, col}}, {:lparen, _} | rest], file) do
    with {:ok, rest} <- skip_argument_name("key", "idempotent", rest, file),
         {:ok, key, rest2} <- parse_expression(rest, file),
         {:ok, _rparen, rest2} <- expect(:rparen, rest2, file) do
      idempotent = %AST.Idempotent{
        key: key,
        meta: %{line: line, col: col, file: file}
      }

      {:ok, idempotent, rest2}
    end
  end

  defp parse_primary([{:fn, _}, {:lparen, _} | _] = tokens, file), do: no_lambda(tokens, file)

  # `fn -> 1 end`, `fn x -> x + 1 end`, `|x| x + 1` and `(x) -> x + 1`
  defp parse_primary([{:fn, _}, {:arrow, _} | _] = tokens, file), do: no_lambda(tokens, file)

  defp parse_primary([{:fn, _}, {:ident, _, _}, {next, _} | _] = tokens, file)
       when next in [:arrow, :comma],
       do: no_lambda(tokens, file)

  defp parse_primary([{:arrow, _} | _] = tokens, file), do: no_lambda(tokens, file)

  # `checked` writes the hint, because it knows what stands before the sign
  defp parse_primary([{sign, at} | _] = tokens, file)
       when sign in [:colon, :gt, :plus, :pipe_single] do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected an expression, got '#{token_text(sign)}'",
      span: token_span(tokens)
    })
  end

  defp parse_primary([{:ampersand, at} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected the name of a fn after '&'",
      fix_hint:
        "Only a fn of this module can be passed on: &name. For an effect or a function of the " <>
          "standard library, call it in such a fn",
      span: token_span(tokens)
    })
  end

  # A reserved word where a value has to be. If nothing after it belongs to its construct,
  # it is meant as the name of a field, or as a call.
  defp parse_primary([{word, at} | rest] = tokens, file) when word in @reserved do
    if stands_alone?(at, rest) or (word == :stop and not match?([{:colon, _} | _], rest)),
      do: reserved_word_error(Atom.to_string(word), at, file, @called[word]),
      else: unexpected_token_error(tokens, file, "an expression")
  end

  defp parse_primary([{:eq, {line, col} = at}, {:gt, {line, next}} | _], file)
       when next == col + 1 do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected an expression, got '=>'",
      fix_hint: "An arm of a match has a '->': pattern -> value. " <> @no_lambda,
      span: Error.span(line, col, 2)
    })
  end

  # `x = 5`: a name without its `let`, a field, or a question
  defp parse_primary([{:eq, at} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected an expression, got '='",
      fix_hint:
        "A new name starts with 'let': let name = value. A field in braces has a ':', as in " <>
          "{ name: value }. To compare two values, write '=='. No name gets a second value",
      span: token_span(tokens)
    })
  end

  defp parse_primary(tokens, file) do
    unexpected_token_error(tokens, file, "an expression")
  end

  defp no_lambda(tokens, file) do
    hint = if match?([{:arrow, _} | _], tokens), do: @arrow_of_arm <> @no_lambda, else: @no_lambda

    single_error(token_location(tokens), file, %Error{
      code: "E0001",
      message: "Expected an expression, got #{describe_token(tokens)}",
      fix_hint: hint,
      span: token_span(tokens)
    })
  end

  # `() => 1`, `(a, b) => a + b` and `(a: Int) -> a`. The `(a) ->` of a guard is none.
  defp parameters?(tokens) do
    {inside, behind} = Enum.split_while(tokens, &(elem(&1, 0) not in [:rparen, :lparen, :eof]))

    arrow? =
      case behind do
        [{:rparen, _}, {:arrow, _} | _] -> true
        [{:rparen, _}, {:eq, {line, col}}, {:gt, {line, next}} | _] -> next == col + 1
        _ -> false
      end

    arrow? and
      case inside do
        [] -> true
        [{:ident, _, _}, {kind, _} | _] -> kind in [:comma, :colon]
        _ -> false
      end
  end

  # The next line is the next expression, whatever it starts with
  defp stands_alone?(_at, []), do: true

  defp stands_alone?({line, _}, [next | _]) do
    {next_line, _} = elem(next, 1)
    next_line > line or (tuple_size(next) == 2 and elem(next, 0) not in [:lparen, :colon])
  end

  # The reserved word that a `${...}` starts with. In `${input.type}` it is after a dot.
  defp reserved_name({:interpolation, token}), do: reserved_name(token)
  defp reserved_name({:field_access, subject, _, _}), do: reserved_name(subject)
  defp reserved_name({:ident, at, word}) when word in @no_value, do: {word, at}
  defp reserved_name(_other), do: nil

  defp reserved_word_error(word, {line, col} = at, file, call \\ nil) do
    first =
      if call,
        do: "Write #{call}",
        else: "'#{word}' is a reserved word, so no value has this name alone"

    error = %Error{
      code: "E0001",
      message: "Expected an expression, got '#{word}'",
      fix_hint:
        "#{first}. A field with this name is read after a dot: event.#{word}, or " <>
          "input.#{word} in a tool",
      span: Error.span(line, col, String.length(word))
    }

    error =
      if call == "stop()",
        do: %{
          error
          | message: "Missing '()' after 'stop'",
            fix_code: call,
            fix_changes: :code,
            edit_kind: :replace
        },
        else: error

    single_error(at, file, error)
  end

  # The one argument of `transition`, `suspend` and `idempotent` may have its name, like the
  # arguments of any other call.
  defp skip_argument_name(name, _call, [{:ident, _, name}, {:colon, _} | rest], _file),
    do: {:ok, rest}

  defp skip_argument_name(name, call, [{:ident, {line, col} = at, other}, {:colon, _} | _], file) do
    single_error(at, file, %Error{
      code: "E0026",
      message: "Unknown argument '#{other}' in call to '#{call}'",
      fix_hint: "Valid argument names: #{name}",
      fix_code: name,
      span: Error.span(line, col, String.length(other)),
      edit_kind: :replace,
      fix_changes: :code
    })
  end

  defp skip_argument_name(_name, _call, tokens, _file), do: {:ok, tokens}

  # ------------------------------------------------------------------
  # List elements
  # ------------------------------------------------------------------

  defp parse_list_elements([{:rbracket, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_list_elements([{:comma, _} | rest], file, acc) do
    parse_list_elements(rest, file, acc)
  end

  defp parse_list_elements(tokens, file, acc) do
    case parse_expression(tokens, file) do
      {:ok, expr, rest} ->
        parse_list_elements(rest, file, [expr | acc])

      {:error, _} = error ->
        error
    end
  end

  # ------------------------------------------------------------------
  # Map literal: { key: value, key: value }
  # ------------------------------------------------------------------

  defp parse_map_literal([{:lbrace, {line, col}} | rest], file) do
    case parse_map_entries(rest, file, []) do
      {:ok, entries, rest} ->
        {:ok, %AST.MapLit{entries: entries, meta: %{line: line, col: col, file: file}}, rest}

      {:error, _} = error ->
        error
    end
  end

  defp parse_map_entries([{:rbrace, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_map_entries([{:comma, _} | rest], file, acc) do
    parse_map_entries(rest, file, acc)
  end

  defp parse_map_entries(tokens, file, acc) do
    with {:ok, name, rest} <- expect_field_name(tokens, file),
         {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, value, rest} <- parse_expression(rest, file) do
      parse_map_entries(rest, file, [{name, value} | acc])
    end
  end

  # ------------------------------------------------------------------
  # Emit fields: { field: value, field: value }
  # ------------------------------------------------------------------

  defp parse_emit_fields([{:rbrace, _} | rest], _file, acc) do
    {:ok, Enum.reverse(acc), rest}
  end

  defp parse_emit_fields([{:comma, _} | rest], file, acc) do
    parse_emit_fields(rest, file, acc)
  end

  defp parse_emit_fields(tokens, file, acc) do
    with {:ok, name, rest} <- expect_field_name(tokens, file),
         {:ok, _colon, rest} <- expect(:colon, rest, file),
         {:ok, value, rest} <- parse_expression(rest, file) do
      parse_emit_fields(rest, file, [{name, value} | acc])
    end
  end

  # ------------------------------------------------------------------
  # String interpolation segments
  # ------------------------------------------------------------------

  # The lexer gives the parts of a `${...}` as tokens. As AST nodes they are like any
  # other expression for all that comes later.
  defp normalize_string_segments(segments, file) do
    Enum.map(segments, fn
      {:interpolation, token} -> {:interpolation, interpolation_expr_to_ast(token, file)}
      literal -> literal
    end)
  end

  defp interpolation_expr_to_ast({kind, {line, col}, name}, file)
       when kind in [:ident, :upper_ident] do
    %AST.Identifier{name: name, meta: %{line: line, col: col, file: file}}
  end

  defp interpolation_expr_to_ast({:field_access, subject, {line, col}, field}, file) do
    subject_ast = interpolation_expr_to_ast(subject, file)

    %AST.FieldAccess{
      subject: subject_ast,
      field: field,
      meta: %{line: line, col: col, file: file}
    }
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp expect(expected, [{expected, {line, col}} | rest], _file) do
    {:ok, {line, col}, rest}
  end

  # What other languages write in this place: `a = 1` for a field, `f(): Int` for the type
  # of a function, and `1 => "one"` in a match
  defp expect(:colon, [{:question, at}, {:colon, _} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected ':', got '?'",
      fix_hint: @can_be_missing <> "Option[T], as in name: Option[String]",
      span: token_span(tokens)
    })
  end

  defp expect(:colon, [{:eq, {line, col} = at}, {:gt, {line, next}} | _], file)
       when next == col + 1 do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected ':', got '=>'",
      fix_hint: "A name in braces has a ':', as in { name: value }. " <> @no_lambda,
      span: Error.span(line, col, 2)
    })
  end

  defp expect(:colon, [{:eq, at} | _], file), do: replacement_error(":", "=", at, file)

  # `Status::Open -> 1`, and `fn f() :: Int`. `checked` writes the hint.
  defp expect(:arrow, [{:colon, at}, {:colon, _} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected '->', got ':'",
      span: token_span(tokens)
    })
  end

  defp expect(:arrow, [{:colon, at} | _], file), do: replacement_error("->", ":", at, file)

  defp expect(:arrow, [{:eq, {line, col} = at}, {:gt, {line, next}} | _], file)
       when next == col + 1,
       do: replacement_error("->", "=>", at, file)

  defp expect(:eq, [{:colon, at} | _] = tokens, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected '=', got ':'",
      fix_hint: "Remove the ':' and the type: a 'let' takes the type of its value",
      span: token_span(tokens)
    })
  end

  defp expect(expected, tokens, file) do
    {line, col} = token_location(tokens)
    expected_text = token_text(expected)

    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Expected '#{expected_text}', got #{describe_token(tokens)}",
         location: %{file: file, line: line, col: col},
         fix_hint: "Add '#{expected_text}' here",
         fix_code: expected_text,
         span: token_span(tokens),
         edit_kind: :insert_before,
         fix_changes: :code
       }
     ]}
  end

  defp replacement_error(right, wrong, {line, col} = at, file) do
    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected '#{right}', got '#{wrong}'",
      fix_hint: "Write '#{right}' here, and not '#{wrong}'",
      fix_code: right,
      span: Error.span(line, col, String.length(wrong)),
      edit_kind: :replace,
      fix_changes: :code
    })
  end

  defp expect_lower_ident([{:ident, _, name} | rest], _file) do
    {:ok, name, rest}
  end

  defp expect_lower_ident([{word, {line, col}} | _] = tokens, file) when word in @reserved do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Expected a name, got '#{word}', which is a reserved word",
         location: %{file: file, line: line, col: col},
         fix_hint: "Use another name",
         span: token_span(tokens)
       }
     ]}
  end

  defp expect_lower_ident(tokens, file) do
    {line, col} = token_location(tokens)

    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Expected an identifier, got #{describe_token(tokens)}",
         location: %{file: file, line: line, col: col},
         fix_hint: "Add an identifier here",
         fix_code: "name",
         span: token_span(tokens),
         fix_changes: :code
       }
     ]}
  end

  # `int count` and `Int count`. In `count int` the ':' is missing, but nobody can tell here
  # which of two small words is the type.
  defp expect_name_before_type(
         [{kind, {line, _} = at, first}, {:ident, {line, _}, second}, next | _],
         file
       )
       when kind in [:ident, :upper_ident] and elem(next, 0) != :colon do
    example = if kind == :upper_ident, do: "#{second}: #{first}", else: "count: Int"

    single_error(at, file, %Error{
      code: "E0001",
      message: "Expected a name, a ':' and a type, got '#{first} #{second}'",
      fix_hint: "The name comes first, then its type, as in #{example}",
      span: Error.span(line, elem(at, 1), String.length(first))
    })
  end

  defp expect_name_before_type(_tokens, _file), do: :ok

  # The name of a field, with a ':' after it. A reserved word means nothing there, so it
  # is a name like any other: `type` and `match` are common keys of JSON.
  defp expect_field_name([{word, _}, {:colon, _} = colon | rest], _file) when word in @reserved,
    do: {:ok, Atom.to_string(word), [colon | rest]}

  defp expect_field_name([{:string, at, segments}, {:colon, _} | _], file),
    do: single_error(at, file, quoted_name_error(at, segments))

  defp expect_field_name(tokens, file), do: expect_lower_ident(tokens, file)

  defp quoted_name_error({line, col}, segments) do
    error = %Error{code: "E0001", message: "The name of a field is written without quotes"}

    with [literal: text] <- segments, true <- text =~ ~r/\A[a-z_][a-zA-Z0-9_]*\z/ do
      %{
        error
        | fix_hint: "Write #{text}: instead of \"#{text}\":",
          fix_code: text,
          fix_changes: :code,
          edit_kind: :replace,
          span: Error.span(line, col, String.length(text) + 2)
      }
    else
      _ ->
        %{
          error
          | fix_hint:
              "A name has only letters, digits and '_', and it starts with a small letter or " <>
                "'_'. Map.put(map, key, value) puts any other text into a map as a key"
        }
    end
  end

  defp expect_upper_ident([{:upper_ident, _, name} | rest], _file) do
    {:ok, name, rest}
  end

  defp expect_upper_ident(tokens, file) do
    {line, col} = token_location(tokens)

    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Expected a type/module name (uppercase), got #{describe_token(tokens)}",
         location: %{file: file, line: line, col: col},
         fix_hint: "Add a capitalized name here",
         fix_code: "TypeName",
         span: token_span(tokens),
         fix_changes: :code
       }
     ]}
  end

  # Syntax errors are labelled as fixes to the code. Inside a capability or the
  # phase graph even a missing bracket is a fix to the rules (see `Skein.Error`).
  defp fix_changes_rules({:error, errors}) do
    {:error, Enum.map(errors, &%{&1 | fix_changes: :rules})}
  end

  defp token_location([{_, {line, col}} | _]), do: {line, col}
  defp token_location([{_, {line, col}, _} | _]), do: {line, col}
  defp token_location(_), do: {0, 0}

  # The span of the token, or only its start if its length is not known
  defp token_span([token | _]) do
    {line, col} = token_position(token)
    Error.span(line, col, token_length(token))
  end

  defp token_span(_), do: nil

  # 0 if it is not known: the lexer keeps the value of a number or a string, and not how it
  # was written.
  defp token_length({kind, _at, name}) when kind in [:ident, :upper_ident],
    do: String.length(name)

  defp token_length({_kind, _at, _value}), do: 0
  defp token_length({:eof, _at}), do: 0
  defp token_length({kind, _at}), do: String.length(token_text(kind))

  defp describe_token([{:eof, _} | _]), do: "end of file"
  defp describe_token([token | _]), do: shown_token(token)
  defp describe_token(_), do: "unknown"

  # The text of a token as a program has it, for a fix.
  defp token_text(:lbrace), do: "{"
  defp token_text(:rbrace), do: "}"
  defp token_text(:lparen), do: "("
  defp token_text(:rparen), do: ")"
  defp token_text(:lbracket), do: "["
  defp token_text(:lbracket_after_value), do: "["
  defp token_text(:rbracket), do: "]"
  defp token_text(:arrow), do: "->"
  defp token_text(:colon), do: ":"
  defp token_text(:comma), do: ","
  defp token_text(:dot), do: "."
  defp token_text(:eq), do: "="
  defp token_text(:eq_eq), do: "=="
  defp token_text(:neq), do: "!="
  defp token_text(:lt), do: "<"
  defp token_text(:gt), do: ">"
  defp token_text(:lte), do: "<="
  defp token_text(:gte), do: ">="
  defp token_text(:and_and), do: "&&"
  defp token_text(:or_or), do: "||"
  defp token_text(:plus), do: "+"
  defp token_text(:minus), do: "-"
  defp token_text(:star), do: "*"
  defp token_text(:slash), do: "/"
  defp token_text(:bang), do: "!"
  defp token_text(:question), do: "?"
  defp token_text(:at), do: "@"
  defp token_text(:ampersand), do: "&"
  defp token_text(:pipe), do: "|>"
  defp token_text(:pipe_single), do: "|"
  defp token_text(keyword), do: to_string(keyword)

  # The fix for an expected token. If the text names the token itself, in quotes, the
  # fix can be made as it is. Anything else is only a template.
  defp default_fix_code(expected) do
    case Regex.run(~r/^'([^']*)'$/, expected) do
      [_, literal] -> {literal, :insert_before}
      nil -> {example_fix_code(expected), nil}
    end
  end

  defp example_fix_code("a pattern"), do: "_"
  defp example_fix_code("a type name"), do: "TypeName"
  defp example_fix_code("a variant name"), do: "VariantName"
  defp example_fix_code("a route string"), do: "\"/path\""
  defp example_fix_code("a queue name string"), do: "\"queue_name\""
  defp example_fix_code("a topic name string"), do: "\"topic_name\""
  defp example_fix_code("a cron string"), do: "\"0 * * * *\""
  defp example_fix_code("a trace file string"), do: "\"trace.json\""
  defp example_fix_code("a description string"), do: "\"description\""
  defp example_fix_code("a test description string"), do: "\"description\""
  defp example_fix_code("a scenario description string"), do: "\"description\""
  defp example_fix_code("a golden test description string"), do: "\"description\""
  defp example_fix_code("an error type name"), do: "ErrorName"

  defp example_fix_code("an HTTP method (GET, POST, PUT, PATCH, DELETE)"), do: "GET"

  defp example_fix_code("a capability kind (e.g., http.out)"), do: "http.out"

  defp example_fix_code("a tool name (e.g., CreateRefund or Stripe.CreateRefund)"),
    do: "CreateRefund"

  defp example_fix_code("a phase reference (Phase.VariantName)"), do: "Phase.VariantName"

  defp example_fix_code("'start' or 'phase' after 'on'"),
    do: "on start(param: Type) -> { ... }"

  defp example_fix_code("a tool section (description, input, output, errors, implement)"),
    do: "input { field: Type }"

  defp example_fix_code("a supervisor body element (child, strategy:, max_restarts:)"),
    do: "strategy: one_for_one"

  defp example_fix_code("an option of the child (name: value)"), do: "restart: transient"

  defp example_fix_code("a nested 'capability' or an 'implement' block"),
    do: "implement(...) -> Type { ... }"

  defp example_fix_code(_expected), do: nil

  defp meta_from_tokens([{_, {line, col}} | _], file), do: %{line: line, col: col, file: file}
  defp meta_from_tokens([{_, {line, col}, _} | _], file), do: %{line: line, col: col, file: file}
  defp meta_from_tokens(_, file), do: %{line: 0, col: 0, file: file}

  defp unexpected_token_error(tokens, file, expected) do
    {fix_code, edit_kind} = default_fix_code(expected)
    unexpected_token_error(tokens, file, expected, fix_code, edit_kind)
  end

  defp unexpected_token_error(tokens, file, expected, fix_code, edit_kind \\ nil) do
    {line, col} = token_location(tokens)

    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Expected #{expected}, got #{describe_token(tokens)}",
         location: %{file: file, line: line, col: col},
         fix_hint: "Write #{expected} here",
         fix_code: fix_code,
         span: token_span(tokens),
         edit_kind: edit_kind,
         fix_changes: if(fix_code, do: :code)
       }
     ]}
  end

  # A comma may stand between the names or values of a list. Between pieces of code
  # there is none.
  defp skip_comma([{:comma, _} | rest]), do: rest
  defp skip_comma(tokens), do: tokens

  defp comma_in_code_error(pieces, {line, col}, file) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "There is no comma between #{pieces}",
         location: %{file: file, line: line, col: col},
         fix_hint: "Remove the comma",
         fix_code: "",
         span: Error.span(line, col, 1),
         edit_kind: :replace,
         fix_changes: :code
       }
     ]}
  end

  # A name that lacks the token after it. The span is that of the name, and the fix goes
  # behind it.
  defp missing_token_after_error(keyword, token, {line, col}, file) do
    {:error,
     [
       %Error{
         code: "E0001",
         severity: :error,
         message: "Missing '#{token}' after '#{keyword}'",
         location: %{file: file, line: line, col: col},
         fix_hint: "Add '#{token}' after '#{keyword}'",
         fix_code: token,
         span: Error.span(line, col, String.length(keyword)),
         edit_kind: :insert_after,
         fix_changes: :code
       }
     ]}
  end

  defp op_to_atom(:plus), do: :+
  defp op_to_atom(:minus), do: :-
  defp op_to_atom(:star), do: :*
  defp op_to_atom(:slash), do: :/
  defp op_to_atom(:eq_eq), do: :==
  defp op_to_atom(:neq), do: :!=
  defp op_to_atom(:lt), do: :<
  defp op_to_atom(:gt), do: :>
  defp op_to_atom(:lte), do: :<=
  defp op_to_atom(:gte), do: :>=
  defp op_to_atom(:and_and), do: :&&
  defp op_to_atom(:or_or), do: :||

  # The first argument of tool.call and tool.schema is the name of a tool.
  defp maybe_convert_tool_ref_arg(
         %AST.FieldAccess{subject: %AST.Identifier{name: "tool"}, field: method},
         [first_arg | rest]
       )
       when method in ["call", "schema"] do
    [AST.to_tool_ref(first_arg) | rest]
  end

  defp maybe_convert_tool_ref_arg(_target, args), do: args
end
