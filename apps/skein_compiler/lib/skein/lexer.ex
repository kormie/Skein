defmodule Skein.Lexer do
  @moduledoc """
  Tokenizer for Skein source code.

  Converts UTF-8 source text into a list of `{token_type, location, value?}` tuples.
  Location is `{line, col}`, both 1-indexed.

  Token formats:
  - Keywords: `{:keyword_name, {line, col}}`
  - Identifiers: `{:ident, {line, col}, name}` or `{:upper_ident, {line, col}, name}`
  - Literals: `{:int, {line, col}, value}`, `{:float, {line, col}, value}`,
    `{:string, {line, col}, segments}`
  - Operators/delimiters: `{:op_name, {line, col}}`
  - End of file: `{:eof, {line, col}}`

  A `[` is a `:lbracket`. If there is a value directly in front of it, as in `xs[0]`, it is a
  `:lbracket_after_value`, because the tokens do not say where the space is.

  String tokens with interpolation are represented as a list of segments:

      {:string, {1, 1}, [
        {:literal, "Hello, "},
        {:interpolation, {:ident, {1, 10}, "name"}},
        {:literal, "!"}
      ]}
  """

  @keywords ~w(
    module fn let match type enum handler agent tool capability
    supervisor test scenario golden on emit transition stop suspend
    true false implement idempotent
  )a

  # Words such as `input` and `state` are not in this list. They mean something in one
  # place only, so they are identifiers here, and the parser knows them by where they
  # stand. `conformance/snapshots/keywords.json` has both lists.

  @keyword_strings Enum.map(@keywords, &Atom.to_string/1)

  @doc """
  The reserved words, sorted.

  Every word that is added takes a name away from programs that use it. A word that only
  means something in one place can stay an identifier.
  """
  @spec keywords() :: [String.t()]
  def keywords, do: Enum.sort(@keyword_strings)

  @spec tokenize(String.t()) :: {:ok, list()} | {:error, [Skein.Error.t()]}
  def tokenize(source) do
    case do_tokenize(source, 1, 1, []) do
      {:ok, tokens} -> {:ok, Enum.reverse(tokens)}
      {:error, [error]} -> {:error, [prefer_missing_quote(error, source)]}
    end
  end

  defp do_tokenize(<<>>, line, col, acc) do
    {:ok, [{:eof, {line, col}} | acc]}
  end

  defp do_tokenize(<<"\r\n", rest::binary>>, line, _col, acc) do
    do_tokenize(rest, line + 1, 1, acc)
  end

  defp do_tokenize(<<"\n", rest::binary>>, line, _col, acc) do
    do_tokenize(rest, line + 1, 1, acc)
  end

  defp do_tokenize(<<"\r", rest::binary>>, line, _col, acc) do
    do_tokenize(rest, line + 1, 1, acc)
  end

  defp do_tokenize(<<c, rest::binary>>, line, col, acc) when c in [?\s, ?\t] do
    do_tokenize(rest, line, col + 1, acc)
  end

  # Comments: -- to end of line
  defp do_tokenize(<<"--", rest::binary>>, line, col, acc) do
    {rest, skipped} = skip_to_eol(rest, 0)
    # The newline handler resets the position; tracking the skipped width
    # keeps the :eof column correct when a comment ends the file.
    do_tokenize(rest, line, col + 2 + skipped, acc)
  end

  defp do_tokenize(<<"\"", rest::binary>>, line, col, acc) do
    case lex_string(rest, line, col + 1, []) do
      {:ok, segments, rest, end_line, end_col} ->
        token = {:string, {line, col}, segments}
        after_value(rest, end_line, end_col, [token | acc])

      {:error, error} ->
        {:error, [error]}
    end
  end

  defp do_tokenize(<<c, _::binary>> = source, line, col, acc) when c in ?0..?9 do
    case lex_number(source, line, col) do
      {:error, error} ->
        {:error, [error]}

      {number_token, rest, new_col} ->
        after_value(rest, line, new_col, [number_token | acc])
    end
  end

  # These come first, because `->` would also be read as `-` and `>`.
  defp do_tokenize(<<"->", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:arrow, {line, col}} | acc])
  end

  defp do_tokenize(<<"|>", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:pipe, {line, col}} | acc])
  end

  defp do_tokenize(<<"==", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:eq_eq, {line, col}} | acc])
  end

  defp do_tokenize(<<"!=", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:neq, {line, col}} | acc])
  end

  defp do_tokenize(<<"<=", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:lte, {line, col}} | acc])
  end

  defp do_tokenize(<<">=", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:gte, {line, col}} | acc])
  end

  defp do_tokenize(<<"&&", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:and_and, {line, col}} | acc])
  end

  defp do_tokenize(<<"||", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 2, [{:or_or, {line, col}} | acc])
  end

  # Single-character operators and delimiters
  defp do_tokenize(<<"=", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:eq, {line, col}} | acc])
  end

  # Behind a value on the same line `!` belongs to it, as in `f(x)!`. Anywhere else it is
  # the "not" of what comes next, which can be a list.
  defp do_tokenize(<<"!", rest::binary>>, line, col, acc) do
    acc = [{:bang, {line, col}} | acc]

    if ends_value?(tl(acc), line),
      do: after_value(rest, line, col + 1, acc),
      else: do_tokenize(rest, line, col + 1, acc)
  end

  defp do_tokenize(<<"?", rest::binary>>, line, col, acc) do
    after_value(rest, line, col + 1, [{:question, {line, col}} | acc])
  end

  defp do_tokenize(<<".", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:dot, {line, col}} | acc])
  end

  defp do_tokenize(<<":", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:colon, {line, col}} | acc])
  end

  defp do_tokenize(<<",", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:comma, {line, col}} | acc])
  end

  defp do_tokenize(<<"@", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:at, {line, col}} | acc])
  end

  defp do_tokenize(<<"&", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:ampersand, {line, col}} | acc])
  end

  defp do_tokenize(<<"{", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:lbrace, {line, col}} | acc])
  end

  defp do_tokenize(<<"}", rest::binary>>, line, col, acc) do
    after_value(rest, line, col + 1, [{:rbrace, {line, col}} | acc])
  end

  defp do_tokenize(<<"(", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:lparen, {line, col}} | acc])
  end

  defp do_tokenize(<<")", rest::binary>>, line, col, acc) do
    after_value(rest, line, col + 1, [{:rparen, {line, col}} | acc])
  end

  defp do_tokenize(<<"[", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:lbracket, {line, col}} | acc])
  end

  defp do_tokenize(<<"]", rest::binary>>, line, col, acc) do
    after_value(rest, line, col + 1, [{:rbracket, {line, col}} | acc])
  end

  defp do_tokenize(<<"|", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:pipe_single, {line, col}} | acc])
  end

  defp do_tokenize(<<"+", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:plus, {line, col}} | acc])
  end

  defp do_tokenize(<<"-", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:minus, {line, col}} | acc])
  end

  defp do_tokenize(<<"*", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:star, {line, col}} | acc])
  end

  # A comment of another language. It gets no `fix_code`, for the reason given at the other
  # characters below.
  defp do_tokenize(<<"/", next, _rest::binary>>, line, col, _acc) when next in [?/, ?*] do
    error = %Skein.Error{
      code: "E0001",
      severity: :error,
      message: "Unexpected characters: /#{<<next>>}",
      location: %{file: "unknown", line: line, col: col},
      fix_hint: "A comment starts with '--' and goes to the end of the line",
      span: Skein.Error.span(line, col, 2)
    }

    {:error, [error]}
  end

  defp do_tokenize(<<"/", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:slash, {line, col}} | acc])
  end

  defp do_tokenize(<<"<", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:lt, {line, col}} | acc])
  end

  defp do_tokenize(<<">", rest::binary>>, line, col, acc) do
    do_tokenize(rest, line, col + 1, [{:gt, {line, col}} | acc])
  end

  defp do_tokenize(<<c, _::binary>> = source, line, col, acc) when c in ?a..?z or c == ?_ do
    {name, rest, new_col} = lex_lower_ident(source, col)

    token =
      if name in @keyword_strings do
        keyword = String.to_atom(name)
        {keyword, {line, col}}
      else
        {:ident, {line, col}, name}
      end

    # Behind a dot a keyword is a name
    if match?({:ident, _, _}, token) or name in ["true", "false"] or match?([{:dot, _} | _], acc),
      do: after_value(rest, line, new_col, [token | acc]),
      else: do_tokenize(rest, line, new_col, [token | acc])
  end

  # Upper identifiers (type names, module names). Behind a dot it is a variant or a field.
  # Without one it can be a type, which has its parameters in brackets.
  defp do_tokenize(<<c, _::binary>> = source, line, col, acc) when c in ?A..?Z do
    {name, rest, new_col} = lex_upper_ident(source, col)
    token = {:upper_ident, {line, col}, name}

    if match?([{:dot, _} | _], acc),
      do: after_value(rest, line, new_col, [token | acc]),
      else: do_tokenize(rest, line, new_col, [token | acc])
  end

  # A character that Skein does not use may be all that keeps the text behind it
  # out of the program: whoever writes `# capability http.out` meant a comment, and
  # without the `#` the capability is real. Only a person knows, so there is no
  # `fix_code`, except for a semicolon that has nothing behind it.
  defp do_tokenize(<<";", rest::binary>>, line, col, _acc) do
    error = %Skein.Error{
      code: "E0001",
      severity: :error,
      message: "Unexpected character: ;",
      location: %{file: "unknown", line: line, col: col},
      fix_hint: "Skein does not use semicolons; a statement ends at the end of the line",
      span: Skein.Error.span(line, col, 1)
    }

    if rest =~ ~r/\A[ \t]*(--|[\r\n]|\z)/,
      do: {:error, [%{error | fix_code: "", edit_kind: :replace, fix_changes: :code}]},
      else: {:error, [error]}
  end

  defp do_tokenize(<<c::utf8, _rest::binary>>, line, col, _acc) do
    {:error,
     [
       %Skein.Error{
         code: "E0001",
         severity: :error,
         message: "Unexpected character: #{<<c::utf8>>}",
         location: %{file: "unknown", line: line, col: col},
         fix_hint:
           "Skein does not use this character; a comment starts with '--', and text goes in " <>
             "double quotes",
         span: Skein.Error.span(line, col, String.length(<<c::utf8>>))
       }
     ]}
  end

  # The tokens from the end of a value on
  defp after_value(<<"[", rest::binary>>, line, col, acc),
    do: do_tokenize(rest, line, col + 1, [{:lbracket_after_value, {line, col}} | acc])

  defp after_value(rest, line, col, acc), do: do_tokenize(rest, line, col, acc)

  defp ends_value?([{:ident, {line, _col}, _name} | _], line), do: true

  defp ends_value?([{kind, {line, _col}} | _], line),
    do: kind in [:rparen, :rbracket, :rbrace, :bang, :question]

  defp ends_value?(_acc, _line), do: false

  # --- String lexing ---

  defp lex_string(<<>>, _line, _col, _segments), do: {:error, :unterminated_string}

  defp lex_string(<<"\"", rest::binary>>, line, col, segments) do
    {:ok, Enum.reverse(segments), rest, line, col + 1}
  end

  defp lex_string(<<"\\n", rest::binary>>, line, col, segments) do
    lex_string(rest, line, col + 2, add_literal_char(segments, "\n"))
  end

  defp lex_string(<<"\\t", rest::binary>>, line, col, segments) do
    lex_string(rest, line, col + 2, add_literal_char(segments, "\t"))
  end

  defp lex_string(<<"\\\\", rest::binary>>, line, col, segments) do
    lex_string(rest, line, col + 2, add_literal_char(segments, "\\"))
  end

  defp lex_string(<<"\\\"", rest::binary>>, line, col, segments) do
    lex_string(rest, line, col + 2, add_literal_char(segments, "\""))
  end

  defp lex_string(<<"\\$", rest::binary>>, line, col, segments) do
    lex_string(rest, line, col + 2, add_literal_char(segments, "$"))
  end

  defp lex_string(<<"${", rest::binary>>, line, col, segments) do
    case lex_interpolation(rest, line, col + 2) do
      {:ok, interp_tokens, rest, end_line, end_col} ->
        lex_string(rest, end_line, end_col, [{:interpolation, interp_tokens} | segments])

      {:error, _} = error ->
        error
    end
  end

  defp lex_string(<<"\n", rest::binary>>, line, _col, segments) do
    lex_string(rest, line + 1, 1, add_literal_char(segments, "\n"))
  end

  defp lex_string(<<c::utf8, rest::binary>>, line, col, segments) do
    lex_string(rest, line, col + 1, add_literal_char(segments, <<c::utf8>>))
  end

  # A string that lacks its closing quote runs on to the next quote. From there the
  # quotes pair up wrongly, and the string that is open at the end of the file is the
  # last one. The broken one is the first that is still open where its line ends.
  #
  # On the way to the end the text of the other strings is read as code, and something
  # in it may not be Skein, such as the `$` of `"${name}"`. That is not what is wrong
  # if the whole program can be read with one more quote.
  defp prefer_missing_quote(error, source) do
    case open_strings(source) do
      [] ->
        error

      [{line, before, text} | more] ->
        missing_quote = missing_quote_error(line, before, text)
        closed = tokenize_closed(missing_quote, source)

        cond do
          error != :unterminated_string and closed == :error ->
            error

          # A string may go on over more lines, and then it is not known which one is broken
          more != [] ->
            hint = "#{missing_quote.fix_hint}, here or in a string further down"
            %{missing_quote | fix_hint: hint}

          text_ends_earlier?(before, text) ->
            missing_quote

          true ->
            offer_quote(missing_quote, closed)
        end
    end
  end

  # For each line that ends inside a string: what is before that string, and its text
  defp open_strings(source) do
    line_with_open_string =
      ~r/\A((?:[^"-]|-(?!-)|"(?:[^"\\]|\\.)*+")*+)"((?:[^"\\]|\\.?)*+)\z/

    for {line_text, line} <- Enum.with_index(String.split(source, ~r/\r\n|\r|\n/), 1),
        [_, before, text] <- [Regex.run(line_with_open_string, line_text)],
        do: {line, before, text}
  end

  defp missing_quote_error(line, before, text) do
    # In characters, as the lexer counts columns
    [col, width] = for part <- [before, "\"" <> text], do: length(String.codepoints(part))

    %Skein.Error{
      code: "E0002",
      severity: :error,
      message: "Unterminated string literal",
      location: %{file: "unknown", line: line, col: col + 1},
      fix_hint: "Add a closing double quote where the text ends",
      span: Skein.Error.span(line, col + 1, width)
    }
  end

  # Whether the text likely ends before its line does, so that a quote at the end of
  # the line would take code into the string: an operator, a closing bracket, a comma or
  # a comment. Without any text the quote may be a closing one, and with another string
  # on the line that one may be broken.
  defp text_ends_earlier?(before, text) do
    before =~ "\"" or String.trim(text) == "" or
      text =~ ~r/&&|\|\||\|>|->|[=!<>]=|\s[-+*\/<>=]\s|[)\]]|,\s*\z|--/
  end

  # The tokens of the program with the string closed at the end of its line.
  defp tokenize_closed(error, source) do
    with {:ok, fixed} <- Skein.Error.Edit.apply_fix(source, with_quote(error)),
         {:ok, tokens} <- do_tokenize(fixed, 1, 1, []) do
      {:ok, Enum.reverse(tokens)}
    else
      _ -> :error
    end
  end

  # Suggests the quote only if the program parses with it.
  defp offer_quote(%{span: %{start: start}} = error, closed) do
    with {:ok, tokens} <- closed,
         {:ok, program} <- Skein.Parser.parse(tokens) do
      in_capability? =
        Enum.any?(Skein.AST.walk(program), fn
          %Skein.AST.Capability{span: span} ->
            position(span.start) < position(start) and position(start) < position(span.end)

          _ ->
            false
        end)

      if in_capability?,
        do: %{with_quote(error) | fix_changes: :rules},
        else: with_quote(error)
    else
      _ -> error
    end
  end

  defp with_quote(error),
    do: %{error | fix_code: "\"", edit_kind: :insert_after, fix_changes: :code}

  defp position(%{line: line, col: col}), do: {line, col}

  defp add_literal_char([{:literal, existing} | rest], char) do
    [{:literal, existing <> char} | rest]
  end

  defp add_literal_char(segments, char) do
    [{:literal, char} | segments]
  end

  # What is between ${ and }: a name, or fields of one, such as req.params.id.
  defp lex_interpolation(source, line, col) do
    case lex_interpolation_expr(source, line, col) do
      {:ok, nil, <<"}", _::binary>>, end_line, end_col} ->
        {:error,
         %Skein.Error{
           code: "E0002",
           severity: :error,
           message: "Empty string interpolation: '${}' must name a value to interpolate",
           location: %{file: "unknown", line: end_line, col: end_col},
           fix_hint:
             "Interpolate a binding (e.g. ${name}), or escape the dollar sign as \\${ for literal text",
           fix_code: nil,
           span: Skein.Error.point(end_line, end_col)
         }}

      {:ok, tokens, <<"}", rest::binary>>, end_line, end_col} ->
        {:ok, tokens, rest, end_line, end_col + 1}

      {:ok, name, rest, end_line, end_col} ->
        if closing_brace_ahead?(rest, name) do
          {:error,
           %Skein.Error{
             code: "E0002",
             severity: :error,
             message:
               "Expressions are not allowed in string interpolation; " <>
                 "only an identifier with optional dot access is supported " <>
                 "(e.g. ${name}, ${user.id})",
             location: %{file: "unknown", line: end_line, col: end_col},
             fix_hint:
               "Bind the expression to a variable with 'let' first, " <>
                 "then interpolate the variable",
             fix_code: nil,
             span: Skein.Error.point(end_line, end_col)
           }}
        else
          {:error,
           %Skein.Error{
             code: "E0002",
             severity: :error,
             message: "Unterminated string interpolation, expected '}'",
             location: %{file: "unknown", line: end_line, col: end_col},
             fix_hint:
               if(name,
                 do: "Add a closing '}' after the interpolation expression",
                 else: "Write a name right after '${', and a '}' behind it"
               ),
             fix_code: if(name, do: "}"),
             span: Skein.Error.point(end_line, end_col),
             edit_kind: if(name, do: :insert_after),
             fix_changes: if(name, do: :code)
           }}
        end

      {:error, _} = error ->
        error
    end
  end

  # A '}' later on the same line means the interpolation is closed but
  # contains more than the supported identifier/dot-access form. There may be
  # whole texts in between, as in `${name || ""}`. A single quote ends the text
  # that the interpolation stands in, as in `fn f() -> String { "Hi ${name" }`,
  # and so does one right behind the name. Behind another '${', the '}' is that one's.
  defp closing_brace_ahead?(<<?", _::binary>>, name) when name != nil, do: false

  defp closing_brace_ahead?(rest, _name),
    do: rest =~ ~r/\A(?:(?!\$\{)[^"\\\r\n}]|(\\?")(?:(?!\$\{)[^"\\\r\n])*\1)*\}/

  defp lex_interpolation_expr(<<c, _::binary>> = source, line, col) when c in ?a..?z or c == ?_ do
    {name, rest, new_col} = lex_lower_ident(source, col)
    token = {:ident, {line, col}, name}
    lex_interpolation_dot(rest, line, new_col, token)
  end

  defp lex_interpolation_expr(<<c, _::binary>> = source, line, col) when c in ?A..?Z do
    {name, rest, new_col} = lex_upper_ident(source, col)
    token = {:upper_ident, {line, col}, name}
    lex_interpolation_dot(rest, line, new_col, token)
  end

  defp lex_interpolation_expr(source, line, col) do
    {:ok, nil, source, line, col}
  end

  defp lex_interpolation_dot(<<".", rest::binary>>, line, col, left_token) do
    case rest do
      <<c, _::binary>> when c in ?a..?z or c == ?_ ->
        {name, rest2, new_col} = lex_lower_ident(rest, col + 1)
        dot_expr = {:field_access, left_token, {line, col + 1}, name}
        lex_interpolation_dot(rest2, line, new_col, dot_expr)

      _ ->
        {:ok, left_token, <<".", rest::binary>>, line, col}
    end
  end

  defp lex_interpolation_dot(rest, line, col, token) do
    {:ok, token, rest, line, col}
  end

  # --- Number lexing ---

  defp lex_number(source, line, col) do
    {digits, rest, new_col} = lex_digits(source, col)

    case rest do
      <<".", c, _::binary>> when c in ?0..?9 ->
        {frac_digits, rest2, new_col2} =
          lex_digits(<<c, binary_part(rest, 2, byte_size(rest) - 2)::binary>>, new_col + 1)

        text = "#{digits}.#{frac_digits}"

        if String.contains?(text, "_") do
          {:error,
           %Skein.Error{
             code: "E0003",
             severity: :error,
             message:
               "Invalid number literal: underscores are not allowed in float literals (got '#{text}')",
             location: %{file: "unknown", line: line, col: col},
             fix_hint: "Remove the underscores from the float literal",
             fix_code: String.replace(text, "_", ""),
             span: Skein.Error.span(line, col, String.length(text)),
             edit_kind: :replace,
             fix_changes: :code
           }}
        else
          value = String.to_float(text)
          {{:float, {line, col}, value}, rest2, new_col2}
        end

      _ ->
        clean_digits = String.replace(digits, "_", "")
        value = String.to_integer(clean_digits)
        {{:int, {line, col}, value}, rest, new_col}
    end
  end

  defp lex_digits(source, col) do
    lex_digits(source, col, "")
  end

  defp lex_digits(<<c, rest::binary>>, col, acc) when c in ?0..?9 do
    lex_digits(rest, col + 1, acc <> <<c>>)
  end

  defp lex_digits(<<"_", c, rest::binary>>, col, acc) when c in ?0..?9 do
    lex_digits(<<c, rest::binary>>, col + 1, acc <> "_")
  end

  defp lex_digits(rest, col, acc) do
    {acc, rest, col}
  end

  # --- Identifier lexing ---

  defp lex_lower_ident(source, col) do
    lex_ident_chars(source, col, "")
  end

  defp lex_upper_ident(source, col) do
    lex_ident_chars(source, col, "")
  end

  defp lex_ident_chars(<<c, rest::binary>>, col, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ do
    lex_ident_chars(rest, col + 1, acc <> <<c>>)
  end

  defp lex_ident_chars(rest, col, acc) do
    {acc, rest, col}
  end

  # --- Comment handling ---

  # Skips to end of line, counting the characters consumed so the caller
  # can keep column tracking accurate.
  defp skip_to_eol(<<"\n", _rest::binary>> = source, count), do: {source, count}
  defp skip_to_eol(<<"\r\n", _rest::binary>> = source, count), do: {source, count}
  defp skip_to_eol(<<"\r", _rest::binary>> = source, count), do: {source, count}
  defp skip_to_eol(<<>>, count), do: {<<>>, count}
  defp skip_to_eol(<<_::utf8, rest::binary>>, count), do: skip_to_eol(rest, count + 1)
end
