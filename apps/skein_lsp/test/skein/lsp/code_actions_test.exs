defmodule Skein.Lsp.CodeActionsTest do
  @moduledoc """
  Unit tests for quickfix code actions derived from compiler `fix_code`.

  Diagnostics come from the real compile pipeline (`compile_diagnostics`)
  so the per-code edit mapping is pinned against the errors the compiler
  actually emits.
  """
  use ExUnit.Case, async: true

  alias GenLSP.Structures.{CodeAction, Position}
  alias Skein.Lsp.{CodeActions, Diagnostics}

  @uri "file:///tmp/code-actions.skein"

  defp actions_for(source) do
    {diagnostics, _ast} = Diagnostics.compile_diagnostics(source, "/tmp/code-actions.skein")
    CodeActions.actions(@uri, source, diagnostics)
  end

  defp single_edit(%CodeAction{edit: %{changes: changes}}) do
    [edit] = Map.fetch!(changes, @uri)
    edit
  end

  describe "missing-token inserts (E0001)" do
    test "missing ':' after description inserts the token after the keyword" do
      source = """
      module M {
        tool Acme.Do {
          description "x"
        }
      }
      """

      [action] = actions_for(source)
      assert action.kind == "quickfix"
      assert is_binary(action.title)

      edit = single_edit(action)
      assert edit.new_text == ":"
      # "description" starts at character 4 on line 2 (0-based); the token
      # inserts immediately after the keyword
      assert edit.range.start == %Position{line: 2, character: 15}
      assert edit.range.end == edit.range.start
    end
  end

  describe "missing capability inserts (E0012)" do
    test "inserts the capability line after the module opening" do
      source = """
      module M {
        fn f() -> String {
          http.get("https://example.com")
        }
      }
      """

      actions = actions_for(source)
      assert [action] = Enum.filter(actions, &(&1.title =~ "capability"))

      edit = single_edit(action)
      assert edit.new_text == ~s|  capability http.out("example.com")\n|
      assert edit.range.start == %Position{line: 1, character: 0}
    end

    test "inserts after the last existing capability line" do
      source = """
      module M {
        capability event.log("audit")

        fn f() -> String {
          event.log("a", "b")
          http.get("https://example.com")
        }
      }
      """

      actions = actions_for(source)
      assert [action] = Enum.filter(actions, &(&1.title =~ "capability"))

      edit = single_edit(action)
      assert edit.new_text == ~s|  capability http.out("example.com")\n|
      assert edit.range.start == %Position{line: 2, character: 0}
    end
  end

  describe "unused declaration deletes (W0002)" do
    test "removes the unused capability's line" do
      source = """
      module M {
        capability timer("maintenance")

        fn f() -> String {
          "ok"
        }
      }
      """

      [action] = actions_for(source)

      edit = single_edit(action)
      assert edit.new_text == ""
      assert edit.range.start == %Position{line: 1, character: 0}
      assert edit.range.end == %Position{line: 2, character: 0}
    end
  end

  describe "unused binding rename (W0001)" do
    test "replaces the binding name with the underscore-prefixed fix" do
      source = """
      module M {
        fn f() -> String {
          let unused = 1
          "ok"
        }
      }
      """

      [action] = actions_for(source)

      edit = single_edit(action)
      assert edit.new_text == "_unused"
      assert edit.range.start.line == 2
      assert edit.range.end.line == 2

      line = source |> String.split("\n") |> Enum.at(2)

      assert String.slice(line, edit.range.start.character, 6) == "unused"
      assert edit.range.end.character - edit.range.start.character == 6
    end
  end

  describe "what a fix changes" do
    test "a fix to the code is preferred and has the hint as its title" do
      assert [action] = actions_for("module M {\n  fn f(amount: Int) -> Int { amout }\n}")
      assert action.title == "Did you mean 'amount'?"
      assert action.is_preferred == true
    end

    test "a fix to the rules says what it does, and is not preferred" do
      for {source, title} <- [
            {~s|module M {\n  fn f() -> Int { let _r = http.get("https://a.example/x") 1 }\n}|,
             ~s|add capability http.out("a.example")|},
            {~s|module M {\n  capability http.out("a.example")\n  fn f() -> Int { let _r = http.get("https://b.example/x") 1 }\n}|,
             ~s|add capability http.out("b.example")|},
            {"module M {\n  capability uuid\n  fn f() -> Int { 1 }\n}", "remove this declaration"},
            {"module M { capability uuid fn f() -> Int { 1 } }", "remove this declaration"},
            {"module M {\n  capability uuidd\n  fn f() -> Uuid { uuid.new() }\n}", "write uuid"}
          ] do
        assert [action] = actions_for(source), source
        assert action.title == "Change what the program may do: " <> title
        assert action.is_preferred == false
      end
    end

    test "a declaration that a person has to complete is not offered as an edit" do
      for call <- ["http.get(url)", "store.users.get(url)", "tool.call(url, {})"] do
        source = "module M {\n  fn f(url: String) -> Int { let _r = #{call} 1 }\n}"
        assert actions_for(source) == [], call
      end
    end

    test "a character that may hide a rule is not offered for removal" do
      source = ~s|module M {\n  capability http.out(\n    "a.example"\n    # , "evil.example"\n  )\n}|
      assert actions_for(source) == []
    end

    test "a fix that does not say what it changes is not offered" do
      for body <- ["{ amout }", "{ let unused = 1 amount }"] do
        source = "module M {\n  fn f(amount: Int) -> Int #{body}\n}"
        {diagnostics, _ast} = Diagnostics.compile_diagnostics(source, "/tmp/code-actions.skein")
        assert [_] = CodeActions.actions(@uri, source, diagnostics)

        unlabelled = Enum.map(diagnostics, &%{&1 | data: Map.delete(&1.data, "fix_changes")})
        assert CodeActions.actions(@uri, source, unlabelled) == []
      end
    end
  end

  describe "errors without an applicable fix" do
    test "produce no action" do
      source = """
      module M {
        fn f() -> Int {
          "nope"
        }
      }
      """

      assert actions_for(source) == []
    end
  end

  describe "generic span + edit_kind application" do
    test "replace: float underscore literal is replaced with the cleaned literal (E0003)" do
      source = """
      module M {
        fn f() -> Float { 1_000.5 }
      }
      """

      [action] = actions_for(source)

      edit = single_edit(action)
      assert edit.new_text == "1000.5"
      assert edit.range.start == %Position{line: 1, character: 20}
      assert edit.range.end == %Position{line: 1, character: 27}
    end

    test "replace: unknown identifier with a close binding is renamed (E0010)" do
      source = """
      module M {
        fn f(amount: Int) -> Int {
          amout
        }
      }
      """

      actions = actions_for(source)
      assert [action] = Enum.filter(actions, &(&1.title =~ "amount"))

      edit = single_edit(action)
      assert edit.new_text == "amount"
      assert edit.range.start == %Position{line: 2, character: 4}
      assert edit.range.end == %Position{line: 2, character: 9}
    end

    test "insert_before: expected token inserts ahead of the unexpected one (E0001)" do
      source = """
      module M {
        fn f() -> Int 42 }
      }
      """

      actions = actions_for(source)
      assert [action | _] = actions

      edit = single_edit(action)
      assert edit.new_text == "{"
      assert edit.range.start == %Position{line: 1, character: 16}
      assert edit.range.end == edit.range.start
    end

    test "insert_after: unterminated interpolation closes the brace (E0002)" do
      source = ~S"""
      module M {
        fn f(name: String) -> String { "${name" }
      }
      """

      [action] = actions_for(source)

      edit = single_edit(action)
      assert edit.new_text == "}"
      assert edit.range.start == edit.range.end
    end
  end

  describe "per-code fallback for span-less diagnostics" do
    test "W0001 diagnostic without span data still maps via the message" do
      source = """
      module M {
        fn f() -> String {
          let unused = 1
          "ok"
        }
      }
      """

      # Simulates a client (or an error path) that ships no span data —
      # only the phase-1 fields and what the fix changes.
      diagnostic = %{
        "code" => "W0001",
        "message" => "Unused binding 'unused'",
        "range" => %{
          "start" => %{"line" => 2, "character" => 2},
          "end" => %{"line" => 2, "character" => 3}
        },
        "data" => %{
          "code" => "W0001",
          "fix_hint" => "Remove this binding or prefix with _",
          "fix_code" => "_unused",
          "fix_changes" => "code"
        }
      }

      [action] = CodeActions.actions(@uri, source, [diagnostic])

      edit = single_edit(action)
      assert edit.new_text == "_unused"
      assert edit.range.start.line == 2
    end
  end
end
