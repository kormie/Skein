defmodule Skein.PermissionCheckTest do
  @moduledoc """
  The compile-time permission checks see the whole program.

  Four checks ask where a program calls an effect: the capability check (E0012,
  E0014), the unused-capability warning (W0002), the purity of `test` bodies and
  providers (E0029) and scenario envelopes (E0028). These tests put an effect in
  every place an expression can be written and want all four to find it.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.EffectABI

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Compiler.check_string(source)
    errors ++ warnings
  end

  defp codes(source), do: source |> diagnostics() |> Enum.map(& &1.code)

  # ------------------------------------------------------------------
  # Where an effect can be written
  # ------------------------------------------------------------------

  # Each one puts an expression, `EXPR`, inside a bigger one.
  @wrappers [
    "(EXPR)!",
    "(EXPR).status",
    "(EXPR)!.body.id",
    "-(EXPR)",
    "!(EXPR)",
    "1 + (EXPR)",
    "(EXPR) == 1",
    "[1, EXPR]",
    "{ a: 1, b: EXPR }",
    "Box { a: EXPR }",
    "twice(EXPR)",
    "twice(n: EXPR)",
    "String.length(EXPR)",
    "(EXPR) |> twice()",
    "1 |> add(EXPR)",
    "match (EXPR) { _ -> 1 }",
    "match 1 { 1 -> 2 _ -> EXPR }",
    "match 1 { _ -> { let x = EXPR x } }"
  ]

  defp wrapped(expression) do
    gen all(wrappers <- list_of(member_of(@wrappers), max_length: 6)) do
      Enum.reduce(wrappers, expression, &String.replace(&1, "EXPR", &2))
    end
  end

  @helpers """
    type Box { a: Int }
    fn twice(n: Int) -> Int { n * 2 }
    fn add(a: Int, b: Int) -> Int { a + b }
  """

  property "an effect inside any expression needs its capability, and uses it" do
    check all(expression <- wrapped("http.get(url)")) do
      body = "#{@helpers} fn f(url: String) -> Int { #{expression} }"

      assert "E0012" in codes("module M { #{body} }"), expression

      declared = codes("module M { capability http.out #{body} }")
      refute "E0012" in declared, expression
      refute "W0002" in declared, expression
    end
  end

  property "an effect inside any expression makes a test body impure" do
    check all(
            effect <- member_of(["http.get(url)", ~s|store.users.get("u1")|]),
            expression <- wrapped(effect)
          ) do
      source = """
      module M {
        capability http.out
        capability store.table("users", User)
        type User { id: String @primary }
        #{@helpers}
        test "t" {
          let url = "https://a.example"
          assert (#{expression})
        }
      }
      """

      assert "E0029" in codes(source), expression
    end
  end

  property "an effect inside any expression of a tool must be in its scenario envelope" do
    check all(
            effect <- member_of(["http.get(url)", "List.map([url], &fetch)", "fetch(url)"]),
            expression <- wrapped(effect)
          ) do
      source = """
      module M {
        capability http.out
        capability tool.use(Shop.Price)
        #{@helpers}
        fn fetch(url: String) -> Result[HttpResponse, HttpError] { http.get(url) }

        tool Shop.Price {
          input { url: String }
          output { price: Int }
          implement {
            let found = #{expression}
            Ok({ price: 1 })
          }
        }

        scenario "s" {
          capability tool.use(Shop.Price) { }
          expect { assert tool.call(Shop.Price, { url: "x" })!.price == 1 }
        }
      }
      """

      assert "E0028" in codes(source), expression
    end
  end

  # Every place outside an ordinary fn body that runs code. `EFFECT` stands for
  # the call.
  @agent_phases """
      enum Phase {
        Work -> []
      }
      on start(url: String) -> { transition(Phase.Work) }
  """

  @places [
    {"an http handler", ~S|capability http.in handler http GET "/" (req) -> { EFFECT }|},
    {"a tool", ~S|tool A.B { input { x: Int } output { y: Int } implement { EFFECT } }|},
    {"the seed values of a scenario", ~S|scenario "s" { given { seed: EFFECT } expect { } }|},
    {"the assertions of a scenario",
     ~S|scenario "s" { expect { assert String.length("a") == EFFECT } }|},
    {"a golden test", ~S|golden "g" from trace "t.json" { assert EFFECT }|},
    {"the key of an idempotent guard",
     ~S|capability http.in handler http GET "/" (req) -> { idempotent(EFFECT) respond.text(200, "") }|},
    {"an agent function",
     "agent A { #{@agent_phases} on phase(Phase.Work) -> { stop() } fn f() -> Int { EFFECT } }"},
    {"an agent start handler",
     "agent A { enum Phase { Work -> [] } on start(u: String) -> { EFFECT transition(Phase.Work) } on phase(Phase.Work) -> { stop() } }"},
    {"an agent phase", "agent A { #{@agent_phases} on phase(Phase.Work) -> { EFFECT stop() } }"},
    {"a field of an emitted event",
     "agent A { #{@agent_phases} on phase(Phase.Work) -> { emit Done { v: EFFECT } stop() } }"},
    {"the reason of a suspend",
     "agent A { #{@agent_phases} on phase(Phase.Work) -> { suspend(EFFECT) } }"}
  ]

  for {place, code} <- @places do
    test "an effect in #{place} needs its capability, and uses it" do
      body = String.replace(unquote(code), "EFFECT", ~s|http.get("https://a.example/")|)

      assert "E0012" in codes("module M { #{body} }")

      declared = codes(~s|module M { capability http.out("a.example") #{body} }|)
      assert Enum.filter(declared, &(&1 in ["E0012", "W0002"])) == []
    end
  end

  test "every effect in the registry is recognised, with the capability it needs" do
    for entry <- EffectABI.entries(), entry.capability do
      args = Enum.map_join(entry.params, ", ", fn _ -> "x" end)

      source = "module M { fn f(x: String) -> Int { #{entry.ns}.#{entry.method}(#{args}) } }"

      assert Enum.any?(diagnostics(source), fn error ->
               error.code == "E0012" and error.message =~ "'#{entry.capability}'"
             end),
             "#{entry.ns}.#{entry.method} went unnoticed"
    end

    for %{method: method} <- EffectABI.store_entries() do
      source = "module M { fn f(x: String) -> Int { store.users.#{method}(x) } }"
      assert "E0012" in codes(source), "store.users.#{method} went unnoticed"
    end
  end

  test "an effect in a provider is reported as impure, not as a missing capability" do
    source = """
    module M {
      capability tool.use(A.B)
      tool A.B { input { x: Int } output { y: Int } implement { Ok({ y: 1 }) } }
      scenario "s" {
        capability tool.use(A.B) { capability uuid { implement() -> Uuid { uuid.new() } } }
        expect { assert tool.call(A.B, { x: 1 })!.y == 1 }
      }
    }
    """

    assert codes(source) == ["E0029"]
  end

  test "a tool called from the seed values of a scenario needs an envelope" do
    source = """
    module M {
      capability tool.use(A.B)
      tool A.B { input { x: Int } output { y: Int } implement { Ok({ y: 1 }) } }
      scenario "s" {
        given { seed: tool.call(A.B, { x: 1 })! }
        expect { assert seed.y == 1 }
      }
    }
    """

    assert codes(source) == ["E0028"]
  end

  test "nothing written in an annotation runs, so it needs no capability" do
    source = "module M { type T { id: Uuid @primary @default(uuid.new()) } }"
    refute "E0012" in codes(source)

    declared = "module M { capability uuid type T { id: Uuid @primary @default(uuid.new()) } }"
    assert "W0002" in codes(declared)
  end
end
