defmodule Skein.CompilerErrorsTest do
  use ExUnit.Case

  alias Skein.Compiler

  @moduletag :tmp_dir

  describe "compile_file/1 error reporting" do
    test "lexer errors carry the source file path, not 'unknown'", %{tmp_dir: tmp} do
      path = Path.join(tmp, "semi.skein")

      File.write!(path, """
      module Semi {
        fn hello() -> String {
          "hi";
        }
      }
      """)

      assert {:error, [error]} = Compiler.compile_file(path)
      assert error.location.file == path
      assert error.location.line == 3
    end

    test "parser errors carry the source file path", %{tmp_dir: tmp} do
      path = Path.join(tmp, "broken.skein")

      File.write!(path, """
      module Broken {
        fn hello() -> String {
      """)

      assert {:error, [error | _]} = Compiler.compile_file(path)
      assert error.location.file == path
    end

    test "analyzer errors carry the source file path", %{tmp_dir: tmp} do
      path = Path.join(tmp, "unknown_ident.skein")

      File.write!(path, """
      module UnknownIdent {
        fn hello() -> String {
          undefined_variable
        }
      }
      """)

      assert {:error, errors} = Compiler.compile_file(path)
      assert Enum.any?(errors, &(&1.location.file == path))
    end

    test "missing file produces a readable message", %{tmp_dir: tmp} do
      path = Path.join(tmp, "does_not_exist.skein")
      assert {:error, message} = Compiler.compile_file(path)
      assert message == "File not found: #{path}"
    end

    test "directory argument produces a readable message with a hint", %{tmp_dir: tmp} do
      assert {:error, message} = Compiler.compile_file(tmp)
      assert message =~ "is a directory"
      assert message =~ "skein build"
    end

    test "compile_to_binary reports missing files readably", %{tmp_dir: tmp} do
      path = Path.join(tmp, "nope.skein")
      assert {:error, "File not found: " <> _} = Compiler.compile_to_binary(path)
    end
  end

  describe "check_string/2" do
    test "a clean module yields zero errors and zero warnings" do
      assert {:ok, %{errors: [], warnings: []}} =
               Compiler.check_string("""
               module Clean {
                 fn double(n: Int) -> Int { n * 2 }
               }
               """)
    end

    test "analyzer errors surface with the given virtual path" do
      assert {:ok, %{errors: [error | _]}} =
               Compiler.check_string(
                 """
                 module Bad {
                   fn f() -> Int { "not an int" }
                 }
                 """,
                 "docs/example.md"
               )

      assert error.code == "E0020"
      assert error.location.file == "docs/example.md"
    end

    test "lexer/parser failures come back as structured check results" do
      assert {:ok, %{errors: [error | _]}} = Compiler.check_string("module Broken {")
      assert error.code =~ ~r/\AE\d{4}\z/
    end

    test "warnings split from errors" do
      assert {:ok, %{errors: [], warnings: warnings}} =
               Compiler.check_string("""
               module Warny {
                 fn f() -> Int {
                   let unused = 1
                   2
                 }
               }
               """)

      assert Enum.any?(warnings, &(&1.code == "W0001"))
    end
  end

  describe "check_file/1 reports agent-only calls in modules without raising" do
    test "transition() in a module fn is a structured error, not a crash", %{tmp_dir: tmp} do
      path = Path.join(tmp, "transition_outside.skein")

      File.write!(path, """
      module M {
        fn f() -> String {
          transition(Phase.Done)
          "x"
        }
      }
      """)

      assert {:ok, %{errors: errors}} = Compiler.check_file(path)
      assert Enum.any?(errors, &(&1.code == "E0033"))
    end

    test "stop() in a module fn is a structured error, not a crash", %{tmp_dir: tmp} do
      path = Path.join(tmp, "stop_outside.skein")

      File.write!(path, """
      module M {
        fn f() -> String {
          stop()
          "x"
        }
      }
      """)

      assert {:ok, %{errors: errors}} = Compiler.check_file(path)
      assert Enum.any?(errors, &(&1.code == "E0036"))
    end
  end

  describe "targeted hints for habits from other languages" do
    test "semicolon errors explain that Skein has no semicolons", %{tmp_dir: tmp} do
      path = Path.join(tmp, "semi.skein")

      File.write!(path, """
      module Semi {
        fn hello() -> String {
          "hi";
        }
      }
      """)

      assert {:error, [error]} = Compiler.compile_file(path)
      assert error.message == "Unexpected character: ;"
      assert error.fix_hint =~ "does not use semicolons"
    end

    test "a reserved word as a name: the error says that it is one" do
      for word <- Skein.Lexer.keywords() -- ["true", "false"],
          source <- [
            "module M { fn f() -> Int { let #{word} = 1 2 } }",
            "module M { fn #{word}() -> Int { 1 } }",
            "module M { fn f(#{word}: Int) -> Int { 1 } }",
            "module M { enum E { A(#{word}: Int) } }",
            "agent A { state { #{word}: Int } on start() -> { stop() } }"
          ] do
        assert {:error, [error]} = Compiler.compile_string(source)
        assert error.message == "Expected a name, got '#{word}', which is a reserved word"
        assert error.fix_hint == "Use another name"
      end
    end

    test "'return' errors explain last-expression semantics" do
      source = """
      module Returner {
        fn hello() -> String {
          return "hi"
        }
      }
      """

      assert {:error, errors} = Compiler.compile_string(source)
      return_error = Enum.find(errors, &(&1.message == "'return' is not a Skein construct"))
      assert return_error
      assert return_error.fix_hint =~ "no 'return' statement"
      assert return_error.fix_hint =~ "last expression"
    end

    test "'if'/'else' point at match instead of a did-you-mean variable hint" do
      source = """
      module Conditional {
        fn classify(action: String) -> String {
          let a = String.downcase(action)
          if String.contains(a, "rest") { "heal" } else { "hurt" }
        }
      }
      """

      assert {:error, errors} = Compiler.compile_string(source)

      if_error = Enum.find(errors, &(&1.message == "'if' is not a Skein construct"))
      assert if_error
      assert if_error.fix_hint =~ "match"
      assert if_error.fix_hint =~ "Bool"
      # `if` is no variable that somebody forgot to declare
      refute if_error.fix_hint =~ "declare this variable"

      else_error = Enum.find(errors, &(&1.message == "'else' is not a Skein construct"))
      assert else_error
      assert else_error.fix_hint =~ "match"
    end
  end
end
