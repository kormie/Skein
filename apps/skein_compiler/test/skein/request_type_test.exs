defmodule Skein.RequestTypeTest do
  @moduledoc """
  How the parser reads the parts of a request, and `json`.
  """
  use ExUnit.Case, async: true

  alias Skein.Compiler
  alias Skein.Error.Edit
  alias Skein.Runtime.Handler

  @declarations """
    capability http.in
    capability queue.consume
    capability model("anthropic", "m")
    type Order { product_id: String quantity: Int @min(1) }
    fn twice(x: Int) -> Int { x * 2 }
    fn shout(text: String) -> String { String.upcase(text) }
  """

  defp program(declaration), do: "module M {\n#{@declarations}\n#{declaration}\n}"

  defp handler(body, route \\ "/orders/:id"),
    do: program(~s|handler http POST "#{route}" (req) -> {\n#{body}\n}|)

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  describe "a parameter whose name is a reserved word" do
    test "is read like any other" do
      source =
        handler(~s|respond.json(200, [req.params.type, "${req.params.type}"])|, "/a/:type")

      assert {:module, module} = Compiler.compile_string(source)
      assert {:ok, 200, ~s(["b","b"]), :json} = Handler.dispatch(module, :post, "/a/b", %{}, "")
    end

    test "belongs to the next expression if it starts a line" do
      assert [%{code: "E0001"}] = errors(handler("let a = req.\nmatch a { _ -> 1 }"))
    end
  end

  # ------------------------------------------------------------------
  # json
  # ------------------------------------------------------------------

  describe "json without '()'" do
    test "is an error with a fix" do
      queue = fn body -> program(~s|handler queue "q" (msg) -> {\n#{body}\n}|) end

      for {source, right} <- [
            {handler("let order = req.json[Order]\nrespond.json(201, \"ok\")"),
             handler("let order = req.json[Order]()\nrespond.json(201, \"ok\")")},
            {handler("respond.json(200, req.json[List[Order]]!)"),
             handler("respond.json(200, req.json[List[Order]]()!)")},
            {handler("let order = req.json[Order]?\nrespond.json(200, order.quantity)"),
             handler("let order = req.json[Order]()?\nrespond.json(200, order.quantity)")},
            {queue.("let order = msg.json[Order]!\ntrace.annotate(\"o\", order.quantity)"),
             queue.("let order = msg.json[Order]()!\ntrace.annotate(\"o\", order.quantity)")}
          ] do
        assert [%{code: "E0001", fix_changes: :code} = error] = errors(source)
        assert error.message =~ ~r/'(req|msg)\.json\[.+\]' without '\(\)' is not a call/
        assert error.fix_hint =~ "()"
        assert Edit.apply_fix(source, error) == {:ok, right}
        assert errors(right) == []
      end
    end

    test "is not a call that goes on in the next line" do
      source = handler("let order = req.json[Order]\n()\nrespond.json(201, \"ok\")")
      assert [%{code: "E0001", fix_code: "()"}] = errors(source)
    end

    test "says for a model what goes into them" do
      source = program("fn ask() -> Int { llm.json[Int]! }")
      assert [%{code: "E0001", fix_code: nil} = error] = errors(source)
      assert error.message =~ "'llm.json[Int]' without '()' is not a call"
      assert error.fix_hint =~ "llm.json[Int](model, system, input)"
    end
  end
end
