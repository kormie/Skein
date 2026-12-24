defmodule Skein.FollowTheHintTest do
  @moduledoc """
  A coding agent does what a hint says, word for word. So each case here is a program with
  one mistake, the one error that it gets, and the program after somebody did what the hint
  says. That program has to compile.
  """
  use ExUnit.Case, async: true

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
end
