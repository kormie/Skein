defmodule Skein.Integration.SchemaEngineTest do
  @moduledoc """
  What does not fit its type is refused at two places:

  - The answer of a model to `llm.json[T]`. If it is JSON of another shape, the program
    gets `Err(LlmError.InvalidSchema(violations))` and can match on it.
  - The output of a tool. If its code returns another shape than the tool declares, the
    caller gets `Err(ToolError.ValidationError(...))`, and each violation starts with
    `output:`.

  `json_schema_test.exs` in the runtime tests the validator itself.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.{Llm, Tool}

  defmodule WrongShapeBackend do
    @moduledoc "Returns valid JSON that violates any non-trivial schema."
    @behaviour Skein.Runtime.Llm.Backend

    @impl true
    def chat(_model, _system, _input), do: {:ok, ~s({"unexpected": true})}

    @impl true
    def json(_model, _system, _input, _schema), do: {:ok, ~s({"unexpected": true})}

    @impl true
    def stream(_model, _system, _input), do: {:ok, [~s({"unexpected": true})]}

    @impl true
    def embed(_model, _input), do: {:ok, [0.0]}
  end

  defp compile!(source) do
    case Compiler.compile_string(source) do
      {:module, mod} -> mod
      {:error, errors} -> flunk("compile failed: #{inspect(errors)}")
    end
  end

  setup do
    previous_backend = Llm.get_backend()
    on_exit(fn -> Llm.set_backend(previous_backend) end)
    :ok
  end

  test "llm.json[T] schema violations surface as Err(LlmError.InvalidSchema(violations))" do
    Llm.set_backend(WrongShapeBackend)

    mod =
      compile!("""
      module Verdicts {
        capability model("anthropic", "claude-opus-4-8")

        type Verdict {
          action: String
          confidence: Int
        }

        fn decide() -> Int {
          match llm.json[Verdict]("claude-opus-4-8", "sys", "input") {
            Ok(_) -> 0
            Err(LlmError.InvalidSchema(violations)) -> List.length(violations)
            Err(_) -> 0 - 1
          }
        }
      }
      """)

    # Both required fields are missing from the backend's response.
    assert mod.decide() == 2
  end

  test "tool output violating its declared schema is Err(ToolError.ValidationError)" do
    Tool.register(
      "Shape.Shifter",
      %{
        input: %{},
        output_schema: %{
          "type" => "object",
          "properties" => %{"count" => %{"type" => "integer"}},
          "required" => ["count"]
        }
      },
      fn _input -> {:ok, %{"count" => "not an int"}} end
    )

    mod =
      compile!("""
      module ShapeCaller {
        capability tool.use(Shape.Shifter)

        fn call_it() -> String {
          match tool.call(Shape.Shifter, {}) {
            Ok(_) -> "ok"
            Err(ToolError.ValidationError(t, violations)) -> "invalid output"
            Err(_) -> "other"
          }
        }
      }
      """)

    assert mod.call_it() == "invalid output"

    # From Elixir the violations can be read
    caps = [%{kind: "tool.use", params: ["Shape.Shifter"]}]

    assert {:error, {:validation_error, "Shape.Shifter", violations}} =
             Tool.call("Shape.Shifter", %{}, caps)

    assert Enum.any?(violations, &(&1 =~ "output:"))
    assert Enum.any?(violations, &(&1 =~ "count"))
  end

  # The compiler checks the types of what a tool returns, but not how large a number is.
  test "a tool of a program is held to the constraints of its output (spec §6.5)" do
    mod =
      compile!("""
      module Shop {
        capability tool.use(Shop.Stock)

        tool Shop.Stock {
          input { left: Int }
          output { left: Int @min(1) }
          implement { Ok({ left: left }) }
        }

        fn stock(left: Int) -> List[String] {
          match tool.call(Shop.Stock, { left: left }) {
            Ok(_) -> []
            Err(ToolError.ValidationError("Shop.Stock", violations)) -> violations
            Err(_) -> ["another error"]
          }
        }
      }
      """)

    Tool.register_module(mod)

    assert mod.stock(1) == []
    assert ["output: " <> violation] = mod.stock(0)
    assert violation =~ "left"
  end
end
