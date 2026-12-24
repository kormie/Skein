defmodule Skein.AnalyzerBoundaryTest do
  @moduledoc """
  A value of a type that the compiler does not know (`:unknown`) must not pass as a
  value of a declared type, and neither may a value whose type depends on the branch.
  Json is a type of its own: every value can be Json, but a Json value is nothing else
  until it is converted.
  """
  use ExUnit.Case, async: true

  alias Skein.Lexer
  alias Skein.Parser
  alias Skein.Analyzer

  defp analyze(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, ast} = Parser.parse(tokens)

    case Analyzer.analyze(ast) do
      {:ok, analyzed_ast, _warnings} -> {:ok, analyzed_ast}
      other -> other
    end
  end

  defp analyze_errors(source) do
    case analyze(source) do
      {:error, errors} -> errors
      {:ok, _} -> []
    end
  end

  describe "E0037 — :unknown rejected at declared fn-return boundary" do
    test "top-level :unknown returned where a concrete type is declared" do
      # A response is the answer of a handler, and has no type that a fn can declare
      errors =
        analyze_errors("""
        module M {
          fn get_base() -> Int {
            respond.text(200, "one")
          }
        }
        """)

      assert [%Skein.Error{code: "E0037"} = error] = errors
      assert error.severity == :error
      assert error.message =~ "Int"
      assert error.message =~ "cannot be verified"
      assert error.fix_hint =~ "A response has no type"
      # There is no value to convert
      assert error.fix_code == nil
    end

    test "a value without a type because of another error has only that error" do
      errors =
        analyze_errors("""
        module M {
          fn get_base() -> Int {
            mystery()!
          }
        }
        """)

      assert [%Skein.Error{code: "E0010"}] = errors
    end

    test "a value from memory, whose type is known only at runtime, is accepted" do
      assert {:ok, _} =
               analyze("""
               module M {
                 capability memory.kv("cache")

                 fn read_count() -> Int {
                   memory.get("count")!
                 }
               }
               """)
    end

    test "incompatible Result error components do not widen through the boundary" do
      errors =
        analyze_errors("""
        module M {
          fn fetch() -> Result[String, HttpError] {
            Ok("h")
          }

          fn load() -> Result[String, StoreError] {
            Ok("s")
          }

          fn pick(use_http: Bool) -> Result[String, HttpError] {
            match use_http {
              true -> fetch()
              false -> load()
            }
          }
        }
        """)

      assert [%Skein.Error{code: "E0037"} = error] = errors
      assert error.message =~ "HttpError"
      assert error.message =~ "StoreError"
    end

    test "a let does not hide that the type depends on the branch" do
      errors =
        analyze_errors("""
        module M {
          fn fetch() -> Result[String, HttpError] {
            Ok("h")
          }

          fn load() -> Result[String, StoreError] {
            Ok("s")
          }

          fn pick(use_http: Bool) -> Result[String, HttpError] {
            let r = match use_http {
              true -> fetch()
              false -> load()
            }
            r
          }
        }
        """)

      assert Enum.any?(errors, &(&1.code == "E0037"))
    end

    test "an unknown type inside a generic type of an effect is accepted" do
      assert {:ok, _} =
               analyze("""
               module M {
                 capability memory.kv("cache")

                 fn save() -> Result[String, MemoryError] {
                   memory.put("k", "v")
                 }
               }
               """)
    end

    test "a discarded widened match (not crossing a boundary) stays legal" do
      assert {:ok, _} =
               analyze("""
               module M {
                 fn fetch() -> Result[String, HttpError] {
                   Ok("h")
                 }

                 fn load() -> Result[String, StoreError] {
                   Ok("s")
                 }

                 fn pick(use_http: Bool) -> String {
                   let r = match use_http {
                     true -> fetch()
                     false -> load()
                   }
                   "done"
                 }
               }
               """)
    end
  end

  describe "Json is concrete, not a wildcard" do
    test "Json cannot flow into a String-typed return" do
      errors =
        analyze_errors("""
        module M {
          fn as_string(payload: Json) -> String {
            payload
          }
        }
        """)

      assert Enum.any?(errors, fn e ->
               e.code == "E0020" and e.message =~ "Json"
             end)
    end

    test "any value can flow into a Json-typed position (upcast)" do
      assert {:ok, _} =
               analyze("""
               module M {
                 fn wrap(s: String) -> Json {
                   s
                 }
               }
               """)
    end

    test "Json flows where Json is declared" do
      assert {:ok, _} =
               analyze("""
               module M {
                 fn pass(payload: Json) -> Json {
                   payload
                 }
               }
               """)
    end
  end
end
