defmodule Skein.GivenTwiceTest do
  @moduledoc """
  A program that says something twice, where only one of the two can count, is refused.
  The compiler never picks one and drops the other without a word.

  `Skein.NamesTest` has the same for parameters, patterns and `given`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.Handler
  alias Skein.Runtime.Tool

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  # An agent that is right, with these lines after its own. The first of them is line 5.
  defp agent(lines),
    do: """
    agent A {
    enum Phase { Work -> [] }
    on start() -> { transition(Phase.Work) }
    on phase(Phase.Work) -> { stop() }
    #{lines}
    }
    """

  # A tool that is right, with these lines after its own. The first of them is line 7.
  defp tool(lines),
    do: """
    tool T {
    description: "Adds one"
    input { n: Int }
    output { m: Int }
    errors { TooBig }
    implement { Ok({ m: n + 1 }) }
    #{lines}
    }
    """

  # What an agent can have twice is an error in a file of its own and inside a module,
  # where it is one line further down.
  defp agent_errors(lines) do
    alone = errors(agent(lines))
    nested = errors("module M {\n" <> agent(lines) <> "}")

    assert Enum.map(nested, &{&1.message, &1.location.line - 1}) ==
             Enum.map(alone, &{&1.message, &1.location.line})

    alone
  end

  describe "a part that a declaration has once" do
    for {part, lines} <- [
          {"description", ~s(description: "Adds one more")},
          {"input", "input { k: Int }"},
          {"output", "output { k: Int }"},
          {"errors", "errors { TooSmall }"},
          {"implement", "implement { Ok({ m: 1 }) }"}
        ] do
      test "is an error the second time: '#{part}' of a tool" do
        assert [%{code: "E0001"} = error] = errors("module M {\n" <> tool(unquote(lines)) <> "}")

        assert error.message == "'#{unquote(part)}' is given twice for this tool"
        assert error.fix_hint == "Put both in one '#{unquote(part)}', or delete one of them"
        assert %{line: 8, col: 1} = error.location
      end
    end

    for {part, lines} <- [
          {"state", "state { a: Int } state { b: Int }"},
          {"state", "state { } state { b: Int }"},
          {"enum Phase", "enum Phase { Other -> [] }"}
        ] do
      test "is an error the second time: '#{lines}' in an agent" do
        assert [%{code: "E0001"} = error] = agent_errors(unquote(lines))
        assert error.message == "'#{unquote(part)}' is given twice for this agent"
        assert error.fix_hint == "Put both in one '#{unquote(part)}', or delete one of them"
        assert %{line: 5} = error.location
      end
    end

    test "is an error before the text of the second one is read" do
      assert [%{message: "'input' is given twice" <> _}] =
               errors("module M {\n" <> tool("input { this is no field }") <> "}")
    end
  end

  describe "a handler of an agent" do
    test "is an error the second time" do
      assert [%{code: "E0011"} = error] = agent_errors("on start(n: Int) -> { stop() }")
      assert error.message == "Duplicate definition: 'on start' is already defined in agent 'A'"
      assert error.fix_hint == "Put both in one handler, or delete one of them"
      assert error.location.line == 5

      assert [%{code: "E0011"} = error] = agent_errors("on phase(Phase.Work) -> { stop() }")

      assert error.message ==
               "Duplicate definition: 'on phase(Phase.Work)' is already defined in agent 'A'"

      assert error.location.line == 5
    end
  end

  describe "one name for two" do
    @a_tool "tool X.T { input { a: Int } output { b: Int } implement { Ok({ b: a }) } }"
    @an_agent "agent A { on start() -> { stop() } }"

    for {place, body, message} <- [
          {"agents", "#{@an_agent}\n#{@an_agent}", "agent 'A' is already defined in this scope"},
          {"tools", "#{@a_tool}\n#{@a_tool}", "tool 'X.T' is already defined in this scope"},
          {"fields of a type", "type P { a: Int,\n a: String }",
           "field 'a' is already defined in type 'P'"},
          {"fields of a type that are the same", "type P { a: Int,\n a: Int }",
           "field 'a' is already defined in type 'P'"},
          {"inputs of a tool",
           "tool T { input { a: Int,\n a: String } output { b: Int } implement { Ok({ b: 1 }) } }",
           "field 'a' is already defined in the input of tool 'T'"},
          {"outputs of a tool",
           "tool T { input { a: Int } output { b: Int,\n b: Int } implement { Ok({ b: 1 }) } }",
           "field 'b' is already defined in the output of tool 'T'"},
          {"fields of a record", "type P { a: Int }\nfn f() -> P { P { a: 1, a: 2 } }",
           "field 'a' is already given in this 'P'"},
          {"fields of an object",
           "capability http.in\nhandler http GET \"/\" (req) -> { respond.json(200, { a: 1, a: 2 }) }",
           "key 'a' is already given in this map"},
          {"annotations", "type P {\n a: Int @min(1) @min(5) }",
           "'@min' is already given for field 'a'"},
          {"parameters of a route",
           "capability http.in\nhandler http GET \"/:id/of/:id\" (req) -> { respond.text(200, req.params.id) }",
           "parameter ':id' is already defined in route '/:id/of/:id'"}
        ] do
      test "is an error: #{place}" do
        assert [%{code: "E0011"} = error] = errors("module M { " <> unquote(body) <> "\n}")
        assert error.message == "Duplicate definition: " <> unquote(message)
        assert error.location.line == 2
        assert error.fix_hint
      end
    end

    test "is an error: two types for the records of one table" do
      # All agents of a program share its tables, so it makes no difference where the
      # two declarations are
      module = fn in_module, in_agent, in_other_agent ->
        """
        module M {
          #{in_module}
          type Game { id: Int @primary }
          type Player { id: Int @primary }
          agent A {
            #{in_agent}
            on start() -> { store.games.delete(1)! stop() }
          }
          agent B {
            #{in_other_agent}
            on start() -> { store.games.delete(1)! stop() }
          }
        }
        """
      end

      games = ~s|capability store.table("games", Game)|
      players = ~s|capability store.table("games", Player)|

      for {source, first, second} <- [
            {module.(games <> "\n" <> players, "", ""), 2, 3},
            {module.(games, players, ""), 2, 6},
            {module.(games, "", players), 2, 10},
            {module.("", games, players), 6, 10},
            {"agent A {\n#{games}\n#{players}\non start() -> { store.games.delete(1)! stop() } }",
             2, 3}
          ] do
        # Only this one: an agent in a file of its own has no types, which is an error too
        assert [error] =
                 for(
                   %{message: "Store table \"games\" is declared" <> _} = e <- errors(source),
                   do: e
                 )

        assert error.code == "E0043"

        assert error.message ==
                 "Store table \"games\" is declared with two record types, 'Game' on line " <>
                   "#{first} and 'Player' here"

        assert error.fix_hint ==
                 "Write the same type in both declarations, or give one of the tables another name"

        assert error.location.line == second
      end

      # The same declaration again takes nothing away
      assert errors(module.(games <> "\n" <> games, games, games)) == []
      assert errors(module.("", games, games)) == []
    end

    test "is an error: fields of the state of an agent, and of an event" do
      assert [%{code: "E0011"} = error] = agent_errors("state { a: Int, a: String }")
      assert error.message =~ "field 'a' is already defined in the state of agent 'A'"

      assert [%{code: "E0011"} = error] =
               errors("agent A { on start() -> { emit Done { a: 1, a: 2 } stop() } }")

      assert error.message =~ "field 'a' is already given in event 'Done'"
    end

    test "is an error in every body, also in the text of a stand-in" do
      source = """
      module M {
        type P { a: Int }
        test "t" { assert P { a: 1, a: 2 }.a == 1 }
        scenario "s" {
          given { p: P { a: 1, a: 2 } }
          expect { assert p.a == 1 }
        }
        tool T { input { a: Int } output { b: Int } implement { Ok({ b: a, b: 2 }) } }
        #{agent("fn f() -> P { P { a: 1, a: 2 } }")}
      }
      """

      assert [3, 5, 8, 13] =
               for(%{code: "E0011", location: %{line: line}} <- errors(source), do: line)
    end

    test "is an error if the language has a type of that name" do
      for {declaration, name} <- [
            {"type Duration { hours: Int }", "type 'Duration'"},
            {"type Map { width: Int }", "type 'Map'"},
            {"type Set { pieces: Int }", "type 'Set'"},
            {"enum Json { Text }", "enum 'Json'"},
            # `http.get(url)!.a` would read a field that no response has
            {"type HttpResponse { a: Int }", "type 'HttpResponse'"},
            # A match on `Err(HttpError.Mine)` alone would look complete, and then crash
            {"enum HttpError { Mine }", "enum 'HttpError'"}
          ] do
        assert [%{code: "E0011"} = error] = errors("module M { #{declaration} }")

        assert error.message ==
                 "Duplicate definition: #{name} has the name of a type of the language"

        assert error.fix_hint == "Choose another name"
      end
    end

    test "is the only error about such a type, whichever of the two a program means" do
      names =
        ~w(Int Float String Bool Uuid Instant Duration Email Url Json) ++
          ~w(Option Result List Map Set HttpRequest LlmResponse ToolName HttpError StoreError JsonError)

      for name <- names, declaration <- ["type #{name} { a: Int }", "enum #{name} { A B }"] do
        use = "fn f(x: #{name}) -> #{name} { x }"
        assert [%{code: "E0011"}] = errors("module M { #{declaration} #{use} }"), declaration
      end

      # These are right, and still are after the declaration has another name
      for type <- [
            "Option[Int]",
            "Result[Int, String]",
            "List[Int]",
            "Map[String, Int]",
            "Set[Int]"
          ],
          name = type |> String.split("[") |> hd(),
          declaration <- ["type #{name} { a: Int }", "enum #{name} { A B }"] do
        use = "fn f(x: #{type}) -> #{type} { x }"
        assert errors("module M { #{use} }") == []
        assert [%{code: "E0011"}] = errors("module M { #{declaration} #{use} }"), declaration
      end
    end
  end

  describe "a text that the compiler has to know" do
    for {what, body} <- [
          {"A route", "capability http.in handler http GET \"/a/${id}\" (req) -> { 1 }"},
          {"The name of a queue",
           "capability queue.consume handler queue \"a-${id}\" (m) -> { 1 }"},
          {"The name of a topic",
           "capability topic.subscribe handler topic \"a-${id}\" (m) -> { 1 }"},
          {"The time of a schedule",
           "capability schedule.trigger handler schedule \"${m} * * * *\" () -> { 1 }"},
          {"The description of a tool", "tool T { description: \"Adds ${n}\" }"},
          {"The name of a trace file",
           "golden \"g\" from trace \"${name}.json\" { assert 1 == 1 }"}
        ] do
      test "cannot hold a value: #{what}" do
        assert [%{code: "E0001"} = error] = errors("module M { " <> unquote(body) <> " }")

        assert error.message ==
                 unquote(what) <> " is a fixed text and cannot hold a value with '${...}'"
      end
    end
  end

  describe "two HTTP handlers" do
    defp service(routes) do
      handlers =
        for {{method, route}, index} <- Enum.with_index(routes) do
          ~s[handler http #{method} "#{route}" (req) -> { respond.text(200, "#{index}") }\n]
        end

      "module M {\ncapability http.in\n#{handlers}}"
    end

    # The lines of the handlers that the compiler refuses; the first handler is line 3.
    defp refused(routes),
      do: for(%{code: "E0011", location: %{line: line}} <- errors(service(routes)), do: line)

    test "for the same requests are an error, because the second would never run" do
      assert [%{code: "E0011"} = error] =
               errors(service([{"GET", "/users/:id"}, {"GET", "/users/:name"}]))

      assert error.message ==
               "Duplicate definition: 'GET /users/:name' never runs, because 'GET /users/:id' " <>
                 "on line 3 answers its requests"

      assert error.fix_hint == "Delete one of the two handlers, or give it another path"
      assert error.location.line == 4

      assert refused([{"GET", "/a"}, {"GET", "/a"}]) == [4]
      assert refused([{"GET", "/a"}, {"GET", "/a/"}, {"GET", "a"}]) == [4, 5]
    end

    test "are an error if the first one leaves nothing for the second" do
      assert [%{code: "E0011"} = error] =
               errors(service([{"GET", "/users/:id"}, {"GET", "/users/me"}]))

      assert error.fix_hint == "Move this handler above the one on line 3"
    end

    test "are fine if each of them has requests of its own" do
      assert refused([{"GET", "/users/me"}, {"GET", "/users/:id"}, {"POST", "/users/me"}]) == []
      assert refused([{"GET", "/:a/b"}, {"GET", "/a/:b"}, {"GET", "/a"}, {"GET", "/a/b/c"}]) == []
    end

    property "are refused exactly when the server would never run the second" do
      # ":" stands for a parameter; each gets a name of its own
      route =
        map(list_of(member_of(["a", "b", ":"]), max_length: 3), fn segments ->
          for {segment, index} <- Enum.with_index(segments), into: "" do
            if segment == ":", do: "/:p#{index}", else: "/" <> segment
          end
        end)

      check all(routes <- list_of(tuple({member_of(["GET", "POST"]), route}), max_length: 5)) do
        handlers =
          for {{method, route}, index} <- Enum.with_index(routes),
              do: %{method: method, route: route, line: index + 3}

        # A request with a text that is in no route, in the place of each parameter, goes
        # to an earlier handler only if all requests of this one do.
        never_run =
          for %{method: method, route: route, line: line} <- handlers,
              path = String.replace(route, ~r":p.", "other"),
              {:ok, first, _params} = Handler.find_handler(handlers, method, path),
              first.line != line,
              do: line

        assert refused(routes) == never_run
      end
    end
  end

  # A name twice here, but nothing is lost: each use says which of the two it means.
  test "what does not get lost is not an error" do
    source = """
    module SaidTwice {
      capability queue.consume
      capability tool.use(Twin)
      capability process.spawn
      type Twin { n: Int }
      handler queue "jobs" (message) -> { trace.annotate("first", 1) }
      handler queue "jobs" (message) -> { trace.annotate("second", 2) }
      tool Twin { input { n: Int } output { m: Int } implement { Ok({ m: n }) } }
      agent Twin { on start(a: Int) -> { stop() } }
      fn start(n: Int) -> Twin {
        let _ = Twin.start(n)!
        let answer = tool.call(Twin, { n: n })!
        Twin { n: answer.m }
      }
      test "one" { assert 1 == 1 }
      test "one" { assert 2 == 2 }
    }
    """

    assert {:ok, %{errors: [], warnings: []}} = Compiler.check_string(source)
    {:module, module} = Compiler.compile_string(source)

    Tool.register_module(module)
    assert module.start(3) == %{n: 3}
    assert length(module.__tests__()) == 2
    assert length(module.__handlers__()) == 2
  end
end
