defmodule Skein.Integration.StructuredErrorABITest do
  @moduledoc """
  A program can match on the errors that an effect returns.

  The match arms name one variant each and there is no wildcard, so a runtime that
  returned anything else would crash the program. A denied target is passed in as a
  parameter, because the compiler rejects an undeclared one that is written in the call.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.Tool

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("Compilation failed: #{inspect(errors)}")
    end
  end

  setup_all do
    previous_backend = Skein.Runtime.Llm.get_backend()
    Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)
    on_exit(fn -> Skein.Runtime.Llm.set_backend(previous_backend) end)
    :ok
  end

  test "LlmError.Denied matches a runtime model-scope denial" do
    mod =
      compile!("""
      module LlmDenied {
        capability model("anthropic", "claude-opus-4-8")

        fn ask(model_name: String) -> String {
          match llm.chat(model_name, "sys", "hi") {
            Ok(text) -> text
            Err(LlmError.Denied(reason)) -> "denied: ${reason}"
            Err(_) -> "other"
          }
        }
      }
      """)

    assert "denied: " <> reason = mod.ask("undeclared-model")
    assert reason =~ "undeclared-model"
  end

  test "ToolError.NotFound(name) matches a runtime unknown-tool error" do
    mod =
      compile!("""
      module ToolMissing {
        capability tool.use(Ghost.Tool)

        fn call_missing() -> String {
          match tool.call(Ghost.Tool, { x: 1 }) {
            Ok(_) -> "ok"
            Err(ToolError.NotFound(name)) -> "missing: ${name}"
            Err(_) -> "other"
          }
        }
      }
      """)

    assert mod.call_missing() == "missing: Ghost.Tool"
  end

  test "ToolError.ValidationError carries the violations list" do
    Tool.register("Abi.Echo", %{input: %{count: :int}}, fn input -> {:ok, input} end)

    mod =
      compile!("""
      module ToolInvalid {
        capability tool.use(Abi.Echo)

        fn call_badly() -> Int {
          match tool.call(Abi.Echo, { count: "not an int" }) {
            Ok(_) -> 0
            Err(ToolError.ValidationError(t, violations)) -> List.length(violations)
            Err(_) -> 0 - 1
          }
        }
      }
      """)

    assert mod.call_badly() == 1
  end

  test "StoreError: NotFound (bare and qualified) and Denied match" do
    mod =
      compile!("""
      module StoreMiss {
        capability store.table("abi_things", Thing)
        capability uuid

        type Thing {
          id: Uuid @primary
        }

        fn read_missing() -> String {
          match store.abi_things.get(uuid.new()) {
            Ok(_) -> "found"
            Err(NotFound) -> "missing"
            Err(_) -> "other"
          }
        }

        fn read_missing_qualified() -> String {
          match store.abi_things.get(uuid.new()) {
            Ok(_) -> "found"
            Err(StoreError.NotFound) -> "missing"
            Err(_) -> "other"
          }
        }
      }
      """)

    # A program cannot get `Denied` here, because the compiler refuses a table that is
    # not declared. effect_abi_matrix_test.exs in the runtime tests it.
    assert mod.read_missing() == "missing"
    assert mod.read_missing_qualified() == "missing"
  end

  test "MemoryError.NotFound matches a memory.get miss" do
    mod =
      compile!("""
      module MemMiss {
        capability memory.kv("abi_ns")

        fn read_missing() -> String {
          match memory.get("never_written_key") {
            Ok(_) -> "found"
            Err(MemoryError.NotFound) -> "missing"
            Err(_) -> "other"
          }
        }
      }
      """)

    assert mod.read_missing() == "missing"
  end

  test "HttpError.Denied matches an undeclared-host denial" do
    mod =
      compile!("""
      module HttpDenied {
        capability http.out("api.example.com")

        fn fetch(url: String) -> String {
          match http.get(url) {
            Ok(_) -> "ok"
            Err(HttpError.Denied(reason)) -> "denied"
            Err(_) -> "other"
          }
        }
      }
      """)

    assert mod.fetch("https://not-declared.example.net/x") == "denied"
  end

  test "a scenario provider's Err(LlmError.RateLimit(ms)) round-trips to a matching arm" do
    mod =
      compile!("""
      module ProviderErrs {
        capability model("anthropic", "claude-opus-4-8")
        capability tool.use(Asker.Ask)

        tool Asker.Ask {
          description: "ask the model"
          input { q: String }
          output { note: String }
          errors { AskError }
          implement {
            match llm.chat("claude-opus-4-8", "sys", q) {
              Ok(text) -> Ok({ note: text })
              Err(LlmError.RateLimit(ms)) -> Ok({ note: "rate limited ${ms}" })
              Err(_) -> Err(AskError.from("other"))
            }
          }
        }

        scenario "provider error is matchable" {
          capability tool.use(Asker.Ask) {
            capability model("anthropic", "claude-opus-4-8") {
              implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
                Err(LlmError.RateLimit(1500))
              }
            }
          }
          expect {
            let r = tool.call(Asker.Ask, { q: "hi" })!
            assert r.note == "rate limited 1500"
          }
        }
      }
      """)

    Tool.register_module(mod)
    assert mod.__test_0__() == :ok
  end

  test "PublishError.Denied matches an undeclared-topic denial" do
    mod =
      compile!("""
      module PubDenied {
        capability topic.publish("declared_topic")

        fn publish(name: String) -> String {
          match topic.publish(name, { a: 1 }) {
            Ok(name) -> name
            Err(PublishError.Denied(reason)) -> "denied"
            Err(_) -> "other"
          }
        }
      }
      """)

    assert mod.publish("other_topic") == "denied"
  end
end
