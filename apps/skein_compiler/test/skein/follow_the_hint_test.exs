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
end
