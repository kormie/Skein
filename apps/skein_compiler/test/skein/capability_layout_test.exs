defmodule Skein.CapabilityLayoutTest do
  @moduledoc """
  The two fixes that add and remove a capability work on the source text, so they
  have to respect how it is laid out: a declaration may go over several lines, and
  it may share a line with other code. Where no edit is sure to be right, the fix
  is only a hint.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error.Edit

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  defp codes(source), do: source |> diagnostics() |> Enum.map(& &1.code)

  defp fix(source, code) do
    assert %{} = error = Enum.find(diagnostics(source), &(&1.code == code)), source
    {error, Edit.apply_fix(source, error, allow: :rules)}
  end

  defp capabilities(source) do
    {:ok, tokens} = Skein.Lexer.tokenize(source)
    {:ok, module} = Skein.Parser.parse(tokens)

    for %Skein.AST.Capability{} = capability <- Skein.AST.walk(module),
        do:
          {capability.kind, Enum.map(capability.params, &Skein.AST.capability_param_to_string/1)}
  end

  @table """
  capability store.table(
      "users",
      User
    )\
  """

  # A module that uses its table, and calls `http` or not.
  defp module(capabilities, calls \\ "") do
    """
    module M {
      #{capabilities}

      type User { id: String @primary }

      fn f(id: String) -> Result[User, StoreError] {
        #{calls}
        store.users.get(id)
      }
    }
    """
  end

  @http ~s|let _r = http.get("https://a.example/")|

  describe "a new capability (E0012)" do
    test "goes under the last one, wherever that ends" do
      for last <- [
            @table,
            @table <> " -- the users",
            "capability store.table(\"users\", -- a )\n    User)",
            "capability uuid\n  #{@table}",
            "#{@table}\n  capability uuid",
            "capability uuid capability store.table(\"users\", User)"
          ] do
        assert {error, {:ok, fixed}} = fix(module(last, @http), "E0012")
        assert error.edit_kind == :insert_line
        assert {"http.out", ["a.example"]} in capabilities(fixed), fixed
        assert {"store.table", ["users", "User"]} in capabilities(fixed), fixed
        assert codes(fixed) -- ["W0002"] == []
      end
    end

    test "is only a hint when the next line belongs to something else" do
      for source <- [
            "module M { fn f() -> Uuid { uuid.new() } }",
            "module M\\n{\\n  fn f() -> Uuid { uuid.new() }\\n}",
            "module M { fn f() -> Uuid {\\n  uuid.new() } }",
            "module M { type T {\\n  a: Int }\\n  fn f() -> Uuid { uuid.new() } }",
            "module M {\\n  capability http.in fn f() -> Uuid {\\n    uuid.new()\\n  }\\n}"
          ] do
        source = String.replace(source, "\\n", "\n")
        assert {error, :not_applicable} = fix(source, "E0012")
        assert %{fix_code: "capability uuid", edit_kind: nil, span: nil} = error
      end
    end

    test "goes under the line that opens the module or agent, when it is the first" do
      for {opening, closing} <- [
            {"module M {", "}"},
            {"module M { -- a module {", "}"},
            {"module M {\n  agent A {", "}\n}"}
          ] do
        phases = "enum Phase { Work -> [] }\non start(n: Int) -> { transition(Phase.Work) }\n"

        body =
          if opening =~ "agent",
            do: phases <> "on phase(Phase.Work) -> { let _u = uuid.new() stop() }",
            else: "fn f() -> Uuid { uuid.new() }"

        assert {_, {:ok, fixed}} = fix("#{opening}\n#{body}\n#{closing}", "E0012")
        assert codes(fixed) == [], fixed
      end
    end
  end

  describe "an unused capability (W0002)" do
    test "goes with all its lines, and nothing else goes" do
      unused = "capability http.out(\n    \"a.example\"\n  )"

      for {before, later} <- [
            {"#{unused}\n  #{@table}", @table},
            {"#{@table}\n  #{unused} -- what for?", @table},
            # It shares its line, so only its own text goes
            {"capability uuid capability store.table(\"users\", User)",
             " capability store.table(\"users\", User)"},
            {"capability store.table(\"users\", User) capability http.out(\"a.example\")",
             "capability store.table(\"users\", User) "}
          ] do
        assert {_, {:ok, fixed}} = fix(module(before), "W0002")
        assert fixed == module(later)
        assert codes(fixed) == []
      end

      assert {_, {:ok, "module M {  fn f() -> Int { 1 } }"}} =
               fix("module M { capability uuid fn f() -> Int { 1 } }", "W0002")
    end

    test "is only a hint when it shares some of its lines" do
      source = module("capability http.out(\n    \"a.example\") #{@table}")
      assert {%{edit_kind: nil, fix_changes: :rules}, :not_applicable} = fix(source, "W0002")
    end
  end

  # Any way to write the same declaration.
  defp laid_out(tokens) do
    space = member_of(["", " ", "\n", "\n    ", " -- a comment ) \" {\n", "\n\n  "])

    gen all(spaces <- list_of(space, length: length(tokens) - 1)) do
      [first | rest] = tokens
      first <> " " <> (spaces |> Enum.zip(rest) |> Enum.map_join(fn {s, t} -> s <> t end))
    end
  end

  property "both fixes do what they say for every layout" do
    check all(
            table <- laid_out(["capability", "store.table", "(", ~s|"users"|, ",", "User", ")"]),
            unused <- laid_out(["capability", "queue.publish", "(", ~s|"jobs"|, ")"]),
            between <- member_of([" ", "\n", "\n  ", " -- a comment\n"]),
            {first, second} <- member_of([{table, unused}, {unused, table}]),
            max_runs: 300
          ) do
      declarations = first <> between <> second
      source = module(declarations, @http)
      before = capabilities(source)

      case fix(source, "E0012") do
        {_, {:ok, fixed}} -> assert capabilities(fixed) == before ++ [{"http.out", ["a.example"]}]
        {%{edit_kind: nil}, :not_applicable} -> flunk("nothing follows the last one:\n#{source}")
      end

      # No capability is unused for sure while the program has an error
      case fix(module(declarations), "W0002") do
        {_, {:ok, fixed}} -> assert capabilities(fixed) == before -- [{"queue.publish", ["jobs"]}]
        {error, :not_applicable} -> assert error.edit_kind == nil and between == " "
      end
    end
  end
end
