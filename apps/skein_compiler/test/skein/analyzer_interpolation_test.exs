defmodule Skein.AnalyzerInterpolationTest do
  @moduledoc """
  `${...}` takes a value with one obvious text: a String, Int, Float, Bool, Uuid,
  Instant, Email or Url, or a value whose type is known only at runtime. Anything else is an E0020
  at that place, with a hint how to convert it.

  The programs that are allowed also run, so a type that the analyzer accepts and the
  code generator cannot turn into text fails here.

  The module that these tests compile has a name that no other test file uses (`InterpSegM`).
  The tests run at the same time as others, and loading a module of the same name twice
  kills a process that still runs the first version.
  """
  use ExUnit.Case, async: true

  alias Skein.Compiler

  defp errors(source) do
    case Compiler.compile_string(source) do
      {:module, _} -> []
      {:error, errs} -> errs
    end
  end

  defp interpolation_errors(source) do
    source |> errors() |> Enum.filter(&(&1.code == "E0020" and &1.message =~ "interpolat"))
  end

  describe "rejected segment types (E0020)" do
    test "a fn reference value" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          fn g() -> Int { 1 }
          fn f() -> String {
            let h = &g
            "value: ${h}"
          }
        }
        """)

      assert [_ | _] = errs
    end

    test "a bare fn name" do
      errs =
        errors("""
        module InterpSegM {
          fn greet() -> String { "hi" }
          fn f() -> String { "${greet}" }
        }
        """)

      assert Enum.any?(errs, &(&1.code == "E0020"))
      refute Enum.any?(errs, &(&1.code == "E0055"))
    end

    test "a record value" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          type User { name: String }
          fn f() -> String {
            let u = User { name: "a" }
            "user: ${u}"
          }
        }
        """)

      assert [_ | _] = errs
    end

    test "a map value" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          fn f() -> String {
            let m = { a: 1 }
            "map: ${m}"
          }
        }
        """)

      assert [_ | _] = errs
    end

    test "a list value" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          fn f() -> String {
            let l = [1, 2]
            "list: ${l}"
          }
        }
        """)

      assert [_ | _] = errs
    end

    test "an Option field, with a match hint" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          type User {
            name: String
            nickname: Option[String]
          }
          fn f(u: User) -> String {
            "nick: ${u.nickname}"
          }
        }
        """)

      assert Enum.any?(errs, &(&1.fix_hint =~ "Match"))
    end

    test "an unwrapped Result, with an unwrap hint" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          fn half(n: Int) -> Result[Int, String] { Ok(n / 2) }
          fn f() -> String {
            let r = half(4)
            "half: ${r}"
          }
        }
        """)

      assert Enum.any?(errs, &(&1.fix_hint =~ "!"))
    end

    test "an enum value (its runtime atom leaks the lowered name)" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          enum Status { Active Idle }
          fn f() -> String {
            let s = Status.Active
            "status: ${s}"
          }
        }
        """)

      assert [_ | _] = errs
    end

    test "a Duration (its runtime value is a bare number), with a to_string hint" do
      errs =
        interpolation_errors("""
        module InterpSegM {
          fn f() -> String {
            let d = Duration.minutes(5)
            "took: ${d}"
          }
        }
        """)

      assert Enum.any?(errs, &(&1.fix_hint =~ "Duration.to_string"))
    end
  end

  describe "allowed types compile and run" do
    test "String, Int, Float, and Bool segments render" do
      assert {:module, mod} =
               Compiler.compile_string("""
               module InterpSegM {
                 fn f(s: String, n: Int, x: Float, b: Bool) -> String {
                   "${s} ${n} ${x} ${b}"
                 }
               }
               """)

      assert mod.f("a", 1, 1.5, true) == "a 1 1.5 true"
    end

    test "a Uuid and an Instant become their usual text" do
      assert {:module, mod} =
               Compiler.compile_string("""
               module InterpSegM {
                 fn f() -> String {
                   let id = Uuid.parse("00000000-0000-4000-8000-000000000001")!
                   let at = Instant.parse("2026-01-01T00:00:00Z")!
                   "${id} at ${at}"
                 }
               }
               """)

      rendered = mod.f()
      assert rendered =~ "00000000-0000-4000-8000-000000000001"
      assert rendered =~ "2026-01-01T00:00:00Z"
    end

    test "an Email and a Url become the text that they are" do
      assert {:module, mod} =
               Compiler.compile_string("""
               module InterpSegM {
                 type Shop { mail: Email, site: Url }
                 fn f(shop: Shop, mail: Email) -> String { "${mail} ${shop.mail} ${shop.site}" }
               }
               """)

      shop = %{mail: "ann@x.example", site: "https://x.example/?a=1"}
      assert mod.f(shop, "b@x.example") == "b@x.example ann@x.example https://x.example/?a=1"
    end

    test "a value whose type is known only at runtime is accepted" do
      assert {:module, _} =
               Compiler.compile_string("""
               module InterpSegM {
                 capability memory.kv
                 fn f() -> String {
                   let v = memory.get("k")!
                   "value: ${v}"
                 }
               }
               """)
    end

    test "a field of a record is checked by its type" do
      assert {:module, mod} =
               Compiler.compile_string("""
               module InterpSegM {
                 type User { name: String }
                 fn f() -> String {
                   let u = User { name: "ada" }
                   "hi ${u.name}"
                 }
               }
               """)

      assert mod.f() == "hi ada"
    end
  end
end
