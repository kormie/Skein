defmodule Skein.Integration.MustFailTest do
  @moduledoc """
  Skein tests that must FAIL when they run.

  A generated `__test_N__/0` returns `:ok` for a pass and can only report a
  failure by raising. So anything between the assertion and the runner that
  swallows an exception turns a false assertion into a pass. That happened:
  the wrapper `?` installs around a body returned `badarg` instead of
  re-raising, and `assert n == 999` passed for `n = 1` in any test using `?`.

  Every case here runs twice: once with a false assertion, which must raise
  `Skein.Runtime.AssertionError`, and once with the same program and a true
  one, which must pass. The second run proves the first failed for the right
  reason.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.AssertionError

  @helpers """
    fn parse(s: String) -> Result[Int, String] {
      let n = Int.parse(s)?
      Ok(n)
    }

    fn ok_or_zero(s: String) -> Int {
      match Int.parse(s) {
        Ok(n) -> n
        Err(e) -> 0
      }
    }
  """

  # `CHECK` stands for the assertion under test.
  @shapes %{
    "no `?` at all" => """
      test "t" {
        let n = 1
        CHECK
      }
    """,
    "after a successful `?`" => """
      test "t" {
        let n = parse("1")?
        CHECK
      }
    """,
    "after `!`" => """
      test "t" {
        let n = parse("1")!
        CHECK
      }
    """,
    "before a later `?`" => """
      test "t" {
        let n = 1
        CHECK
        let m = parse("2")?
        assert m == 2
      }
    """,
    "between two `?`" => """
      test "t" {
        let n = parse("1")?
        CHECK
        let m = parse("2")?
        assert m == 2
      }
    """,
    "inside a match arm, with `?` in the subject" => """
      test "t" {
        match parse("1")? {
          n if n > 0 -> CHECK
          n -> assert n == 1
        }
      }
    """,
    "after a match that uses `?` in one arm" => """
      test "t" {
        let n = match true {
          true -> parse("1")?
          false -> 1
        }
        CHECK
      }
    """,
    "in a scenario with `?` in the expect block" => """
      scenario "t" {
        given { seed: 1 }
        expect {
          let n = parse("1")?
          CHECK
        }
      }
    """,
    "in a scenario with `?` in a given binding" => """
      scenario "t" {
        given { n: parse("1")? }
        expect {
          CHECK
        }
      }
    """
  }

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}\n#{source}")
    end
  end

  defp run(shape, check) do
    name = "MustFail#{System.unique_integer([:positive])}"
    body = String.replace(shape, "CHECK", check)
    compile!("module #{name} {\n#{@helpers}\n#{body}\n}").__test_0__()
  end

  describe "a false assertion fails the test" do
    for {name, shape} <- @shapes do
      test name do
        error = assert_raise AssertionError, fn -> run(unquote(shape), "assert n == 999") end
        assert error.left == 1
        assert error.right == 999

        assert run(unquote(shape), "assert n == 1") == :ok
      end
    end

    test "in a golden test that uses `?`" do
      trace = Path.join(System.tmp_dir!(), "must_fail_#{System.unique_integer([:positive])}.json")
      File.write!(trace, "[]")
      on_exit(fn -> File.rm(trace) end)

      shape = """
        golden "t" from trace "#{trace}" {
          let n = parse("1")?
          CHECK
        }
      """

      assert_raise AssertionError, fn -> run(shape, "assert n == 999") end
      assert run(shape, "assert n == 1") == :ok
    end

    property "wherever it sits among statements that use `?`, `!` and match" do
      check all(
              before_check <- list_of(statement(), max_length: 4),
              after_check <- list_of(statement(), max_length: 4),
              max_runs: 40
            ) do
        numbered = fn statements, offset ->
          statements
          |> Enum.with_index(offset)
          |> Enum.map_join("\n", fn {text, i} -> String.replace(text, "VAR", "v#{i}") end)
        end

        shape = """
        test "t" {
          let n = 1
          #{numbered.(before_check, 0)}
          CHECK
          #{numbered.(after_check, 10)}
        }
        """

        assert_raise AssertionError, fn -> run(shape, "assert n == 999") end
        assert run(shape, "assert n == 1") == :ok
      end
    end
  end

  # Each statement binds VAR to 7 and checks it, by a different route.
  defp statement do
    member_of([
      ~s|let VAR = parse("7")?\nassert VAR == 7|,
      ~s|let VAR = parse("7")!\nassert VAR == 7|,
      ~s|let VAR = ok_or_zero("7")\nassert VAR == 7|,
      ~s|let VAR = match parse("7") {\n  Ok(x) -> x\n  Err(e) -> 0\n}\nassert VAR == 7|,
      ~s|let VAR = match 7 > parse("3")? {\n  true -> 7\n  false -> 0\n}\nassert VAR == 7|
    ])
  end
end
