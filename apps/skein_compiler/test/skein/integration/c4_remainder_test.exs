defmodule Skein.Integration.EmbedAndGivenTest do
  @moduledoc """
  Two things about scenarios, from the source to the result:

  1. `llm.embed` in a scenario with an `implement` block for the model does not use that
     block, because its LlmResponse is text. It uses the test backend (spec §6.4).

  2. `given` is evaluated in order before `expect`, in the same scope, so a `store.put`
     in it is there for the tool that the scenario calls (spec §3.10).
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.{CapabilityStack, Tool}

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("compile failed: #{inspect(errors)}")
    end
  end

  setup do
    Tool.clear_registry()
    CapabilityStack.clear()
    Skein.Runtime.Store.clear_all()

    previous_backend = Skein.Runtime.Llm.get_backend()
    Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)

    on_exit(fn ->
      Tool.clear_registry()
      CapabilityStack.clear()
      Skein.Runtime.Store.clear_all()
      Skein.Runtime.Llm.set_backend(previous_backend)
    end)

    :ok
  end

  test "llm.embed inside a scenario model envelope resolves to the deterministic backend" do
    mod =
      compile!("""
      module Embedder {
        capability model("voyage", "voyage-3-large")
        capability tool.use(Embed.Text)

        tool Embed.Text {
          description: "embed a text and report the vector width"
          input { text: String }
          output { dims: Int, said: String }
          errors { EmbedError }
          implement {
            match llm.embed("voyage-3-large", text) {
              Ok(vector) -> {
                let said = llm.chat("voyage-3-large", "sys", text)!
                Ok({ dims: List.length(vector), said: said })
              }
              Err(e) -> Err(EmbedError.from(e))
            }
          }
        }

        scenario "embed works under a chat-shaped model provider" {
          capability tool.use(Embed.Text) {
            capability model("voyage", "voyage-3-large") {
              implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
                Ok(LlmResponse { text: "stood in" })
              }
            }
          }
          expect {
            let r = tool.call(Embed.Text, { text: "hello world" })!
            assert r.dims > 0
            assert r.said == "stood in"
          }
        }
      }
      """)

    Tool.register_module(mod)

    # The vector of the test backend, which is always the same for one text
    assert mod.__test_0__() == :ok
    assert CapabilityStack.depth() == 0
  end

  test "given seeds the scenario-local store before expect runs" do
    mod =
      compile!("""
      module Fixtures {
        capability store.table("fixture_rows", Row)
        capability uuid
        capability tool.use(Count.Rows)

        type Row {
          id: Uuid @primary
          label: String
        }

        tool Count.Rows {
          description: "count the fixture rows"
          input { table: String }
          output { count: Int }
          errors { CountError }
          implement {
            match store.fixture_rows.query({}) {
              Ok(rows) -> Ok({ count: List.length(rows) })
              Err(e) -> Err(CountError.from(e))
            }
          }
        }

        scenario "the tool sees rows seeded by given" {
          capability tool.use(Count.Rows) {
            capability store.table("fixture_rows")
          }
          given {
            first: store.fixture_rows.put(Row { id: uuid.new(), label: "one" })!
            second: store.fixture_rows.put(Row { id: uuid.new(), label: "two" })!
          }
          expect {
            let r = tool.call(Count.Rows, { table: "fixture_rows" })!
            assert r.count == 2
          }
        }
      }
      """)

    Tool.register_module(mod)
    assert mod.__test_0__() == :ok
    assert CapabilityStack.depth() == 0
  end
end
