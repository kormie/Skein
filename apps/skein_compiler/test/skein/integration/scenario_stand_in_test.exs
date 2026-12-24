defmodule Skein.Integration.ScenarioStandInTest do
  @moduledoc """
  A stand-in (`implement`) in a scenario answers the calls it was written for, and
  no others. Every program here runs under the policy of `skein test`, where a call
  that nothing answers is blocked or gets a default. So a passing scenario shows
  that its stand-in was used.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.{CapabilityStack, LiveEffectError, Llm, Store, TestPolicy, Tool}

  setup do
    clear = fn ->
      Tool.clear_registry()
      CapabilityStack.clear()
      TestPolicy.reset_scenario_state()
    end

    clear.()
    on_exit(clear)

    # "Live" is whatever backend is set, and here that is the test model.
    backend = Llm.get_backend()
    Llm.set_backend(Llm.TestBackend)
    on_exit(fn -> Llm.set_backend(backend) end)
  end

  # Compiles a module and runs its tests as `skein test` does. Raises what they raise.
  defp run!(source) do
    module = compile!(source)
    Enum.each(module.__tests__(), &run_test!(module, &1))
    module
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, module} ->
        Tool.register_module(module)
        module

      {:error, errors} ->
        flunk("compile failed: #{inspect(errors)}\n#{source}")
    end
  end

  defp run_test!(module, %{fn: name}, policy \\ []) do
    TestPolicy.reset_scenario_state()
    assert TestPolicy.with_policy(policy, fn -> apply(module, name, []) end) == :ok
  end

  @store [%{kind: "store.table", params: ["stand_in_results", "Found"]}]

  @answer ~s|implement(req: HttpRequest) -> Result[HttpResponse, HttpError]|
  @reply ~s|implement(req: LlmRequest) -> Result[LlmResponse, LlmError]|

  # kind => what the module declares and has, the stand-in, and what is true of the
  # value of `ask()` only if the stand-in answered.
  @kinds %{
    "model" => %{
      declares: ~s|capability model("anthropic", "claude-opus-4-8")
        fn ask() -> String { llm.chat("claude-opus-4-8", "sys", "hi")! }|,
      stand_in: ~s|capability model("anthropic", "claude-opus-4-8") {
        #{@reply} { Ok(LlmResponse { text: "stood in" }) }
      }|,
      answer: ~s|"stood in"|
    },
    "http.out" => %{
      declares: ~s|capability http.out("api.example.com")
        fn ask() -> String { let status = status() "${status}" }
        fn status() -> Int { http.get("https://api.example.com/x")!.status }|,
      stand_in: ~s|capability http.out("api.example.com") {
        #{@answer} { Ok(HttpResponse { status: 207, body: {}, headers: {} }) }
      }|,
      answer: ~s|"207"|
    },
    "uuid" => %{
      declares: ~s|capability uuid
        fn ask() -> String { let id = uuid.new() "${id}" }|,
      stand_in: ~s|capability uuid {
        implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-0000000000aa")! }
      }|,
      answer: ~s|"00000000-0000-4000-8000-0000000000aa"|
    },
    "instant" => %{
      declares: ~s|capability instant
        fn ask() -> String { let now = instant.now() "${now}" }|,
      stand_in: ~s|capability instant {
        implement() -> Instant { Instant.parse("1999-12-31T00:00:00Z")! }
      }|,
      answer: ~s|"1999-12-31T00:00:00Z"|
    }
  }

  describe "a stand-in that is written directly in a scenario" do
    test "answers the model call of a function of the module" do
      run!("""
      module StandInTriage {
        capability model("anthropic", "claude-opus-4-8")
        type Verdict { reason: String }
        fn triage(text: String) -> Result[Verdict, LlmError] {
          llm.json[Verdict]("claude-opus-4-8", "How urgent?", text)
        }
        scenario "the stand-in answers" {
          capability model("anthropic", "claude-opus-4-8") {
            implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
              Ok(LlmResponse { text: "{\\"reason\\": \\"water\\"}" })
            }
          }
          expect { assert triage("The basement floods")!.reason == "water" }
        }
      }
      """)
    end

    for {kind, parts} <- @kinds do
      test "answers #{kind} in expect, in given and behind two functions" do
        %{declares: declares, stand_in: stand_in, answer: answer} = unquote(Macro.escape(parts))

        run!("""
        module StandInDirect {
          #{declares}
          fn outer() -> String { ask() }
          scenario "in expect" {
            #{stand_in}
            expect { assert ask() == #{answer} }
          }
          scenario "in given" {
            #{stand_in}
            given { found: ask() }
            expect { assert found == #{answer} }
          }
          scenario "two functions away" {
            #{stand_in}
            expect { assert outer() == #{answer} }
          }
        }
        """)
      end

      for start <- [
            ~s|process.spawn("job", &work)!|,
            ~s|timer.after(0, "job", &work)!|
          ] do
        test "answers #{kind} in work that the scenario starts with #{start}" do
          %{declares: declares, stand_in: stand_in, answer: answer} = unquote(Macro.escape(parts))

          module =
            compile!("""
            module StandInSpawned {
              capability process.spawn
              capability timer
              capability store.table("stand_in_results", Found)
              type Found { id: String @primary text: String }
              #{declares}
              fn work() -> String {
                store.stand_in_results.put(Found { id: "1", text: ask() })!
                "done"
              }
              scenario "in the background" {
                #{stand_in}
                expect { let _ref = #{unquote(start)} }
              }
            }
            """)

          [%{fn: scenario}] = module.__tests__()

          # A timer ends with the test, so its work is only done if the test is still there.
          found =
            TestPolicy.with_policy([], fn ->
              apply(module, scenario, [])
              eventually(fn -> Store.get("stand_in_results", "1", @store) end)
            end)

          assert found.text == String.trim(answer, "\"")
        end
      end
    end

    test "is gone when the scenario is over" do
      module =
        compile!("""
        module StandInGone {
          #{@kinds["uuid"].declares}
          scenario "with a stand-in" {
            #{@kinds["uuid"].stand_in}
            expect { assert ask() == #{@kinds["uuid"].answer} }
          }
          scenario "without" {
            expect { assert ask() == "00000000-0000-4000-8000-000000000001" }
          }
        }
        """)

      Enum.each(module.__tests__(), &run_test!(module, &1))
      assert CapabilityStack.depth() == 0
    end

    test "is gone when an assertion of the scenario fails" do
      module =
        compile!("""
        module StandInGoneAfterFailure {
          #{@kinds["uuid"].declares}
          scenario "fails" {
            #{@kinds["uuid"].stand_in}
            expect { assert ask() == "something else" }
          }
        }
        """)

      assert_raise Skein.Runtime.AssertionError, fn -> module.__test_0__() end
      assert CapabilityStack.depth() == 0
    end
  end

  describe "a tool that a scenario calls" do
    defp ids_tool do
      """
      capability uuid
      capability tool.use(Ids.New)
      fn mint() -> String { let id = uuid.new() "${id}" }
      tool Ids.New {
        input { kind: String }
        output { id: String }
        implement { Ok({ id: mint() }) }
      }
      """
    end

    defp uuid_stand_in(digits),
      do: ~s|implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-0000000000#{digits}")! }|

    test "is answered by its own envelope, and the scenario by the scenario's" do
      run!("""
      module StandInLevels {
        #{ids_tool()}
        scenario "each its own" {
          capability uuid { #{uuid_stand_in("aa")} }
          capability tool.use(Ids.New) {
            capability uuid { #{uuid_stand_in("bb")} }
          }
          expect {
            assert mint() == "00000000-0000-4000-8000-0000000000aa"
            assert tool.call(Ids.New, { kind: "x" })!.id == "00000000-0000-4000-8000-0000000000bb"
            assert mint() == "00000000-0000-4000-8000-0000000000aa"
          }
        }
      }
      """)
    end

    test "does not get the stand-ins of the scenario" do
      run!("""
      module StandInNotInherited {
        #{ids_tool()}
        scenario "the tool has the default ids of a test" {
          capability uuid { #{uuid_stand_in("aa")} }
          capability tool.use(Ids.New) { capability uuid }
          expect {
            assert mint() == "00000000-0000-4000-8000-0000000000aa"
            assert tool.call(Ids.New, { kind: "x" })!.id == "00000000-0000-4000-8000-000000000001"
          }
        }
      }
      """)
    end

    test "keeps its envelope when it calls itself" do
      run!("""
      module StandInRecursive {
        capability uuid
        capability tool.use(Ids.Down)
        tool Ids.Down {
          input { left: Int }
          output { id: String }
          implement {
            match left > 0 {
              true -> Ok({ id: tool.call(Ids.Down, { left: left - 1 })!.id })
              false -> { let id = uuid.new() Ok({ id: "${id}" }) }
            }
          }
        }
        scenario "three levels down" {
          capability tool.use(Ids.Down) { capability uuid { #{uuid_stand_in("aa")} } }
          expect {
            assert tool.call(Ids.Down, { left: 3 })!.id == "00000000-0000-4000-8000-0000000000aa"
          }
        }
      }
      """)
    end

    test "must have an envelope, also when only the running program knows the tool" do
      # The compiler cannot see what a tool of another module calls.
      compile!("""
      module StandInElsewhere {
        capability tool.use(Else.Outer)
        capability tool.use(Else.Inner)
        tool Else.Inner { input { a: Int } output { b: Int } implement { Ok({ b: a }) } }
        tool Else.Outer {
          input { a: Int }
          output { b: Int }
          implement { Ok({ b: tool.call(Else.Inner, { a: a })!.b }) }
        }
      }
      """)

      error =
        assert_raise LiveEffectError, fn ->
          run!("""
          module StandInMissingEnvelope {
            capability tool.use(Else.Outer)
            scenario "the envelope of the outer tool lacks the inner one" {
              capability tool.use(Else.Outer)
              expect { assert tool.call(Else.Outer, { a: 1 })!.b == 1 }
            }
          }
          """)
        end

      assert error.message =~ "'Else.Inner'"
      assert error.message =~ "capability tool.use(Else.Outer)"

      run!("""
      module StandInWholeEnvelope {
        capability tool.use(Else.Outer)
        scenario "the envelope of the outer tool has the inner one" {
          capability tool.use(Else.Outer) { capability tool.use(Else.Inner) }
          expect { assert tool.call(Else.Outer, { a: 1 })!.b == 1 }
        }
      }
      """)
    end
  end

  describe "stand-ins for several targets" do
    # A capability with a stand-in for each host that answers with the number of
    # that host.
    defp host_stand_ins(hosts) do
      Enum.map_join(hosts, "\n", fn {host, status} ->
        ~s|capability http.out("#{host}") {
          #{@answer} { Ok(HttpResponse { status: #{status}, body: {}, headers: {} }) }
        }|
      end)
    end

    property "each call is answered by the stand-in for its host, whatever the order" do
      check all(
              count <- integer(1..4),
              hosts = for(n <- 1..count, do: {"h#{n}.example.com", 200 + n}),
              order <- shuffle(hosts),
              in_tool? <- boolean(),
              computed_url? <- boolean(),
              max_runs: 40
            ) do
        calls =
          if computed_url?,
            do: ~s|http.get("https://${host}/x")!.status|,
            else:
              ~s|match host { | <>
                Enum.map_join(hosts, " ", fn {host, _} ->
                  ~s|"#{host}" -> http.get("https://#{host}/x")!.status|
                end) <> " _ -> 0 }"

        {envelope, call} =
          if in_tool?,
            do:
              {"capability tool.use(Net.Status) { #{host_stand_ins(order)} }",
               &~s|tool.call(Net.Status, { host: "#{&1}" })!.status|},
            else: {host_stand_ins(order), &~s|status("#{&1}")|}

        run!("""
        module StandInHosts {
          #{Enum.map_join(hosts, "\n", fn {host, _} -> ~s|capability http.out("#{host}")| end)}
          capability tool.use(Net.Status)
          fn status(host: String) -> Int { #{calls} }
          tool Net.Status {
            input { host: String }
            output { status: Int }
            implement { Ok({ status: status(host) }) }
          }
          scenario "every host" {
            #{envelope}
            expect {
              #{Enum.map_join(hosts, "\n", fn {host, status} -> "assert #{call.(host)} == #{status}" end)}
            }
          }
        }
        """)
      end
    end

    test "two models are told apart" do
      run!("""
      module StandInModels {
        capability model("anthropic", "claude-opus-4-8")
        capability model("anthropic", "claude-haiku-4-5")
        fn ask(name: String) -> String { llm.chat(name, "sys", "hi")! }
        scenario "each model" {
          capability model("anthropic", "claude-opus-4-8") {
            #{@reply} { Ok(LlmResponse { text: "large" }) }
          }
          capability model("claude-haiku-4-5") {
            #{@reply} { Ok(LlmResponse { text: "small" }) }
          }
          expect {
            assert ask("claude-opus-4-8") == "large"
            assert ask("claude-haiku-4-5") == "small"
          }
        }
      }
      """)
    end

    test "a capability without a target stands in for every target, and upper case is the same host" do
      run!("""
      module StandInAny {
        capability http.out
        fn status(url: String) -> Int { http.get(url)!.status }
        scenario "any host" {
          capability http.out {
            #{@answer} { Ok(HttpResponse { status: 207, body: {}, headers: {} }) }
          }
          expect {
            assert status("https://a.example/") == 207
            assert status("https://b.example/") == 207
          }
        }
        scenario "one host" {
          capability http.out("API.example.com") {
            #{@answer} { Ok(HttpResponse { status: 207, body: {}, headers: {} }) }
          }
          expect { assert status("https://api.Example.com/") == 207 }
        }
      }
      """)
    end
  end

  describe "a call that no stand-in of the scenario is for" do
    # The compiler does not know which model or host these programs use.
    defp computed_model(expect) do
      """
      module StandInOtherModel {
        capability model("anthropic", "claude-opus-4-8")
        capability model("anthropic", "claude-haiku-4-5")
        fn ask(name: String) -> Result[String, LlmError] { llm.chat(name, "sys", "hi") }
        scenario "another model" {
          capability model("anthropic", "claude-opus-4-8") {
            #{@reply} { Ok(LlmResponse { text: "large" }) }
          }
          #{expect}
        }
      }
      """
    end

    test "is not answered by the built-in test model" do
      error =
        assert_raise LiveEffectError, fn ->
          run!(computed_model(~s|expect { assert Result.is_ok(ask("claude-haiku-4-5")) }|))
        end

      assert error.message =~ "claude-haiku-4-5"
      assert error.message =~ "claude-opus-4-8"
    end

    test "is answered by it if the scenario names the model without a stand-in" do
      run!(
        computed_model("""
        capability model("anthropic", "claude-haiku-4-5")
        expect { assert Result.is_ok(ask("claude-haiku-4-5")) }
        """)
      )
    end

    test "is still refused first if the module may not make it" do
      run!(
        computed_model("""
        expect {
          assert Result.is_err(ask("not-declared"))
          assert ask("claude-opus-4-8")! == "large"
        }
        """)
      )
    end

    test "goes out if the person who runs the tests allowed that" do
      asks = ~s|expect { assert Result.is_ok(ask("claude-haiku-4-5")) }|
      module = compile!(computed_model(asks))
      [test] = module.__tests__()

      run_test!(module, test, allow_live: [{"model", "claude-haiku-4-5"}])
    end

    test "is blocked with the hosts that have one" do
      error =
        assert_raise LiveEffectError, fn ->
          run!("""
          module StandInOtherHost {
            capability http.out
            fn status(host: String) -> Int { http.get("https://${host}/")!.status }
            scenario "another host" {
              capability http.out("api.stripe.com") {
                #{@answer} { Ok(HttpResponse { status: 207, body: {}, headers: {} }) }
              }
              expect { assert status("api.other.com") == 207 }
            }
          }
          """)
        end

      assert error.message =~ "api.other.com"
      assert error.message =~ "api.stripe.com"
      assert error.message =~ "--allow-live http.out:api.other.com"
    end
  end

  # The value of `check` once it is `{:ok, value}`, for work in another process.
  describe "an agent that a scenario starts" do
    # The agent asks a model as it starts, so its answer is in the store when
    # `start` returns.
    defp agent(expect, declares) do
      """
      module AskingAgent {
        capability process.spawn
        capability store.table("notes", Note)
        type Note { id: String @primary text: String }

        tool Math.Two { description: "2" input { n: Int } output { n: Int } implement { Ok({ n: 2 }) } }

        agent Asker {
          capability model("anthropic", "claude-opus-4-8")
          capability store.table("notes", Note)
          capability tool.use(Math.Two)
          enum Phase { Later -> [] }
          on start() -> {
            store.notes.put(Note { id: "1", text: ask() })!
            transition(Phase.Later)
          }
          on phase(Phase.Later) -> { let _two = tool.call(Math.Two, { n: 1 }) stop() }
          fn ask() -> String { llm.chat("claude-opus-4-8", "sys", "hi")! }
        }

        scenario "s" {
          #{declares}
          expect { #{expect} }
        }
      }
      """
    end

    @model ~s|capability model("anthropic", "claude-opus-4-8") { #{@reply} { Ok(LlmResponse { text: "stood in" }) } }|
    @two "capability tool.use(Math.Two)"

    test "gets the stand-ins of the scenario" do
      run!(
        agent(
          ~s|let _id = Asker.start()! assert store.notes.get("1")!.text == "stood in"|,
          @model <> @two
        )
      )
    end

    test "needs an envelope for each tool that a phase calls" do
      assert {:error, [%{code: "E0028", message: message}]} =
               Compiler.compile_string(agent("let _id = Asker.start()! assert true", @model))

      assert message =~ "Math.Two"
      assert message =~ "Asker.start"
    end

    test "is the only one that these are for" do
      assert {:error, errors} = Compiler.compile_string(agent("assert true", @model <> @two))
      assert ["E0052", "E0052"] = for(%{severity: :error, code: code} <- errors, do: code)
    end
  end

  defp eventually(check, tries \\ 100) do
    case check.() do
      {:ok, value} ->
        value

      _ when tries > 0 ->
        Process.sleep(10)
        eventually(check, tries - 1)

      other ->
        flunk("still #{inspect(other)}")
    end
  end
end
