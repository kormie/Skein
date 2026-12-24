defmodule Skein.LibraryTypesTest do
  @moduledoc """
  The functions of the standard library have the types that section 5 of the spec gives
  them. A letter in a signature, as in `List.map(l: List[T], f: &(T -> U)) -> List[U]`,
  stands for one type in the whole call. So a function that is handed over takes what the
  library hands to it, and what comes out has the type of what went in.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Analyzer
  alias Skein.Analyzer.Library
  alias Skein.Compiler

  @spec_file Path.expand("../../../../docs/SKEIN_SPEC.md", __DIR__)

  # The functions that the examples hand over
  @functions """
    type Order { quantity: Int }
    fn double(x: Int) -> Int { x * 2 }
    fn shout(s: String) -> String { String.upcase(s) }
    fn size(s: String) -> Int { String.length(s) }
    fn big(x: Int) -> Bool { x > 3 }
    fn blank(s: String) -> Bool { s == "" }
    fn add(a: Int, b: Int) -> Int { a + b }
    fn longer(n: Int, s: String) -> Int { n + String.length(s) }
    fn join(a: String, b: String) -> String { "${a}${b}" }
    fn text(n: Int) -> String { "${n}" }
    fn quantity(o: Order) -> Int { o.quantity }
    fn some(x: Int) -> Option[Int] { List.first([x]) }
    fn check(x: Int) -> Result[Int, String] { Ok(x) }
    fn code(s: String) -> Int { String.length(s) }
    fn pair_ok(k: String, v: Int) -> Bool { k != "" && v > 0 }
    fn tally(acc: Map[String, Int], s: String) -> Map[String, Int] { Map.put(acc, s, 1) }
    fn count(x: Json) -> Int { 1 }
  """

  defp errors(body) do
    {:ok, %{errors: errors}} = Compiler.check_string("module M {\n#{@functions}\n#{body}\n}")
    errors
  end

  defp refused!(body) do
    case errors(body) do
      [%{code: "E0020"} = error] -> error
      [] -> flunk("accepted: #{body}")
      other -> flunk("#{body}\n#{Enum.map_join(other, "\n", &"#{&1.code} #{&1.message}")}")
    end
  end

  # ------------------------------------------------------------------
  # Section 5 of the spec
  # ------------------------------------------------------------------

  test "the signatures are the ones in section 5 of the spec" do
    [_, section] = Regex.run(~r/^## 5\. (.*?)^## 6\. /ms, File.read!(@spec_file))

    in_spec =
      for [_, name, params, return] <-
            Regex.scan(~r/^([A-Z]\w+\.\w+)\((.*)\) -> (.*?)(?:\s+--.*)?$/m, section),
          into: %{},
          do: {name, {split_params(params), return}}

    in_compiler =
      for {module, functions} <- Library.signatures(),
          {name, %{params: params, return_type: return}} <- functions,
          into: %{},
          do: {"#{module}.#{name}", {Enum.map(params, &written/1), written(return)}}

    assert Enum.sort(Map.keys(in_spec)) == Enum.sort(Map.keys(in_compiler))
    for {name, signature} <- in_spec, do: assert({name, in_compiler[name]} == {name, signature})
  end

  # `l: List[T], f: &(T -> U)` is `["List[T]", "&(T -> U)"]`
  defp split_params(params) do
    for [_, type] <- Regex.scan(~r/\w+: (&\(.*?\)|\w+(?:\[.*?\]+)?)(?:, (?=\w+: )|$)/, params),
        do: type
  end

  defp written({:fn, params, return}),
    do: "&(#{Enum.map_join(params, ", ", &written/1)} -> #{written(return)})"

  defp written(:dynamic), do: "_"
  defp written({:list, inner}), do: "List[#{written(inner)}]"
  defp written({:option, inner}), do: "Option[#{written(inner)}]"
  defp written({:map, key, value}), do: "Map[#{written(key)}, #{written(value)}]"
  # What `Result.ok` says about the error is nothing, and the spec has a letter for it
  defp written({:result, ok, :unknown}), do: "Result[#{written(ok)}, E]"
  defp written({:result, :unknown, error}), do: "Result[T, #{written(error)}]"
  defp written({:result, ok, error}), do: "Result[#{written(ok)}, #{written(error)}]"
  defp written(type), do: Analyzer.format_type(type)

  # ------------------------------------------------------------------
  # A function that is handed over
  # ------------------------------------------------------------------

  describe "a function that is handed over takes what the library hands to it" do
    test "every function of the library that takes one" do
      wrong = [
        "fn f(xs: List[Int]) -> List[String] { List.map(xs, &shout) }",
        "fn f(xs: List[Int]) -> List[Int] { List.filter(xs, &blank) }",
        "fn f(xs: List[Int]) -> String { List.reduce(xs, \"\", &join) }",
        "fn f(xs: List[Int]) -> Option[Int] { List.find(xs, &blank) }",
        "fn f(xs: List[Int]) -> List[Int] { List.sort_by(xs, &size) }",
        "fn f(xs: List[Int]) -> Bool { List.any(xs, &blank) }",
        "fn f(xs: List[Int]) -> Bool { List.all(xs, &blank) }",
        "fn f(xs: List[Int]) -> Bool { List.none(xs, &blank) }",
        "fn f(xs: List[Int]) -> Int { List.count(xs, &blank) }",
        "fn f(xs: List[Int]) -> Map[Int, List[Int]] { List.group_by(xs, &size) }",
        "fn f(m: Map[String, Int]) -> Map[String, String] { Map.map_values(m, &shout) }",
        "fn f(m: Map[Int, Int]) -> Map[Int, Int] { Map.filter(m, &pair_ok) }",
        "fn f(m: Map[String, String]) -> Map[String, String] { Map.filter(m, &pair_ok) }",
        "fn f(o: Option[Int]) -> Option[String] { Option.map(o, &shout) }",
        "fn f(o: Option[String]) -> Option[Int] { Option.flat_map(o, &some) }",
        "fn f(r: Result[Int, String]) -> Result[String, String] { Result.map(r, &shout) }",
        "fn f(r: Result[Int, String]) -> Result[Int, Int] { Result.map_err(r, &double) }",
        "fn f(r: Result[String, String]) -> Result[Int, String] { Result.flat_map(r, &check) }"
      ]

      for body <- wrong do
        error = refused!(body)
        assert error.message =~ ~r/Type mismatch in call to '\w+\.\w+': expected fn\(/, body
      end

      tested = for body <- wrong, do: Regex.run(~r/([A-Z]\w+\.\w+)\(/, body) |> List.last()

      all =
        for {module, functions} <- Library.signatures(),
            {name, %{params: params}} <- functions,
            Enum.any?(params, &match?({:fn, _, _}, &1)),
            do: "#{module}.#{name}"

      assert Enum.sort(Enum.uniq(tested)) == Enum.sort(all)
    end

    test "the error says what is handed over, and what the function takes" do
      error = refused!("fn f() -> List[String] { List.map([1], &shout) }")
      assert error.message =~ "expected fn(Int) -> String, got fn(String) -> String"
      assert error.fix_hint =~ "It is called with a value of type Int, and takes a String"

      error = refused!("fn f() -> List[Int] { List.map([\"1\"], &double) }")
      assert error.fix_hint =~ "Int.parse(text)"

      error = refused!("fn f(xs: List[Int]) -> List[Int] { List.map(xs, &add) }")
      assert error.fix_hint =~ "It is called with 1 argument(s), and takes 2"

      error = refused!("fn f(xs: List[Int]) -> List[Int] { List.filter(xs, &double) }")
      assert error.fix_hint =~ "It has to give a Bool, and gives an Int"
    end

    test "a request, a map and a record are different things" do
      handler = fn body ->
        "capability http.in handler http GET \"/\" (req) -> { respond.json(200, #{body}) }"
      end

      error = refused!(handler.("List.map([req], &quantity)"))
      assert error.fix_hint =~ "Pass the parts that are needed"

      refused!("fn f() -> List[Int] { List.map([{ quantity: 1 }], &quantity) }")
      assert errors("fn f() -> List[Int] { List.map([Order { quantity: 1 }], &quantity) }") == []
    end

    test "a function in a variable is checked too" do
      refused!("fn f(xs: List[Int]) -> List[String] { let g = &shout List.map(xs, g) }")
    end
  end

  describe "the result of the function is what the library needs" do
    test "the accumulator of a reduce goes in, comes out and goes in again" do
      assert errors("fn f(xs: List[Int]) -> Int { List.reduce(xs, 0, &add) }") == []
      assert errors("fn f(xs: List[String]) -> Int { List.reduce(xs, 0, &longer) }") == []

      refused!("fn f(xs: List[String]) -> Int { List.reduce(xs, \"\", &longer) }")
      refused!("fn f(xs: List[Int]) -> Int { List.reduce(xs, 0, &longer) }")
      refused!("fn f(xs: List[Int]) -> Bool { List.reduce(xs, 0, &add) }")
    end

    test "a reduce can start with an empty map or list" do
      assert errors("fn f(xs: List[String]) -> Map[String, Int] { List.reduce(xs, {}, &tally) }") ==
               []

      refused!(
        "fn f(xs: List[String]) -> Map[String, Int] { List.reduce(xs, { a: true }, &tally) }"
      )
    end

    test "flat_map needs an Option or a Result" do
      refused!("fn f(o: Option[Int]) -> Option[Int] { Option.flat_map(o, &double) }")

      refused!(
        "fn f(r: Result[Int, String]) -> Result[Int, String] { Result.flat_map(r, &double) }"
      )

      # The errors have to be of one type
      refused!("fn f(r: Result[Int, Int]) -> Result[Int, String] { Result.flat_map(r, &check) }")
    end

    test "the type of the call follows from the function" do
      assert errors("fn f(xs: List[Int]) -> List[String] { List.map(xs, &text) }") == []
      refused!("fn f(xs: List[Int]) -> List[Int] { List.map(xs, &text) }")
      refused!("fn f(m: Map[String, Int]) -> Map[String, Int] { Map.map_values(m, &text) }")
      refused!("fn f(o: Option[Int]) -> Option[Int] { Option.map(o, &text) }")
      refused!("fn f(xs: List[Int]) -> Map[Int, List[Int]] { List.group_by(xs, &text) }")
    end
  end

  # ------------------------------------------------------------------
  # Values of two types
  # ------------------------------------------------------------------

  describe "a letter is one type in the whole call" do
    test "two lists, sets, maps or errors that are put together" do
      for body <- [
            "fn f() -> List[Int] { List.concat([1], [\"a\"]) }",
            "fn f() -> List[List[Int]] { List.concat([[1]], [[\"a\"]]) }",
            "fn f(s: Set[Int]) -> Set[Int] { Set.add(s, \"a\") }",
            "fn f(s: Set[Int], t: Set[String]) -> Set[Int] { Set.union(s, t) }",
            "fn f(m: Map[String, Int]) -> Map[String, Int] { Map.put(m, \"a\", \"x\") }",
            "fn f(m: Map[String, Int]) -> Map[String, Int] { Map.put(m, 1, 1) }",
            "fn f(m: Map[String, Int]) -> Map[String, Int] { Map.merge(m, { a: \"x\" }) }",
            "fn f(o: Option[Int]) -> Int { Option.unwrap(o, \"none\") }",
            "fn f(r: Result[Int, String]) -> Int { Result.unwrap(r, \"none\") }"
          ],
          do: refused!(body)
    end

    test "a value or a key that cannot be there is not looked for" do
      for body <- [
            "fn f(xs: List[Int]) -> Bool { List.contains(xs, \"1\") }",
            "fn f(s: Set[Int]) -> Bool { Set.contains(s, \"1\") }",
            "fn f(s: Set[Int]) -> Set[Int] { Set.remove(s, \"1\") }",
            "fn f(m: Map[String, Int]) -> Option[Int] { Map.get(m, 1) }",
            "fn f(m: Map[String, Int]) -> Bool { Map.has(m, 1) }",
            "fn f(m: Map[String, Int]) -> Map[String, Int] { Map.delete(m, 1) }",
            "fn f() -> Option[Int] { Map.get({ a: 1 }, 1) }"
          ],
          do: refused!(body)
    end

    test "a map literal can hold values of several types, but a Map[K, V] cannot" do
      assert errors("fn f() -> Map[String, Json] { { a: 1, b: \"x\" } }") == []
      assert errors("fn f() -> Map[String, Int] { { a: 1, b: 2 } }") == []
      assert errors("fn f() -> Json { Map.put({ a: 1 }, \"b\", \"x\") }") == []
      assert errors("fn f(k: String) -> Json { Map.put({ a: 1 }, k, \"x\") }") == []
      assert errors("fn f(m: Map[String, Int]) -> Json { Map.merge({ a: \"x\" }, m) }") == []

      error = refused!("fn f() -> Map[String, Int] { { a: 1, b: \"x\" } }")
      assert error.message =~ "expected Map[String, Int], got Map[String, Json]"
      refused!("fn f() -> Map[String, Int] { Map.put({ a: 1 }, \"b\", \"x\") }")
      refused!("fn f() -> Map[String, Map[String, Int]] { { a: { b: \"x\" } } }")
      refused!("fn f() -> List[Map[String, Int]] { [{ a: 1 }, { b: \"x\" }] }")

      error =
        refused!("fn g(m: Map[String, Int]) -> Int { 1 } fn f() -> Int { g({ a: 1, b: \"x\" }) }")

      assert error.fix_hint =~ "The value of 'b' is of type String, and has to be Int"
    end

    test "a map that is built on a literal can hold values of several types too" do
      for built <- [
            ~s|{ a: 1 } \|> Map.put(k, "x") \|> Map.put("b", true)|,
            ~s|{ a: 1 } \|> Map.put(k, 1) \|> Map.put(k, "x") \|> Map.put("b", true)|,
            ~s|{ a: "x" } \|> Map.merge(m) \|> Map.put("b", true)|,
            ~s|{ a: "x" } \|> Map.merge(m) \|> Map.merge({ b: true })|,
            ~s|{ a: "x" } \|> Map.delete(k) \|> Map.put("b", true)|,
            ~s|{ a: "x" } \|> Map.filter(&known) \|> Map.put("b", true)|,
            ~s|{ a: 1, b: "x" } \|> Map.delete("b") \|> Map.put("a", true)|
          ] do
        body = fn return ->
          "fn known(k: String, v: String) -> Bool { true } " <>
            "fn f(k: String, m: Map[String, Int]) -> #{return} { #{built} }"
        end

        assert {built, errors(body.("Map[String, Json]"))} == {built, []}
        assert {built, errors(body.("Json"))} == {built, []}
        assert refused!(body.("Map[String, Int]")).message =~ "got Map[String, "
      end

      # One type for all of the values is a Map[K, V]
      ok = "fn f(k: String) -> Map[String, Int] { { a: 1 } |> Map.put(k, 2) |> Map.delete(k) }"
      assert errors(ok) == []
      refused!("fn f(k: String) -> Map[String, Int] { Map.put({ a: 1 }, k, \"x\") }")
      # Its keys are of one type, and a map that is no literal has values of one type
      refused!("fn f(k: String) -> Json { { a: 1 } |> Map.put(k, 1) |> Map.put(2, 1) }")
      refused!("fn f(m: Map[String, Int]) -> Json { Map.put(m, \"a\", \"x\") }")
    end

    test "the arms of a match with a literal and a map do not hide a type" do
      assert [%{code: "E0037"}] =
               errors("""
               fn f(m: Map[String, Int], b: Bool) -> Map[String, Int] {
                 match b { true -> m false -> { a: "x" } }
               }
               """)
    end

    test "a map with any keys starts with {}" do
      assert errors("fn f() -> Map[Int, String] { Map.put({}, 1, \"x\") }") == []
      assert errors("fn f() -> Map[Int, String] { {} }") == []
      refused!("fn f() -> Map[Int, String] { Map.put({}, \"a\", \"x\") }")
    end

    test "the pairs of a map have the type of its keys and values, if that is one" do
      assert errors("fn f(m: Map[String, String]) -> List[List[String]] { Map.entries(m) }") == []
      refused!("fn f(m: Map[String, String]) -> List[List[Int]] { Map.entries(m) }")
      refused!("fn f(m: Map[String, Int]) -> List[Int] { Map.entries(m) }")
      refused!("fn f(xs: List[Int]) -> List[Int] { List.zip(xs, xs) }")
    end
  end

  describe "a String, an Email and a Url are texts" do
    @user """
      type User { email: Email, page: Url, name: String, all: List[Email], alt: Option[Email] }
      fn known(e: Email) -> Bool { true }
      fn named(s: String) -> Bool { true }
    """

    test "and go together in a call" do
      for {return, call} <- [
            {"Bool", ~s|List.contains(u.all, "a@b.c")|},
            {"Bool", "List.contains(u.all, u.name)"},
            {"Bool", "List.contains([u.name], u.email)"},
            {"Bool", ~s|Set.contains(Set.from(u.all), "a@b.c")|},
            {"Bool", ~s|Map.has(Map.put({}, u.email, 1), "a@b.c")|},
            {"Bool", "String.contains(u.email, u.page)"},
            {"Option[Int]", ~s|Map.get(scores, "a@b.c")|},
            {"Map[Email, Int]", "Map.put(scores, u.email, 1)"},
            {"List[Email]", "List.filter(u.all, &named)"},
            {"List[String]", "List.filter([u.name], &known)"},
            {"List[Email]", "List.concat(u.all, [u.email])"},
            # What holds two of them holds Strings
            {"String", ~s|Option.unwrap(u.alt, "none")|},
            {"List[String]", "List.concat(u.all, [u.name])"},
            {"List[String]", ~s|List.concat(["a"], u.all)|},
            {"Map[String, Int]", ~s|Map.put(scores, "a", 1)|},
            {"String", "String.trim(u.email)"},
            # A map literal has Strings too, where a map of texts is needed
            {"Map[String, Email]", ~s|{ a: "a@b.c", b: u.email }|}
          ] do
        body = "#{@user} fn f(u: User, scores: Map[Email, Int]) -> #{return} { #{call} }"
        assert {call, errors(body)} == {call, []}
      end
    end

    test "but the text of a String is not checked, so it does not become an Email" do
      for {return, call} <- [
            {"Email", ~s|Option.unwrap(u.alt, "none")|},
            {"List[Email]", ~s|List.concat(u.all, ["none"])|},
            {"Email", "String.trim(u.email)"},
            {"List[Email]", "[u.name]"}
          ],
          do: refused!("#{@user} fn f(u: User) -> #{return} { #{call} }")
    end

    test "and nothing else is one" do
      refused!("#{@user} fn f(u: User) -> Bool { List.contains(u.all, 1) }")
      refused!("fn f(id: Uuid) -> Bool { List.contains([id], \"a\") }")
      refused!("fn f(id: Uuid) -> Int { String.length(id) }")
    end
  end

  # ------------------------------------------------------------------
  # Values whose type is not known
  # ------------------------------------------------------------------

  describe "a value whose type is not known goes through" do
    test "Json, and what memory gives" do
      ok = [
        "fn f(xs: List[Json]) -> List[Int] { List.map(xs, &double) }",
        "fn f(xs: List[Int]) -> List[Int] { List.map(xs, &count) }",
        "fn f(xs: List[Json]) -> Bool { List.contains(xs, 1) }",
        "fn f(xs: List[Json]) -> List[Json] { List.concat(xs, [1]) }",
        "fn f(xs: List[Json]) -> List[Json] { List.concat([1], xs) }",
        "fn f(m: Map[String, Json]) -> Map[String, Json] { Map.put(m, \"a\", 1) }",
        "fn f(o: Option[Json]) -> Json { Option.unwrap(o, 1) }"
      ]

      for body <- ok, do: assert({body, errors(body)} == {body, []})

      memory = """
      capability memory.kv("x")
      fn f() -> List[String] { List.map(memory.get("k")!, &shout) }
      fn g() -> List[Int] { List.map([memory.get("k")!], &double) }
      fn h() -> List[Int] { List.concat(memory.get("k")!, [1]) }
      fn i() -> Int { List.reduce([1], memory.get("k")!, &add) }
      """

      assert errors(memory) == []

      # What the function gives is known all the same
      error =
        refused!("""
        capability memory.kv("x")
        fn f() -> String { List.reduce([1], memory.get("k")!, &add) }
        """)

      assert error.message =~ "expected String, got Int"
    end

    test "the error for a map with values of any type calls them Json" do
      error = refused!("fn f() -> Json { Map.put({ a: 1 }, 5, 1) }")
      assert error.message =~ "expected String, got Int"

      error = refused!("fn f() -> Json { Map.merge({ a: 1 }, 5) }")
      assert error.message =~ "expected Map[String, Json], got Int"
      refute error.fix_hint =~ "dynamic"
    end

    test "a list with a Json value is a list of Json, in any order" do
      for list <- ["[j, 1, \"a\"]", "[1, j, \"a\"]", "[1, j]"],
          do: assert({list, errors("fn f(j: Json) -> List[Json] { #{list} }")} == {list, []})

      for list <- ["[m, { a: 1 }]", "[{ a: 1 }, m]", "[{ a: 1, b: \"x\" }, m]"],
          type = "Map[String, Json]",
          do:
            assert({list, errors("fn f(m: #{type}) -> List[#{type}] { #{list} }")} == {list, []})

      refused!("fn f(m: Map[String, Int]) -> List[Map[String, Int]] { [{ a: 1, b: \"x\" }, m] }")
      refused!("fn f(m: Map[String, Int]) -> List[Map[String, Int]] { [m, { a: 1, b: \"x\" }] }")
    end

    test "what an empty list gives is None, so the other argument says what comes out" do
      for value <- ["List.first([])", ~s|Map.get({}, "a")|, "List.find([], &big)"] do
        assert errors("fn f() -> String { Option.unwrap(#{value}, \"\") }") == []
        assert errors("fn f() -> Option[Int] { #{value} }") == []
        assert refused!("fn f() -> Int { Option.unwrap(#{value}, \"\") }").message =~ "got String"
      end
    end

    test "an empty list fits everywhere" do
      assert errors("fn f() -> List[Int] { List.concat([], [1]) }") == []
      assert errors("fn f() -> List[String] { List.map([], &shout) }") == []
      assert errors("fn f(s: String) -> Set[String] { Set.add(Set.from([]), s) }") == []
      assert errors("fn f() -> List[Int] { List.tail([]) }") == []
    end

    test "a result that is left open is still known to be a list" do
      refused!("fn f(xs: List[Int], ys: List[String]) -> List[Int] { List.zip(xs, ys) }")
    end
  end

  # ------------------------------------------------------------------
  # Any function, with any values
  # ------------------------------------------------------------------

  # The pairs of `zip` and `entries` can hold two types, and then the type of what is in
  # them is not known (spec §4.4).
  @open ~w(List.zip Map.entries)

  @calls for {module, functions} <- Library.signatures(),
             {name, signature} <- functions,
             "#{module}.#{name}" not in @open,
             do: {"#{module}.#{name}", signature}

  @letters ~w(T U K V E F)

  @texts [:string, :email, :url]

  property "a call is accepted exactly if each letter is one type, and then it never crashes" do
    check all(
            {name, %{params: params, return_type: return}} <- member_of(@calls),
            right <- letters(),
            wrong <- letters(),
            slips <- list_of(frequency([{5, constant(false)}, {1, constant(true)}]), length: 4),
            {last_slip, param_slips} = List.pop_at(slips, -1),
            given =
              for(
                {param, slip} <- Enum.zip(params, param_slips),
                do: put_letters(param, if(slip, do: wrong, else: right))
              ),
            used = put_letters(return, if(last_slip, do: wrong, else: right)),
            values <-
              given |> Enum.reject(&match?({:fn, _, _}, &1)) |> Enum.map(&value/1) |> fixed_list(),
            max_runs: 600
          ) do
      source = program(name, given, used)

      case Compiler.compile_string(source) do
        {:module, mod} ->
          assert fits?(params, given, return, used),
                 "accepted, and the types do not fit:\n" <> source

          assert is_integer(apply(mod, :run, values)), source

        {:error, errors} ->
          assert Enum.all?(errors, &(&1.code == "E0020")), inspect(errors)

          refute fits?(params, given, return, used),
                 "refused, and the types fit:\n#{source}\n#{inspect(Enum.map(errors, & &1.message))}"
      end
    end
  end

  defp letters do
    type =
      member_of(@texts ++ [:int, :bool, {:list, :int}, {:list, :email}, {:option, :string}])

    fixed_map(Map.new(@letters, &{&1, type}))
  end

  defp put_letters({:var, letter}, letters), do: Map.fetch!(letters, letter)
  # What `Result.ok` leaves open
  defp put_letters(:unknown, _letters), do: :string

  defp put_letters(types, letters) when is_list(types),
    do: Enum.map(types, &put_letters(&1, letters))

  defp put_letters(type, letters) when is_tuple(type) do
    [tag | parts] = Tuple.to_list(type)
    List.to_tuple([tag | put_letters(parts, letters)])
  end

  defp put_letters(type, _letters), do: type

  # Is there one type for each letter that makes `params` into `given`, and `return` into
  # `used`? The three texts are one type for this, but not in what comes out: that has the
  # type that went in, and a String if several did. None of the other types fits another one.
  defp fits?(params, given, return, used) do
    found =
      params
      |> in_letters(given, :gives)
      |> Enum.group_by(fn {_side, letter, _type} -> letter end)

    letters =
      Map.new(found, fn {letter, types} ->
        case Enum.uniq(for {:gives, _, type} <- types, do: type) do
          [type] -> {letter, type}
          [type | _] -> {letter, as_string(type)}
        end
      end)

    one_type? = fn {_letter, types} ->
      types |> Enum.uniq_by(fn {_side, _letter, type} -> as_string(type) end) |> length() == 1
    end

    Enum.all?(found, one_type?) and put_letters(return, letters) == used
  end

  # Every type that stands where `param` has a letter. What a function takes has to fit, and
  # does not say what the letter is.
  defp in_letters({:var, letter}, type, side), do: [{side, letter, type}]

  defp in_letters({:fn, params, return}, {:fn, takes, gives}, _side),
    do: in_letters(params, takes, :takes) ++ in_letters(return, gives, :gives)

  defp in_letters(params, types, side) when is_list(params),
    do: params |> Enum.zip(types) |> Enum.flat_map(fn {p, t} -> in_letters(p, t, side) end)

  defp in_letters(param, type, side) when is_tuple(param),
    do: in_letters(Tuple.to_list(param), Tuple.to_list(type), side)

  defp in_letters(_param, _type, _side), do: []

  defp as_string(type) when type in @texts, do: :string
  defp as_string({kind, type}), do: {kind, as_string(type)}
  defp as_string(type), do: type

  # A module with `run`, which hands the values and functions to the call and uses all of the
  # result. Each function uses all of what it gets.
  defp program(name, given, used) do
    given = Enum.with_index(given)

    functions =
      for {{:fn, takes, gives}, i} <- given do
        params =
          takes
          |> Enum.with_index()
          |> Enum.map_join(", ", fn {t, j} -> "p#{j}: #{Analyzer.format_type(t)}" end)

        uses =
          takes
          |> Enum.with_index()
          |> Enum.map_join("\n", fn {t, j} -> "let _u#{j} = #{use_name(t)}(p#{j})" end)

        "fn f#{i}(#{params}) -> #{Analyzer.format_type(gives)} { #{uses} #{constant_of(gives)} }"
      end

    values =
      for {type, i} <- given,
          not match?({:fn, _, _}, type),
          do: "a#{i}: #{Analyzer.format_type(type)}"

    args = for {type, i} <- given, do: if(match?({:fn, _, _}, type), do: "&f#{i}", else: "a#{i}")

    types = [
      used
      | for(
          {type, _} <- given,
          part <- if(match?({:fn, _, _}, type), do: elem(type, 1), else: []),
          do: part
        )
    ]

    """
    module LibraryCall {
      fn add(a: Int, b: Int) -> Int { a + b }
      #{types |> Enum.flat_map(&parts/1) |> Enum.uniq() |> Enum.map_join("\n  ", &use_fn/1)}
      #{Enum.join(functions, "\n  ")}
      fn run(#{Enum.join(values, ", ")}) -> Int { #{use_name(used)}(#{name}(#{Enum.join(args, ", ")})) }
    }
    """
  end

  defp parts(type) when is_atom(type), do: [type]
  defp parts(type), do: [type | type |> Tuple.to_list() |> tl() |> Enum.flat_map(&parts/1)]

  defp use_name(type),
    do:
      "use_" <>
        (type |> Analyzer.format_type() |> String.replace(~r/\W+/, "_") |> String.downcase())

  defp use_fn(type),
    do: "fn #{use_name(type)}(x: #{Analyzer.format_type(type)}) -> Int { #{use_all(type)} }"

  defp use_all(:int), do: "x + 1"
  defp use_all(:string), do: "String.length(String.upcase(x))"
  defp use_all(:bool), do: "match x { true -> 1 false -> 0 }"
  defp use_all({:list, t}), do: "List.reduce(List.map(x, &#{use_name(t)}), 0, &add)"
  defp use_all({:set, t}), do: "List.reduce(List.map(Set.to_list(x), &#{use_name(t)}), 0, &add)"
  defp use_all({:option, t}), do: "match x { Some(v) -> #{use_name(t)}(v) None -> 0 }"

  defp use_all({:result, t, e}),
    do: "match x { Ok(v) -> #{use_name(t)}(v) Err(e) -> #{use_name(e)}(e) }"

  defp use_all({:map, k, v}),
    do:
      "List.reduce(List.map(Map.keys(x), &#{use_name(k)}), List.reduce(List.map(Map.values(x), &#{use_name(v)}), 0, &add), &add)"

  defp use_all(type) when type in [:email, :url], do: "String.length(x)"
  defp use_all(type) when type in [:uuid, :instant], do: "String.length(\"${x}\")"
  defp use_all(:float), do: "Float.floor(x + 1.0)"
  defp use_all(:duration), do: "Duration.to_seconds(x)"

  defp constant_of(:int), do: "7"
  defp constant_of(:string), do: "\"seven\""
  defp constant_of(:bool), do: "true"
  # A literal is a String, and what Json holds can be an Email
  defp constant_of(type) when type in [:email, :url],
    do: "Option.unwrap(Map.get({ a: 1, b: \"b\" }, \"b\"), \"\")"

  defp constant_of({:list, t}), do: "[#{constant_of(t)}]"
  defp constant_of({:option, t}), do: "List.first([#{constant_of(t)}])"
  defp constant_of({:result, t, _e}), do: "Ok(#{constant_of(t)})"

  defp value(:int), do: integer(0..9)
  defp value(type) when type in @texts, do: string(:alphanumeric, max_length: 4)
  defp value(:bool), do: boolean()
  defp value(:float), do: float(min: -9.0, max: 9.0)
  defp value(:uuid), do: constant("550e8400-e29b-41d4-a716-446655440000")
  defp value(:instant), do: constant("2026-01-01T00:00:00Z")
  defp value(:duration), do: integer(0..9)
  defp value({:list, t}), do: list_of(value(t), max_length: 3)
  defp value({:set, t}), do: map(value({:list, t}), &MapSet.new/1)
  defp value({:option, t}), do: one_of([constant(:none), map(value(t), &{:some, &1})])

  defp value({:map, k, v}),
    do: map(list_of({value(k), value(v)}, max_length: 3), &Map.new/1)

  defp value({:result, t, e}),
    do: one_of([map(value(t), &{:ok, &1}), map(value(e), &{:error, &1})])
end
