defmodule Skein.Analyzer.Patterns do
  @moduledoc """
  The patterns of a `match`. A match that passes takes every value of its type.

  - A pattern fits the type of the value: a literal has this type (E0020), a variant is one
    of its variants (E0010, E0020), and it has a pattern for each of its fields (E0020).
  - No value is left without an arm (E0021 for `Bool`, E0024 for every other type). An arm
    with a guard does not count, because the guard can be false.

  A type with too many values to list, such as `String`, needs an arm that takes them all,
  and so does a value whose type the compiler does not know.
  """

  alias Skein.Analyzer
  alias Skein.AST
  alias Skein.Error

  # What a pattern takes: every value, or the values of one variant or literal, with what
  # is inside it.
  @typep shape :: :_ | {String.t() | boolean() | integer() | list(), [shape()]}

  # So many missing patterns are named in one error.
  @shown 10

  # ------------------------------------------------------------------
  # One pattern
  # ------------------------------------------------------------------

  @doc """
  Reads one pattern for a value of this type: its shape, the names that it gives to values
  with their types, and its errors.

  A pattern with an error counts as the variant that it names, or else as one that takes
  everything. So the match gets no second error for the same mistake.
  """
  @spec read(AST.expr(), Analyzer.skein_type(), map()) ::
          {shape(), [{String.t(), Analyzer.skein_type()}], [Error.t()]}
  def read(%AST.Wildcard{}, _type, _env), do: {:_, [], []}

  # A type that nobody declared has an error of its own. A name in lower case is a record of
  # the compiler, such as the state of an agent or the request of a handler.
  def read(pattern, {:user_type, <<first, _::binary>> = name}, env)
      when first in ?A..?Z and not is_map_key(env.types, name),
      do: {:_, open_bindings([pattern], env), []}

  def read(%AST.Identifier{name: <<first, _::binary>> = name}, type, _env)
      when first not in ?A..?Z,
      do: {:_, [{name, type}], []}

  # In its arm, the name of a variant without data stands for this value, with this type. A
  # `None` holds nothing, so it is an Option of whatever is needed.
  def read(%AST.Identifier{name: name} = pattern, type, env) do
    {shape, [], errors} = read_variant(pattern, name, nil, type, env)
    type = if match?({:option, _}, type), do: {:option, :unknown}, else: type
    {shape, [{name, type}], errors}
  end

  def read(%AST.Call{target: %AST.Identifier{name: name}, args: args} = pattern, type, env),
    do: read_variant(pattern, name, args, type, env)

  def read(literal, type, env) do
    {value, literal_type} =
      case literal do
        %AST.IntLit{value: value} -> {value, :int}
        %AST.BoolLit{value: value} -> {value, :bool}
        %AST.StringLit{segments: segments} -> {segments, :string}
      end

    # An Email or a Url is the text that somebody wrote, so a text is a pattern for them.
    # The other types have a form of their own as text, which `Uuid.to_string` and its like
    # give.
    if Analyzer.types_compatible?(literal_type, type) or
         (literal_type == :string and type in [:email, :url]),
       do: {{value, []}, [], []},
       else: {:_, [], [type_error(literal, written(literal), literal_type, type, env)]}
  end

  # `args` is nil for a pattern without parentheses.
  defp read_variant(pattern, name, args, type, env) do
    case candidates(name, type, env) do
      [] ->
        {:_, open_bindings(args, env), [variant_error(pattern, name, type, env)]}

      [first | _] = candidates ->
        {_owner, variant, fields} = found = Enum.find(candidates, first, &fits?(&1, args))

        if fits?(found, args) do
          read =
            fields |> Enum.zip_with(args || [], fn {_, type}, arg -> read(arg, type, env) end)

          {{variant, Enum.map(read, &elem(&1, 0))}, Enum.flat_map(read, &elem(&1, 1)),
           Enum.flat_map(read, &elem(&1, 2))}
        else
          {{variant, Enum.map(fields, fn _ -> :_ end)}, open_bindings(args, env),
           [shape_error(pattern, name, args, found, env)]}
        end
    end
  end

  defp fits?({_owner, _variant, []}, args), do: args == nil

  defp fits?({_owner, _variant, fields}, args),
    do: is_list(args) and length(args) == length(fields)

  # The names in patterns that nothing else is reported about. With an open type they cause
  # no error in the arm.
  defp open_bindings(patterns, env),
    do: Enum.flat_map(patterns || [], &(&1 |> read(:unknown, env) |> elem(1)))

  # ------------------------------------------------------------------
  # All arms together
  # ------------------------------------------------------------------

  @doc """
  The error of a match whose arms leave out a value, or none. Takes the shapes of the arms
  without a guard. `guarded?` says if there are others.
  """
  @spec check_complete([shape()], Analyzer.skein_type(), boolean(), AST.meta(), map()) ::
          [Error.t()]
  def check_complete(shapes, type, guarded?, meta, env) do
    gaps = shapes |> Enum.map(&[&1]) |> gaps([type], env) |> Enum.take(@shown + 1)

    case Enum.map(gaps, fn [pattern] -> pattern end) do
      [] ->
        []

      missing ->
        {shown, more} = Enum.split(missing, @shown)
        list = Enum.join(shown, ", ")

        [
          %Error{
            code: if(type == :bool, do: "E0021", else: "E0024"),
            severity: :error,
            message:
              "Non-exhaustive match on #{subject(type)}: " <>
                if(missing == ["_"],
                  do: "no arm takes all other values",
                  else: "missing pattern(s) #{list}#{if more != [], do: " and more"}"
                ),
            location: Analyzer.location_from_meta(meta, env.file),
            fix_hint:
              if(missing == ["_"],
                do: "Add an arm for them: '_ -> ...'",
                else: "Add arms for #{list} or a wildcard '_' pattern"
              ) <>
                if(guarded?,
                  do: ". An arm with a guard does not count, because the guard can be false",
                  else: ""
                ),
            fix_code: Enum.map_join(shown, "\n", &"#{&1} -> value"),
            fix_changes: :code
          }
        ]
    end
  end

  # What the rows leave out: for each gap, one pattern for each of the types. A row holds
  # what one arm asks of the values of these types. Lazy, because there can be many gaps.
  #
  # This is the usual way to check a match (Maranget, "Warnings for pattern matching"): take
  # the first type apart into its variants, and look at the rows that take each of them.
  defp gaps([], types, _env), do: [Enum.map(types, fn _ -> "_" end)]
  defp gaps(_rows, [], _env), do: []

  defp gaps(rows, [type | types], env) do
    named = for [{variant, _} | _] <- rows, uniq: true, do: variant
    others = for [:_ | rest] <- rows, do: rest

    # Without a name in this place nothing is gained by taking the type apart, and a type
    # that holds itself would never end.
    case named != [] && variants(type, env) do
      variants when is_list(variants) ->
        Stream.flat_map(variants, fn {_owner, variant, fields} ->
          inner = Enum.map(fields, &elem(&1, 1))

          if variant in named do
            rows
            |> Enum.flat_map(&take_apart(&1, variant, inner))
            |> gaps(inner ++ types, env)
            |> Stream.map(fn gap ->
              {args, rest} = Enum.split(gap, length(inner))
              [written(variant, args) | rest]
            end)
          else
            args = Enum.map(inner, fn _ -> "_" end)
            others |> gaps(types, env) |> Stream.map(&[written(variant, args) | &1])
          end
        end)

      _too_many ->
        others |> gaps(types, env) |> Stream.map(&["_" | &1])
    end
  end

  defp take_apart([{variant, args} | rest], variant, _inner), do: [args ++ rest]
  defp take_apart([:_ | rest], _variant, inner), do: [Enum.map(inner, fn _ -> :_ end) ++ rest]
  defp take_apart(_other_variant, _variant, _inner), do: []

  # ------------------------------------------------------------------
  # Variants
  # ------------------------------------------------------------------

  # The variants of a type, `{type, name, fields}` each, or nil if the type has none or has
  # too many values to list.
  defp variants(:bool, _env), do: [{"Bool", true, []}, {"Bool", false, []}]

  defp variants({:option, inner}, _env),
    do: [{"Option", "Some", [{"value", Analyzer.taken_out(inner)}]}, {"Option", "None", []}]

  defp variants({:result, ok, error}, _env),
    do: [{"Result", "Ok", [{"value", ok}]}, {"Result", "Err", [{"error", error}]}]

  defp variants({kind, name}, env) when kind in [:enum, :user_type] do
    with %AST.EnumDecl{variants: variants} <- env.enums[name] do
      for %AST.Variant{name: variant, fields: fields} <- variants,
          do:
            {name, variant,
             Enum.map(fields, &{&1.name, Analyzer.resolve_type(&1.type, env.types)})}
    end
  end

  defp variants(_type, _env), do: nil

  # The variants that a name can mean, alone or after its type (`Paid` or `Order.Paid`). If
  # the type of the value is not known, that is any variant that the program knows. What is
  # in a value that can be anything can be anything too.
  defp candidates(name, type, env) do
    if open?(type) do
      inside = if type == :unknown or match?({:widened, _, _}, type), do: :unknown, else: :dynamic
      enums = for enum <- Map.keys(env.enums), do: {:enum, enum}
      tool_errors = for error <- env.tool_error_names, do: {error, error, [{"cause", inside}]}

      [{:option, :unknown}, {:result, :unknown, :unknown} | enums]
      |> Enum.flat_map(&variants(&1, env))
      |> Enum.concat(tool_errors)
      |> Enum.filter(&named?(&1, name))
      |> Enum.map(fn {owner, variant, fields} ->
        {owner, variant, Enum.map(fields, fn {field, _type} -> {field, inside} end)}
      end)
    else
      Enum.filter(variants(type, env) || [], &named?(&1, name))
    end
  end

  defp named?({owner, variant, _fields}, name), do: name in [variant, "#{owner}.#{variant}"]

  # A value of a type that says nothing about its variants
  defp open?(type), do: Analyzer.types_compatible?({:enum, nil}, type)

  # ------------------------------------------------------------------
  # Errors
  # ------------------------------------------------------------------

  defp shape_error(%{meta: meta}, name, args, {owner, variant, fields}, env) do
    variant = if owner in ["Option", "Result"], do: variant, else: "#{owner}.#{variant}"
    blank = written(name, Enum.map(fields, fn _ -> "_" end))
    named = written(name, Enum.map(fields, &elem(&1, 0)))

    given =
      case args do
        nil -> name
        [] -> "#{name}()"
        _ -> "#{name}(...)"
      end

    {message, hint, fix} =
      cond do
        fields == [] ->
          {"Variant '#{variant}' has no fields, so its pattern has no parentheses. " <>
             "'#{given}' can never match", "Write #{name}", name}

        args in [nil, []] ->
          {"Variant '#{variant}' has #{length(fields)} field(s), so its pattern has " <>
             "parentheses. '#{given}' can never match",
           "Write #{blank}, or #{named} to use the data", blank}

        true ->
          {"Pattern '#{name}' binds #{length(args)} value(s), but variant '#{variant}' has " <>
             "#{length(fields)} field(s) — this arm can never match", "Bind each field: #{named}",
           named}
      end

    # An editor would delete the patterns between the parentheses, so it gets no edit if
    # there are any.
    span = if args in [nil, []], do: Analyzer.span_of_text(meta, given, env)

    %Error{
      code: "E0020",
      severity: :error,
      message: message,
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: hint,
      fix_code: fix,
      span: span,
      edit_kind: if(span, do: :replace),
      fix_changes: :code
    }
  end

  # The type has no variant with this name: it is one of another type, or there is none.
  defp variant_error(%{meta: meta} = pattern, name, type, env) do
    enum = name |> String.split(".") |> hd()

    case {candidates(name, :unknown, env), variants(type, env)} do
      {[{owner, _variant, _fields} | _], _variants} ->
        type_error(pattern, "'#{name}'", {:enum, owner}, type, env)

      {[], [_ | _] = variants} ->
        unknown_variant_error(name, variants, meta, env)

      # `Order.Payd` says which enum it means, whatever the value is
      {[], nil} when is_map_key(env.enums, enum) ->
        unknown_variant_error(name, variants({:enum, enum}, env), meta, env)

      {[], nil} ->
        Analyzer.unknown_constructor_error(name, meta, meta, env)
    end
  end

  defp unknown_variant_error(name, [{owner, _, _} | _] = variants, meta, env) do
    names = Enum.map(variants, fn {_owner, variant, _fields} -> to_string(variant) end)
    variant = String.replace_prefix(name, "#{owner}.", "")
    similar = Analyzer.similar_name(variant, names)
    fix = if similar, do: String.replace_suffix(name, variant, similar)
    span = if similar, do: Analyzer.span_of_text(meta, name, env)
    kind = if is_map_key(env.enums, owner), do: "Enum", else: "Type"

    %Error{
      code: "E0010",
      severity: :error,
      message: "#{kind} '#{owner}' has no variant '#{variant}'",
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: "Its variants are #{Enum.join(names, ", ")}",
      fix_code: fix,
      span: span,
      edit_kind: if(span, do: :replace),
      fix_changes: if(fix, do: :code)
    }
  end

  defp type_error(%{meta: meta}, written, pattern_type, type, env) do
    value = if match?({:fields, _}, type), do: "is ", else: "has type "

    %Error{
      code: "E0020",
      severity: :error,
      message:
        "Pattern #{written} has type #{Analyzer.format_type(pattern_type)}, but the value " <>
          value <> Analyzer.format_type(type),
      location: Analyzer.location_from_meta(meta, env.file),
      fix_hint: type_hint(type, variants(type, env))
    }
  end

  defp type_hint(_type, [_ | _] = variants) do
    patterns =
      Enum.map_join(variants, ", ", fn {_owner, variant, fields} ->
        written(variant, Enum.map(fields, fn _ -> "_" end))
      end)

    "The patterns for this type are #{patterns}"
  end

  defp type_hint(:int, _), do: "Write a whole number, such as 0, or a name for the value"

  defp type_hint(type, _) when type in [:string, :email, :url],
    do: "Write a text in quotes, or a name for the value"

  defp type_hint(:float, _),
    do: "A Float has no literal patterns. Compare it in a guard: 'x if x == 1.5'"

  defp type_hint(:duration, _), do: "Match on the number: match Duration.to_seconds(value)"

  defp type_hint(type, _) when type in [:uuid, :instant],
    do: "Match on the text: match #{Analyzer.format_type(type)}.to_string(value)"

  defp type_hint({:fields, _}, _), do: Analyzer.output_hint()

  defp type_hint(type, _),
    do: "For type #{Analyzer.format_type(type)} only a name or '_' can be a pattern"

  defp subject({:option, _inner}), do: "Option"
  defp subject({:result, _ok, _error}), do: "Result"

  defp subject(type) do
    if type != :json and open?(type),
      do: "a value whose type is not known",
      else: Analyzer.format_type(type)
  end

  # A pattern as it is written
  defp written(%AST.StringLit{segments: segments}),
    do: inspect(for({:literal, text} <- segments, into: "", do: text))

  defp written(%{value: value}), do: to_string(value)

  defp written(name, args) when args in [nil, []], do: to_string(name)
  defp written(name, args), do: "#{name}(#{Enum.join(args, ", ")})"
end
