defmodule Skein.AgentStateTest do
  @moduledoc """
  The `state` of an agent: its fields have types, and hold what `on start` got.
  """

  use ExUnit.Case, async: true

  alias Skein.Compiler

  defp agent(state, params, work, extra \\ "") do
    """
    agent Refunds {
      state { #{state} }
      enum Phase { Work -> [] }
      on start(#{params}) -> { transition(Phase.Work) }
      on phase(Phase.Work) -> {
        #{work}
        stop()
      }
    #{extra}
    }
    """
  end

  defp errors(source) do
    case Compiler.compile_string(source) do
      {:error, errors} -> Enum.filter(errors, &(&1.severity == :error))
      _compiled -> []
    end
  end

  test "a field that on start fills can be read, and has its type" do
    assert [] =
             errors(
               agent(
                 "ticket_id: String",
                 "ticket_id: String",
                 "emit Seen { id: state.ticket_id }"
               )
             )

    assert [] =
             errors(
               agent(
                 "ticket_id: String",
                 "ticket_id: String",
                 ~s|emit Seen { t: "id ${state.ticket_id}" }|
               )
             )

    assert [%{code: "E0020", message: message}] =
             errors(agent("n: Int", "n: Int", "let _x = String.length(state.n)"))

    assert message =~ "String"
    assert message =~ "Int"
  end

  test "the state as a whole is a value too" do
    assert {:module, module} =
             Compiler.compile_string(
               agent(
                 "count: Int",
                 "count: Int",
                 "let all = state\n emit Seen { n: all.count + 1 }"
               )
             )

    assert {:stop, [%{event: "Seen", n: 8}]} = module.__phase_handler__(:work, %{count: 7}, [])
  end

  test "a field of a record in the state is checked too" do
    source = fn field ->
      """
      module M {
        type Ticket { id: String  amount: Int }
      #{agent("ticket: Ticket", "ticket: Ticket", "emit Seen { x: state.ticket.#{field} }")}
      }
      """
    end

    assert [] = errors(source.("amount"))
    assert [%{code: "E0020", message: message}] = errors(source.("amuont"))
    assert message =~ "Ticket"
  end

  test "a field that does not exist is an error" do
    assert [%{code: "E0020", message: message, fix_hint: hint, fix_code: "ticket_id"}] =
             errors(
               agent("ticket_id: String", "ticket_id: String", "emit Seen { id: state.ticket }")
             )

    assert message =~ "state"
    assert message =~ "'ticket'"
    assert hint =~ "ticket_id"

    assert [%{code: "E0020", fix_hint: hint}] =
             errors(agent("", "x: Int", "emit Seen { x: state.x }"))

    assert hint =~ "state { x: "
  end

  describe "a field that nothing fills" do
    test "can be declared" do
      assert [] = errors(agent("id: String  summary: String", "id: String", ""))
    end

    test "cannot be read" do
      assert [%{code: "E0045", severity: :error} = error] =
               errors(
                 agent("id: String  summary: String", "id: String", "emit S { s: state.summary }")
               )

      assert error.message =~ "'summary'"
      assert error.message =~ "never has a value"
      assert error.fix_hint =~ "on start(id: String, summary: String)"
      assert error.fix_hint =~ "memory"
      assert error.fix_code == "on start(id: String, summary: String)"
      assert error.fix_changes == :code
      assert error.location.line == 6
    end

    test "cannot be read in on start, or in an agent without one" do
      source = """
      agent Refunds {
        state { id: String }
        on start() -> { suspend(state.id) }
      }
      """

      assert [%{code: "E0045", fix_code: "on start(id: String)"}] = errors(source)

      source = """
      agent Refunds {
        state { id: String }
        enum Phase { Work -> [] }
        on phase(Phase.Work) -> { suspend(state.id) }
      }
      """

      assert [%{code: "E0045", fix_code: "on start(id: String)"}] = errors(source)
    end
  end

  test "a field and a parameter of one name must have one type" do
    assert [%{code: "E0020", message: message, fix_hint: hint, location: %{line: 2}}] =
             errors(agent("n: Int", "n: String", ""))

    assert message =~ "'n'"
    assert message =~ "Int"
    assert message =~ "String"
    assert hint =~ "same type"

    assert [%{code: "E0020"}] = errors(agent("n: Option[Int]", "n: Int", ""))
    assert [%{code: "E0020"}] = errors(agent("n: List[Int]", "n: List[String]", ""))
  end

  describe "a name that is only in the state" do
    test "is not a variable of a handler" do
      assert [%{code: "E0010", fix_hint: hint, fix_code: "state.ticket_id"}] =
               errors(
                 agent("ticket_id: String", "ticket_id: String", "emit Seen { id: ticket_id }")
               )

      assert hint =~ "state.ticket_id"
    end

    test "is not a variable of a fn, and nor is the state" do
      hint_for = fn name ->
        extra = "fn helper() -> String { #{name} }"

        assert [%{code: "E0010", fix_hint: hint} | _] =
                 errors(agent("ticket_id: String", "ticket_id: String", "", extra))

        hint
      end

      for name <- ["ticket_id", "state.ticket_id"] do
        assert hint_for.(name) =~
                 "a parameter 'ticket_id: String', and pass state.ticket_id to it",
               name
      end

      assert hint_for.("state") =~ "a parameter for the field that it needs"

      # What the hint says works.
      assert [] =
               errors(
                 agent(
                   "ticket_id: String",
                   "ticket_id: String",
                   "emit Seen { id: helper(state.ticket_id) }",
                   "fn helper(ticket_id: String) -> String { ticket_id }"
                 )
               )
    end
  end

  test "a binding called state is the binding" do
    assert [%{code: "E0020", message: "Type 'Case' has no field 'ticket_id'"}] =
             errors("""
             module M {
               type Case { name: String }
             #{agent("ticket_id: String", "ticket_id: String", ~s|let state = Case { name: "x" }\n emit Seen { id: state.ticket_id }|)}
             }
             """)
  end
end
