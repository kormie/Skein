defmodule Skein.CompleteMatchTest do
  @moduledoc """
  A `match` that the compiler accepts has an arm for every value. For that, a pattern has
  the type of the value and the shape of its variant (E0020, E0010), and the arms together
  leave no value out (E0021, E0024). The property runs the programs to see if both are
  true.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error.Edit

  @declarations """
  enum E { A(x: Int) B Pair(x: Int, y: Int) }
  enum Other { A B }
  type User { name: String email: Email }
  type T { a: Option[Int] }
  tool Shop.Price {
    input { sku: String }
    output { price: Int }
    errors { SoldOut }
    implement { Ok({ price: 1 }) }
  }
  """

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  # A program with one arm in each line, from line 2 on
  defp program(type, arms) do
    """
    module M { #{String.replace(@declarations, "\n", " ")} fn f(v: #{type}, ok: Bool) -> Int { match v {
    #{Enum.join(arms, "\n")}
    } } }
    """
  end

  defp errors(type, arms), do: diagnostics(program(type, arms))

  # The code of each error, with its line and what it proposes
  defp summary(type, arms),
    do: for(error <- errors(type, arms), do: {error.code, error.location.line, error.fix_code})

  describe "a pattern without the shape of its variant" do
    test "is one error at the pattern, which says how to write it" do
      assert [bare] = errors("E", ["E.A -> 1", "E.B -> 2", "E.Pair(_, _) -> 3"])
      assert %{code: "E0020", location: %{line: 2, col: 1}, fix_code: "E.A(_)"} = bare

      assert bare.message ==
               "Variant 'E.A' has 1 field(s), so its pattern has parentheses. " <>
                 "'E.A' can never match"

      assert bare.fix_hint == "Write E.A(_), or E.A(x) to use the data"

      assert [called] = errors("E", ["A(_) -> 1", "E.B() -> 2", "Pair(_, _) -> 3"])
      assert %{code: "E0020", location: %{line: 3, col: 1}, fix_code: "E.B"} = called

      assert called.message ==
               "Variant 'E.B' has no fields, so its pattern has no parentheses. " <>
                 "'E.B()' can never match"

      assert called.fix_hint == "Write E.B"
    end

    test "has a fix that an editor can apply, at any depth" do
      for {type, pattern, repaired} <- [
            {"E", "E.A", "E.A(_)"},
            {"E", "A", "A(_)"},
            {"E", "A()", "A(_)"},
            {"E", "E.Pair", "E.Pair(_, _)"},
            {"E", "B()", "B"},
            {"Option[Int]", "Some", "Some(_)"},
            {"Option[Int]", "None()", "None"},
            {"Option[Int]", "Some()", "Some(_)"},
            {"Result[Int, String]", "Ok", "Ok(_)"},
            {"Result[Int, String]", "Err", "Err(_)"},
            {"Option[Option[Int]]", "Some(None())", "Some(None)"},
            {"Option[Option[Int]]", "Some(Some)", "Some(Some(_))"},
            {"Result[E, String]", "Ok(E.A)", "Ok(E.A(_))"},
            {"Result[E, Option[E]]", "Err(Some(B()))", "Err(Some(B))"},
            {"StoreError", "NotFound()", "NotFound"},
            {"Result[Int, HttpError]", "Err(HttpError.Status)", "Err(HttpError.Status(_, _))"},
            # A value whose type is not known can be a value of any enum
            {"Json", "E.A", "E.A(_)"},
            {"Json", "None()", "None"},
            {"Json", "SoldOut", "SoldOut(_)"}
          ] do
        source = program(type, ["#{pattern} -> 1", "_ -> 2"])
        assert [%{code: "E0020"} = error] = diagnostics(source), pattern
        assert {:ok, fixed} = Edit.apply_fix(source, error)
        assert fixed == program(type, ["#{repaired} -> 1", "_ -> 2"])
        assert diagnostics(fixed) == [], repaired
      end
    end

    test "counts as the variant that it names, so another one that is missing is reported too" do
      assert summary("Option[Int]", ["Some -> 1", "None -> 0"]) == [{"E0020", 2, "Some(_)"}]

      assert summary("Result[Int, String]", ["Ok -> 1", "Err -> 0"]) == [
               {"E0020", 2, "Ok(_)"},
               {"E0020", 3, "Err(_)"}
             ]

      assert [{"E0020", 2, "E.A(_)"}, {"E0024", 1, "Pair(_, _) -> value"}] =
               summary("E", ["E.A -> 1", "E.B -> 2"])
    end

    test "is found with the wrong number of values too" do
      assert [error] = errors("E", ["A(x, y) -> x", "_ -> 2"])
      assert %{code: "E0020", fix_code: "A(x)", edit_kind: nil} = error

      assert error.message ==
               "Pattern 'A' binds 2 value(s), but variant 'E.A' has 1 field(s) — " <>
                 "this arm can never match"

      assert [%{code: "E0020", fix_code: "B", edit_kind: nil}] =
               errors("E", ["B(x) -> x", "_ -> 2"])

      assert [%{code: "E0020"} = option] = errors("Option[Int]", ["Some(x, y) -> x", "_ -> 2"])
      assert option.message =~ "Pattern 'Some' binds 2 value(s), but variant 'Some' has 1"
    end

    test "is found in the phases of an agent" do
      source = """
      agent M {
        enum Phase { Work -> [] }
        on start() -> { transition(Phase.Work) }
        on phase(Phase.Work) -> {
          let _ = match Phase.Work { Phase.Work() -> 1 }
          stop()
        }
      }
      """

      assert [%{code: "E0020", fix_code: "Phase.Work"}] = diagnostics(source)
    end
  end

  describe "a pattern of another type" do
    test "is an error at the pattern, which says what can stand there" do
      for {type, pattern, hint} <- [
            {"Float", "1", "'x if x == 1.5'"},
            {"String", "1", "a text in quotes"},
            {"Email", "1", "a text in quotes"},
            {"Url", "true", "a text in quotes"},
            {"Int", ~s("1"), "such as 0"},
            {"Int", "true", "such as 0"},
            {"Bool", "0", "true, false"},
            {"Uuid", ~s("a"), "Uuid.to_string(value)"},
            {"Instant", ~s("2026-01-01T00:00:00Z"), "Instant.to_string(value)"},
            {"Duration", "60", "Duration.to_seconds(value)"},
            {"User", ~s("ann"), "a name or '_'"},
            {"List[Int]", "None", "a name or '_'"},
            {"E", "1", "A(_), B, Pair(_, _)"},
            {"E", "None", "A(_), B, Pair(_, _)"},
            {"E", "Other.B", "A(_), B, Pair(_, _)"},
            {"Int", "E.B", "such as 0"},
            {"Option[Int]", "Ok(_)", "Some(_), None"},
            {"Option[Int]", "Some(B)", "such as 0"},
            {"Result[Int, String]", ~s|Err(1)|, "a text in quotes"}
          ] do
        assert [error] = errors(type, ["#{pattern} -> 1", "_ -> 2"]), "#{type}: #{pattern}"
        assert %{code: "E0020", severity: :error, location: %{line: 2}} = error
        assert error.message =~ "but the value has type"
        assert error.fix_hint =~ hint, error.fix_hint
      end
    end

    test "says both types" do
      assert [error] = errors("Float", ["1 -> 1", "_ -> 2"])

      assert error.message == "Pattern 1 has type Int, but the value has type Float"

      assert [error] = errors("E", ["Other.A -> 1", "_ -> 2"])
      assert error.message == "Pattern 'Other.A' has type Other, but the value has type E"
    end

    # An Email and a Url are the text that somebody wrote, so a text is a pattern for them.
    # The other types that are written as a text or a number need a function first.
    test "is not a text for an Email or a Url" do
      {:module, module} =
        Skein.Compiler.compile_string("""
        module TextPatterns {
          fn email(v: Email) -> Int { match v { "ann@x.example" -> 1 _ -> 2 } }
          fn url(v: Option[Url]) -> Int { match v { Some("https://x.example/") -> 1 _ -> 2 } }
          fn uuid(v: Uuid) -> Int { match Uuid.to_string(v) { "u" -> 1 _ -> 2 } }
          fn instant(v: Instant) -> Int {
            match Instant.to_string(v) { "2026-01-01T00:00:00Z" -> 1 _ -> 2 }
          }
          fn duration(v: Duration) -> Int { match Duration.to_seconds(v) { 60 -> 1 _ -> 2 } }
        }
        """)

      assert [module.email("ann@x.example"), module.email("bob@x.example")] == [1, 2]
      assert [module.url({:some, "https://x.example/"}), module.url(:none)] == [1, 2]
      assert [module.uuid("u"), module.uuid("v")] == [1, 2]
      assert module.instant("2026-01-01T00:00:00Z") == 1
      assert [module.duration(60), module.duration(61)] == [1, 2]

      for type <- ["Email", "Url"] do
        assert [%{code: "E0024", fix_code: "_ -> value"}] = errors(type, [~s("a" -> 1)])
      end
    end

    test "is the variant of the value if two enums have a variant with this name" do
      assert errors("E", ["A(_) -> 1", "B -> 2", "Pair(_, _) -> 3"]) == []
      assert errors("Other", ["A -> 1", "B -> 2"]) == []
      assert errors("Json", ["A -> 1", "A(_) -> 2", "_ -> 3"]) == []
    end
  end

  describe "a variant that does not exist" do
    test "is not taken for a name that fits every value" do
      assert [error] = errors("E", ["A(_) -> 1", "Pear(_, _) -> 2", "B -> 3"])
      assert %{code: "E0010", location: %{line: 3}} = error
      assert error.message == "Enum 'E' has no variant 'Pear'"
      assert error.fix_code =~ "Pair"

      for {type, pattern} <- [
            {"E", "Nope"},
            {"E", "E.Nope"},
            {"Option[Int]", "Nope"},
            {"Result[Int, String]", "Result.Nope"},
            {"Json", "Nope(_)"},
            {"Json", "E.Nope"}
          ] do
        assert [%{code: "E0010", location: %{line: 2}}] =
                 errors(type, ["#{pattern} -> 1", "_ -> 2"]),
               pattern
      end
    end
  end

  describe "arms that leave a value out" do
    test "are an error that names what is missing" do
      for {type, arms, code, missing} <- [
            {"Bool", ["true -> 1"], "E0021", ["false"]},
            {"E", ["A(_) -> 1"], "E0024", ["B", "Pair(_, _)"]},
            {"Option[Int]", ["None -> 1"], "E0024", ["Some(_)"]},
            {"Option[Bool]", ["None -> 1", "Some(true) -> 2"], "E0024", ["Some(false)"]},
            {"Option[Int]", ["None -> 1", "Some(1) -> 2"], "E0024", ["Some(_)"]},
            {"E", ["A(1) -> 1", "B -> 2", "Pair(_, 0) -> 3"], "E0024", ["A(_)", "Pair(_, _)"]},
            {"Result[Option[Int], String]", ["Ok(Some(_)) -> 1", "Err(_) -> 2"], "E0024",
             ["Ok(None)"]},
            {"Result[User, StoreError]", ["Ok(_) -> 1", "Err(NotFound) -> 2"], "E0024",
             ["Err(Failed(_))", "Err(Denied(_))"]},
            # Each variant has an arm, and still the two together do not take every value
            {"Result[Bool, Bool]", ["Ok(true) -> 1", "Err(false) -> 2"], "E0024",
             ["Ok(false)", "Err(true)"]}
          ] do
        assert [error] = errors(type, arms), inspect(arms)
        assert %{code: ^code, severity: :error, location: %{line: 1}} = error
        assert error.message =~ "missing pattern(s) #{Enum.join(missing, ", ")}"
        assert error.fix_code == Enum.map_join(missing, "\n", &"#{&1} -> value")
      end
    end

    test "need an arm for all other values if the type has too many to list" do
      for {type, arms} <- [
            {"Int", ["0 -> 1", "1 -> 2"]},
            {"String", [~s("a" -> 1)]},
            {"Uuid", ["v if ok -> 1"]},
            {"Json", [~s("a" -> 1), "0 -> 2", "true -> 3", "false -> 4"]},
            {"Json", ["Some(_) -> 1", "None -> 2"]}
          ] do
        assert [%{code: "E0024", fix_code: "_ -> value"}] = errors(type, arms), inspect(arms)
        assert errors(type, arms ++ ["_ -> 9"]) == []
        assert errors(type, arms ++ ["other -> 9"]) == []
      end
    end

    test "do not count an arm with a guard, because the guard can be false" do
      assert [error] = errors("Int", ["n if n > 0 -> 1", "n if n <= 0 -> 2"])
      assert %{code: "E0024", fix_code: "_ -> value"} = error
      assert error.fix_hint =~ "guard"

      assert [%{code: "E0024", fix_code: "_ -> value"}] = errors("Int", ["_ if true -> 1"])

      assert [%{fix_code: "None -> value"}] =
               errors("Option[Int]", ["Some(_) -> 1", "None if ok -> 2"])
    end

    test "are found in a value whose type the compiler does not know" do
      for {value, arm} <- [
            {~s|memory.get("k")!|, ~s("a" -> 1)},
            {~s|memory.get("k")!|, "Some(_) -> 1 None -> 2"}
          ] do
        found = fn arms ->
          diagnostics("""
          module M {
            capability memory.kv("m")
            fn f() -> Int { match #{value} { #{arms} } }
          }
          """)
        end

        assert [%{code: "E0024", message: message, fix_code: "_ -> value"}] = found.(arm)
        assert message =~ "not known"
        assert found.(arm <> " _ -> 9") == []
      end
    end

    test "are not reported for a value that has an error of its own" do
      for source <- [
            "module M { fn f() -> Int { match nope(1) { true -> 1 } } }",
            "module M { fn f() -> Int { let x = nope(1) match x { true -> 1 } } }"
          ] do
        assert [%{code: "E0010"}] = diagnostics(source)
      end
    end

    # A test is checked for a Bool that nothing uses (E0053), and for that one arm of a
    # match is looked at without the others.
    test "are not looked for in a part of a match" do
      found = fn arms ->
        diagnostics("""
        module M {
          fn log(s: String) -> String { s }
          test "t" {
            match Err("no") {
              Err(m) -> assert m == "no"
              Ok(v) -> match v { #{arms} }
            }
          }
        }
        """)
      end

      one = ~s|1 -> { log("one") assert false }|
      assert found.(one <> " _ -> assert false") == []
      assert [%{code: "E0024", location: %{line: 6}}] = found.(one)
    end

    test "stop at a few examples if there are many" do
      fields = Enum.map_join(1..12, ", ", &"f#{&1}: Bool")
      flags = List.duplicate("true", 12) |> Enum.join(", ")

      assert [%{code: "E0024"} = error] =
               diagnostics("""
               module M {
                 enum Flags { F(#{fields}) }
                 fn f(v: Flags) -> Int { match v { F(#{flags}) -> 1 } }
               }
               """)

      assert length(String.split(error.fix_code, "\n")) < 12
      assert error.message =~ "and more"
    end

    test "end for an enum that holds itself" do
      tree = "enum Tree { Leaf Node(left: Tree, right: Tree) }"
      arms = "Leaf -> 1 Node(Leaf, _) -> 2 Node(_, Leaf) -> 3"

      assert [%{fix_code: "Node(Node(_, _), Node(_, _)) -> value"}] =
               diagnostics("module M { #{tree} fn f(v: Tree) -> Int { match v { #{arms} } } }")
    end
  end

  describe "a value that is no value of its enum" do
    test "is an error, with the way to write one" do
      for {value, message, fix} <- [
            {"A", "Variant 'E.A' has 1 field(s)", "E.A(x)"},
            {"E.A", "Variant 'E.A' has 1 field(s)", "E.A(x)"},
            {"E", "'E' is an enum, and not a value", nil}
          ] do
        assert [%{code: "E0020"} = error] =
                 diagnostics(
                   "module M { enum E { A(x: Int) B } fn f() -> Int { match #{value} { A(_) -> 1 B -> 2 } } }"
                 )

        assert error.message =~ message
        assert error.fix_code == fix
      end
    end

    test "is an enum before it is a variant of another one" do
      assert [%{code: "E0020", message: "'Status' is an enum, and not a value"} = error] =
               diagnostics("module M { enum Status { On Off } fn f() -> Status { Status } }")

      assert error.fix_hint == "Name one of its variants: Status.On, Status.Off"

      # Without that enum it is a variant of HttpError, which has no name behind a dot
      assert [%{code: "E0010", message: "Unknown enum 'Status'"}] =
               diagnostics("module M { fn f() -> Int { let _s = Status.On 1 } }")
    end

    test "is not the variant that has the name of its enum, or that needs no values" do
      {:module, module} =
        Skein.Compiler.compile_string("""
        module Values {
          enum Off { Off On }
          enum Late { Timeout(x: Int) }
          fn off() -> Off { Off }
          fn missing() -> Result[Int, NotFound] { Err(NotFound) }
          fn timeout() -> HttpError { Timeout }
          fn same(r: Result[Int, StoreError]) -> Result[Int, StoreError] {
            match r { Ok(n) -> Ok(n) Err(NotFound) -> Err(NotFound) Err(e) -> Err(e) }
          }
        }
        """)

      assert module.off() == :off
      assert module.missing() == {:error, :not_found}
      assert module.timeout() == :timeout
      assert module.same({:error, :not_found}) == {:error, :not_found}
    end
  end

  test "in its own arm, None is an Option of whatever is needed" do
    {:module, module} =
      Skein.Compiler.compile_string("""
      module NoneInItsArm {
        fn length(names: List[String]) -> Option[Int] {
          match List.first(names) { Some(s) -> List.first([String.length(s)]) None -> None }
        }
        fn nested(r: Result[Option[String], String]) -> Option[Option[Int]] {
          match r { Ok(None) -> List.first([None]) Ok(_) -> List.first([List.first([1])]) Err(_) -> List.first([]) }
        }
        fn same(name: Option[String]) -> Option[String] { match name { Some(_) -> name None -> None } }
      }
      """)

    assert {module.length(["ann"]), module.length([])} == {{:some, 3}, :none}
    assert {module.nested({:ok, :none}), module.nested({:error, "x"})} == {{:some, :none}, :none}
    assert module.same(:none) == :none

    # It is still an Option, and an enum is still the enum
    for {type, result, arms} <- [
          {"Option[Int]", "Int", "Some(n) -> n None -> None"},
          {"E", "Other", "A(_) -> Other.A B -> B _ -> Other.B"}
        ] do
      source =
        "module M { enum E { A(x: Int) B C } enum Other { A B } " <>
          "fn f(v: #{type}) -> #{result} { match v { #{arms} } } }"

      assert ["E0020" | _] = for(error <- diagnostics(source), do: error.code)
    end

    # The messages say `None`, and there is no type to propose
    [arms, returned] =
      diagnostics(
        "module M { fn f(o: Option[String]) -> String { match o { None -> None Some(x) -> x } } }"
      )

    assert arms.message == "Match arm type mismatch: expected None, got String"
    assert returned.message == "Function return type mismatch: expected String, got None"
    assert {returned.fix_code, returned.fix_changes} == {nil, nil}
  end

  # The compiler does not know what a memory holds, see rule 4 in section 4.3 of the
  # specification.
  test "a value that is not of the type it is passed on as has no arm, and the program crashes" do
    {:module, module} =
      Skein.Compiler.compile_string("""
      module PassedOn {
        capability memory.kv("passed_on")
        fn label(done: Bool) -> String { match done { true -> "done" false -> "open" } }
        fn f() -> String {
          memory.put("task", { done: "yes" })!
          label(memory.get("task")!.done)
        }
      }
      """)

    assert_raise CaseClauseError, ~r/"yes"/, fn -> module.f() end
  end

  # ------------------------------------------------------------------
  # Against the running program
  # ------------------------------------------------------------------

  # {name in the source, some values, literal patterns, variants with the types of their
  # fields}. If the type is open, one of the values has no literal pattern, so `_` is the
  # only way to take them all.
  @open_types [
    {"Int", [0, 1, 7], ["0", "1"], []},
    {"String", ["", "a", "z"], [~s|""|, ~s|"a"|], []},
    {"Float", [0.0, 2.5], [], []},
    {"Email", ["ann@x.example", "bob@x.example"], [~s|"ann@x.example"|], []},
    {"Uuid", ["6f9b1c1e-0000-4000-8000-000000000000"], [], []},
    {"Duration", [60], [], []},
    {"Json", [nil, 0, "a", true, %{"a" => 1}], ["0", ~s|"a"|, "true", "None"], []}
  ]
  @bool {"Bool", [true, false], ["true", "false"], []}

  # The enums share the names of their variants, so only the type tells them apart. An
  # enum can hold the ones before it.
  defp enums do
    gen all(
          shapes <- list_of(list_of(integer(0..2), min_length: 1, max_length: 3), length: 2),
          picks <- list_of(integer(0..100), length: 12)
        ) do
      {enums, _picks} =
        shapes
        |> Enum.with_index()
        |> Enum.reduce({[], picks}, fn {arities, index}, {enums, picks} ->
          known = @open_types ++ [@bool | enums]

          {variants, picks} =
            Enum.zip(["Low", "Mid", "HighUp"], arities)
            |> Enum.map_reduce(picks, fn {name, arity}, picks ->
              {used, picks} = Enum.split(picks, arity)
              {{name, Enum.map(used, &Enum.at(known, rem(&1, length(known))))}, picks}
            end)

          {enums ++ [enum("Enum#{index}", variants)], picks}
        end)

      enums
    end
  end

  defp enum(name, variants) do
    values =
      for {variant, fields} <- variants, values <- all(Enum.map(fields, &elem(&1, 1))) do
        tag = %{"Low" => :low, "Mid" => :mid, "HighUp" => :high_up}[variant]
        if values == [], do: tag, else: List.to_tuple([tag | values])
      end

    {name, values, [], variants}
  end

  # Every way to take one value from each list
  defp all([]), do: [[]]
  defp all([values | rest]), do: for(value <- values, tail <- all(rest), do: [value | tail])

  defp type(enums, depth) do
    simple = member_of(@open_types ++ [@bool | enums])

    if depth == 0 do
      simple
    else
      inner = type(enums, depth - 1)

      frequency([
        {2, simple},
        {2, map(inner, &option/1)},
        {2, map({inner, inner}, fn {ok, error} -> result(ok, error) end)}
      ])
    end
  end

  defp option({name, values, _, _} = inner),
    do:
      {"Option[#{name}]", [:none | Enum.map(values, &{:some, &1})], [],
       [{"None", []}, {"Some", [inner]}]}

  defp result({ok, ok_values, _, _} = left, {error, error_values, _, _} = right) do
    {"Result[#{ok}, #{error}]",
     Enum.map(ok_values, &{:ok, &1}) ++ Enum.map(error_values, &{:error, &1}), [],
     [{"Ok", [left]}, {"Err", [right]}]}
  end

  # Every name in a pattern is its own, so it has its place in the pattern in it
  defp pattern(type, place \\ "v")

  defp pattern({name, _values, literals, variants}, place) do
    variants =
      for {variant, fields} <- variants do
        parts = Enum.with_index(fields, &pattern(&1, "#{place}#{&2}"))
        [owner | _] = String.split(name, "[")

        gen all(parts <- fixed_list(parts), prefix <- member_of(["", "#{owner}."])) do
          if parts == [],
            do: prefix <> variant,
            else: "#{prefix}#{variant}(#{Enum.join(parts, ", ")})"
        end
      end

    case Enum.map(literals, &constant/1) ++ variants do
      [] -> member_of(["_", place])
      named -> frequency([{1, member_of(["_", place])}, {5, one_of(named)}])
    end
  end

  defp declaration({name, _values, _literals, variants}) do
    variants =
      Enum.map_join(variants, " ", fn
        {variant, []} ->
          variant

        {variant, fields} ->
          "#{variant}(#{Enum.map_join(Enum.with_index(fields), ", ", fn {{type, _, _, _}, i} -> "f#{i}: #{type}" end)})"
      end)

    "enum #{name} { #{variants} }"
  end

  defp source(enums, type, arms) do
    """
    module CompleteMatch {
      #{Enum.map_join(enums, "\n", &declaration/1)}
      fn f(v: #{type}, ok: Bool) -> Int { match v {
        #{Enum.join(arms, "\n")}
      } }
    }
    """
  end

  defp compile!(source) do
    assert {:module, module} = Skein.Compiler.compile_string(source), source
    module
  end

  property "an accepted match takes every value, and an incomplete one leaves a value out" do
    check all(
            enums <- enums(),
            {name, values, _, _} = type <- type(enums, 2),
            length(values) <= 400,
            arms <-
              list_of(tuple({pattern(type), member_of(["", "", "", "", " if ok"])}),
                min_length: 1,
                max_length: 7
              ),
            max_runs: 200
          ) do
      arms = Enum.map(arms, fn {pattern, guard} -> "#{pattern}#{guard} -> 1" end)
      source = source(enums, name, arms)
      found = Enum.filter(diagnostics(source), &(&1.severity == :error))

      if found == [] do
        module = compile!(source)
        for value <- values, ok <- [true, false], do: assert(module.f(value, ok) == 1, source)
      else
        assert [%{code: code, fix_code: fix_code, message: message}] = found, source
        assert code == if(name == "Bool", do: "E0021", else: "E0024")

        # With an arm for the rest, some value gets there
        module = compile!(source(enums, name, arms ++ ["_ -> 0"]))
        assert Enum.any?(values, &(module.f(&1, false) == 0)), source

        # The arms that the error proposes are what was missing
        proposed = String.split(String.replace(fix_code, "-> value", "-> 0"), "\n")
        module = compile_with(enums, name, arms ++ proposed, message)
        for value <- values, do: assert(module.f(value, false) in [0, 1], source)
      end
    end
  end

  # An error that stops at a few examples has more after those.
  defp compile_with(enums, name, arms, message) do
    source = source(enums, name, arms)

    case Enum.filter(diagnostics(source), &(&1.severity == :error)) do
      [] ->
        compile!(source)

      [%{fix_code: fix_code} = next] ->
        assert message =~ "and more", source
        proposed = String.split(String.replace(fix_code, "-> value", "-> 0"), "\n")
        compile_with(enums, name, arms ++ proposed, next.message)
    end
  end
end
