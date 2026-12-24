defmodule Skein.DottedCallTest do
  @moduledoc """
  A call `head.name(...)` means something only for a few heads: an effect, a
  standard library module, `respond`, an enum, a tool error, and a request for
  `req.json[T]()`. For any other head the compiler has to say what is wrong.
  It must not pass the program on to the code generator, which cannot translate
  such a call.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error
  alias Skein.Error.Edit

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  defp errors(source), do: Enum.filter(diagnostics(source), &(&1.severity == :error))

  @declarations """
    capability http.out
    capability http.in
    capability process.spawn
    capability store.table("users", User)
    type User { id: String @primary name: String }
    enum Colour { Red Green(level: Int) }
    tool Shop.Price {
      input { sku: String }
      output { price: Int }
      errors { SoldOut }
      implement { Ok({ price: 1 }) }
    }
    fn helper(n: Int) -> Int { n }
  """

  # A module with this expression in a function that has `text`, `user` and
  # `number` in scope.
  defp in_fn(expression) do
    """
    module M {
      #{@declarations}
      fn f(text: String, user: User, number: Int) -> Int {
        let _x = #{expression}
        1
      }
    }
    """
  end

  defp only_error(expression) do
    assert [%Error{} = error] = errors(in_fn(expression)), expression
    error
  end

  # ------------------------------------------------------------------
  # What the error says
  # ------------------------------------------------------------------

  describe "an unknown name before the dot (E0010)" do
    test "is replaced by a close name that has this function" do
      for {written, repaired} <- [
            {~s|repond.json(400, "x")|, ~s|respond.json(400, "x")|},
            {~s|htp.get("https://a.example/")|, ~s|http.get("https://a.example/")|},
            {~s|string.length("x")|, ~s|String.length("x")|},
            {~s|Strng.length("x")|, ~s|String.length("x")|},
            {~s|list.length([1])|, ~s|List.length([1])|},
            {~s|proces.spawn("x")|, ~s|process.spawn("x")|},
            {~s|stor.users.get("u1")|, ~s|store.users.get("u1")|},
            {"Color.Green(1)", "Colour.Green(1)"},
            {~s|1 \|> int.to_string()|, ~s|1 \|> Int.to_string()|},
            {~s|{ a: [repond.text(200, "x")] }|, ~s|{ a: [respond.text(200, "x")] }|}
          ] do
        error = only_error(written)
        [head] = Regex.run(~r/\w+(?=\.)/, written)
        [suggestion] = Regex.run(~r/\w+(?=\.)/, repaired)

        assert error.code == "E0010"
        assert error.message =~ "'#{head}'"
        assert error.fix_hint == "Did you mean '#{suggestion}'?"
        assert %{fix_code: ^suggestion, edit_kind: :replace, fix_changes: :code} = error

        assert Edit.apply_fix(in_fn(written), error) == {:ok, in_fn(repaired)}
        assert errors(in_fn(repaired)) == [], repaired
      end
    end

    test "is a table of the store without `store.` in front of it" do
      written = ~s|users.get("u1")|
      error = only_error(written)
      assert %{code: "E0010", fix_code: "store.users", fix_changes: :code} = error
      assert error.fix_hint == "Did you mean 'store.users'?"

      assert {:ok, fixed} = Edit.apply_fix(in_fn(written), error)
      assert fixed == in_fn("store." <> written)
      assert errors(fixed) == []
    end

    test "is replaced by a close name in scope" do
      source = """
      module M {
        capability http.in
        type Note { text: String }
        handler http POST "/notes" (request) -> {
          let note = reqest.json[Note]()!
          respond.json(200, note.text)
        }
      }
      """

      assert [%{code: "E0010", fix_code: "request"} = error] = errors(source)
      assert {:ok, fixed} = Edit.apply_fix(source, error)
      assert errors(fixed) == []

      assert %{code: "E0010", fix_code: "user"} = only_error("usr.name()")
    end

    test "that is close to nothing says where a function of this name is" do
      for {written, hint} <- [
            {~s|task.spawn("x")|, "'spawn' is a function of process"},
            {~s|foo.keys("x")|, "'keys' is a function of Map"}
          ] do
        error = only_error(written)
        assert error.code == "E0010"
        assert error.fix_hint =~ hint
        assert %{fix_code: nil, edit_kind: nil, fix_changes: nil} = error
      end
    end

    test "with nothing to go by says what may stand there" do
      error = only_error("foo.bar(1)")
      assert error.code == "E0010"
      assert error.message == "Unknown identifier 'foo'"
      for name <- ["http", "String", "respond"], do: assert(error.fix_hint =~ name)
      assert error.fix_code == nil
    end

    test "may still be another module, when it is close to nothing (E0016)" do
      for written <- [~s|App.get("x")|, "Billing.charge(1)", "Stores.get(1)"] do
        assert %{code: "E0016"} = only_error(written)
      end
    end

    test "is an error in a handler without a parameter too" do
      source =
        ~s|module M { capability schedule.trigger("* * * * *") | <>
          ~s|handler schedule "* * * * *" () -> { tiemr.cancel() let _n = nubmer 1 } }|

      assert ["E0010", "E0010"] = Enum.map(errors(source), & &1.code)
    end

    test "may start with an underscore" do
      assert %{code: "E0010"} = only_error("_foo(1)")
      assert %{code: "E0010"} = only_error("_foo.bar(1)")
    end

    test "is located at the name" do
      assert [%{location: location, span: span}] =
               errors("module M {\n  fn f() -> Int {\n    repond.json(1, 2)\n    1\n  }\n}")

      assert %{line: 3, col: 5} = location
      assert span == Error.span(3, 5, 6)
    end
  end

  describe "a known name that has no such function (E0010)" do
    test "says which ones there are" do
      for {written, message, fix_code} <- [
            {~s|respond.jsn(200, "x")|, "Unknown function 'respond.jsn'", "respond.json"},
            {~s|SoldOut.of("x")|, "Unknown function 'SoldOut.of'", "SoldOut.from"},
            {~s|store.get("u1")|, "Unknown function 'store.get'", "store.table_name.get"},
            {~s|store.users("u1")|, "Unknown function 'store.users'", "store.table_name.get"}
          ] do
        error = only_error(written)
        assert error.code == "E0010"
        assert error.message == message
        assert is_binary(error.fix_hint)
        assert error.fix_code == fix_code
        assert error.edit_kind == nil
      end
    end
  end

  test "a tool error is built from exactly one value (E0020)" do
    for written <- ["SoldOut.from()", "SoldOut.from(1, 2)"] do
      assert %{code: "E0020", fix_code: "SoldOut.from(cause)"} = only_error(written)
    end
  end

  describe "something without functions before the dot (E0020)" do
    test "gets the library function that was meant" do
      error = only_error("text.length()")
      assert error.code == "E0020"
      assert error.message == "'text.length' cannot be called"
      assert error.fix_hint == "Write String.length(text)"
      assert %{fix_code: "String.length(text)", edit_kind: nil, fix_changes: :code} = error

      assert only_error(~s|text.contains("a")|).fix_code == "String.contains(text, ...)"
    end

    test "gets the form that reads a request body" do
      # Only a request has this function
      for {body, expected} <- [
            {"{ let r = req.body r.json[User]() }", "A request body is read with req.json[T]()"},
            {"{ let req = 1 req.json[User]() }",
             "'req' is another value here, and not what the handler got. Give that value another name"}
          ] do
        source =
          "module M { capability http.in type User { id: String } " <>
            ~s|handler http GET "/" (req) -> { let _x = #{body} respond.text(200, "") } }|

        assert [%{code: "E0020", fix_hint: hint}] = errors(source), body
        assert hint == expected
      end
    end

    test "gets the names of the fields, for `input` in a tool (E0010)" do
      source =
        "module M { tool A.B { input { sku: String } output { y: Int } " <>
          "implement { Ok({ y: input.sku.length() }) } } }"

      assert [%{code: "E0010", message: message, fix_hint: hint}] = errors(source)
      assert message == "Unknown identifier 'input'"
      assert hint =~ "(sku)"
    end

    test "is an error whatever it is" do
      for written <- [
            "text.foo(1)",
            "user.name()",
            "user.nope()",
            "helper.foo(1)",
            "user.json[User]()",
            "User.new(1)",
            "User.New(1)",
            "User.from(1)",
            "Email.parse(text)"
          ] do
        assert %{code: "E0020", fix_code: nil} = error = only_error(written)
        assert error.message =~ ~r/^'\w+\.\w+' cannot be called$/
        assert is_binary(error.fix_hint)
      end
    end

    test "is an error in a handler and in an agent too" do
      handler =
        "module M { capability http.in " <>
          ~s|handler http GET "/" (req) -> { let _x = req.foo(1) respond.text(200, "") } }|

      assert ["E0020"] = Enum.map(errors(handler), & &1.code)

      for call <- ["state.count()", "state.json[User]()"] do
        agent = """
        module M {
          type User { id: String }
          agent A {
            state { count: Int }
            enum Phase { Work -> [] }
            on start(n: Int) -> { transition(Phase.Work) }
            on phase(Phase.Work) -> { let _x = #{call} stop() }
          }
        }
        """

        assert ["E0020"] = Enum.map(errors(agent), & &1.code), call
      end
    end
  end

  # ------------------------------------------------------------------
  # No call of this form reaches the code generator by mistake
  # ------------------------------------------------------------------

  # Each one puts an expression, `EXPR`, inside a bigger one.
  @wrappers [
    "(EXPR)!",
    "(EXPR).status",
    "-(EXPR)",
    "1 + (EXPR)",
    "[EXPR]",
    "{ a: 1, b: EXPR }",
    ~s|User { id: EXPR, name: "n" }|,
    "helper(EXPR)",
    "helper(n: EXPR)",
    "String.length(EXPR)",
    "(EXPR) |> helper()",
    "Ok(EXPR)",
    "SoldOut.from(EXPR)",
    "match (EXPR) { _ -> 1 }",
    "match 1 { 1 -> 2 _ -> EXPR }",
    "match 1 { _ -> { let x = EXPR x } }"
  ]

  # Every place that runs code.
  @places [
    "fn some_function(text: String) -> Int { let _x = EXPR 1 }",
    ~s|handler http GET "/" (req) -> { let _x = EXPR respond.text(200, "") }|,
    ~s|handler http GET "/i" (req) -> { idempotent(EXPR) respond.text(200, "") }|,
    ~s|handler schedule "* * * * *" () -> { let _x = EXPR 1 }|,
    "tool A.B { input { text: String } output { y: Int } implement { let _x = EXPR Ok({ y: 1 }) } }",
    ~s|test "t" { let x = EXPR assert x == 1 }|,
    ~s|scenario "s" { given { text: EXPR } expect { let x = EXPR assert x == 1 } }|,
    ~s|golden "g" from trace "t.json" { let x = EXPR assert x == 1 }|,
    """
    agent A {
      enum Phase { Work -> [Done] Done -> [] }
      on start(text: String) -> { let _x = EXPR transition(Phase.Work) }
      on phase(Phase.Work) -> { emit Seen { v: EXPR } transition(Phase.Done) }
      on phase(Phase.Done) -> { suspend(EXPR) }
      fn agent_function() -> Int { let _x = EXPR 1 }
    }
    """
  ]

  @known_heads ~w(http llm process respond store tool state req text String List Colour User
                  SoldOut Json Phase helper)

  # What may be known in some place without being in the list above
  @other_names ~w(input trace memory queue topic schedule timer uuid instant) ++
                 ~w(Int Float Map Set Option Result Ok Err Uuid Url Bool A B M)

  defp head do
    one_of([
      member_of(@known_heads),
      # A known name with a letter missing
      gen all(name <- member_of(@known_heads), at <- integer(1..(String.length(name) - 1))) do
        String.slice(name, 0, at) <> String.slice(name, (at + 1)..-1//1)
      end,
      word([?_ | Enum.to_list(?a..?z)]),
      word(Enum.to_list(?A..?Z))
    ])
  end

  # Any name that is not a keyword; `x.fn(1)` is a syntax error.
  defp word(first_letters) do
    gen all(
          first <- member_of(first_letters),
          rest <- string(Enum.concat([?a..?z, ?0..?9, [?_]]), max_length: 7)
        ) do
      <<first>> <> rest
    end
    |> filter(fn name ->
      {:ok, [token | _]} = Skein.Lexer.tokenize(name)
      elem(token, 0) in [:ident, :upper_ident]
    end)
  end

  defp call do
    gen all(
          head <- head(),
          names <-
            list_of(
              one_of([
                member_of(~w(get json length from call users Red Green)),
                word(Enum.to_list(?a..?z))
              ]),
              max_length: 2
            ),
          type_param <-
            if(names == [], do: constant(""), else: member_of(["", "", "", "", "[User]"])),
          args <- member_of(["", "1", ~s|"x", 2|, "1, 2, 3"])
        ) do
      {head, Enum.join([head | names], ".") <> "#{type_param}(#{args})"}
    end
  end

  test "the wrappers and places below are all correct syntax" do
    for wrapper <- @wrappers, place <- @places do
      body = String.replace(place, "EXPR", String.replace(wrapper, "EXPR", "text"))
      codes = Enum.map(errors("module M {\n#{@declarations}#{body}\n}"), & &1.code)
      refute "E0001" in codes, body
    end
  end

  property "`<any name>(...)` and `<any name>.<any name>(...)` never reaches the code generator by mistake" do
    check all(
            {head, call} <- call(),
            wrappers <- list_of(member_of(@wrappers), max_length: 3),
            place <- member_of(@places),
            max_runs: 1500
          ) do
      expression = Enum.reduce(wrappers, call, &String.replace(&1, "EXPR", &2))
      body = String.replace(place, "EXPR", expression)
      source = "module M {\n#{@declarations}#{body}\n}"

      # An exception fails the property
      errors = errors(source)
      for error <- errors, do: refute(error.code == "E0055", body)

      unless head in @known_heads or head in @other_names do
        assert Enum.any?(errors, &(&1.code in ["E0010", "E0016"] and &1.message =~ head)), body
      end
    end
  end
end
