defmodule Skein.RequestTypeTest do
  @moduledoc """
  The runtime gives every HTTP handler the same kind of map, so the compiler knows what is
  in it. A part that is not there, or that does not fit, is an error and not a crash.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Error.Edit
  alias Skein.Runtime.Handler

  @declarations """
    capability http.in
    capability queue.consume
    capability model("anthropic", "m")
    capability store.table("visits", Visit)
    type Order { product_id: String quantity: Int @min(1) }
    type Visit { id: Uuid @primary at: Instant }
    enum Size { Exact(grams: Int) Any }
    fn twice(x: Int) -> Int { x * 2 }
    fn shout(text: String) -> String { String.upcase(text) }
  """

  defp program(declaration), do: "module M {\n#{@declarations}\n#{declaration}\n}"

  defp handler(body, route \\ "/orders/:id"),
    do: program(~s|handler http POST "#{route}" (req) -> {\n#{body}\n}|)

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  defp only_error(body, route \\ "/orders/:id") do
    assert [error] = errors(handler(body, route)), body
    assert is_binary(error.fix_hint)
    error
  end

  # What the handler answers to a POST, for a body that the compiler accepts
  defp answer(body, path \\ "/orders/7", headers \\ %{}, sent \\ "{}") do
    source = String.replace(handler(body), "module M", "module RequestType#{unique()}", [])
    assert {:module, module} = Compiler.compile_string(source)
    assert {:ok, status, json, :json} = Handler.dispatch(module, :post, path, headers, sent)
    {status, Jason.decode!(json)}
  end

  defp unique, do: System.unique_integer([:positive])

  describe "the parts of a request" do
    test "have their types" do
      for {part, type} <- [
            {"req", "request"},
            {"req.params", "params"},
            {"req.params.id", "String"},
            {"req.headers", "Map[String, String]"},
            {~s|Map.get(req.headers, "host")|, "Option[String]"},
            {"req.body", "String"},
            {"req.path", "String"},
            {"req.method", "String"}
          ] do
        error = only_error("respond.json(200, twice(#{part}))")
        assert error.code == "E0020"

        assert error.message ==
                 "Type mismatch in call to 'twice': parameter 'x' expects Int, got #{type}"
      end

      assert %{code: "E0020", message: message} =
               only_error("respond.json(200, req.params.id + 1)")

      assert message =~ "requires numeric operands, got String and Int"
    end

    test "are what the client sent" do
      body = """
      let host = match Map.get(req.headers, "host") { Some(host) -> host None -> "" }
      respond.json(200, [req.params.id, host, req.body, req.path, req.method, shout(req.body)])
      """

      assert answer(body, "/orders/a%20b", %{"host" => "h"}, "text") ==
               {200, ["a b", "h", "text", "/orders/a%20b", "POST", "TEXT"]}
    end

    test "can be compared, also in a guard" do
      assert answer(~s|respond.json(200, req.method == "POST")|) == {200, true}

      body =
        ~s|match req { r if r.params.id == "7" -> respond.json(200, 7) _ -> respond.json(404, 0) }|

      assert answer(body) == {200, 7}
    end

    test "a route without parameters has none" do
      source =
        program("""
        handler http GET "/" (req) -> { respond.json(200, req.params) }
        handler http GET "/a" (req) -> { respond.json(200, req.path) }
        """)

      assert errors(source) == []
    end

    test "a request can be sent back whole" do
      sent = %{"params" => %{"id" => "7"}, "headers" => %{"a" => "b"}, "method" => "POST"}
      sent = Map.merge(sent, %{"path" => "/orders/7", "body" => "{}"})

      assert answer("respond.json(200, req)", "/orders/7", %{"a" => "b"}) == {200, sent}
      assert answer("req", "/orders/7", %{"a" => "b"}) == {200, sent}

      assert answer("respond.json(200, [req.params, req.params])") ==
               {200, [%{"id" => "7"}, %{"id" => "7"}]}
    end
  end

  describe "a part that is not there" do
    test "is an error with the parts that there are" do
      for field <- ["nope", "cookies", "Nope"] do
        error = only_error("respond.json(200, req.#{field})")
        assert %{code: "E0020", fix_code: nil, edit_kind: nil} = error
        assert error.message == "A request has no field '#{field}'"
        assert error.fix_hint == "It has: params, headers, body, method, path"
      end
    end

    test "that looks like one that is there has a fix" do
      for {written, right} <- [
            {"req.param.id", "req.params.id"},
            {~s|Map.get(req.header, "host")|, ~s|Map.get(req.headers, "host")|},
            {"req.Body", "req.body"},
            {"req.id", "req.params.id"},
            {"req.params.idd", "req.params.id"},
            {"req.params.ID", "req.params.id"},
            {~s|"ü ${req.param.id} y"|, ~s|"ü ${req.params.id} y"|},
            {~s|"${req.path} ${req.params.idd}"|, ~s|"${req.path} ${req.params.id}"|},
            {~s|"${req.pathh}"|, ~s|"${req.path}"|}
          ] do
        source = handler("respond.json(200, #{written})")
        assert [%{code: "E0020", fix_changes: :code} = error] = errors(source), written
        assert error.fix_hint =~ "Did you mean '"
        assert Edit.apply_fix(source, error) == {:ok, handler("respond.json(200, #{right})")}
        assert errors(handler("respond.json(200, #{right})")) == []
      end
    end

    test "is a query: a program cannot see it" do
      for field <- ["query", "query_params", "query_string", "search"] do
        error = only_error("respond.json(200, req.#{field})")
        assert %{code: "E0020", fix_code: nil} = error
        assert error.message == "A request has no field '#{field}'"
        assert error.fix_hint =~ "Skein has no query parameters"
        assert error.fix_hint =~ "in the route"
      end
    end

    test "is a parameter of the route: the error lists those that there are" do
      error = only_error("respond.json(200, req.params.user)", "/a/:id/:name")
      assert %{code: "E0020", fix_code: nil, edit_kind: nil} = error
      assert error.message == "The route \"/a/:id/:name\" has no parameter 'user'"
      assert error.fix_hint == "Its parameters are: id, name"

      error = only_error("respond.json(200, req.params.user)", "/a")
      assert error.message == "The route \"/a\" has no parameter 'user'"

      assert error.fix_hint ==
               "It has none. A part of a route that starts with ':' is one, as in \"/a/:user\""
    end

    test "is a parameter with a name that cannot be read" do
      assert [error, %{code: "E0010"}] =
               errors(handler("respond.json(200, req.params.user-id)", "/a/:user-id"))

      assert error.message == "The route \"/a/:user-id\" has no parameter 'user'"

      assert error.fix_hint == cannot_read("user-id", "user_id")

      # What people try next, in the source and in a text, and then anything else
      for {field, route, written, name} <- [
            {"user_id", "/a/:user-id", "user-id", "user_id"},
            {"userid", "/a/:user-id", "user-id", "user_id"},
            {"userId", "/a/:id/:user-id", "user-id", "user_id"},
            {"id", "/a/:user-id", "user-id", "user_id"},
            {"first", "/a/:1st", "1st", "first"},
            {"id", "/a/:", "", "id"}
          ],
          body <- [
            "respond.json(200, req.params.FIELD)",
            ~S|respond.json(200, "${req.params.FIELD}")|
          ] do
        error = only_error(String.replace(body, "FIELD", field), route)
        assert %{code: "E0020", fix_code: nil, edit_kind: nil} = error
        assert error.fix_hint == cannot_read(written, name)

        renamed = String.replace(route, ":" <> written, ":" <> name)
        assert errors(handler("respond.json(200, req.params.#{name})", renamed)) == []
      end

      # With one that can be read, the error lists them
      for route <- ["/a/:user-id/:b", "/a/:1st/:b"] do
        assert only_error("respond.json(200, req.params.zz)", route).fix_hint =~
                 "Its parameters are: "
      end
    end

    defp cannot_read(written, name) do
      "A program cannot read ':#{written}': a name has only the letters A to Z, digits and '_', " <>
        "and does not start with a digit. Call it ':#{name}' in the route"
    end

    test "is a header: they are in a map" do
      error = only_error("respond.json(200, req.headers.host)")
      assert %{code: "E0020", fix_code: nil} = error
      assert error.message == "Cannot access field 'host' on type Map[String, String]"

      assert error.fix_hint ==
               ~s|A map has keys and no fields: Map.get(map, "host") gives an Option|
    end

    test "is a field of the body: that is a text" do
      error = only_error("respond.json(200, req.body.quantity)")
      assert error.message == "Cannot access field 'quantity' on type String"
      assert error.fix_hint =~ "req.json[T]()"
    end

    test "is found however the program gets to the request" do
      for body <- [
            "let r = req respond.json(200, r.nope)",
            "let r = req let s = r respond.json(200, s.nope)",
            "match req { r -> respond.json(200, r.nope) }",
            "match req.params { p -> respond.json(200, p.nope) }",
            "let p = req.params respond.json(200, p.nope)",
            "match List.first([req]) { Some(r) -> respond.json(200, r.nope) None -> respond.json(404, 0) }",
            ~s|respond.json(200, "${req.nope}")|,
            ~s|respond.json(200, "${req.params.nope}")|,
            "respond.json(200, String.length(req.nope))",
            "respond.json(200, req.nope |> String.length())",
            "match 1 { n if req.nope == n -> respond.json(200, 1) _ -> respond.json(404, 0) }"
          ] do
        assert %{code: "E0020", message: message} = only_error(body)
        assert message =~ "'nope'"
      end
    end

    test "is not a part of something else with the same name" do
      assert errors(
               handler(
                 "let req = Order { product_id: \"p\", quantity: 1 } respond.json(200, req.quantity)"
               )
             ) == []

      assert %{message: message} = only_error("let req = 1 respond.json(200, req.body)")
      assert message == "Cannot access field 'body' on type Int"
    end
  end

  describe "a whole request, or all of its parameters," do
    test "cannot be passed to a function, because no type has its name" do
      for body <- ["respond.json(200, twice(req))", "respond.json(200, req |> twice())"] do
        error = only_error(body)
        assert error.code == "E0020"

        assert error.fix_hint ==
                 "The type of a request has no name in the language. Pass the parts that are " <>
                   "needed, such as req.body or req.params.id"
      end

      error = only_error("respond.json(200, twice(req.params))")

      assert error.fix_hint ==
               "The parameters of a route are fields. Read the one that is needed, such as req.params.id"
    end

    test "is not a map" do
      error = only_error(~s|respond.json(200, Map.get(req.params, "id"))|)
      assert %{code: "E0020", fix_code: nil} = error
      assert error.message =~ "Type mismatch in call to 'Map.get'"
      assert error.fix_hint =~ "req.params.id"

      assert %{code: "E0020"} = only_error(~s|respond.json(200, Map.get(req, "body"))|)
    end
  end

  describe "a value of the wrong type has a hint that says what to write," do
    # Each place that takes a value, with the usual hint for it
    @places [
      {"twice(VALUE)", "Pass an Int value for 'x'"},
      {"{ let g = &twice g(VALUE) }", "Pass an Int value"},
      {"Int.max(1, VALUE)", "Pass a value of type Int"},
      {~s|Order { product_id: "p", quantity: VALUE }|, "Provide an Int for 'quantity'"},
      {"Size.Exact(VALUE)", "Pass an Int for 'grams'"},
      {"store.visits.get(VALUE)", "Pass a Uuid value for 'id'"},
      {"trace.annotate(VALUE, 1)", "Pass a String value for 'key'"}
    ]

    test "for a parameter of the route where its number or its Uuid is needed" do
      for {place, usual} <- @places, not (usual =~ "String") do
        error =
          only_error("respond.json(200, #{String.replace(place, "VALUE", "req.params.id")})")

        type = if usual =~ "Uuid", do: "Uuid", else: "Int"

        assert error.fix_hint ==
                 "#{usual}. #{type}.parse(text) reads one from a String, and gives a Result"
      end
    end

    test "for the output of a tool" do
      source =
        program(
          "tool T.Count { input { text: String } output { n: Int } implement { Ok({ n: text }) } }"
        )

      assert [%{code: "E0020", fix_hint: hint}] = errors(source)

      assert hint ==
               "Provide an Int for 'n'. Int.parse(text) reads one from a String, and gives a Result"
    end

    test "for a value that is no String where its text is needed" do
      for {value, type} <- [
            {"1", "Int"},
            {"1.5", "Float"},
            {"visit().id", "Uuid"},
            {"visit().at", "Instant"},
            {"visit().long", "Duration"},
            {"visit().by", "Email"},
            {"visit().page", "Url"}
          ],
          {call, usual} <- [
            {"trace.annotate(VALUE, 1)", "Pass a String value for 'key'"},
            {"String.length(VALUE)", "Pass a value of type String"},
            {~s|VALUE == "a"|, "Ensure operands have compatible types"},
            {~s|"a" != VALUE|, "Ensure operands have compatible types"}
          ],
          # In the library an Email and a Url do for a String
          call != "String.length(VALUE)" or type not in ["Email", "Url"] do
        source =
          program("""
          type Stay { id: Uuid, at: Instant, long: Duration, by: Email, page: Url }
          fn visit() -> Stay { visit() }
          fn f() -> Json { let _x = #{String.replace(call, "VALUE", value)} 1 }
          """)

        assert [%{code: "E0020", fix_hint: hint}] = errors(source)
        assert hint == "#{usual}. #{type}.to_string(value) gives its text"
      end
    end

    test "for a whole request" do
      for {place, _usual} <- @places do
        error = only_error("respond.json(200, #{String.replace(place, "VALUE", "req")})")
        assert error.fix_hint =~ "Pass the parts that are needed, such as req.body"
      end
    end

    test "and only the usual one if nothing reads the type from a text" do
      for {place, usual} <- @places do
        error = only_error("respond.json(200, #{String.replace(place, "VALUE", "[1]")})")
        assert error.fix_hint == usual
      end
    end
  end

  describe "a parameter whose name is a reserved word" do
    test "is read like any other" do
      source =
        handler(~s|respond.json(200, [req.params.type, "${req.params.type}"])|, "/a/:type")

      assert {:module, module} = Compiler.compile_string(source)
      assert {:ok, 200, ~s(["b","b"]), :json} = Handler.dispatch(module, :post, "/a/b", %{}, "")
    end

    test "belongs to the next expression if it starts a line" do
      assert [%{code: "E0001"}] = errors(handler("let a = req.\nmatch a { _ -> 1 }"))
    end
  end

  # ------------------------------------------------------------------
  # json
  # ------------------------------------------------------------------

  describe "json without '()'" do
    test "is an error with a fix" do
      queue = fn body -> program(~s|handler queue "q" (msg) -> {\n#{body}\n}|) end

      for {source, right} <- [
            {handler("let order = req.json[Order]\nrespond.json(201, \"ok\")"),
             handler("let order = req.json[Order]()\nrespond.json(201, \"ok\")")},
            {handler("respond.json(200, req.json[List[Order]]!)"),
             handler("respond.json(200, req.json[List[Order]]()!)")},
            {handler("let order = req.json[Order]?\nrespond.json(200, order.quantity)"),
             handler("let order = req.json[Order]()?\nrespond.json(200, order.quantity)")},
            {queue.("let order = msg.json[Order]!\ntrace.annotate(\"o\", order.quantity)"),
             queue.("let order = msg.json[Order]()!\ntrace.annotate(\"o\", order.quantity)")}
          ] do
        assert [%{code: "E0001", fix_changes: :code} = error] = errors(source)
        assert error.message =~ ~r/'(req|msg)\.json\[.+\]' without '\(\)' is not a call/
        assert error.fix_hint =~ "()"
        assert Edit.apply_fix(source, error) == {:ok, right}
        assert errors(right) == []
      end
    end

    test "is not a call that goes on in the next line" do
      source = handler("let order = req.json[Order]\n()\nrespond.json(201, \"ok\")")
      assert [%{code: "E0001", fix_code: "()"}] = errors(source)
    end

    test "says for a model what goes into them" do
      source = program("fn ask() -> Int { llm.json[Int]! }")
      assert [%{code: "E0001", fix_code: nil} = error] = errors(source)
      assert error.message =~ "'llm.json[Int]' without '()' is not a call"
      assert error.fix_hint =~ "llm.json[Int](model, system, input)"
    end
  end

  describe "json without a type" do
    test "is an error that says how to get any JSON" do
      for {source, callee} <- [
            {handler("respond.json(200, req.json()!)"), "req.json"},
            {handler("let r = req respond.json(200, r.json()!)"), "r.json"},
            {program(~s|handler queue "q" (msg) -> { trace.annotate("m", msg.json()!) }|),
             "msg.json"},
            {program(~s|fn ask() -> Int { llm.json("m", "s", "i")! }|), "llm.json"},
            {program(~s|fn ask() -> Int { ("m" \|> llm.json("s", input: "i"))! }|), "llm.json"}
          ] do
        assert [%{code: "E0056"} = error] = errors(source), source
        assert error.message == "'#{callee}' takes 1 type parameter(s), got 0"
        assert error.fix_hint =~ "#{callee}[T](" and error.fix_hint =~ "#{callee}[Json]("
        assert %{fix_code: fix_code, fix_changes: :code, edit_kind: nil} = error
        assert fix_code =~ "#{callee}[T]("
      end
    end

    test "or parentheses is not a field" do
      for body <- ["respond.json(200, req.json)", "let r = req.json respond.json(200, r)"] do
        assert %{code: "E0020"} = error = only_error(body)
        assert error.message == "'json' of a request is a function, and not a field"
        assert error.fix_hint =~ "req.json[T]()"
      end
    end

    test "is a different matter from Json" do
      assert errors(handler("respond.json(200, req.json[Json]()!)")) == []
      assert answer("respond.json(200, req.json[Json]()!)", "/orders/7", %{}, "[1]") == {200, [1]}

      source = program(~s|fn ask() -> Int { llm.json[Json]("m", "s", "i")! }|)
      assert [%{code: "E0020", message: message}] = errors(source)
      assert message == "Function return type mismatch: expected Int, got Json"
    end
  end

  describe "req.json[T]()" do
    test "takes no arguments" do
      error = only_error("respond.json(200, req.json[Order](1)!)")
      assert %{code: "E0020", fix_code: "req.json[T]()"} = error
      assert error.message == "'req.json' expects 0 argument(s), got 1"
    end

    test "is for the request, and not for a value of any type with its name" do
      body = ~s|let req = memory.get("k")! respond.json(200, req.json[Order]()!)|
      source = program(~s|capability memory.kv("m") handler http GET "/" (req) -> { #{body} }|)
      assert [%{code: "E0020", message: message, fix_hint: hint}] = errors(source)
      assert message == "'req.json' cannot be called"
      assert hint =~ "'req' is another value here"
    end

    test "goes with the request to another name" do
      order = ~s({"product_id": "p", "quantity": 2})

      for body <- [
            "let r = req respond.json(200, r.json[Order]()!.quantity)",
            "match req { r -> respond.json(200, r.json[Order]()!.quantity) }"
          ] do
        assert answer(body, "/orders/7", %{}, order) == {200, 2}
        assert {400, _} = answer(body, "/orders/7", %{}, ~s({"product_id": "p", "quantity": -4}))
      end
    end
  end

  describe "a result that nothing looks at" do
    defp warnings(source) do
      assert {:ok, %{errors: [], warnings: warnings}} = Compiler.check_string(source)
      # Not every program uses all the capabilities
      Enum.reject(warnings, &(&1.code == "W0002"))
    end

    test "is a warning that says how to look at it" do
      for {source, name} <- [
            {handler(~s|let order = req.json[Order]() respond.json(201, "ok")|), "order"},
            {program(~s|handler queue "q" (msg) -> { let m = msg.json[Order]() "ok" }|), "m"},
            {program(~s|fn f() -> Int { let n = llm.json[Int]("m", "s", "i") 1 }|), "n"}
          ] do
        assert [%{code: "W0001", severity: :warning} = warning] = warnings(source)
        assert warning.message == "Unused binding '#{name}'"

        assert warning.fix_hint ==
                 "Nothing looks at this result, and it is an Err if the JSON does not fit the " <>
                   "type. Put a '?' after the call to stop there, or match on '#{name}'"

        # `_order` would hide it
        assert %{fix_code: fix_code, edit_kind: nil} = warning
        assert fix_code == "match #{name} { Ok(value) -> ... Err(reasons) -> ... }"
      end
    end

    test "is not a warning if something looks at it" do
      for body <- [
            ~s|let order = req.json[Order]()? respond.json(201, order.quantity)|,
            ~s|let _order = req.json[Order]()? respond.json(201, "ok")|,
            "match req.json[Order]() { Ok(o) -> respond.json(201, o) Err(e) -> respond.json(400, e) }"
          ] do
        assert warnings(handler(body)) == []
      end
    end

    test "is not a warning wherever a handler uses the name" do
      for use <- [
            "idempotent(name)",
            "shout(text: name)",
            "[name]",
            "{ a: name }",
            "Order { product_id: name, quantity: 1 }",
            ~s("${name}"),
            "name == req.body",
            "name |> shout()",
            "match name { _ -> 1 }",
            "match 1 { n if name == req.body -> n _ -> 2 }",
            "match 1 { _ -> name }",
            "Int.parse(name)!"
          ] do
        assert warnings(handler("let name = req.params.id\n#{use}\nrespond.json(200, 1)")) == [],
               use
      end
    end

    test "is a warning however the program gets to it" do
      for call <- [
            "{ req.json[Order]() }",
            "match 1 { 1 -> req.json[Order]() _ -> Result.err(\"\") }",
            ~s/"m" |> llm.json[Int]("s", "i")/
          ] do
        source = handler("let a = #{call}\nrespond.json(200, 1)")
        assert [%{code: "W0001", edit_kind: nil, fix_hint: hint}] = warnings(source)
        assert hint =~ "Put a '?' after the call"
      end
    end

    test "is a warning without a name for it too" do
      for {call, name} <- [
            {"req.json[Order]()", "req.json"},
            {"{ req.json[Order]() }", "req.json"},
            {~s|llm.json[Int]("m", "s", "i")|, "llm.json"}
          ] do
        assert [%{code: "W0001", severity: :warning} = warning] =
                 warnings(handler("#{call}\nrespond.json(200, 1)"))

        assert warning.message == "Unused result of '#{name}'"

        assert warning.fix_hint ==
                 "Nothing looks at this result, and it is an Err if the JSON does not fit the " <>
                   "type. Put a '?' after the call to stop there, or match on it"

        # The last value of a body is its result
        assert warnings(handler("match #{call} { Ok(_) -> 1 Err(_) -> 2 }")) == []
        assert warnings(handler(call)) == []
        assert warnings(handler("#{call}?\nrespond.json(200, 1)")) == []
      end
    end

    test "is a warning in an agent too" do
      agent = fn start, phase ->
        """
        agent Bot {
          capability model("anthropic", "m")
          capability event.log("bot")
          enum Phase { A -> [] }
          fn one() -> Int { #{start} 1 }
          on start(n: Int) -> { #{start} transition(Phase.A) }
          on phase(Phase.A) -> { #{phase} }
        }
        """
      end

      let = ~s|let order = llm.json[Int]("m", "s", "i")|
      assert [in_fn, in_start, in_phase] = warnings(agent.("let spare = 1", "#{let} stop()"))

      for warning <- [in_fn, in_start],
          do:
            assert(
              %{code: "W0001", fix_code: "_spare", message: "Unused binding 'spare'"} = warning
            )

      assert %{code: "W0001", message: "Unused binding 'order'", fix_hint: hint} = in_phase
      assert hint =~ "Put a '?' after the call"

      for use <- ["emit Seen { order: name }", "suspend(name)", ~s|suspend("${name}")|] do
        assert warnings(agent.("", ~s|let name = "a" #{use}|)) == [], use
      end
    end

    test "is an ordinary unused name if '?' looked at it" do
      source = handler(~s|let order = req.json[Order]()? respond.json(201, "ok")|)
      assert [%{code: "W0001", fix_code: "_order", edit_kind: :replace}] = warnings(source)
    end
  end

  test "the program on the page about storage answers an address that is not a Uuid" do
    page = Path.expand("../../../../docs/site/src/content/docs/runtime/storage.md", __DIR__)
    [_, program] = Regex.run(~r/```skein\n(module .*?)```/s, File.read!(page))
    source = String.replace(program, "module UserService", "module RequestType#{unique()}")

    assert {:module, module} = Compiler.compile_string(source)
    answer = Handler.dispatch(module, :get, "/users/7", %{}, "")
    assert {:ok, 400, ~s({"error":"not a user id"}), :json} = answer
  end

  test "every mistake of a program is found at once" do
    source =
      program("""
      fn untyped() -> Int { llm.json("m", "s", "i")! }
      handler http POST "/a/:id" (req) -> { respond.json(200, twice(req.nope)) }
      handler http POST "/b/:id" (req) -> { respond.json(200, twice(req.params.idd)) }
      handler http POST "/c/:id" (req) -> { respond.json(200, req.params.id + 1) }
      handler http POST "/d" (req) -> { respond.json(200, twice(req)) }
      """)

    assert source |> errors() |> Enum.map(& &1.code) |> Enum.sort() ==
             ["E0020", "E0020", "E0020", "E0020", "E0056"]
  end

  test "the parts of a message have any type" do
    assert errors(program(~s|handler queue "q" (msg) -> { trace.annotate("n", twice(msg.a.b)) }|)) ==
             []
  end

  # ------------------------------------------------------------------
  # Properties
  # ------------------------------------------------------------------

  # Reserved words are names here too
  defp parameter_name do
    one_of([
      member_of(~w(id a_b userId Id _x x1 json body params) ++ Skein.Lexer.keywords()),
      map({string(?a..?z, length: 1), string([?a..?z, ?_, ?0..?9], max_length: 4)}, fn {a, b} ->
        a <> b
      end)
    ])
  end

  property "req.params.<name> compiles for the names in the route, and is the text in the path" do
    check all(
            names <- uniq_list_of(parameter_name(), max_length: 4),
            other <- parameter_name(),
            values <- list_of(string([?a..?z, ?0..?9, ?\s, ?%, ?ü], min_length: 1), length: 4),
            max_runs: 60
          ) do
      route = "/start" <> Enum.map_join(names, &"/:#{&1}")
      sent = Enum.zip(names, values)

      path =
        "/start" <> Enum.map_join(sent, fn {_, value} -> "/" <> URI.encode_www_form(value) end)

      path = String.replace(path, "+", "%20")

      parts = Enum.map_join(names, ", ", &"req.params.#{&1}")

      assert {:module, module} =
               Compiler.compile_string(handler("respond.json(200, [#{parts}])", route))

      assert {:ok, 200, json, :json} = Handler.dispatch(module, :post, path, %{}, "")
      assert Jason.decode!(json) == Enum.map(sent, &elem(&1, 1))

      assert errors(handler("respond.json(200, req.params.#{other})", route)) == [] ==
               other in names
    end
  end

  # Each step gives a name to something that it gets from the one before, `v`. The first is
  # the request.
  defp step do
    field = member_of(~w(params headers body method path id type query host nope))

    frequency([
      {6, map(field, &"v.#{&1}")},
      {1, constant("v")},
      {1, constant("match v { x -> x }")},
      {1, constant("match List.first([v]) { Some(x) -> x None -> v }")},
      {1, constant(~s|match Map.get({ a: v }, "a") { Some(x) -> x None -> v }|)},
      {1, constant(~s|match Map.get(v, "id") { Some(x) -> x None -> "" }|)},
      {1, constant("match v.json[Order]() { Ok(x) -> x Err(_) -> v }")},
      {1, constant("Result.unwrap(Result.ok(v), v)")}
    ])
  end

  # These are not all the steps that there are. In `List.map([req], &f)`, for one, nothing
  # compares the request with the parameter of `f`, nor any other value.
  property "no program made of these steps compiles and then misses a part of its request" do
    check all(steps <- list_of(step(), max_length: 4), max_runs: 300) do
      lets = Enum.map_join(["req" | steps], "\n", &"let v = #{&1}")
      source = handler("#{lets}\nrespond.json(200, v)", "/a/:id/:type")

      with {:module, module} <- Compiler.compile_string(source) do
        headers = %{"host" => "h"}
        assert {:ok, 200, _, :json} = Handler.dispatch(module, :post, "/a/1/2", headers, "{}")
      end
    end
  end
end
