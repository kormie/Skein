defmodule Skein.FunctionValueTest do
  @moduledoc """
  A function runs with the permissions of its module. So only a function of this module can be
  called or handed over, and a function is no data (E0020).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler

  defp errors(body) do
    source = """
    module Worker {
      capability queue.consume("jobs")
      capability queue.publish("jobs")
      capability topic.publish("news")
      capability memory.kv("shared")
      capability event.log("worker")
      capability process.spawn("pool")
      capability timer("group")
      capability model("example", "m")
      capability http.out("a.example")
      capability tool.use(Worker.Here, Gateway.There)
      type Box { value: Json }
      tool Worker.Here {
        description: "Here"
        input { n: Int }
        output { go: Json }
        implement { Ok({ go: n }) }
      }
      fn id(text: String) -> String { text }
      fn work() -> String { "done" }
      handler queue "jobs" (msg) -> { #{body} }
    }
    """

    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  defp refused!(body) do
    case errors(body) do
      [%{code: "E0020"} = error] -> error
      other -> flunk("#{body}\nexpected one E0020, got #{inspect(other)}")
    end
  end

  # Values that another module can have made, or that hold one
  @unknown [
    "msg",
    "msg.go",
    ~s|memory.get("go")!|,
    ~s|http.get("https://a.example/")!.body|,
    "tool.call(Worker.Here, { n: 1 })!.go",
    "tool.call(Gateway.There, { n: 1 })!.go",
    "match msg.ok { true -> msg.go _ -> &id }",
    "match msg.ok { true -> &id _ -> msg.go }",
    "match msg.ok { true -> tool.call(Gateway.There, { n: 1 })!.go _ -> &id }",
    "match List.first([msg, &id]) { Some(g) -> g None -> &id }",
    "match List.first([&id, msg]) { Some(g) -> g None -> &id }",
    "Option.unwrap(match msg.ok { true -> msg.go _ -> List.first([&id]) }, &id)",
    "match Map.get({ a: msg, b: &id }, \"a\") { Some(g) -> g None -> &id }",
    "match Map.get({ a: 1, b: &id }, \"b\") { Some(g) -> g None -> &id }",
    "match msg { Ok(g) -> g _ -> &id }",
    "Option.unwrap(msg, &id)",
    "match msg { Ok(g) -> g Err(e) -> e Some(g) -> g _ -> msg }"
  ]

  describe "a value whose type is not known" do
    test "cannot be called" do
      for value <- @unknown do
        error = refused!(~s|let go = #{value}  let _text = go("x")  1|)
        assert error.message =~ "'go' cannot be called: only a function of this module can"
        assert error.fix_hint =~ "make it a tool there"
      end

      # What `!` leaves of two results that do not go together
      refused!("""
      let one = match msg.n { 1 -> Ok(Ok(1)) 2 -> Ok("a") _ -> memory.get("r")! }
      let go = one!!
      let _text = go("x")
      """)
    end

    test "cannot be handed over as a function" do
      for value <- @unknown,
          call <- [
            "List.map([\"a\"], go)",
            "List.first([\"a\"]) |> Option.map(go)",
            "process.spawn(\"x\", go)!",
            "timer.after(5, \"x\", go)!",
            "timer.interval(5, \"x\", go)!",
            ~s|llm.stream("m", "s", "i", go)!|
          ] do
        error = refused!("let go = #{value}  let _done = #{call}  1")
        assert error.message =~ "got a value whose type is not known"
        assert error.fix_hint =~ "make it a tool there"
      end
    end

    test "is no more a function if it is known to be an object" do
      whole = "let go = tool.call(Gateway.There, { n: 1 })!"

      assert refused!(~s|#{whole}  let _text = go("x")  1|).message =~
               "'go' is a tool output"

      error = refused!(~s|#{whole}  let _all = List.map(["x"], go)  1|)
      assert error.message =~ "got the output of a tool"
      assert error.fix_hint =~ "make it a tool there"
    end

    test "is reported once, and not behind another error" do
      assert [%{code: "E0010"}] = errors("let go = nobody  go(1)")
      assert [%{code: "E0010"}] = errors("List.map([1], nobody)")
      assert [%{code: "E0010"}] = errors("process.spawn(\"x\", nobody)!")
    end
  end

  test "a function of this module can be called and handed over, whatever way it takes" do
    for value <- [
          "&id",
          "match msg.ok { true -> &id _ -> &id }",
          "match List.first([&id]) { Some(g) -> g None -> &id }",
          "match Map.get({ a: &id, b: &id }, \"a\") { Some(g) -> g None -> &id }",
          "Option.unwrap(List.first(List.concat([&id], [])), &id)",
          "Option.unwrap(List.first(List.concat([], [&id])), &id)"
        ] do
      assert {value, errors(~s|let go = #{value}  let _text = go("x")  1|)} == {value, []}

      assert {value, errors(~s|let go = #{value}  let _all = List.map(["x"], go)  1|)} ==
               {value, []}
    end

    # Two types of functions in one map are fine too, as long as nobody calls one
    for call <- ["Map.size(all)", "Map.keys(all)", ~s|Map.put(all, "x", &id)|],
        do: assert(errors("let all = { a: &id, b: &work, c: 1 }  let _it = #{call}  1") == [])

    assert errors(~s|process.spawn("x", &work)!|) == []
    assert errors(~s|process.spawn("x")!|) == []
    assert errors(~s|timer.after(5, "x", match msg.ok { true -> &work _ -> &work })!|) == []
  end

  describe "a function is no data" do
    @payloads [
      ~s|memory.put("k", VALUE)!|,
      ~s|topic.publish("news", VALUE)!|,
      ~s|queue.publish("jobs", VALUE)!|,
      ~s|event.log("e", VALUE)!|,
      ~s|trace.annotate("k", VALUE)|
    ]

    test "so no effect takes one, also not inside another value" do
      for call <- @payloads do
        for value <- ["&id", "[&id]", "{ a: { go: &id } }", "List.first([&id])", "Ok(&id)"] do
          error = refused!(String.replace(call, "VALUE", value))
          assert error.message =~ "expects Json, got "
          assert error.fix_hint =~ "A function is not data"
        end

        for value <- ["1", "msg", ~s|id("x")|, ~s|{ a: 1, b: "x" }|, "Ok(1)", "[]", "{}"],
            do: assert({value, errors(String.replace(call, "VALUE", value))} == {value, []})
      end
    end

    test "and none fits a Json" do
      for body <- ["Box { value: &id }", "Box { value: [&id] }"],
          do: assert(refused!("memory.put(\"k\", #{body})!").message =~ "expects Json, got ")
    end

    test "the output of a tool and the result of a function hold none" do
      source = """
      module M {
        tool M.T {
          description: "d"
          input { n: Int }
          output { go: Json }
          implement { Ok({ go: &id }) }
        }
        fn id(n: Int) -> Int { n }
      }
      """

      assert {:ok, %{errors: [%{code: "E0020"}]}} = Compiler.check_string(source)

      for {type, value, given} <- [
            {"Json", "&id", "fn(Int) -> Int"},
            {"Json", "{ go: &id }", "Map[String, fn(Int) -> Int]"},
            {"Map[String, Json]", "{ n: 1, go: &id }", "Map[String, <dynamic>]"},
            # Not `Map[String, Json]`, which is what the function has to give
            {"Map[String, Json]", "{ n: j, go: &id }", "Map[String, <dynamic>]"},
            {"List[Json]", "[&id]", "List[fn(Int) -> Int]"},
            {"Option[Json]", "List.first([&id])", "Option[fn(Int) -> Int]"},
            {"Result[Json, String]", "Ok([&id])", "Result[List[fn(Int) -> Int], <unknown>]"}
          ] do
        source = "module M { fn id(n: Int) -> Int { n } fn f(j: Json) -> #{type} { #{value} } }"
        assert {:ok, %{errors: [error]}} = Compiler.check_string(source)

        assert error.message ==
                 "Function return type mismatch: expected #{type}, got #{given}"

        assert error.fix_hint =~ "A function is not data"
        # No program can write the type of a function
        assert {error.fix_code, error.fix_changes} == {nil, nil}
      end
    end

    test "an event of an agent has none" do
      source = fn value ->
        """
        agent A {
          enum Phase { Working -> [] }
          fn id(n: Int) -> Int { n }
          on start() -> { transition(Phase.Working) }
          on phase(Phase.Working) -> {
            emit Done { n: 1, go: #{value} }
            stop()
          }
        }
        """
      end

      assert {:ok, %{errors: []}} = Compiler.check_string(source.("id(1)"))

      for value <- ["&id", "[&id]"] do
        assert {:ok, %{errors: [error]}} = Compiler.check_string(source.(value))
        assert error.code == "E0020"
        assert error.message =~ "Field 'go' of the event 'Done' expects Json, got "
        assert error.fix_hint =~ "A function is not data"
        assert error.location.line == 6
      end
    end
  end
end
