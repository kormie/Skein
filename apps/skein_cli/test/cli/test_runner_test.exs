defmodule Skein.CLI.TestRunnerTest do
  use ExUnit.Case, async: false

  alias Skein.CLI

  @tmp_dir Path.expand("../../tmp/test_runner_test", __DIR__)

  setup do
    File.rm_rf!(@tmp_dir)
    File.mkdir_p!(@tmp_dir)

    src_dir = Path.join(@tmp_dir, "src")
    test_dir = Path.join(@tmp_dir, "test")
    File.mkdir_p!(src_dir)
    File.mkdir_p!(test_dir)

    on_exit(fn ->
      File.rm_rf!(@tmp_dir)
    end)

    %{tmp_dir: @tmp_dir, src_dir: src_dir, test_dir: test_dir}
  end

  describe "test_all/1 with a single .skein file" do
    test "runs the tests of that file only", %{tmp_dir: tmp, test_dir: test_dir} do
      for name <- ["One", "Two"] do
        File.write!(Path.join(test_dir, "#{String.downcase(name)}.skein"), """
        module Single#{name} {
          test "from #{name}" { assert 1 == 1 }
        }
        """)
      end

      assert {:ok, result} = CLI.test_all([Path.join(test_dir, "one.skein")])
      assert Enum.map(result.results, & &1.description) == ["from One"]

      File.cd!(tmp, fn ->
        assert {:ok, result} = CLI.test_all(["test/two.skein"])
        assert Enum.map(result.results, & &1.description) == ["from Two"]
      end)
    end

    test "loads the rest of src/ first when the file is part of the project",
         %{tmp_dir: tmp} do
      Skein.Runtime.Tool.clear_registry()
      project_dir = Path.join(tmp, "single_file_app")
      {:ok, _} = CLI.new([project_dir, "--no-git"])

      File.cd!(project_dir, fn ->
        assert {:ok, result} = CLI.test_all(["test/main_test.skein"])
        assert %{total: 1, passed: 1, compile_errors: 0} = result
        assert [%{kind: :scenario}] = result.results
      end)
    end

    test "that does not exist is named in the error" do
      assert {:error, "File not found: no/such.skein"} = CLI.test_all(["no/such.skein"])
    end
  end

  describe "test_all/1 (enhanced test runner)" do
    test "discovers and runs tests in test/ directory", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "math_test.skein"), """
      module MathTest {
        fn add(a: Int, b: Int) -> Int { a + b }

        test "addition works" {
          assert add(1, 2) == 3
        }

        test "negative addition" {
          assert add(0 - 1, 0 - 2) == 0 - 3
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 2
      assert result.passed == 2
      assert result.failed == 0
      assert result.files == 1
    end

    test "also discovers tests in src/ files", %{tmp_dir: tmp, src_dir: src} do
      File.write!(Path.join(src, "greeter.skein"), """
      module Greeter {
        fn greet(name: String) -> String {
          "Hi, ${name}!"
        }

        test "greet works" {
          assert greet("Bob") == "Hi, Bob!"
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 1
      assert result.passed == 1
    end

    test "reports failures with file context", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "fail_test.skein"), """
      module FailTest {
        fn add(a: Int, b: Int) -> Int { a + b }

        test "wrong answer" {
          assert add(2, 2) == 5
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 1
      assert result.failed == 1

      [failure] = result.results |> Enum.filter(&(&1.status == :failed))
      assert failure.file =~ "fail_test.skein"
    end

    test "aggregates results across multiple files", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "a_test.skein"), """
      module ATest {
        fn ok(x: Int) -> Int { x }
        test "a passes" { assert ok(1) == 1 }
      }
      """)

      File.write!(Path.join(test_dir, "b_test.skein"), """
      module BTest {
        fn ok(x: Int) -> Int { x }
        test "b passes" { assert ok(2) == 2 }
        test "b also passes" { assert ok(3) == 3 }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 3
      assert result.passed == 3
      assert result.files == 2
    end

    test "skips files that fail to compile and reports them", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "good_test.skein"), """
      module GoodTest {
        fn ok(x: Int) -> Int { x }
        test "works" { assert ok(1) == 1 }
      }
      """)

      File.write!(Path.join(test_dir, "bad_test.skein"), """
      module BadTest {
        fn broken( -> { }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 1
      assert result.passed == 1
      assert result.compile_errors == 1

      # The structured errors are carried so the CLI can print them
      bad_file = Path.join(test_dir, "bad_test.skein")
      assert [%{file: ^bad_file, errors: [error | _]}] = result.compile_failed
      assert error.location.file == bad_file
    end

    test "defaults to the current directory with no arguments" do
      # The CLI app has no src/ or test/ .skein files at the default dir
      assert {:error, message} = CLI.test_all([])
      assert message =~ "No .skein files found"
      assert message =~ Path.expand(".")
    end

    test "returns error when no .skein files found", %{tmp_dir: tmp} do
      assert {:error, message} = CLI.test_all([tmp])
      assert message =~ "No .skein files"
    end
  end

  describe "test_all/1 two-phase runner (compile everything, then test)" do
    test "test/ file exercising a tool defined in src/ passes", %{
      tmp_dir: tmp,
      src_dir: src,
      test_dir: test_dir
    } do
      Skein.Runtime.Tool.clear_registry()

      # Named so the test/ file sorts before the src/ file in a naive
      # combined ordering: the runner must load all of src/ before
      # running anything from test/.
      File.write!(Path.join(src, "z_tools.skein"), """
      module RunnerToolService {
        tool Runner.Add {
          description: "Adds two integers"
          input {
            a: Int
            b: Int
          }
          output { sum: Int }
          implement { Ok({ sum: a + b }) }
        }
      }
      """)

      File.write!(Path.join(test_dir, "a_integration_test.skein"), """
      module RunnerIntegrationTest {
        capability tool.use(Runner.Add)

        scenario "calls the tool from src/" {
          capability tool.use(Runner.Add) { }
          expect {
            let result = tool.call(Runner.Add, { a: 2, b: 3 })!
            assert result.sum == 5
          }
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.compile_errors == 0
      assert result.total == 1
      assert result.passed == 1
      assert result.failed == 0
    end

    test "src/ tests still run when a test/ file fails to compile", %{
      tmp_dir: tmp,
      src_dir: src,
      test_dir: test_dir
    } do
      File.write!(Path.join(src, "good.skein"), """
      module TwoPhaseGood {
        fn ok(x: Int) -> Int { x }
        test "src test runs" { assert ok(1) == 1 }
      }
      """)

      File.write!(Path.join(test_dir, "broken_test.skein"), """
      module TwoPhaseBroken {
        fn broken( -> { }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 1
      assert result.passed == 1
      assert result.compile_errors == 1
      assert [%{file: file}] = result.compile_failed
      assert file =~ "broken_test.skein"
    end
  end

  describe "test_all/1 with scenario and golden tests" do
    test "discovers and runs scenario tests", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "scenario_test.skein"), """
      module ScenarioRunner {
        fn add(a: Int, b: Int) -> Int { a + b }

        scenario "addition scenario" {
          given {
            x: 5
            y: 10
          }

          expect {
            assert add(x, y) == 15
          }
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 1
      assert result.passed == 1
      assert result.failed == 0

      [test_result] = result.results
      assert test_result.kind == :scenario
    end

    test "no agent outlives the test that started it", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "agents_test.skein"), """
      module AgentsOfTests {
        capability process.spawn

        agent Waiting {
          enum Phase { Idle -> [] }
          on start(name: String) -> { transition(Phase.Idle) }
          on phase(Phase.Idle) -> { suspend("waits for ever") }
        }

        scenario "passes" {
          expect { assert Result.is_ok(Waiting.start("one")) }
        }

        scenario "fails" {
          expect {
            assert Result.is_ok(Waiting.start("two"))
            assert false
          }
        }
      }
      """)

      assert {:ok, %{passed: 1, failed: 1}} = CLI.test_all([tmp])
      assert Skein.Runtime.AgentSupervisor.running() == []
    end

    test "discovers and runs golden tests", %{tmp_dir: tmp, test_dir: test_dir} do
      trace_path = Path.join(test_dir, "trace.json")
      File.write!(trace_path, "[]")

      File.write!(Path.join(test_dir, "golden_test.skein"), """
      module GoldenRunner {
        golden "empty trace" from trace "#{trace_path}" {
          assert true
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 1
      assert result.passed == 1

      [test_result] = result.results
      assert test_result.kind == :golden
    end

    test "finds the recording of a golden test in the project, wherever it is started",
         %{tmp_dir: tmp, src_dir: src_dir} do
      File.mkdir_p!(Path.join(tmp, "traces"))

      File.write!(Path.join(tmp, "traces/hello.json"), """
      [{"kind": "http", "url": "https://example.com/x", "status": 200, "response_body": "hi"}]
      """)

      File.write!(Path.join(src_dir, "golden.skein"), """
      module GoldenPath {
        capability http.out("example.com")

        golden "the recorded answer" from trace "traces/hello.json" {
          assert http.get("https://example.com/x")!.body == "hi"
        }
      }
      """)

      assert {:ok, %{passed: 1, failed: 0}} = CLI.test_all([tmp])

      # A file on its own belongs to the project that it is started in.
      for args <- [[], ["src/golden.skein"]] do
        assert {:ok, %{passed: 1, failed: 0}} = File.cd!(tmp, fn -> CLI.test_all(args) end)
      end
    end

    test "runs mixed test/scenario/golden and aggregates results", %{
      tmp_dir: tmp,
      test_dir: test_dir
    } do
      trace_path = Path.join(test_dir, "mix_trace.json")
      File.write!(trace_path, "[]")

      File.write!(Path.join(test_dir, "mixed_test.skein"), """
      module MixedTests {
        fn ok() -> Bool { true }

        test "unit test" { assert ok() }

        scenario "scenario test" {
          given { n: 42 }
          expect { assert n == 42 }
        }

        golden "golden test" from trace "#{trace_path}" {
          assert ok()
        }
      }
      """)

      assert {:ok, result} = CLI.test_all([tmp])
      assert result.total == 3
      assert result.passed == 3

      kinds = Enum.map(result.results, & &1.kind)
      assert :test in kinds
      assert :scenario in kinds
      assert :golden in kinds
    end
  end

  describe "test_all/1 when a test breaks off" do
    # The compiler does not see what the tool of another module does.
    test "the others keep their results, also as JSON", %{tmp_dir: tmp, test_dir: test_dir} do
      schema = %{name: "Breaks.Off", description: "", input_schema: %{}, output_schema: %{}}

      impl = fn input ->
        case Map.values(input) do
          ["throw"] -> throw({:thrown, "away"})
          ["exit"] -> exit(:gone)
        end
      end

      Skein.Runtime.Tool.register("Breaks.Off", schema, impl)

      breaks_off = fn how ->
        """
        scenario "#{how}" {
          capability tool.use(Breaks.Off)
          expect { let _ = tool.call(Breaks.Off, { how: "#{how}" }) }
        }
        """
      end

      File.write!(Path.join(test_dir, "breaks_test.skein"), """
      module BreaksOff {
        capability tool.use(Breaks.Off)
        test "false" { assert 1 + 1 == 3 }
        #{breaks_off.("throw")}
        #{breaks_off.("exit")}
        test "true" { assert 1 + 1 == 2 }
      }
      """)

      assert {:ok, %{total: 4, passed: 1, failed: 3} = result} = CLI.test_all([tmp])
      assert [_, %{error: thrown}, %{error: exited}, %{status: :passed}] = result.results
      assert thrown == ~s|The test broke off: ** (throw) {:thrown, "away"}|
      assert exited == "The test broke off: ** (exit) :gone"

      json = {:ok, result} |> Skein.CLI.Json.test() |> Skein.CLI.Json.encode() |> Jason.decode!()
      assert %{"ok" => false, "data" => %{"total" => 4, "results" => [_, _, _, _]}} = json
    end
  end

  describe "test_all/1 and what a scenario starts" do
    # The first test that a reader of the README writes.
    test "a scenario starts the refund agent, and a person approves", %{test_dir: test_dir} do
      previous = Skein.Runtime.Llm.get_backend()
      on_exit(fn -> Skein.Runtime.Llm.set_backend(previous) end)
      Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

      example = Path.expand("../../../../examples/refund_agent.skein", __DIR__)

      scenarios =
        for n <- 1..40 do
          """
            scenario "a person approves #{n}" {
              given { saved: store.tickets.put(Ticket { id: "t-1", details: "It broke" })! }
              expect {
                let id = RefundAgent.start(ticket_id: saved.id)!
                assert RefundAgent.resume(id, Phase.Refund) == Ok(id)
              }
            }
          """
        end

      file = Path.join(test_dir, "refund_test.skein")
      module = example |> File.read!() |> String.replace(~r/}\n\z/, "#{scenarios}}\n")
      File.write!(file, module)

      assert {:ok, %{failed: 0, passed: passed}} = CLI.test_all([file])
      assert passed >= 40
    end

    test "fails with an agent or a task, and says where", %{tmp_dir: tmp, test_dir: test_dir} do
      file = Path.join(test_dir, "background_test.skein")

      File.write!(file, """
      module Background {
        capability http.out("api.bank.example")
        capability process.spawn
        capability model("anthropic", "claude-opus-4-8")

        fn pay() -> Int { http.post("https://api.bank.example/pay", { amount: 500 })!.status }
        fn check() -> Int { assert 1 == 2 1 }

        agent Judge {
          state { ticket: String }
          enum Phase { Ask -> [] }
          on start(ticket: String) -> { transition(Phase.Ask) }
          on phase(Phase.Ask) -> {
            llm.chat("claude-opus-4-8", "Is it fair?", state.ticket)!
            stop()
          }
        }

        scenario "a task pays" { expect { assert Result.is_ok(process.spawn("pay", &pay)) } }
        scenario "one is two" { expect { assert Result.is_ok(process.spawn("check", &check)) } }
        scenario "the judge asks about the ticket" {
          capability model("anthropic", "claude-opus-4-8") {
            implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
              assert req.prompt == "another ticket"
              Ok(LlmResponse { text: "yes" })
            }
          }
          expect { assert Result.is_ok(Judge.start("t-1")) }
        }
      }
      """)

      assert {:ok, %{failed: 3} = result} = CLI.test_all([tmp])
      assert [%{error: blocked}, %{location: check}, %{location: judge}] = result.results
      assert blocked =~ "an outbound HTTP request to api.bank.example"
      assert check == "#{file}:7"
      assert judge == "#{file}:24"
    end

    test "an agent that goes round in a circle fails its test and no other", %{
      tmp_dir: tmp,
      test_dir: test_dir
    } do
      File.write!(Path.join(test_dir, "circle_test.skein"), """
      module Circle {
        capability process.spawn

        agent Looker {
          enum Phase { Look -> [Wait] Wait -> [Look] }
          on start() -> { transition(Phase.Look) }
          on phase(Phase.Look) -> { transition(Phase.Wait) }
          on phase(Phase.Wait) -> { transition(Phase.Look) }
        }

        scenario "round and round" { expect { assert Result.is_ok(Looker.start()) } }
        scenario "after it" { expect { assert 1 == 1 } }
      }
      """)

      assert {:ok, %{passed: 1, failed: 1} = result} = CLI.test_all([tmp])
      assert [%{error: error}, %{status: :passed}] = result.results
      assert error =~ ~r/^Looker \(id \w+\) was still at work after 5 seconds\./
      assert Skein.Runtime.AgentSupervisor.running() == []
    end

    test "timers and tasks do not write into the next test", %{tmp_dir: tmp, test_dir: test_dir} do
      File.write!(Path.join(test_dir, "leak_test.skein"), """
      module Leak {
        capability timer
        capability process.spawn
        capability uuid
        capability store.table("polls", Poll)

        type Poll { id: Uuid @primary }

        fn poll() -> Int { store.polls.put(Poll { id: uuid.new() })! 1 }
        fn poll_again() -> Int { timer.after(1, "poll", &poll_again)! poll() }
        fn poll_on() -> Int { poll() poll_on() }
        fn polls() -> Int { List.length(store.polls.query({})!) }
        fn wait(n: Int) -> Int { match n { 0 -> 0 _ -> wait(n - 1) } }

        scenario "polls" {
          expect {
            timer.interval(1, "poll", &poll)!
            timer.after(1, "poll", &poll_again)!
            timer.after(1, "poll", &poll_on)!
            assert wait(5000000) == 0
          }
        }

        scenario "does not poll" {
          expect { assert wait(5000000) == 0 assert polls() == 0 }
        }
      }
      """)

      assert {:ok, %{passed: 2}} = CLI.test_all([tmp])
    end
  end
end
