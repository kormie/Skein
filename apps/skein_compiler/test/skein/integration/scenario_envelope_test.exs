defmodule Skein.Integration.ScenarioEnvelopeTest do
  @moduledoc """
  Every tool that a scenario calls has an envelope, `capability tool.use(T)`, and
  the envelope declares every effect that the tool has. A scenario with a stand-in
  for one host or model declares the others that it calls. A call counts wherever it
  is made, also in the functions that the scenario or the tool uses. The diagnostic
  is E0028.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.{Analyzer, Lexer, Parser}
  alias Skein.Runtime.{CapabilityStack, LiveEffectError}

  defp envelope_errors(source), do: Enum.filter(errors(source), &(&1.code == "E0028"))

  defp errors(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, ast} = Parser.parse(tokens)

    case Analyzer.analyze(ast, source_text: source) do
      {:error, errors} -> errors
      {:ok, _} -> []
      {:ok, _, warnings} -> warnings
    end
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

  describe "a scenario with a stand-in for one host or model" do
    @http "implement(req: HttpRequest) -> Result[HttpResponse, HttpError] { " <>
            "Ok(HttpResponse { status: 200, body: {}, headers: {} }) }"
    @model "implement(req: LlmRequest) -> Result[LlmResponse, LlmError] { " <>
             ~s|Ok(LlmResponse { text: "yes" }) }|

    defp own_calls(scenario) do
      errors("""
      module M {
        capability http.out("a.example")
        capability http.out("b.example")
        capability model("anthropic", "large")
        capability model("anthropic", "small")
        fn a() -> Int { http.get("https://a.example/")!.status }
        fn b() -> Int { http.get("https://b.example/")!.status }
        fn both() -> Int { a() + b() }
        fn at(host: String) -> Int { http.get("https://${host}/")!.status }
        fn large() -> String { llm.chat("large", "sys", "hi")! }
        fn small() -> String { llm.chat("small", "sys", "hi")! }
        fn width() -> Int { List.length(llm.embed("small", "hi")!) }
        scenario "s" {
          #{scenario}
        }
      }
      """)
    end

    test "must declare the others that it calls" do
      a = ~s|capability http.out("a.example") { #{@http} }|

      assert [%{code: "E0028"} = error] = own_calls("#{a} expect { assert both() == 400 }")
      assert error.message =~ "calls host 'b.example'"
      assert error.message =~ "for 'a.example'"
      assert error.message =~ "(reached via both -> b)"
      assert error.fix_code == ~s|capability http.out("b.example")|
      assert error.fix_hint =~ "--allow-live http.out:b.example"

      for b <- [error.fix_code, "#{error.fix_code} { #{@http} }"] do
        assert own_calls("#{a} #{b} expect { assert both() == 400 }") == []
      end
    end

    test "must declare the other models that it calls, but not for an embedding" do
      large = ~s|capability model("anthropic", "large") { #{@model} }|

      # The embedding comes first, and says nothing about the call after it
      assert [%{code: "E0028"} = error] =
               own_calls("#{large} expect { assert width() > 0 assert large() == small() }")

      assert error.message =~ "calls model 'small'"
      assert error.fix_code == ~s|capability model("anthropic", "small")|
      assert error.fix_hint =~ "built-in test model"
      assert own_calls(~s|#{large} expect { assert width() > 0 assert large() == "yes" }|) == []
    end

    test "need not, if its stand-in is for every one or for another kind" do
      for {stand_in, calls} <- [
            {"capability http.out { #{@http} }", "both() == 400"},
            {~s|capability http.out("a.example")|, "both() == 400"},
            {~s|capability http.out("a.example") { #{@http} }|,
             ~s|large() == "yes" && a() == 200|},
            {~s|capability http.out("a.example") { #{@http} }|, ~s|at("b.example") == a()|}
          ] do
        assert own_calls("#{stand_in} expect { assert #{calls} }") == []
      end
    end
  end

  describe "one envelope for several tools" do
    # Tools that call the tools given for them, and a scenario that calls some.
    defp tools(calls, called, envelopes) do
      names = Map.keys(calls)

      errors("""
      module M {
        #{Enum.map_join(names, "\n", &"capability tool.use(T.#{&1})")}
        #{Enum.map_join(calls, "\n", fn {name, called} -> """
        tool T.#{name} {
          input { x: Int }
          output { n: Int }
          implement { #{calls_to(called)} Ok({ n: 1 }) }
        }
        """ end)}
        scenario "s" {
          #{envelopes(envelopes)}
          expect { #{calls_to(called)} assert 1 == 1 }
        }
      }
      """)
    end

    defp calls_to(names), do: Enum.map_join(names, " ", &"let _r = tool.call(T.#{&1}, { x: 1 })")

    # `[{["A", "B"], [...]}]` is `capability tool.use(T.A, T.B) { ... }`
    defp envelopes(envelopes) do
      Enum.map_join(envelopes, " ", fn {names, inside} ->
        "capability tool.use(#{Enum.map_join(names, ", ", &"T.#{&1}")}) { #{envelopes(inside)} }"
      end)
    end

    test "does not hide that one of them calls the other" do
      calls = %{"A" => ["B"], "B" => []}

      assert [error] = tools(calls, ["A", "B"], [{["A", "B"], []}])
      assert error.message =~ "envelope for tool 'T.A' is missing 'capability tool.use(T.B)'"

      assert [] = tools(calls, ["A", "B"], [{["A", "B"], [{["B"], []}]}])
    end

    test "is kept by each of them when it calls itself" do
      assert [] = tools(%{"A" => ["A"], "B" => ["B"]}, ["A", "B"], [{["A", "B"], []}])
    end

    test "is not around a tool inside it for certain, unless only one of them calls it" do
      envelopes = [{["A", "B"], [{["C"], []}]}]

      # C calls A back, which has an envelope only if A called C
      assert [] = tools(%{"A" => ["C"], "B" => [], "C" => ["A"]}, ["A", "B"], envelopes)
      assert [error] = tools(%{"A" => ["C"], "B" => ["C"], "C" => ["A"]}, ["A", "B"], envelopes)
      assert error.message =~ "envelope for tool 'T.C' is missing 'capability tool.use(T.A)'"
    end

    # What `skein test` does with these tools: every call, made in the envelopes.
    defp refused?(calls, called, envelopes) do
      nested = fn envelopes, nested ->
        for {names, inside} <- envelopes, name <- names, into: %{} do
          {name, %{tool: name, nested: nested.(inside, nested)}}
        end
      end

      run = fn
        _names, 0, _run -> :ok
        names, left, run -> Enum.each(names, &in_envelope(&1, calls, left, run))
      end

      CapabilityStack.with_envelope(%{nested: nested.(envelopes, nested)}, fn ->
        run.(called, 6, run)
      end)

      false
    rescue
      LiveEffectError -> true
    end

    defp in_envelope(name, calls, left, run),
      do: CapabilityStack.with_tool_envelope(name, fn -> run.(calls[name], left - 1, run) end)

    defp some_tools, do: member_of([[], [], ["A"], ["B"], ["C"], ["A", "B"], ["B", "C"]])

    # No tool has two envelopes in one place (E0052)
    defp some_envelopes(0), do: constant([])

    defp some_envelopes(depth) do
      gen all(
            names <- shuffle(["A", "B", "C"]),
            sizes <- member_of([[], [1], [2], [3], [1, 1], [1, 2]]),
            inside <- list_of(some_envelopes(depth - 1), length: length(sizes))
          ) do
        {groups, _rest} = Enum.map_reduce(sizes, names, &Enum.split(&2, &1))
        Enum.zip(groups, inside)
      end
    end

    property "is refused here if a call would be refused when the program runs" do
      check all(
              calls <- fixed_map(%{"A" => some_tools(), "B" => some_tools(), "C" => some_tools()}),
              envelopes <- some_envelopes(3),
              # Each envelope of the scenario is used, so what is wrong is further in
              called = Enum.flat_map(envelopes, &elem(&1, 0)),
              max_runs: 400
            ) do
        # An envelope that no call uses (E0052) can be the one that is missing elsewhere
        codes = for error <- tools(calls, called, envelopes), do: error.code

        if refused?(calls, called, envelopes),
          do: assert(codes != []),
          else: refute("E0028" in codes)
      end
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
