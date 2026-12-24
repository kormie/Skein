defmodule Skein.SuggestedFixTest do
  @moduledoc """
  What a suggested fix proposes.

  When the code and a rule disagree, the hint leads with the repair of the code, and
  a new permission is never wider than the call needs.
  """
  use ExUnit.Case, async: true

  alias Skein.Error
  alias Skein.Error.Edit

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  defp errors(source), do: Enum.filter(diagnostics(source), &(&1.severity == :error))

  defp find(source, code) do
    assert %Error{} = error = Enum.find(diagnostics(source), &(&1.code == code)), source
    error
  end

  # ------------------------------------------------------------------
  # E0030: the hint repairs the code
  # ------------------------------------------------------------------

  describe "an illegal phase change (E0030)" do
    defp review_agent(allowed) do
      """
      agent Refunds {
        enum Phase {
          Review -> [#{allowed}]
          Paid -> []
          Denied -> []
          Approved -> [Paid]
        }
        on start(id: String) -> { transition(Phase.Review) }
        on phase(Phase.Review) -> { transition(Phase.Paid) }
        on phase(Phase.Approved) -> { transition(Phase.Paid) }
        on phase(Phase.Denied) -> { stop() }
        on phase(Phase.Paid) -> { stop() }
      }
      """
    end

    test "names the phases it may go to, in the order they are declared" do
      error = find(review_agent("Denied, Approved"), "E0030")

      assert error.fix_hint == "Go to an allowed phase instead: Denied, Approved"
      assert error.fix_code == "Review -> [Denied, Approved, Paid]"
      assert error.fix_changes == :rules
    end

    test "says when a phase is final, and its wider arrow is well formed" do
      error = find(review_agent(""), "E0030")

      assert error.fix_hint == "This phase is final: remove the transition"
      assert error.fix_code == "Review -> [Paid]"
      assert error.fix_changes == :rules
    end

    defp illegal_change(source) do
      assert %Error{} =
               error = Enum.find(diagnostics(source), &(&1.message =~ "cannot transition to"))

      error
    end

    test "never sends anyone to a phase that does not exist" do
      # The first is a phase with a typo in the graph, so the call may be right
      error = illegal_change(review_agent("Piad, Denied"))
      assert error.fix_hint == "Go to an allowed phase instead: Denied"
      assert error.fix_code == "Review -> [Denied, Paid]"

      error = illegal_change(review_agent("Piad, Dneied"))
      assert error.fix_hint == "Correct the phase graph first: there is no phase Piad or Dneied"
      assert error.fix_code == "Review -> [Paid]"
    end

    test "names the phase that a handler with a typo is for, and that is all it says" do
      source =
        String.replace(review_agent("Paid"), "on phase(Phase.Review)", "on phase(Phase.Reviw)")

      assert [%Error{code: "E0030", severity: :error} = error] = errors(source)

      assert error.message == "There is no phase 'Reviw', so this handler never runs"
      assert error.fix_hint == "Did you mean 'Review'? That phase has no handler"
      assert error.fix_code == "on phase(Phase.Review)"
      assert error.fix_changes == :code
      assert error.location.line == 9
    end

    test "does not guess when no phase is waiting for a handler" do
      extra = "on phase(Phase.Paidd) -> { transition(Phase.Paid) }\n}"
      source = String.replace(review_agent("Paid"), ~r/}\n\z/, extra)

      assert [%Error{code: "E0030", fix_code: nil} = error] = errors(source)
      assert error.fix_hint == "Delete this handler, or add the phase to 'enum Phase'"
      assert error.fix_changes == :rules
    end

    test "is found in an agent without phases" do
      assert [%Error{code: "E0030", fix_code: nil} = error] =
               errors("agent A { on start() -> { stop() } on phase(Phase.Work) -> { stop() } }")

      assert error.message == "There is no phase 'Work', so this handler never runs"
      assert error.fix_hint == "Delete this handler, or add the phase to 'enum Phase'"
      assert error.fix_changes == :rules
    end
  end

  # ------------------------------------------------------------------
  # E0012: never more than the call needs
  # ------------------------------------------------------------------

  describe "a missing capability (E0012)" do
    defp calling(call),
      do: "module M {\n  fn f(x: String) -> Int {\n    let _r = #{call}\n    1\n  }\n}"

    test "is fixed by declaring exactly the target in the call" do
      for {call, declaration} <- [
            {~S|http.get("https://api.stripe.com/v1/refunds")|,
             ~S|capability http.out("api.stripe.com")|},
            {~S|http.get("https://api.stripe.com/v1/${x}")|,
             ~S|capability http.out("api.stripe.com")|},
            {~S|llm.chat(model: "claude-opus-4-8", system: "s", input: x)|,
             ~S|capability model("claude-opus-4-8")|},
            {~S|topic.publish("order.events", x)|, ~S|capability topic.publish("order.events")|},
            {~S|queue.publish("jobs", x)|, ~S|capability queue.publish("jobs")|},
            {~S|topic.publish("a \"b\" \$c", x)|, ~S|capability topic.publish("a \"b\" \$c")|},
            {~S|tool.call(Billing.Refund, {})|, ~S|capability tool.use(Billing.Refund)|}
          ] do
        source = calling(call)
        error = find(source, "E0012")

        assert error.fix_code == declaration
        assert error.fix_hint =~ declaration
        assert error.edit_kind == :insert_line
        assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
        assert diagnostics(fixed) == [], fixed
      end
    end

    test "is only a template when the call does not show its target" do
      for {call, word, template} <- [
            {"http.get(x)", "host", ~s|capability http.out("host")|},
            {~S|http.get("https://${x}/")|, "host", ~s|capability http.out("host")|},
            {~S|http.get("https://a.example${x}")|, "host", ~s|capability http.out("host")|},
            {~S|http.get("/v1/refunds")|, "host", ~s|capability http.out("host")|},
            {~S|llm.chat(model: x, system: "s", input: x)|, "model",
             ~s|capability model("model")|},
            {"topic.publish(x, x)", "topic", ~s|capability topic.publish("topic")|},
            {"queue.publish(x, x)", "queue", ~s|capability queue.publish("queue")|},
            {"tool.call(x, {})", "tool", "capability tool.use(ToolName)"},
            {"tool.list()", "tool", "capability tool.use(ToolName)"},
            {"store.users.get(x)", "type of its records",
             ~s|capability store.table("users", RecordType)|}
          ] do
        source = calling(call)
        error = find(source, "E0012")

        assert error.fix_code == template
        assert error.fix_hint =~ word, error.fix_hint
        assert error.fix_hint =~ template
        assert error.fix_changes == :rules
        assert error.edit_kind == nil and error.span == nil
        assert Edit.apply_fix(source, error, allow: :rules) == :not_applicable
      end
    end

    test "keeps the short form for a kind that limits no target" do
      for {call, kind} <- [{"uuid.new()", "uuid"}, {~S|memory.get("k")|, "memory.kv"}] do
        source = calling(call)
        error = find(source, "E0012")

        assert error.fix_code == "capability #{kind}"
        assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
        assert diagnostics(fixed) == []
      end
    end
  end

  test "a call to an undeclared tool (E0014) leads with the repair of the code" do
    error =
      find(
        "module M {\n  capability tool.use(A.B)\n  fn f() -> Int { let _r = tool.call(A.C, {}) 1 }\n}",
        "E0014"
      )

    assert error.fix_hint ==
             "Use a declared tool, or, if this one is meant to be allowed, declare it: " <>
               "capability tool.use(A.C)"
  end

  test "an annotation on the wrong type (E0025) is repaired by keeping the limit" do
    error =
      find(
        "module M {\n  type T { amount: String @max(5000) }\n  fn f() -> Int { 1 }\n}",
        "E0025"
      )

    assert error.fix_hint == "Change the field type to Int or Float, or remove @max"
    assert %{fix_code: "Int", fix_changes: :code} = error
  end

  # ------------------------------------------------------------------
  # E0043: the name of the record type of a table can be taken
  # ------------------------------------------------------------------

  describe "a store table for a type that is no record (E0043)" do
    test "a declaration is only proposed for a name that is free" do
      source = fn type ->
        ~s|module M { capability store.table("t", #{type}) enum Stage { New } fn f() -> Int { 1 } }|
      end

      declaration = "type Order { id: Uuid @primary }"
      assert %{fix_code: ^declaration, fix_changes: :code} = find(source.("Order"), "E0043")

      for type <- ["List", "Int", "Stage"] do
        assert %{fix_code: nil} = error = find(source.(type), "E0043")

        assert error.message ==
                 "'#{type}' is not a record type, so store table \"t\" cannot keep it"

        assert error.fix_hint ==
                 "Name a type that the program declares, with one '@primary' field"
      end
    end
  end
end
