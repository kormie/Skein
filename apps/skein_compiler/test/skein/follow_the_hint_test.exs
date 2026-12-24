defmodule Skein.FollowTheHintTest do
  @moduledoc """
  A coding agent does what a hint says, word for word. So each case here is a program with
  one mistake, the one error that it gets, and the program after somebody did what the hint
  says. That program has to compile.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error.Edit

  defp errors(source) do
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
    errors
  end

  # Checks both programs and returns the error of the first one.
  defp repaired_by(wrong, hint, right) do
    assert [error] = errors(wrong), wrong
    assert error.fix_hint =~ hint, "#{error.message}\n#{error.fix_hint}"
    assert errors(right) == [], right

    if error.edit_kind do
      assert {:ok, fixed} = Edit.apply_fix(wrong, error, allow: :rules)
      assert fixed == right
    end

    error
  end

  # The same for a change of one part of a program.
  defp repaired_by(source, wrong, hint, right) do
    assert String.contains?(source, wrong)
    repaired_by(source, hint, String.replace(source, wrong, right))
  end

  describe "an Option at a '!' or a '?'" do
    test "gets a value for None, and never Result.ok, which '!' takes off again" do
      source = """
      module Users {
        type User { name: String }
        fn first(users: List[User], nobody: User) -> String {
          let user = List.first(users)!
          user.name
        }
      }
      """

      error =
        repaired_by(
          source,
          "List.first(users)!",
          "Option.unwrap(value, default)",
          "Option.unwrap(List.first(users), nobody)"
        )

      assert %{code: "E0022", fix_code: "Option.unwrap(value, default)"} = error
      assert error.fix_changes == :code
    end

    test "or a match on Some and None, which can give an Err" do
      source = """
      module Users {
        fn first(names: List[String]) -> Result[String, String] {
          let name = List.first(names)?
          Ok(name)
        }
      }
      """

      right = """
      module Users {
        fn first(names: List[String]) -> Result[String, String] {
          match List.first(names) {
            Some(name) -> Ok(name)
            None -> Err("no names")
          }
        }
      }
      """

      assert %{code: "E0023", fix_code: "Option.unwrap(value, default)"} =
               repaired_by(source, "match on Some and None", right)
    end

    test "and no advice about the type of the function, which the '?' does not need" do
      for {type, body} <- [
            {"Option[Int]", "let n = List.first(numbers)?\n    List.last(numbers)"},
            {"Int", "List.first(numbers) ?? 1"}
          ] do
        source = "module M {\n  fn f(numbers: List[Int]) -> #{type} {\n    #{body}\n  }\n}"
        assert [%{code: "E0023", fix_hint: "'?' is for a Result" <> _}] = errors(source)
      end

      source = """
      module M {
        fn f(numbers: List[Int]) -> Int {
          List.first(numbers) ?? 1
        }
      }
      """

      repaired_by(
        source,
        "List.first(numbers) ?? 1",
        "Option.unwrap(value, default)",
        "Option.unwrap(List.first(numbers), 1)"
      )
    end

    test "but any other value just loses the sign" do
      for {sign, code} <- [{"!", "E0022"}, {"?", "E0023"}] do
        source = """
        module M {
          fn long(text: String) -> Result[Int, String] {
            let n = String.length(text)#{sign}
            Ok(n)
          }
        }
        """

        assert %{code: ^code, fix_code: nil} =
                 repaired_by(source, "(text)" <> sign, "Remove the '#{sign}'", "(text)")
      end
    end
  end

  describe "an error in the value that a function gives" do
    test "is the only error: its type is not a second mistake" do
      for {body, code} <- [
            {~s|"Hello, " + name|, "E0020"},
            {"nam", "E0010"},
            {"helo(name)", "E0010"},
            {"List.first([name])!", "E0022"}
          ] do
        source = "module M {\n  fn f(name: String) -> String {\n    #{body}\n  }\n}"
        assert [%{code: ^code}] = errors(source), body
      end
    end

    test "leaves out nothing when it is the only thing that is wrong" do
      source = """
      module M {
        fn f(name: String) -> String {
          respond.text(200, name)
        }
      }
      """

      assert [%{code: "E0037"}] = errors(source)
    end
  end

  test "an Err in a function that gives a plain value asks for a Result, and not for a '!'" do
    source = "module M {\n  fn f(a: Int) -> Int { Err(\"zero\") }\n}"

    error =
      repaired_by(
        source,
        "-> Int {",
        "returns a Result: -> Result[Int, String]",
        "-> Result[Int, String] {"
      )

    assert %{code: "E0020", fix_code: "-> Result[Int, String]"} = error
    refute error.fix_hint =~ "'!'"
  end

  describe "'<' and the other signs of order" do
    test "say which types they compare, and what compares two instants" do
      source = "module M {\n  fn f(a: Instant, b: Instant) -> Bool {\n    a < b\n  }\n}"

      for {sign, call} <- [
            {"<", "Instant.is_before(a, b)"},
            {">", "Instant.is_after(a, b)"},
            {"<=", "!Instant.is_after(a, b)"},
            {">=", "!Instant.is_before(a, b)"}
          ] do
        compared = String.replace(source, "<", sign)
        error = repaired_by(compared, "a #{sign} b", "two instants write #{call}", call)
        assert error.fix_hint =~ "'#{sign}' compares only Int and Float"
      end
    end

    test "do not ask for the same type when both sides have one" do
      for type <- ["String", "Bool", "List[Int]"] do
        source = "module M {\n  fn f(a: #{type}, b: #{type}) -> Bool {\n    a > b\n  }\n}"
        assert [%{code: "E0020", fix_hint: hint}] = errors(source)
        assert hint =~ "'>' compares only Int and Float"
        refute hint =~ "compatible"
      end
    end

    test "say how a number comes out of a text" do
      source = """
      module M {
        fn f(a: String) -> Result[Bool, String] {
          Ok(a < 5)
        }
      }
      """

      repaired_by(source, "a < 5", "Int.parse(text)", "Int.parse(a)? < 5")
    end
  end

  test "a field of a Result needs the value in it first" do
    source = """
    module M {
      capability http.out("a.example")
      fn f() -> Result[Int, HttpError] {
        Ok(http.get("https://a.example/").status)
      }
    }
    """

    error =
      repaired_by(source, ~s|/").status|, "'!' or '?'", ~s|/")?.status|)

    assert %{code: "E0020", fix_code: nil} = error
    assert error.fix_hint =~ "match on Ok and Err"
  end

  test "a field of an Option needs the value in it first" do
    source = """
    module M {
      type User { name: String }
      fn f(users: List[User], nobody: User) -> String {
        List.first(users).name
      }
    }
    """

    repaired_by(
      source,
      "List.first(users)",
      "Option.unwrap(value, default)",
      "Option.unwrap(List.first(users), nobody)"
    )
  end

  test "a '=' in the place of a ':' is replaced, and not kept behind it" do
    for source <- [
          "module M {\n  type T { a = String }\n}",
          "module M {\n  type T { a: Int }\n  fn f() -> T { T { a: 1 } }\n  fn g() -> T { T { a = 1 } }\n}",
          ~s|module M {\n  scenario "s" {\n    given { a = 5 }\n    expect { assert a == 5 }\n  }\n}|
        ] do
      right = String.replace(source, "a = ", "a : ")
      error = repaired_by(source, "Write ':' here", right)
      assert %{code: "E0001", fix_code: ":", edit_kind: :replace} = error
      assert error.message == "Expected ':', got '='"
    end
  end

  describe "an effect that is not called" do
    test "gets its parentheses" do
      source = """
      module Ids {
        capability uuid
        capability instant
        fn next() -> Uuid { uuid.new }
        fn now() -> Instant { instant.now() }
      }
      """

      error = repaired_by(source, "uuid.new", "uuid.new()", "uuid.new()")
      assert error.message == "'uuid.new' is an effect, and an effect can only be called"
      assert %{code: "E0020", fix_code: "uuid.new()", fix_changes: :code} = error
    end

    test "is called in a fn, which can be passed on" do
      for value <- ["http.get", "&http.get", "http", "&http"] do
        source = """
        module Pages {
          capability http.out("example.com")
          fn load(urls: List[String]) -> List[Result[HttpResponse, HttpError]] {
            List.map(urls, #{value})
          }
        }
        """

        right = """
        module Pages {
          capability http.out("example.com")
          fn load(urls: List[String]) -> List[Result[HttpResponse, HttpError]] {
            List.map(urls, &get)
          }
          fn get(url: String) -> Result[HttpResponse, HttpError] { http.get(url) }
        }
        """

        assert %{fix_code: "http.get(url)"} =
                 repaired_by(source, "call it in a fn of this module and pass that fn", right)
      end
    end

    test "but does not exist gets the ones that do" do
      for {value, message, hint, fix_code} <- [
            {"process.env.API_KEY", "Unknown effect method 'process.env'", "spawn", nil},
            {"http.fetch", "Unknown effect method 'http.fetch'", "get, post", nil},
            {"&http.fetch", "Unknown effect method 'http.fetch'", "get, post", nil},
            {"event.id", "Unknown effect method 'event.id'", "log", nil},
            {"memory.gett", "Unknown effect method 'memory.gett'", "put, get", "memory.get"},
            {"store.users.count", "Unknown store method 'store.users.count'", "get, put", nil},
            {"respond.sse", "Unknown function 'respond.sse'", "html, json, text", nil},
            {"String.size", "Unknown function 'String.size'", "length", nil}
          ] do
        source = "module M {\n  fn f() -> Int {\n    let _a = #{value}\n    1\n  }\n}"
        assert [%{code: "E0010", message: ^message, fix_code: ^fix_code} = error] = errors(source)
        assert error.fix_hint =~ hint
      end

      # A name behind an effect that exists says nothing against it
      for {value, call} <- [
            {"http.get.status", "http.get(url)"},
            {"store.users.get.name", "store.users.get(...)"}
          ] do
        source = "module M {\n  fn f() -> Int {\n    let _a = #{value}\n    1\n  }\n}"
        assert [%{code: "E0020", fix_code: ^call}] = errors(source)
      end
    end

    test "is a store too, and a function of the standard library cannot be passed on either" do
      for {value, call} <- [
            {"store.users", "store.users.get(...)"},
            {"store.users.put", "store.users.put(...)"},
            {"store", "store.table_name.get(...)"},
            {"llm.json", "llm.json[T](model, system, input)"},
            {"String.upcase", "String.upcase(arg1)"}
          ] do
        source = "module M {\n  fn f() -> Int {\n    let _a = #{value}\n    1\n  }\n}"
        assert [%{code: "E0020", fix_code: ^call, message: message}] = errors(source)
        assert message =~ "'#{value}' is a"
        assert message =~ "can only be called"
      end
    end

    test "does not make a value of the same name wrong" do
      source = """
      module M {
        type Job { new: String }
        capability queue.consume("jobs")
        handler queue "jobs" (queue) -> { trace.annotate("job", queue.new) }
        fn f(uuid: Job, store: Job) -> String { "${uuid.new}${store.new}" }
        fn http() -> Int { 1 }
        fn g() -> Int { let h = &http
          h() }
      }
      """

      assert errors(source) == []
    end

    test "does not make its capability look unused" do
      for value <- ["http.get", "http.gett(\"https://a.example/\")"] do
        source =
          "module M {\n  capability http.out\n  fn f() -> Int {\n    let _a = #{value}\n    1\n  }\n}"

        assert {:ok, %{errors: [_one], warnings: []}} = Skein.Compiler.check_string(source)
      end
    end
  end

  test "a message can have the name of an effect" do
    for name <- ["event", "queue", "http", "message"] do
      source = """
      module Orders {
        capability queue.consume("orders")
        type Order { id: String }
        handler queue "orders" (#{name}) -> {
          let order = #{name}.json[Order]()?
          trace.annotate("order", order.id)
        }
      }
      """

      assert errors(source) == [], name
    end
  end

  describe "the name of a tool" do
    @shop """
    module Shop {
      capability tool.use(Shop.Price)
      tool Shop.Price {
        description: "The price of an item"
        input { item: String }
        output { cents: Int }
        implement { Ok({ cents: 5 }) }
      }
      fn price(item: String) -> Json { CALL }
    }
    """

    test "goes before the input, so a pipe is no place for it" do
      right = String.replace(@shop, "CALL", "tool.call(Shop.Price, { item: item })!")
      schema = String.replace(@shop, "{ CALL }", "{ item |> tool.schema(Shop.Price)! }")

      for wrong <- [
            "{ item: item } |> tool.call(Shop.Price)!",
            "{ item: item } |> tool.call(Shop.Price)"
          ] do
        source = String.replace(@shop, "CALL", wrong)
        error = repaired_by(source, "without the pipe: tool.call(Shop.Price, input)", right)
        assert %{code: "E0020", fix_code: "tool.call(Shop.Price, input)"} = error
      end

      assert [%{code: "E0020", fix_code: "tool.schema(Shop.Price)"}] = errors(schema)
    end

    test "is no value, and a text in a variable" do
      source =
        String.replace(@shop, "CALL", "let t = Shop.Price\n    tool.call(t, { item: item })!")

      error = repaired_by(source, "= Shop.Price", ~s|as a text: "Shop.Price"|, ~s|= "Shop.Price"|)
      assert error.message == "'Shop.Price' is the name of a tool, and not a value"

      # In the wrong place of a call, for a name without a dot, and without the capability
      swapped = String.replace(@shop, "CALL", "tool.call({ item: item }, Shop.Price)!")

      assert %{code: "E0020"} =
               repaired_by(
                 swapped,
                 "{ item: item }, Shop.Price",
                 "first argument of a call: tool.call(Shop.Price, input)",
                 "Shop.Price, { item: item }"
               )

      # Called like a function
      called = String.replace(@shop, "CALL", "Shop.Price({ item: item })!")

      repaired_by(
        called,
        "Shop.Price({ item",
        "first argument of a call: tool.call(Shop.Price, input)",
        "tool.call(Shop.Price, { item"
      )

      short = String.replace(source, "Shop.Price", "Price")
      assert [%{message: "'Price' is the name of a tool, and not a value"}] = errors(short)

      undeclared = String.replace(source, "capability tool.use(Shop.Price)", "")

      assert "'Shop.Price' is the name of a tool, and not a value" in Enum.map(
               errors(undeclared),
               & &1.message
             )
    end
  end

  describe "a host that no capability can name" do
    @books """
    module Books {
      CAPABILITY
      fn list() -> Result[HttpResponse, HttpError] {
        http.get("https://HOST/new")
      }
    }
    """

    defp books(capability, host),
      do: @books |> String.replace("CAPABILITY", capability) |> String.replace("HOST", host)

    test "is a mistake in the URL, whatever the program declares" do
      declared = ~s|capability http.out("xn--bcher-kva.example")|

      for capability <- [declared, "capability http.out", ""],
          host <- ["bücher", "b%C3%BCcher"] do
        source = books(capability, host <> ".example")
        assert [%{code: "E0013", fix_code: nil, fix_changes: nil} = error] = errors(source)
        assert error.message =~ "has the host '#{host}.example', which cannot be requested"
        assert error.fix_hint =~ "xn-- form"
      end

      repaired_by(
        books(declared, "bücher.example"),
        "bücher",
        "xn--bcher-kva.example",
        "xn--bcher-kva"
      )
    end

    property "is never in a capability that the compiler proposes" do
      part = string([?a..?z, ?0..?9, ?-, ?_, ?., ?%, ?*, ?ü, ?:, ?@, ?!], min_length: 1)

      check all(
              host <- one_of([part, constant("[::1]"), map(part, &"a.example#{&1}")]),
              capability <- member_of(["", ~s|capability http.out("b.example")|])
            ) do
        source = books(capability, host)

        for %{fix_code: "capability " <> _} = error <- errors(source) do
          assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
          assert errors(fixed) == [], fixed
        end
      end
    end
  end

  describe "a habit from another language:" do
    # The mistake, the part of its hint that says what to do, and the program after that.
    # All of them stand in a module with the types and functions that the right ones use.
    @habits [
      {"return", "fn f(a: Int) -> Int { return a + 1 }", "Remove the word",
       "fn f(a: Int) -> Int {  a + 1 }"},
      {"null", "fn f() -> User { User { name: \"Ada\", nick: null } }",
       "a record leaves the field out", "fn f() -> User { User { name: \"Ada\" } }"},
      {"+ on texts", "fn f(a: String) -> String { \"Hello, \" + a }", "with interpolation",
       "fn f(a: String) -> String { \"Hello, ${a}\" }"},
      {"await", "fn f() -> Int { await one() }", "Remove the word", "fn f() -> Int {  one() }"},
      {"async", "async fn f() -> Int { one() }", "Remove this word", " fn f() -> Int { one() }"},
      {"def", "def f() -> Int { 1 }", "starts with 'fn'", "fn f() -> Int { 1 }"},
      {"struct", "struct Point { x: Int }", "declared with 'type'", "type Point { x: Int }"},
      {"const", "const LIMIT = 5", "A fn without parameters", "fn limit() -> Int { 5 }"},
      {"no '!'", "fn f() -> Int { get(\"/\").status }", "with '!' or '?'",
       "fn f() -> Int { get(\"/\")!.status }"},
      {"no '!' on the last line", "fn f() -> HttpResponse { get(\"/\") }", "with '!' or '?'",
       "fn f() -> HttpResponse { get(\"/\")! }"},
      {"no return type", "fn f() { 1 }", "-> Type", "fn f() -> Int { 1 }"},
      {"a type after let", "fn f() -> Int { let a: Int = 1 a }", "Remove the ':' and the type",
       "fn f() -> Int { let a = 1 a }"},
      {"no let", "fn f() -> Int { a = 1 a }", "starts with 'let'",
       "fn f() -> Int { let a = 1 a }"},
      {"print", "fn f(a: Int) -> Int { print(a) a }", "trace.annotate(\"key\", value)",
       "fn f(a: Int) -> Int { trace.annotate(\"a\", a) a }"},
      {"console.log", "fn f(a: Int) -> Int { console.log(a) a }",
       "trace.annotate(\"key\", value)", "fn f(a: Int) -> Int { trace.annotate(\"a\", a) a }"},
      {"a method", "fn f(a: String) -> Int { a.length() }", "Write String.length(a)",
       "fn f(a: String) -> Int { String.length(a) }"},
      {"a property", "fn f(a: List[Int]) -> Int { a.length }", "List.length(value) gives it",
       "fn f(a: List[Int]) -> Int { List.length(a) }"},
      {"a function without its module", "fn f(a: List[Int]) -> Int { length(a) }",
       "a function of List, String", "fn f(a: List[Int]) -> Int { List.length(a) }"},
      {"an index", "fn f(a: List[Int]) -> Option[Int] { a[0] }", "List.first(a)",
       "fn f(a: List[Int]) -> Option[Int] { List.first(a) }"},
      {"a function without a name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, fn(n) -> n + 1) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"an arrow function", "fn f(a: List[Int]) -> List[Int] { List.map(a, (n) => n + 1) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"a library function as a value",
       "fn f(a: List[String]) -> List[String] { List.map(a, &String.upcase) }",
       "call it in such a fn", "fn f(a: List[String]) -> List[String] { List.map(a, &loud) }"},
      {"a constructor", "fn f() -> User { User(\"Ada\") }",
       "with braces: User { name: value, nick: value }",
       "fn f() -> User { User { name: \"Ada\" } }"},
      {"a constructor with names", "fn f() -> User { User(name: \"Ada\") }",
       "with braces: User { name: value, nick: value }",
       "fn f() -> User { User { name: \"Ada\" } }"},
      {"a record without its name", "fn f() -> User { { name: \"Ada\" } }", "User { ... }",
       "fn f() -> User { User { name: \"Ada\" } }"},
      {"a record beside a map", "fn f(a: User) -> Bool { a == { name: \"Ada\" } }",
       "User { ... }", "fn f(a: User) -> Bool { a == User { name: \"Ada\" } }"},
      {"a variant in quotes", "fn f(a: Color) -> Bool { a == \"Red\" }", "Color.Name",
       "fn f(a: Color) -> Bool { a == Color.Red }"},
      {"a default value", "fn f(a: Int = 1) -> Int { a }", "Remove the '='",
       "fn f(a: Int) -> Int { a }"},
      {"<> around types", "fn f(a: List<Int>) -> Int { 1 }", "List[Int]",
       "fn f(a: List[Int]) -> Int { 1 }"},
      {"? and :", "fn f(a: Bool) -> Int { a ? 1 : 2 }",
       "match condition { true -> a false -> b }",
       "fn f(a: Bool) -> Int { match a { true -> 1 false -> 2 } }"},
      {"//", "// one\nfn f() -> Int { 1 }", "starts with '--'", "-- one\nfn f() -> Int { 1 }"},
      {"the library of another language", "fn f(a: Int) -> Int { Math.max(a, 1) }", "Int.max",
       "fn f(a: Int) -> Int { Int.max(a, 1) }"},

      # These get the exact edit
      {": for ->", "fn f(): Int { 1 }", "Write '->' here", "fn f()-> Int { 1 }"},
      {"=> for ->", "fn f(a: Int) -> Int { match a { 1 => 2 _ -> 3 } }", "Write '->' here",
       "fn f(a: Int) -> Int { match a { 1 -> 2 _ -> 3 } }"},
      {"= for :", "fn f() -> Int { next(n = 1) }", "Write ':' here",
       "fn f() -> Int { next(n : 1) }"},
      {"int", "fn f(a: int) -> Int { a }", "capital letter: Int", "fn f(a: Int) -> Int { a }"},
      {"and", "fn f(a: Bool, b: Bool) -> Bool { a and b }", "Write '&&'",
       "fn f(a: Bool, b: Bool) -> Bool { a && b }"},
      {"or", "fn f(a: Bool, b: Bool) -> Bool { a or b }", "Write '||'",
       "fn f(a: Bool, b: Bool) -> Bool { a || b }"},
      {"not", "fn f(a: Bool) -> Bool { not a }", "Write '!'", "fn f(a: Bool) -> Bool { ! a }"}
    ]

    for {name, wrong, hint, right} <- @habits do
      test name do
        program = fn declaration ->
          """
          module M {
          #{declaration}
          type User { name: String, nick: Option[String] }
          enum Color { Red Blue }
          capability http.out("a.example")
          fn get(path: String) -> Result[HttpResponse, HttpError] { http.get("https://a.example${path}") }
          fn one() -> Int { 1 }
          fn next(n: Int) -> Int { n + 1 }
          fn loud(text: String) -> String { String.upcase(text) }
          }
          """
        end

        repaired_by(program.(unquote(wrong)), unquote(hint), program.(unquote(right)))
      end
    end

    test "an if becomes a match, and its else has the same hint" do
      wrong = "module M {\n  fn f(a: Int) -> Int { if (a > 1) { 1 } else { 2 } }\n}"
      right = "module M {\n  fn f(a: Int) -> Int { match a > 1 { true -> 1 false -> 2 } }\n}"

      assert [%{message: "'if'" <> _} = error, %{message: "'else'" <> _}] = errors(wrong)
      assert error.fix_hint =~ "match cond { true -> ... false -> ... }"
      assert errors(right) == []
    end

    test "an error is a value, and nothing is thrown" do
      wrong = "module M {\n  fn f() -> Result[Int, String] { throw \"no\" }\n}"
      right = "module M {\n  fn f() -> Result[Int, String] { Err(\"no\") }\n}"

      # The text behind the word is the last value of the fn, so its type is wrong too
      assert [%{message: "'throw'" <> _} = error, %{code: "E0020"}] = errors(wrong)
      assert error.fix_hint =~ "Ok(value) or Err(reason)"
      assert errors(right) == []
    end

    test "nothing has to be imported" do
      right = "module M {\n  fn f() -> Int { 1 }\n}"
      repaired_by("import http\n" <> right, "Remove this line", right)
    end
  end

  describe "a name that nothing declares" do
    test "gets a similar name, and no guess at another one" do
      source = "module M {\n  fn total(price: Int) -> Int { NAME }\n}"

      for {name, meant} <- [{"prise", "price"}, {"pirce", "price"}, {"tax", nil}, {"x", nil}] do
        assert [%{fix_code: fix_code, edit_kind: kind}] =
                 errors(String.replace(source, "NAME", name))

        if meant,
          do: assert({fix_code, kind} == {meant, :replace}),
          else: assert({fix_code, kind} == {"let #{name} = value", nil})
      end

      for call <- ["save(price)", "&save", "Int.sum(price)", "http.fetch(\"x\")", "state.x"] do
        assert %{fix_code: code} = hd(errors(String.replace(source, "NAME", call)))
        refute (code || "") =~ ~r/total|patch|min/, call
      end
    end
  end

  describe "a missing token" do
    test "that is a word goes in with a space behind it" do
      right = "module M {\n  fn f() -> Int { 1 }\n}"
      wrong = "M {\n  fn f() -> Int { 1 }\n}"

      assert %{edit_kind: :insert_before} = repaired_by(wrong, "Add 'module' here", right)
    end

    @examples Path.wildcard(Path.expand("../../../../examples/**/*.skein", __DIR__))
    @tokens for path <- @examples,
                source = File.read!(path),
                [at] <- Regex.scan(~r/--[^\n]*|"[^"]*"|->|\w+|[^\s\w]/, source, return: :index),
                do: {source, at}

    property "an edit that can be applied to a syntax error leaves none before it" do
      check all({whole, {start, length}} <- member_of(@tokens), max_runs: 300) do
        <<before::binary-size(^start), _gone::binary-size(^length), rest::binary>> = whole
        source = before <> rest

        for %{code: "E0001", edit_kind: kind} = error when kind != nil <- errors(source) do
          assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
          place = &{&1.location.line, &1.location.col}

          for %{code: "E0001"} = next <- errors(fixed) do
            assert place.(next) > place.(error), "#{error.message}\n#{next.message}\n#{fixed}"
          end
        end
      end
    end
  end
end
