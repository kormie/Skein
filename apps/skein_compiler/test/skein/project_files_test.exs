defmodule Skein.ProjectFilesTest do
  @moduledoc """
  The files of a project run as one program. Two files that are both right can still
  disagree, and then the compiler says so. It does not let one of them win.

  The commands of `skein` that use this check are in `Skein.CLI.ProjectFilesTest`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.AST
  alias Skein.CodeGen.SchemaGen
  alias Skein.Compiler
  alias Skein.Runtime.Router

  @moduletag :tmp_dir

  # Writes `a.skein`, `b.skein` and so on, and compares them.
  defp compare(sources, dir, served \\ &Function.identity/1) do
    paths =
      for {source, index} <- Enum.with_index(sources) do
        path = Path.join(dir, <<?a + index>> <> ".skein")
        File.write!(path, source)
        path
      end

    Compiler.check_project(paths, served.(paths))
  end

  # A path as a message shows it.
  defp shown(dir, name), do: dir |> Path.join(name) |> Path.relative_to_cwd()

  describe "a name in two files" do
    test "is an error for modules, and names both files", %{tmp_dir: dir} do
      module = "module Shop { fn f() -> Int { 1 } }"

      assert [error] = compare([module, "module Other { }", "\n" <> module], dir)

      assert error.code == "E0011"
      assert error.severity == :error

      assert error.message ==
               "Duplicate definition: module 'Shop' is in #{shown(dir, "a.skein")}:1 and " <>
                 "again in #{shown(dir, "c.skein")}"

      assert error.location == %{file: Path.join(dir, "c.skein"), line: 2, col: 1}

      assert error.fix_hint ==
               "Rename one of the two modules, or move everything into one of them and " <>
                 "delete the other file"
    end

    test "is an error for agents", %{tmp_dir: dir} do
      agent = "agent Bot { on start() -> { stop() } }"

      assert [%{code: "E0011", message: message} = error] = compare([agent, agent], dir)
      assert message =~ "agent 'Bot' is in"
      assert error.fix_hint == "Rename one of the two agents, or delete one of the two files"
    end

    test "is an error for tools, whatever modules they are in", %{tmp_dir: dir} do
      assert [error] = compare([tool("A", "Greet"), "\n" <> tool("B", "Greet")], dir)

      assert error.code == "E0011"

      assert error.message ==
               "Duplicate definition: tool 'Greet' is in #{shown(dir, "a.skein")}:2 and " <>
                 "again in #{shown(dir, "b.skein")}"

      assert %{line: 3} = error.location

      assert error.fix_hint ==
               "Rename one of the two tools. A good name starts with the module, as in " <>
                 "'Shop.Refund'"
    end

    test "is reported once for a copy, and not for all that the copy holds", %{tmp_dir: dir} do
      module = """
      module Shop {
        capability http.in
        handler http GET "/a" (req) -> { respond.text(200, "a") }
        tool Shop.One { input { n: Int } output { n: Int } implement { Ok({ n: n }) } }
      }
      """

      assert [%{message: message}] = compare([module, module], dir)
      assert message =~ "module 'Shop'"
    end

    test "is reported for each file that has it", %{tmp_dir: dir} do
      files = for file <- compare(List.duplicate("module M { }", 3), dir), do: file.location.file
      assert Enum.map(files, &Path.basename/1) == ["b.skein", "c.skein"]
    end

    test "is no error where nothing is lost", %{tmp_dir: dir} do
      # Agents and types are private to their module, every handler of a queue runs, and an
      # agent does not take the name of a module.
      module = fn name ->
        """
        module #{name} {
          capability queue.consume("jobs")
          capability memory.kv("shared")
          type Job { id: String }
          handler queue "jobs" (message) -> { trace.annotate("got", 1) }
          agent Worker { on start() -> { stop() } }
          fn same() -> Int { memory.put("k", 1)! }
        }
        """
      end

      assert compare([module.("A"), module.("B"), "agent A { on start() -> { stop() } }"], dir) ==
               []
    end
  end

  defp tool(module, name),
    do: """
    module #{module} {
      tool #{name} { input { n: Int } output { n: Int } implement { Ok({ n: n }) } }
    }
    """

  describe "a store table in two files" do
    defp notes(module, type, declarations) do
      """
      module #{module} {
        capability store.table("notes", #{type})
        #{declarations}
        fn all() -> Int { List.length(store.notes.query({ })!) }
      }
      """
    end

    defp two_tables(first, second, dir),
      do: compare([notes("A", "Note", first), notes("B", "Note", second)], dir)

    test "with two record types is an error that names both files", %{tmp_dir: dir} do
      assert [error] =
               two_tables(
                 "type Note { id: String @primary n: Int text: String }",
                 "type Note { id: String @primary n: Float more: Int }",
                 dir
               )

      assert error.code == "E0043"

      assert error.message ==
               "Store table \"notes\" is declared with two record types, 'Note' in " <>
                 "#{shown(dir, "a.skein")}:2 and 'Note' in #{shown(dir, "b.skein")}. " <>
                 "These fields are not the same in both: more, n, text"

      assert error.location == %{file: Path.join(dir, "b.skein"), line: 2, col: 3}

      assert error.fix_hint ==
               "Declare the record type in the same way in both files, or give one of the " <>
                 "tables another name"
    end

    test "is an error too if the difference is deeper, or only in the values that fit",
         %{tmp_dir: dir} do
      id = "id: String @primary"

      for {field, first, second} <- [
            {"n", "type Note { #{id} n: Int }", "type Note { #{id} n: Option[Int] }"},
            {"n", "type Note { #{id} n: Int @min(1) }", "type Note { #{id} n: Int }"},
            {"n", "type Note { #{id} n: Int @max(3) }", "type Note { #{id} n: Int @max(4) }"},
            {"n", "type Note { #{id} n: Int @min(-3) }", "type Note { #{id} n: Int @min(-4) }"},
            {"s", ~s|type Note { #{id} s: String @one_of(["a"]) }|,
             ~s|type Note { #{id} s: String @one_of(["b"]) }|},
            {"m", "type Note { #{id} m: Map[Int, Int] }",
             "type Note { #{id} m: Map[String, Int] }"},
            {"a", "type Note { #{id} a: List[Who] } type Who { x: Int }",
             "type Note { #{id} a: List[Who] } type Who { x: String }"},
            {"c", "type Note { #{id} c: Color } enum Color { Red Green }",
             "type Note { #{id} c: Color } enum Color { Red Blue }"},
            {"c", "type Note { #{id} c: Color } enum Color { Red(of: Int) }",
             "type Note { #{id} c: Color } enum Color { Red(of: String) }"},
            # The data of a variant is found by its place
            {"c", "type Note { #{id} c: Color } enum Color { Red(a: Int, b: Int) }",
             "type Note { #{id} c: Color } enum Color { Red(b: Int, a: Int) }"},
            {"a", "type Note { #{id} a: Who } type Who { x: Int }",
             "type Note { #{id} a: Who } enum Who { X }"},
            # The key is another one, so the records of the two would not meet
            {"id, key", "type Note { #{id} key: String }",
             "type Note { id: String key: String @primary }"}
          ] do
        assert [%{code: "E0043", message: message}] = two_tables(first, second, dir)
        assert String.ends_with?(message, "not the same in both: #{field}"), message
      end
    end

    test "is fine if both hold the same records, whatever the types are called",
         %{tmp_dir: dir} do
      first = """
      type Note { id: String @primary by: Who tree: Option[Tree] state: State n: Int @min(1) }
      type Who { name: String @primary age: Int }
      type Tree { children: List[Tree] owner: Who }
      enum State { Open Done(at: Instant) }
      """

      second = """
      enum Status { Done(at: Instant) Open }
      type Branch { owner: Person children: List[Branch] }
      type Person { age: Int name: String @description("Said out loud") }
      type Row { n: Int @min(1) @default(1) state: Status by: Person tree: Option[Branch] id: String @primary }
      """

      assert compare([notes("A", "Note", first), notes("B", "Row", second)], dir) == []
    end

    test "is compared before anything has checked the types in the two files", %{tmp_dir: dir} do
      right = "type Note { id: String @primary n: Int @min(1) l: List[Int] }"

      for {written, wrong} <- [
            {"@min(1)", "@min"},
            {"@min(1)", "@min(low)"},
            {"@min(1)", "@one_of(3)"},
            {"@min(1)", ~S|@one_of([low, "${low}"])|},
            {"List[Int]", "List[Int, Int]"},
            {"List[Int]", "List"},
            {"List[Int]", "Missing[Int]"}
          ] do
        mistake = String.replace(right, written, wrong)

        # What is wrong with the mistake is for compile_file to say
        assert [%{code: "E0043"}] = two_tables(right, mistake, dir)
        assert two_tables(mistake, mistake, dir) == []
      end
    end

    test "can have a type that contains itself in many ways", %{tmp_dir: dir} do
      # Every type here has a field of every other one. Writing them out in full would take
      # longer than anyone can wait.
      names = for index <- 1..14, do: "T#{index}"
      types = fn last -> Enum.map_join(names, "\n", &recursive_type(&1, names, last)) end

      note = "type Note { id: String @primary t: T1 }\n"

      assert two_tables(note <> types.("Int"), note <> types.("Int"), dir) == []

      assert [%{message: message}] =
               two_tables(note <> types.("Int"), note <> types.("String"), dir)

      assert message =~ "in both: t"
    end

    defp recursive_type(name, names, last) do
      fields = Enum.map_join(names, " ", &"#{String.downcase(&1)}: Option[#{&1}]")
      "type #{name} { #{fields} last: #{last} }"
    end

    property "is refused exactly when the JSON of the records differs", %{tmp_dir: dir} do
      check all(
              first <- record_types(),
              # Independent types are rarely the same
              second <- one_of([constant(first), record_types()]),
              max_runs: 200
            ) do
        a = notes("A", "Note", declarations(first, %{"Who" => "Who", "State" => "State"}, & &1))

        # The same with other names, and in another order
        names = %{"Who" => "Person", "State" => "Status"}
        b = notes("B", "Note", declarations(second, names, &Enum.reverse/1))

        accepted? = compare([a, b], dir) == []
        assert accepted? == (note_schema(a) == note_schema(b))
      end
    end

    # The fields of `Note` and `Who`, and the variants of `State`.
    defp record_types do
      simple = member_of(["Int", "String", "List[Int]", "Option[Int]", "Option[String]"])
      note = one_of([simple, member_of(["Who", "State", "List[Who]", "Option[State]"])])

      fields = fn type ->
        map(
          list_of(tuple({member_of(["a", "b"]), type}), max_length: 3),
          &Enum.uniq_by(&1, fn {name, _} -> name end)
        )
      end

      variants = [["X"], ["X", "Y"], ["X", "Y(a: Int)"], ["X", "Y(a: Int, b: Int)"]]

      tuple({fields.(note), fields.(simple), member_of(variants)})
    end

    defp declarations({note, who, state}, names, order) do
      fields = fn fields ->
        fields |> order.() |> Enum.map_join(" ", fn {name, type} -> "#{name}: #{type}" end)
      end

      source = """
      type Note { id: String @primary #{fields.(note)} }
      type Who { #{fields.(who)} }
      enum State { #{state |> order.() |> Enum.join(" ")} }
      """

      String.replace(source, Map.keys(names), &names[&1])
    end

    defp note_schema(source) do
      {:ok, tokens} = Skein.Lexer.tokenize(source)
      {:ok, %{declarations: declarations}} = Skein.Parser.parse(tokens)

      types =
        for {tag, kind} <- [type: AST.TypeDecl, enum: AST.EnumDecl],
            %^kind{name: name} = declaration <- declarations,
            into: %{},
            do: {name, {tag, declaration}}

      {:type, note} = types["Note"]
      SchemaGen.to_json_schema(note, types)
    end

    test "counts for an agent too, and the first file decides", %{tmp_dir: dir} do
      int = "type Note { id: String @primary n: Int }"

      in_agent = """
      module B {
        type Note { id: String @primary n: String }
        agent Writer {
          capability store.table("notes", Note)
          on start() -> { store.notes.delete("1")! stop() }
        }
      }
      """

      # The third file says the same as the first one
      assert [error] =
               compare([notes("A", "Note", int), in_agent, notes("C", "Note", int)], dir)

      assert Path.basename(error.location.file) == "b.skein"
      assert error.location.line == 4
    end
  end

  describe "an HTTP route in two files" do
    defp service(module, routes) do
      handlers =
        for {{method, route}, index} <- Enum.with_index(routes, 3) do
          ~s|handler http #{method} "#{route}" (req) -> { respond.text(200, "#{module}:#{index}") }\n|
        end

      "module #{module} {\ncapability http.in\n#{handlers}}"
    end

    test "is an error, because only the first file answers", %{tmp_dir: dir} do
      assert [error] =
               compare([service("A", [{"GET", "/a"}]), service("B", [{"GET", "/a"}])], dir)

      assert error.code == "E0011"

      assert error.message ==
               "Duplicate definition: 'GET /a' in #{shown(dir, "b.skein")} never runs, " <>
                 "because 'GET /a' in #{shown(dir, "a.skein")}:3 answers its requests"

      assert error.location == %{file: Path.join(dir, "b.skein"), line: 3, col: 1}
      assert error.fix_hint == "Delete one of the two handlers, or give it another path"
    end

    test "is an error too if the first one answers these requests and others",
         %{tmp_dir: dir} do
      by_id = service("A", [{"GET", "/users/:id"}])
      me = service("B", [{"GET", "/users/me"}])

      assert [error] = compare([by_id, me], dir)
      assert error.message =~ "'GET /users/me' in"

      assert error.fix_hint ==
               "Give this handler another path, or put both in one file, this one first"

      assert compare([me, by_id], dir) == []
    end

    test "is fine if one server does not answer for both", %{tmp_dir: dir} do
      same = [service("A", [{"GET", "/a"}]), service("B", [{"GET", "/a"}])]
      assert compare(same, dir, &Enum.take(&1, 1)) == []
      # Tools are another matter: those of every file are loaded
      assert [_] = compare([tool("A", "T"), tool("B", "T")], dir, fn _paths -> [] end)
    end

    property "is refused exactly when the server never asks the second file", %{tmp_dir: dir} do
      # ":" stands for a parameter; each gets a name of its own
      route =
        map(list_of(member_of(["a", "b", ":"]), max_length: 2), fn segments ->
          segments
          |> Enum.with_index(fn segment, index ->
            if segment == ":", do: ":p#{index}", else: segment
          end)
          |> Enum.join("/")
        end)

      routes = list_of(tuple({member_of(["GET", "POST"]), route}), max_length: 3)

      check all(files <- list_of(routes, min_length: 2, max_length: 3), max_runs: 50) do
        files =
          for {routes, index} <- Enum.with_index(files) do
            name = <<?A + index>>
            {name, without_lost_handlers(name, routes)}
          end

        sources = for {name, routes} <- files, do: service(name, routes)

        modules =
          for {name, routes} <- files do
            # A name that no other test compiles
            {:module, module} = Compiler.compile_string(service("Property#{name}", routes))
            module
          end

        # A request with a text that is in no route, in the place of each parameter, goes
        # to another file only if all requests of this handler do.
        never_asked =
          for {name, routes} <- files,
              {{method, route}, line} <- Enum.with_index(routes, 3),
              request = Plug.Test.conn(method, "/" <> String.replace(route, ~r":p.", "other")),
              answer = Router.dispatch_multi(request, modules).resp_body,
              answer != "Property#{name}:#{line}",
              do: {name, line}

        refused =
          for %{code: "E0011", location: location} <- compare(sources, dir),
              do: {location.file |> Path.basename(".skein") |> String.upcase(), location.line}

        assert refused == never_asked
      end
    end

    # What one file says twice is refused before files are compared.
    defp without_lost_handlers(name, routes) do
      {:ok, %{errors: errors}} = Compiler.check_string(service(name, routes))
      lost = for error <- errors, do: error.location.line
      for {route, line} <- Enum.with_index(routes, 3), line not in lost, do: route
    end
  end

  test "what is wrong in one file is left to compile_file", %{tmp_dir: dir} do
    twice = """
    module A {
      capability http.in
      handler http GET "/a" (req) -> { respond.text(200, "a") }
      handler http GET "/a" (req) -> { respond.text(200, "a") }
      tool T { input { n: Int } output { n: Int } implement { Ok({ n: n }) } }
      tool T { input { n: Int } output { n: Int } implement { Ok({ n: n }) } }
      capability store.table("t", One)
      capability store.table("t", Two)
      type One { id: Int @primary }
      type Two { id: String @primary }
    }
    """

    assert compare([twice, "module B { }"], dir) == []

    # So is a file that cannot be read or parsed
    assert compare(["module Shop {", "module Shop { }"], dir) == []

    missing = Path.join(dir, "missing.skein")
    assert Compiler.check_project([missing, Path.join(dir, "b.skein")], []) == []
  end
end
