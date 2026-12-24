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

  # The same for a right program in which `wrong` stands in the place of `right`.
  defp repaired_by(source, right, wrong, hint, right),
    do: repaired_by(String.replace(source, right, wrong), hint, source)

  # What an agent does that makes every edit that it may make without asking.
  defp repaired_by_edits(source, tries \\ 10) do
    case Enum.find(errors(source), &(&1.edit_kind != nil and &1.fix_changes == :code)) do
      error when error != nil and tries > 0 ->
        {:ok, fixed} = Edit.apply_fix(source, error)
        repaired_by_edits(fixed, tries - 1)

      _ ->
        source
    end
  end

  describe "a type that does not exist" do
    @orders """
    module Orders {
      type Order { id: String, vip: Option[Bool] }
      fn total(order: Order) -> Int { 1 }
    }
    """

    test "gets the type that is meant as an exact edit" do
      for {written, meant} <- [
            {"order", "Order"},
            {"Odrer", "Order"},
            {"Ordder", "Order"},
            {"int", "Int"},
            {"Integer", "Int"},
            {"str", "String"},
            {"Str", "String"},
            {"string", "String"},
            {"Strng", "String"},
            {"Strin", "String"},
            {"boolean", "Bool"},
            {"double", "Float"},
            {"uuid", "Uuid"},
            {"httpresponse", "HttpResponse"},
            {"list[Int]", "List[Int]"},
            {"option[int]", "Option[Int]"}
          ] do
        source = String.replace(@orders, "(order: Order)", "(order: #{written})")
        right = String.replace(@orders, "(order: Order)", "(order: #{meant})")

        assert Enum.all?(errors(source), &(&1.code == "E0024")), written
        assert repaired_by_edits(source) == right
        assert errors(right) == []
      end
    end

    test "gets no edit if it can be another one, because the program would compile with it" do
      others =
        ~w(Customer customer number Number any object dict datetime void text char long) ++
          ~w(OrderId Error OrderLines array[Int] Vec[Order])

      similar = [
        {"Ordr", "Order"},
        {"Orders", "Order"},
        {"Order2", "Order"},
        {"book", "Bool"},
        {"Flat", "Float"},
        {"Donation", "Duration"},
        {"HttpResult", "HttpRequest"},
        {"Lint[Int]", "List"}
      ]

      for {written, meant} <- Enum.map(others, &{&1, nil}) ++ similar do
        source = String.replace(@orders, "(order: Order)", "(order: #{written})")
        assert [%{code: "E0024", fix_code: nil, edit_kind: nil} = error] = errors(source)

        if meant,
          do: assert(error.fix_hint =~ "Did you mean '#{meant}'? "),
          else: refute(error.fix_hint =~ "mean")

        if written =~ "[",
          do: assert(error.fix_hint =~ "Only List[T]"),
          else: assert(error.fix_hint =~ ~r/type [A-Z]\w+ \{ field: Type \}.* Int, /)
      end
    end

    test "is declared, with a capital letter" do
      right = """
      module Shop {
        type Customer { name: String }
        fn greet(customer: Customer) -> String { customer.name }
      }
      """

      for {use, hint} <- [
            {"Customer", "with its fields: type Customer { field: Type }"},
            {"customer", "starts with a capital letter. For a type of your own, declare it"}
          ] do
        right
        |> String.replace("  type Customer { name: String }\n", "")
        |> String.replace(": Customer", ": " <> use)
        |> repaired_by(hint, right)
      end
    end

    test "is found in a record and in the body of a request too" do
      record =
        "module M {\n  type Order { id: String }\n  fn f() -> Order { Oder { id: \"a\" } }\n}"

      repaired_by(record, "Oder", "Did you mean 'Order'?", "Order")

      request = """
      module M {
        capability http.in
        type Order { id: String }
        handler http POST "/" (req) -> {
          let order = req.json[order]()?
          respond.text(200, order.id)
        }
      }
      """

      repaired_by(request, "json[order]", "Did you mean 'Order'?", "json[Order]")
    end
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

      assert [%{fix_hint: not_a_value}, %{fix_hint: not_a_name}] = errors(swapped)
      assert not_a_value =~ "first argument of a call: tool.call(Shop.Price, input)"
      assert not_a_name == "The name of a tool comes first, as in tool.call(Shop.Buy, { ... })"

      assert swapped
             |> String.replace("{ item: item }, Shop.Price", "Shop.Price, { item: item }")
             |> errors() == []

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

  test "a value in the place of a declaration is named in plain words" do
    assert [%{code: "E0001", message: message}] = errors(~s|module M { "abc" }|)
    assert message =~ ~r/^Expected a declaration \(fn, .*\), got a string$/
  end

  test "a target of a capability without its parentheses" do
    right = """
    module M {
      capability http.out("a.example")
      fn f() -> Result[HttpResponse, HttpError] { http.get("https://a.example/") }
    }
    """

    hint = ~s|Write capability http.out("a.example")|

    error =
      repaired_by(right |> String.replace(~s|out("a.example")|, ~s|out "a.example"|), hint, right)

    assert %{code: "E0001", fix_changes: :rules, edit_kind: nil} = error
  end

  describe "the phases of an agent" do
    @worker """
    agent Worker {
      enum Phase { Work -> [Done]
        Done -> [] }
      on start(n: Int) -> { transition(Phase.Work) }
      on phase(Phase.Work) -> { transition(Phase.Done) }
      on phase(Phase.Done) -> { stop() }
    }
    """

    test "have a '->', and an edit of it changes the rules" do
      for sign <- [":", "=>"] do
        wrong = String.replace(@worker, "Work -> [", "Work #{sign} [")
        error = repaired_by(wrong, "Write '->' here, and not '#{sign}'", @worker)
        assert %{code: "E0001", fix_code: "->", fix_changes: :rules} = error
      end
    end

    test "are missing, and the hint does not end in an empty list of them" do
      source = "agent Worker {\n  enum Phase { }\n  on start() -> { transition(Phase.Done) }\n}"

      right = """
      agent Worker {
        enum Phase { Done -> [] }
        on start() -> { transition(Phase.Done) }
        on phase(Phase.Done) -> { stop() }
      }
      """

      assert %{code: "E0030", fix_changes: :rules} =
               repaired_by(source, "This agent has no phases. Declare them", right)
    end
  end

  test "a property of a value gets the library function that takes the value" do
    for {type, property, call} <- [
          {"String", "length", "String.length(VALUE)"},
          {"String", "split", "String.split(VALUE, ...)"},
          {"List[Int]", "map", "List.map(VALUE, ...)"},
          {"Instant", "is_before", "Instant.is_before(VALUE, ...)"},
          {"Duration", "seconds", "Duration.to_seconds(VALUE)"},
          {"Int", "parse", nil},
          {"Email", "domain", nil}
        ] do
      source =
        "module M {\n  fn f(a: #{type}) -> Int {\n    let _b = a.#{property}\n    1\n  }\n}"

      method = String.replace(source, "a.#{property}", "a.#{property}()")

      assert [%{code: "E0020", fix_hint: hint}] = errors(source)
      assert [%{code: "E0020", fix_code: fix_code}] = errors(method)

      if call do
        assert hint == String.replace(call, "VALUE", "value") <> " gives it"
        assert fix_code == String.replace(call, "VALUE", "a")
      else
        assert hint == "Field access is only supported on user-defined types"
        assert fix_code == nil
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
      {"{:ok, a}", "fn f(a: Int) -> Result[Int, String] { {:ok, a} }",
       "gives Ok(value) or Err(reason)", "fn f(a: Int) -> Result[Int, String] { Ok(a) }"},
      {"{:ok, n} as a pattern",
       "fn f(a: Result[Int, String]) -> Int { match a { {:ok, n} -> n _ -> 0 } }",
       "has the arms Ok(value) and Err(reason)",
       "fn f(a: Result[Int, String]) -> Int { match a { Ok(n) -> n Err(_) -> 0 } }"},
      {"[first | rest]", "fn f(a: List[Int]) -> Int { match a { [n | _] -> n _ -> 0 } }",
       "Match on List.first(list), which is Some(first) or None",
       "fn f(a: List[Int]) -> Int { match List.first(a) { Some(n) -> n None -> 0 } }"},
      {"::", "fn f() -> Color { Color::Red }", "a dot after its enum",
       "fn f() -> Color { Color.Red }"},
      {"<>", "fn f(a: String) -> String { \"Hello, \" <> a }", "joined with interpolation",
       "fn f(a: String) -> String { \"Hello, ${a}\" }"},
      {"++", "fn f(a: List[Int]) -> List[Int] { a ++ [1] }", "List.concat(a, b)",
       "fn f(a: List[Int]) -> List[Int] { List.concat(a, [1]) }"},
      {"a value without Ok",
       "fn f(a: String) -> Result[Int, String] { let n = Int.parse(a)? n + 1 }",
       "put the value in Ok(...)",
       "fn f(a: String) -> Result[Int, String] { let n = Int.parse(a)? Ok(n + 1) }"},
      {"a value without Ok in an arm",
       "fn f(a: String) -> Result[Int, String] { match Int.parse(a) { Err(b) -> Err(b) Ok(n) -> n } }",
       "put the value of the other arm in Ok(...)",
       "fn f(a: String) -> Result[Int, String] { match Int.parse(a) { Err(b) -> Err(b) Ok(n) -> Ok(n) } }"},
      {"a quoted text in ${...}", "fn f(a: String) -> String { \"Hello, ${a || \"you\"}\" }",
       "to a variable with 'let' first",
       "fn f(a: String) -> String { let b = String.trim(a) \"Hello, ${b}\" }"},
      {"return in an arm", "fn f(a: Int) -> Int { match a { 0 -> return 1 _ -> 2 } }",
       "Remove the word", "fn f(a: Int) -> Int { match a { 0 -> 1 _ -> 2 } }"},
      {"raise in an arm",
       "fn f(a: Int) -> Result[Int, String] { match a { 0 -> raise \"no\" _ -> Ok(2) } }",
       "gives a Result: Ok(value) or Err(reason)",
       "fn f(a: Int) -> Result[Int, String] { match a { 0 -> Err(\"no\") _ -> Ok(2) } }"},
      {"case", "fn f(a: Int) -> Int { case a { 1 -> 2 _ -> 3 } }", "Write 'match'",
       "fn f(a: Int) -> Int { match a { 1 -> 2 _ -> 3 } }"},
      {"case with do", "fn f(a: Int) -> Int {\ncase a do\n1 -> 2\n_ -> 3\nend\n}",
       "Write 'match'", "fn f(a: Int) -> Int {\nmatch a {\n1 -> 2\n_ -> 3\n}\n}"},
      {"switch", "fn f(a: Int) -> Int { switch a { 1 -> 2 _ -> 3 } }", "'->' in each arm",
       "fn f(a: Int) -> Int { match a { 1 -> 2 _ -> 3 } }"},
      {"n =>", "fn f(a: List[Int]) -> List[Int] { List.map(a, n => n + 1) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"fn n ->", "fn f(a: List[Int]) -> List[Int] { List.map(a, fn n -> n + 1 end) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"|n|", "fn f(a: List[Int]) -> List[Int] { List.map(a, |n| n + 1) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"(n) ->", "fn f(a: List[Int]) -> List[Int] { List.map(a, (n) -> n + 1) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"the function before the start value",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: List[Int]) -> Int { List.reduce(a, &add, 0) }",
       "Write List.reduce(arg1, arg2, &name)",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: List[Int]) -> Int { List.reduce(a, 0, &add) }"},
      {"json() of a response", "fn f() -> Json { let r = get(\"/\")! r.json() }",
       "its field 'id' is r.body.id", "fn f() -> Json { let r = get(\"/\")! r.body.id }"},
      {"a method of a field", "fn f(a: User) -> Int { a.name.length() }",
       "Write String.length(a.name)", "fn f(a: User) -> Int { String.length(a.name) }"},
      {"IO.puts", "fn f(a: Int) -> Int { IO.puts(a) a }", "trace.annotate(\"key\", value)",
       "fn f(a: Int) -> Int { trace.annotate(\"a\", a) a }"},
      {"JSON.parse",
       "capability http.in\nhandler http POST \"/x\" (r) -> { respond.json(200, JSON.parse(r.body)) }",
       "req.json[T]()",
       "capability http.in\nhandler http POST \"/x\" (r) -> { respond.json(200, r.json[User]()!) }"},
      {"DateTime.utc_now", "capability instant\nfn f() -> Instant { DateTime.utc_now() }",
       "instant.now()", "capability instant\nfn f() -> Instant { instant.now() }"},
      {"Instant.now", "capability instant\nfn f() -> Instant { Instant.now() }",
       "Did you mean 'instant.now'?", "capability instant\nfn f() -> Instant { instant.now() }"},
      {"Uuid.new", "capability uuid\nfn f() -> Uuid { Uuid.new() }", "Did you mean 'uuid.new'?",
       "capability uuid\nfn f() -> Uuid { uuid.new() }"},
      {"no body yet", "fn f() -> Int { }", "Its last expression has to give an Int",
       "fn f() -> Int { 1 }"},
      {"an answer from a fn", "fn f() -> Color { respond.text(200, \"Red\") }",
       "let the fn give the data", "fn f() -> Color { Color.Red }"},
      {"String?", "type Point { x: String? }", "has the type Option[String]",
       "type Point { x: Option[String] }"},
      {"String? of a variant", "enum Order { Paid(note: String?) }",
       "has the type Option[String]", "enum Order { Paid(note: Option[String]) }"},
      {"String? of a parameter", "fn f(a: String?) -> Int { 1 }", "as in name: String",
       "fn f(a: String) -> Int { 1 }"},
      {"a?: String of a parameter", "fn f(b: Int, a?: String) -> Int { b }", "as in name: String",
       "fn f(b: Int, a: String) -> Int { b }"},
      {"-> String | null",
       "fn f(a: Bool) -> String | null { match a { true -> \"x\" false -> null } }",
       "-> Result[String, String], with Ok(value) or Err(reason)",
       "fn f(a: Bool) -> Result[String, String] { match a { true -> Ok(\"x\") false -> Err(\"no\") } }"},
      {"String | null", "type Point { x: String | null }", "has the type Option[String]",
       "type Point { x: Option[String] }"},
      {"x?: String", "type Point { x?: String }", "as in name: Option[String]",
       "type Point { x: Option[String] }"},
      {"a '!' after an annotation", "fn f(a: Int) -> Int { trace.annotate(\"a\", a)! a }",
       "Remove the '!'", "fn f(a: Int) -> Int { trace.annotate(\"a\", a) a }"},
      {"the name of an error alone",
       "tool A.B { description: \"x\" input { id: String } output { n: Int } errors { Gone } implement { Err(Gone) } }",
       "Gone.from(value)",
       "tool A.B { description: \"x\" input { id: String } output { n: Int } errors { Gone } implement { Err(Gone.from(id)) } }"},
      {"a Result in one arm of a plain match",
       "fn f(a: String) -> Int { match a { \"\" -> 0 _ -> Int.parse(a) } }",
       "Take its value out with '!' or '?'",
       "fn f(a: String) -> Int { match a { \"\" -> 0 _ -> Int.parse(a)! } }"},
      {"return of a list or a Bool",
       "fn f(a: Bool) -> Bool { match a { true -> return false _ -> return true } }",
       "Remove the word", "fn f(a: Bool) -> Bool { match a { true -> false _ -> true } }"},
      {"return []", "fn f(a: Int) -> List[Int] {\nmatch a {\n0 -> return []\n_ -> [a]\n}\n}",
       "Remove the word", "fn f(a: Int) -> List[Int] {\nmatch a {\n0 -> []\n_ -> [a]\n}\n}"},
      {"switch with case",
       "fn f(a: Int) -> Int {\nswitch (a) {\ncase 1:\nreturn 2\ndefault:\nreturn 3\n}\n}",
       "match value { pattern -> ... _ -> ... }",
       "fn f(a: Int) -> Int {\nmatch a {\n1 -> 2\n_ -> 3\n}\n}"},
      {":: in a pattern", "fn f(a: Color) -> Int { match a { Color::Red -> 1 _ -> 2 } }",
       "a dot after its enum", "fn f(a: Color) -> Int { match a { Color.Red -> 1 _ -> 2 } }"},
      {":ok as a pattern",
       "fn f(a: Result[Int, String]) -> Int { match a { :ok -> 1 :error -> 2 } }", "no atoms",
       "fn f(a: Result[Int, String]) -> Int { match a { Ok(_) -> 1 Err(_) -> 2 } }"},
      {"<> for not equal", "fn f(a: Int) -> Bool { a <> 5 }", "write '!='",
       "fn f(a: Int) -> Bool { a != 5 }"},
      {"a++", "fn f(a: Int) -> Int { a++ }", "Write value + 1", "fn f(a: Int) -> Int { a + 1 }"},
      {"a | b", "fn f(a: Bool, b: Bool) -> Bool { a | b }", "Write '||' for 'or'",
       "fn f(a: Bool, b: Bool) -> Bool { a || b }"},
      {"[first | rest] as a value", "fn f(a: List[Int]) -> List[Int] { [0 | a] }",
       "List.concat(a, b)", "fn f(a: List[Int]) -> List[Int] { List.concat([0], a) }"},
      {"{a, b}", "fn f(a: Int, b: Int) -> Json { {a, b} }", "a name: { a: a, b: b }",
       "fn f(a: Int, b: Int) -> Json { { a: a, b: b } }"},
      {"{a, b} in a call", "fn f(a: String) -> Result[Json, String] { Ok({a, \"x\"}) }",
       "has brackets: [id, name]", "fn f(a: String) -> Result[Json, String] { Ok([a, \"x\"]) }"},
      {"{a, b} on the line of a body", "fn f(a: Int) -> Json {\nlet b = a\n{ a, b }\n}",
       "a name: { a: a, b: b }", "fn f(a: Int) -> Json {\nlet b = a\n{ a: a, b: b }\n}"},
      {"a, b on the last line", "fn f(a: Int) -> Json {\nlet b = a\na, b\n}",
       "a name: { a: a, b: b }", "fn f(a: Int) -> Json {\nlet b = a\n{ a: a, b: b }\n}"},
      {"{a, b} in a map", "fn f(a: Int, b: Int) -> Json { { c: {a, b} } }",
       "a name: { a: a, b: b }", "fn f(a: Int, b: Int) -> Json { { c: { a: a, b: b } } }"},
      {"{a, f(a)}", "fn f(a: List[Int]) -> Json { let b = {a, List.length(a)} b }",
       "a name, as in { id: id, name: name }",
       "fn f(a: List[Int]) -> Json { let b = { list: a, size: List.length(a) } b }"},
      {"match {a, b}", "fn f(a: Int, b: Int) -> Int { match {a, b} { _ -> 1 } }",
       "Match on the first one",
       "fn f(a: Int, b: Int) -> Int { match a { _ -> match b { _ -> 1 } } }"},
      {"{ name, age: 5 }",
       "type Point { x: Int y: Int }\nfn f(x: Int) -> Point {\nPoint {\nx,\ny: 1,\n}\n}",
       "Write x: x, and not only x",
       "type Point { x: Int y: Int }\nfn f(x: Int) -> Point {\nPoint {\nx: x,\ny: 1,\n}\n}"},
      {"{ a.name, age: 5 }", "fn f(a: User) -> Json { { a.name, age: 5 } }",
       "Write name: a.name, and not only a.name",
       "fn f(a: User) -> Json { { name: a.name, age: 5 } }"},
      {"a ? \"b\" : \"c\" in a map", "fn f(a: Bool) -> Json { { age: 5, b: a ? \"b\" : \"c\" } }",
       "match condition { true -> a false -> b }",
       "fn f(a: Bool) -> Json { { age: 5, b: match a { true -> \"b\" false -> \"c\" } } }"},
      {"a ? b : c in a map", "fn f(a: Int, b: Int, c: Int) -> Json { { x: a > 1 ? b : c } }",
       "match condition { true -> a false -> b }",
       "fn f(a: Int, b: Int, c: Int) -> Json { { x: match a > 1 { true -> b false -> c } } }"},
      {"fn f() :: Int", "fn f() :: Int { 1 }", "Write '->' here, and not '::'",
       "fn f() -> Int { 1 }"},
      {"else without an arrow", "fn f(a: Bool) -> Int { match a { true -> 1 else 2 } }",
       "Add '->' here", "fn f(a: Bool) -> Int { match a { true -> 1 else ->2 } }"},
      {":: in a field", "fn f() -> Json { { color: Color::Red } }", "a dot after its enum",
       "fn f() -> Json { { color: Color.Red } }"},
      {":: inside a pattern",
       "fn f(a: Result[Int, Color]) -> Int { match a { Err(Color::Red) -> 1 _ -> 2 } }",
       "a dot after its enum",
       "fn f(a: Result[Int, Color]) -> Int { match a { Err(Color.Red) -> 1 _ -> 2 } }"},
      {"(a, b) =>",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: List[Int]) -> Int { List.reduce(a, 0, (b, c) => b + c) }",
       "declare a fn in the module and pass &name",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: List[Int]) -> Int { List.reduce(a, 0, &add) }"},
      {"|n: Int|", "fn f(a: List[Int]) -> List[Int] { List.map(a, |n: Int| n + 1) }",
       "declare a fn in the module and pass &name",
       "fn f(a: List[Int]) -> List[Int] { List.map(a, &next) }"},
      {"++ at the end of a line", "fn f(a: List[Int]) -> List[Int] {\na ++\n[1]\n}",
       "List.concat(a, b)", "fn f(a: List[Int]) -> List[Int] {\nList.concat(a, [1])\n}"},
      {"++a", "fn f(a: Int) -> Int { let b = 1\n++b }", "Write value + 1",
       "fn f(a: Int) -> Int { let b = 1\nb + 1 }"},
      {"return of a tool call",
       "capability tool.use(A.B)\ntool A.B { description: \"x\" input { id: String } output { n: Int } implement { Ok({ n: 1 }) } }\nfn f(a: Int) -> Int { match a { 0 -> 1 _ -> return tool.call(A.B, { id: \"a\" })!.n } }",
       "Remove the word",
       "capability tool.use(A.B)\ntool A.B { description: \"x\" input { id: String } output { n: Int } implement { Ok({ n: 1 }) } }\nfn f(a: Int) -> Int { match a { 0 -> 1 _ -> tool.call(A.B, { id: \"a\" })!.n } }"},
      {"Enum.count", "fn f(a: List[Int]) -> Int { Enum.count(a) }",
       "In the standard library there is List.length",
       "fn f(a: List[Int]) -> Int { List.length(a) }"},
      {"implement:",
       "tool A.B { description: \"x\" input { id: String } output { n: Int } implement: { Ok({ n: 1 }) } }",
       "Remove the ':'",
       "tool A.B { description: \"x\" input { id: String } output { n: Int } implement { Ok({ n: 1 }) } }"},
      {"no '}' in the first of two texts on a line",
       "fn f(a: String) -> List[String] { [\"Hello, ${a!\", \"Bye, ${a}\"] }",
       "Add a closing '}'",
       "fn f(a: String) -> List[String] { [\"Hello, ${a}!\", \"Bye, ${a}\"] }"},
      {"IO.puts without parentheses", "fn f(a: Int) -> Int {\nIO.puts \"x\"\na\n}",
       "trace.annotate(\"key\", value)", "fn f(a: Int) -> Int {\ntrace.annotate(\"x\", a)\na\n}"},
      {"List.take without parentheses", "fn f(a: List[Int]) -> List[Int] { List.take a, 2 }",
       "as in List.take(arg1, arg2)", "fn f(a: List[Int]) -> List[Int] { List.take(a, 2) }"},
      {"add without parentheses",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: Int) -> Int { let b = add a, 2 b }",
       "as in add(arg1, arg2)",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: Int) -> Int { let b = add(a, 2) b }"},
      {"respond.json without parentheses",
       "capability http.in\nhandler http GET \"/x\" (r) -> { respond.json 200, \"ok\" }",
       "as in respond.json(arg1, arg2)",
       "capability http.in\nhandler http GET \"/x\" (r) -> { respond.json(200, \"ok\") }"},
      {"? a :b", "fn f(a: Bool, b: Int) -> Int { a ? 1 :b }",
       "match condition { true -> a false -> b }",
       "fn f(a: Bool, b: Int) -> Int { match a { true -> 1 false -> b } }"},
      {"String | Int", "type Point { x: String | Int }", "is an enum, as in enum Name {",
       "enum Text { Word(text: String) Number(value: Int) }\ntype Point { x: Text }"},
      {"null | String", "type Point { x: null | String }", "has the type Option[String]",
       "type Point { x: Option[String] }"},
      {"List[String]?", "type Point { x: List[String]? }", "has the type Option[List[String]]",
       "type Point { x: Option[List[String]] }"},
      {"json() of a response that is still in its Result",
       "fn f() -> Json { let r = get(\"/\") r.json() }",
       "'!' or '?' after the call that gives 'r'",
       "fn f() -> Json { let r = get(\"/\")! r.body }"},
      {"Enum.reduce",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: List[Int]) -> Int { Enum.reduce(a, 0, &add) }",
       "In the standard library there is List.reduce",
       "fn add(a: Int, b: Int) -> Int { a + b }\nfn f(a: List[Int]) -> Int { List.reduce(a, 0, &add) }"},
      {"DateTime.parse", "fn f(a: String) -> Instant { DateTime.parse(a)! }", "Instant.parse",
       "fn f(a: String) -> Instant { Instant.parse(a)! }"},
      {"a '!' after an annotation in a pipe",
       "fn f(a: Int) -> Int { \"a\" |> trace.annotate(a)! a }", "Remove the '!'",
       "fn f(a: Int) -> Int { \"a\" |> trace.annotate(a) a }"},

      # These get the exact edit
      {"no '}' in a text on the line of its fn", "fn f(a: String) -> String { \"Hello, ${a!\" }",
       "Add a closing '}'", "fn f(a: String) -> String { \"Hello, ${a}!\" }"},
      {"a slip in the name of an enum", "fn f() -> Color { Colr.Red }", "Did you mean 'Color'?",
       "fn f() -> Color { Color.Red }"},
      {"input:",
       "tool A.B { description: \"x\" input: { id: String } output { n: Int } implement { Ok({ n: 1 }) } }",
       "Remove the ':'",
       "tool A.B { description: \"x\" input { id: String } output { n: Int } implement { Ok({ n: 1 }) } }"},
      {": for ->", "fn f(): Int { 1 }", "Write '->' here", "fn f()-> Int { 1 }"},
      {"=> for ->", "fn f(a: Int) -> Int { match a { 1 => 2 _ -> 3 } }", "Write '->' here",
       "fn f(a: Int) -> Int { match a { 1 -> 2 _ -> 3 } }"},
      {"= for :", "fn f() -> Int { next(n = 1) }", "Write ':' here",
       "fn f() -> Int { next(n : 1) }"},
      {"int", "fn f(a: int) -> Int { a }", "Did you mean 'Int'?", "fn f(a: Int) -> Int { a }"},
      {"and", "fn f(a: Bool, b: Bool) -> Bool { a and b }", "Write '&&'",
       "fn f(a: Bool, b: Bool) -> Bool { a && b }"},
      {"or", "fn f(a: Bool, b: Bool) -> Bool { a or b }", "Write '||'",
       "fn f(a: Bool, b: Bool) -> Bool { a || b }"},
      {"not", "fn f(a: Bool) -> Bool { not a }", "Write '!'", "fn f(a: Bool) -> Bool { ! a }"},
      {"and in a match",
       "fn f(a: Bool, b: Bool) -> Int { match a and b { true -> 1 false -> 2 } }", "Write '&&'",
       "fn f(a: Bool, b: Bool) -> Int { match a && b { true -> 1 false -> 2 } }"},
      {"or in parentheses", "fn f(a: Bool, b: Bool) -> Bool { (a or b) }", "Write '||'",
       "fn f(a: Bool, b: Bool) -> Bool { (a || b) }"},
      {"not in a match", "fn f(a: Bool) -> Int { match not a { true -> 1 false -> 2 } }",
       "Write '!'", "fn f(a: Bool) -> Int { match ! a { true -> 1 false -> 2 } }"},
      {"and in a field", "fn f(a: Bool) -> Flag { Flag { on: a and a } }", "Write '&&'",
       "fn f(a: Bool) -> Flag { Flag { on: a && a } }"},
      {"when", "fn f(a: Int) -> Int { match a { x when x > 0 -> 1 _ -> 2 } }",
       "A guard starts with 'if'", "fn f(a: Int) -> Int { match a { x if x > 0 -> 1 _ -> 2 } }"},
      {"case in a match", "fn f(a: Int) -> Int { match a { case 1 -> 2 _ -> 3 } }",
       "Remove the word", "fn f(a: Int) -> Int { match a {  1 -> 2 _ -> 3 } }"},
      {"with in a match", "fn f(a: Bool) -> Int { match a with { true -> 1 false -> 2 } }",
       "Remove the word", "fn f(a: Bool) -> Int { match a  { true -> 1 false -> 2 } }"},
      {"let mut", "fn f() -> Int { let mut a = 1 a }", "Remove the word",
       "fn f() -> Int { let  a = 1 a }"},
      {"end", "fn f() -> Int { 1 end }", "Remove the word", "fn f() -> Int { 1  }"}
    ]

    for {name, wrong, hint, right} <- @habits do
      test name do
        program = fn declaration ->
          """
          module M {
          #{declaration}
          type User { name: String, nick: Option[String] }
          type Flag { on: Bool }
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

    test "is no mistake if the word is a name of the program, or starts a guard" do
      for part <- [
            "match new { 0 -> loop _ -> 2 }",
            "match a.end { 0 -> loop _ -> 2 }",
            "match a.end { end -> match end { 0 -> 1 _ -> 2 } }",
            "match new { n if n > 2 -> loop _ -> 2 }",
            "{ let step = &print step(new) }"
          ] do
        source = """
        module M {
          type Span { end: Int }
          fn print(for: Int) -> Int { for }
          fn f(a: Span, new: Int) -> Int { let loop = 1 #{part} } fn g() -> Int { 1 + }
        }
        """

        assert [%{code: "E0001", message: "Expected an expression, got '}'"}] = errors(source)
        assert errors(String.replace(source, "1 +", "1")) == [], source
      end

      # Here only the token behind the name is missing
      for {wrong, right} <- [{"{ end Int }", "{ end :Int }"}, {"{ new Int }", "{ new :Int }"}] do
        assert repaired_by_edits("module M {\n  type Span #{wrong}\n}") ==
                 "module M {\n  type Span #{right}\n}"
      end
    end

    test "an error is a value, and nothing is thrown" do
      wrong = "module M {\n  fn f() -> Result[Int, String] { throw \"no\" }\n}"
      right = "module M {\n  fn f() -> Result[Int, String] { Err(\"no\") }\n}"

      # The text behind the word is the last value of the fn, so its type is wrong too
      assert [%{message: "'throw'" <> _} = error, %{code: "E0020"}] = errors(wrong)
      assert error.fix_hint =~ "Ok(value) or Err(reason)"
      assert errors(right) == []
    end

    test "a block with do and end gets its braces" do
      wrong = "module M {\n  fn f() -> Int do 1 end\n  fn g() -> Int do 2 end\n}"

      assert [%{message: "'do' is not a Skein construct"} = error] = errors(wrong)
      assert error.fix_hint =~ "write '{' here, and '}' in the place of 'end'"

      # The edits, one after another, lead there too
      assert errors(repaired_by_edits(wrong)) == []

      right = "module M {\n  fn f() -> Int { 1 }\n  fn g() -> Int { 2 }\n}"
      assert errors(right) == []
    end

    test "a condition with several of these words is repaired one by one" do
      wrong =
        "module M {\n  fn f(a: Bool) -> Int { match a and not a or a { true -> 1 false -> 2 } }\n}"

      right =
        "module M {\n  fn f(a: Bool) -> Int { match a && ! a || a { true -> 1 false -> 2 } }\n}"

      assert repaired_by_edits(wrong) == right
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

      # `ids` beside `id`, and `total2` beside `total1`, can be another value. So the question
      # stays, and there is no edit that a tool may make by itself.
      for {written, near} <- [{"price", "prices"}, {"prices", "price"}, {"price2", "price1"}] do
        source =
          source |> String.replace("price:", "#{near}:") |> String.replace("NAME", written)

        assert [%{edit_kind: nil, fix_code: ^near} = error] = errors(source)
        assert error.fix_hint == "Did you mean '#{near}'?"
      end

      # The warning about an unused name puts a '_' in front, and that is not a likeness either
      unused = "module M { fn f(a: Int) -> Int { let price1 = a let price2 = a price } }"
      assert [%{message: "Unknown identifier 'price'"}] = errors(repaired_by_edits(unused))

      for call <- ["save(price)", "&save", "Int.sum(price)", "http.fetch(\"x\")", "state.x"] do
        assert %{fix_code: code} = hd(errors(String.replace(source, "NAME", call)))
        refute (code || "") =~ ~r/total|patch|min/, call
      end
    end
  end

  test "a name before a dot that is no enum gets the enums of the module" do
    source = "module M {\n  enum Level { Low High }\n  fn f() -> Level { Rank.High }\n}"
    repaired_by(source, "Rank.High", "The enums of this module: Level", "Level.High")

    assert [%{message: "Unknown enum 'Rank'", fix_hint: "This module declares no enum"}] =
             errors("module M { fn f() -> Int { let _a = Rank.High 1 } }")
  end

  test "an enum is a guess only if it has the variant, and an edit only if no other one has it" do
    for {enums, written, hint} <- [
          {"enum Statue { Stone }", "Status.Stone", "Did you mean 'Statue'?"},
          {"enum Statue { Stone }", "Status.Open", "The enums of this module: Statue"},
          {"enum Plan1 { Free } enum Plan3 { Free }", "Plan2.Free", "Did you mean 'Plan1'?"},
          {"enum Level1 { High }", "Level2.High", "Did you mean 'Level1'?"},
          {"enum OrderState { On } enum OrderStats { On }", "OrderStat.On", nil}
        ] do
      source = "module M { #{enums} fn f() -> Int { let _a = #{written} 1 } }"
      assert [%{code: "E0010", message: "Unknown enum" <> _} = error] = errors(source)
      if hint, do: assert(error.fix_hint == hint)
      assert error.edit_kind == if(written == "Status.Stone", do: :replace), written
    end
  end

  test "a type before a dot is a type, and a word of another language stays one" do
    for {written, message} <- [
          {"Order.New", "'Order' is a type, and not a value or a function"},
          {"HttpResponse.Ok", "'HttpResponse' is a type, and not a value or a function"},
          {"null.Count", "'null' is not a Skein construct"},
          {"cost.Count", "Unknown identifier 'cost'"}
        ] do
      source = "module M { type Order { id: Int } fn f() -> Int { let _a = #{written} 1 } }"
      assert [%{message: ^message}] = errors(source)
    end
  end

  test "a module of Elixir that is the name of a tool here stays a tool" do
    source =
      "module M { capability tool.use(System.Status) fn f() -> Json { System.status({ id: 1 })! } }"

    assert [%{code: "E0016", fix_hint: hint}] = errors(source)
    assert hint =~ "call it with tool.call"
  end

  test "'!' and '?' after an effect that has no value are refused" do
    source = """
    module M {
      capability http.in
      handler http POST "/x" (req) -> {
        idempotent("a")
        trace.annotate("b", 1)
        respond.json(200, 1)
      }
    }
    """

    assert errors(source) == []

    for call <- [~s|idempotent("a")|, ~s|trace.annotate("b", 1)|],
        {sign, code} <- [{"!", "E0022"}, {"?", "E0023"}] do
      error = repaired_by(source, call, call <> sign, "Remove the '#{sign}'", call)
      assert error.code == code
    end
  end

  property "an expression in ${...} is never closed for the reader" do
    check all(
            before <- member_of(["", "a || ", "a == ", "Map.get(m, ", "m[", "f(a, "]),
            text <- string(:alphanumeric, max_length: 5),
            rest <- member_of(["", ")", "]", " + a"])
          ) do
      source =
        "module M {\n  fn f(a: String) -> String { \"x ${#{before}\"#{text}\"#{rest}} y\" }\n}"

      assert [%{code: "E0002", fix_code: nil, edit_kind: nil} = error] = errors(source)
      assert error.fix_hint =~ "with 'let' first"
    end
  end

  describe "a missing token" do
    test "that is a word goes in with a space behind it" do
      right = "module M {\n  fn f() -> Int { 1 }\n}"
      wrong = "M {\n  fn f() -> Int { 1 }\n}"

      assert %{edit_kind: :insert_before} = repaired_by(wrong, "Add 'module' here", right)
    end

    test "is put in too when the declaration around it is not complete" do
      for {wrong, right} <- [
            {~s|description "x"\n  |, ~s|description: "x"\n  |},
            {~s|description "x" |, ~s|description: "x" |},
            {~s|description: "x" end|, ~s|description: "x" }|}
          ] do
        source = "module M {\n  tool Shop.Price { #{wrong}}\n}"
        assert [%{code: "E0001", edit_kind: kind} = error] = errors(source)
        assert kind != nil, wrong
        assert {:ok, fixed} = Edit.apply_fix(source, error)
        assert fixed =~ right
        assert [%{message: message, location: %{line: 2}}] = errors(fixed)
        assert message =~ "Shop.Price", wrong
      end
    end

    @examples Path.wildcard(Path.expand("../../../../examples/**/*.skein", __DIR__))
    @tokens for path <- @examples,
                source = File.read!(path),
                [at] <- Regex.scan(~r/--[^\n]*|"[^"]*"|->|\w+|[^\s\w]/, source, return: :index),
                do: {source, at}

    test "is not put in front of a word that nobody knows, where the parser would take it" do
      for {wrong, message} <- [
            {"fn f() -> Int returns { 1 }", "Expected '{', got 'returns'"},
            {"fn f() -> Int { let x as 5 x }", "Expected '=', got 'as'"},
            {"fn f() -> T { T { n: 7 mod 2 } }", "Expected ':', got a number"}
          ] do
        source = "module M {\n  type T { n: Int }\n  #{wrong}\n  fn g() -> Int { 2 }\n}"
        assert [%{code: "E0001", fix_code: nil, edit_kind: nil} = error] = errors(source)
        assert error.message == message
        assert error.fix_hint =~ "cannot follow it"
      end
    end

    test "is not put between a type and the name behind it" do
      for {wrong, example} <- [
            {"fn f(int count) -> Int { 1 }", "count: Int"},
            {"fn f(String name) -> Int { 1 }", "name: String"},
            {"fn f(a: Int, b int) -> Int { 1 }", "count: Int"},
            {"type T { int count }", "count: Int"},
            {"type T {\n    a: Int\n    String name\n  }", "name: String"}
          ] do
        assert [%{code: "E0001", fix_code: nil, edit_kind: nil} = error] =
                 errors("module M {\n  #{wrong}\n}")

        assert error.fix_hint == "The name comes first, then its type, as in #{example}"
      end
    end

    @words ~w(and or not when do end case mut with then of is in as mod if else return new await)

    property "is not put in front of a word that is wrong itself" do
      check all(
              {whole, {start, _length}} <- member_of(@tokens),
              word <- member_of(@words),
              max_runs: 300
            ) do
        <<before::binary-size(^start), rest::binary>> = whole
        source = before <> word <> " " <> rest

        for %{code: "E0001", edit_kind: :insert_before} = error <- errors(source) do
          assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)

          for %{code: "E0001", edit_kind: nil} = next <- errors(fixed) do
            assert next.location.line > error.location.line,
                   "#{error.message}\n#{next.message}\n#{fixed}"
          end
        end
      end
    end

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
