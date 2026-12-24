defmodule Skein.Integration.ScenarioEnvelopeTest do
  @moduledoc """
  Every tool that a scenario calls has an envelope, `capability tool.use(T)`, and
  the envelope declares every effect that the tool has. A call counts wherever it
  is made, also in the functions that the scenario or the tool uses. The diagnostic
  is E0028.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.{Analyzer, Lexer, Parser}

  defp envelope_errors(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, ast} = Parser.parse(tokens)

    errs =
      case Analyzer.analyze(ast, source_text: source) do
        {:error, e} -> e
        {:ok, _} -> []
        {:ok, _, w} -> w
      end

    Enum.filter(errs, &(&1.code == "E0028"))
  end

  describe "envelope coverage" do
    test "a complete envelope (effect reached through a helper) is accepted" do
      assert [] =
               envelope_errors("""
               module M {
                 capability tool.use(Billing.Refund)

                 fn charge() -> Result[HttpResponse, HttpError] {
                   http.get("https://api.stripe.com/v1/charges")
                 }

                 tool Billing.Refund {
                   input { ticket_id: String }
                   output { status: String }
                   implement {
                     let r = charge()!
                     { status: "ok" }
                   }
                 }

                 scenario "refund" {
                   capability tool.use(Billing.Refund) {
                     capability http.out("api.stripe.com") {
                       implement(req: HttpRequest) -> Result[HttpResponse, HttpError] {
                         Ok(HttpResponse { status: 200, body: {}, headers: {} })
                       }
                     }
                   }
                   expect {
                     let result = tool.call(Billing.Refund, { ticket_id: "t1" })!
                     assert result.status == "ok"
                   }
                 }
               }
               """)
    end

    test "an envelope missing the transitively-required http.out is E0028" do
      errs =
        envelope_errors("""
        module M {
          capability tool.use(Billing.Refund)

          fn charge() -> Result[HttpResponse, HttpError] {
            http.get("https://api.stripe.com/v1/charges")
          }

          tool Billing.Refund {
            input { ticket_id: String }
            output { status: String }
            implement {
              let r = charge()!
              { status: "ok" }
            }
          }

          scenario "refund" {
            capability tool.use(Billing.Refund) {
              capability uuid {
                implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-000000000001")! }
              }
            }
            expect {
              let result = tool.call(Billing.Refund, { ticket_id: "t1" })!
              assert result.status == "ok"
            }
          }
        }
        """)

      assert Enum.any?(errs, fn e -> e.message =~ "http.out" and e.message =~ "Billing.Refund" end)
    end

    test "calling a tool with no envelope at all is E0028" do
      errs =
        envelope_errors("""
        module M {
          capability tool.use(Billing.Refund)

          tool Billing.Refund {
            input { ticket_id: String }
            output { status: String }
            implement { Ok({ status: "ok" }) }
          }

          scenario "refund" {
            expect {
              let result = tool.call(Billing.Refund, { ticket_id: "t1" })!
              assert result.status == "ok"
            }
          }
        }
        """)

      assert Enum.any?(errs, fn e ->
               e.message =~ "declares no" and e.message =~ "Billing.Refund"
             end)
    end

    test "uuid/instant effects in the tool require matching nested capabilities" do
      errs =
        envelope_errors("""
        module M {
          capability tool.use(Ids.New)

          tool Ids.New {
            input { kind: String }
            output { id: Uuid }
            implement { Ok({ id: uuid.new() }) }
          }

          scenario "ids" {
            capability tool.use(Ids.New) { }
            expect {
              let result = tool.call(Ids.New, { kind: "x" })!
              assert true
            }
          }
        }
        """)

      assert Enum.any?(errs, fn e -> e.message =~ "uuid" end)
    end

    test "a pure tool (no controlled effects) needs only the bare envelope" do
      assert [] =
               envelope_errors("""
               module M {
                 capability tool.use(Math.Add)

                 tool Math.Add {
                   input { a: Int, b: Int }
                   output { sum: Int }
                   implement { Ok({ sum: 1 }) }
                 }

                 scenario "add" {
                   capability tool.use(Math.Add) { }
                   expect {
                     let result = tool.call(Math.Add, { a: 1, b: 2 })!
                     assert true
                   }
                 }
               }
               """)
    end
  end

  describe "a tool that is reached through a function of the module" do
    # A pure tool `Math.Add`, these functions, and a scenario without an envelope.
    defp without_envelope(functions, expect) do
      envelope_errors("""
      module M {
        capability tool.use(Math.Add)
        capability process.spawn
        tool Math.Add {
          input { a: Int, b: Int }
          output { sum: Int }
          implement { Ok({ sum: a + b }) }
        }
        #{functions}
        scenario "add" { #{expect} }
      }
      """)
    end

    @add "fn add() -> Int { tool.call(Math.Add, { a: 1, b: 2 })!.sum }"

    test "needs an envelope, and the message names the function" do
      assert [%{message: message}] =
               without_envelope(@add, "expect { assert add() == 3 }")

      assert message =~ "calls tool 'Math.Add'"
      assert message =~ "(reached via add)"
    end

    test "needs one from given, from two functions away, and from a &reference" do
      twice = @add <> " fn twice() -> Int { add() * 2 }"

      assert [%{message: message}] =
               without_envelope(twice, "given { six: twice() } expect { assert six == 6 }")

      assert message =~ "(reached via twice -> add)"

      assert [_] = without_envelope(@add, ~s|expect { let _r = process.spawn("job", &add) }|)
    end

    test "needs one envelope, however often it is called" do
      assert [_] =
               without_envelope(@add <> " fn again() -> Int { add() + again() }", """
               expect {
                 assert add() + add() == 6
                 assert again() == 3
                 assert tool.call(Math.Add, { a: 1, b: 2 })!.sum == 3
               }
               """)
    end

    property "needs an envelope at any depth" do
      check all(depth <- integer(1..5), in_given? <- boolean(), max_runs: 20) do
        chain = for i <- 2..depth//1, do: "fn h#{i}() -> Int { h#{i - 1}() }"
        call = "h#{depth}()"

        expect =
          if in_given?,
            do: "given { n: #{call} } expect { assert n == 3 }",
            else: "expect { assert #{call} == 3 }"

        functions = Enum.join([String.replace(@add, "add()", "h1()") | chain], "\n")
        assert [%{code: "E0028"}] = without_envelope(functions, expect)
      end
    end
  end

  describe "an envelope declares the hosts and models of the tool" do
    defp two_hosts(envelope) do
      envelope_errors("""
      module M {
        capability tool.use(Net.Both)
        capability http.out("a.example")
        capability http.out("b.example")
        fn second() -> Int { http.get("https://b.example/")!.status }
        tool Net.Both {
          input { x: Int }
          output { n: Int }
          implement { Ok({ n: http.get("https://a.example/")!.status + second() }) }
        }
        scenario "both" {
          capability tool.use(Net.Both) { #{envelope} }
          expect { assert tool.call(Net.Both, { x: 1 })!.n == 400 }
        }
      }
      """)
    end

    test "each of them, by name" do
      assert [error] = two_hosts(~s|capability http.out("a.example")|)
      assert error.message =~ ~s|capability http.out("b.example")|
      assert error.message =~ "(reached via second)"
      assert error.fix_code == ~s|capability http.out("b.example")|

      assert [] =
               two_hosts(~s|capability http.out("A.example") capability http.out("b.example")|)

      assert [] = two_hosts(~s|capability http.out("a.example", "b.example")|)
      assert [] = two_hosts("capability http.out")
      assert [_, _] = two_hosts("")
    end

    test "a model as the module declares it" do
      assert [error] =
               envelope_errors("""
               module M {
                 capability tool.use(Ask.It)
                 capability model("anthropic", "claude-opus-4-8")
                 tool Ask.It {
                   input { x: Int }
                   output { said: String }
                   implement { Ok({ said: llm.chat("claude-opus-4-8", "sys", "hi")! }) }
                 }
                 scenario "ask" {
                   capability tool.use(Ask.It) { }
                   expect { assert tool.call(Ask.It, { x: 1 })!.said == "hi" }
                 }
               }
               """)

      assert error.fix_code == ~s|capability model("anthropic", "claude-opus-4-8")|
      # Where the capability is missing, not where the scenario starts
      assert error.location.line == 10
    end
  end

  describe "effect summary is closed under helper-call composition" do
    @namespaces %{
      "http.get(\"https://x\")" => "http.out",
      "uuid.new()" => "uuid",
      "instant.now()" => "instant",
      "llm.chat(\"m\", \"s\", \"i\")" => "model"
    }

    property "an effect called through a chain of helpers appears in the tool summary" do
      check all(
              {call, cap} <- StreamData.member_of(Map.to_list(@namespaces)),
              depth <- StreamData.integer(1..3)
            ) do
        helpers =
          for i <- 1..depth do
            next = if i < depth, do: "h#{i + 1}()", else: call
            "  fn h#{i}() -> Int { let _x = #{next}\n    0 }"
          end
          |> Enum.join("\n")

        source = """
        module M {
          capability tool.use(T.Deep)
        #{helpers}
          tool T.Deep {
            input { x: Int }
            output { ok: Bool }
            implement { let _r = h1()
              Ok({ ok: true }) }
          }
          scenario "deep" {
            capability tool.use(T.Deep) { }
            expect {
              let result = tool.call(T.Deep, { x: 1 })!
              assert true
            }
          }
        }
        """

        errs = envelope_errors(source)
        # The bare envelope omits the deep effect, so coverage must flag it.
        assert Enum.any?(errs, fn e -> e.message =~ cap end),
               "expected missing-#{cap} E0028 for call #{call} at depth #{depth}"
      end
    end
  end
end
