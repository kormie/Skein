defmodule Skein.AgentStartTest do
  @moduledoc """
  `RefundAgent.start(...)` and `RefundAgent.resume(id, Phase.X)`, as the compiler
  checks them.
  """

  use ExUnit.Case, async: true

  alias Skein.Compiler

  # A module with an agent, in which `body` is the body of a fn.
  defp refunds(body, opts \\ []) do
    """
    module RefundDesk {
      #{Keyword.get(opts, :capability, "capability process.spawn")}
      type Ticket { id: String }
    #{Keyword.get(opts, :extra, "")}
      agent RefundAgent {
        enum Phase {
          Review -> [Refund, Denied]
          Refund -> []
          Denied -> []
        }

        on start(ticket_id: String, amount: Int) -> {
          transition(Phase.Review)
        }
        on phase(Phase.Review) -> { suspend("waiting") }
        on phase(Phase.Refund) -> { stop() }
        on phase(Phase.Denied) -> { stop() }
      }

      agent NoStart {
        enum Phase { Only -> [] }
        on phase(Phase.Only) -> { stop() }
      }

      agent NoPhase { on start() -> { suspend("waiting") } }

      fn go(id: String, n: Int) -> #{Keyword.get(opts, :returns, "Result[String, String]")} {
        #{body}
      }
    }
    """
  end

  defp errors(source) do
    case Compiler.compile_string(source) do
      {:error, errors} -> Enum.filter(errors, &(&1.severity == :error))
      {:module, _mod} -> []
      {:module, _mod, _warnings} -> []
    end
  end

  defp warnings(source) do
    case Compiler.compile_string(source) do
      {:module, _mod} -> []
      {:module, _mod, warnings} -> warnings
    end
  end

  describe "start" do
    test "takes the parameters of on start: by position, by name, and from a pipe" do
      for call <- [
            ~s|RefundAgent.start("t-1", 5)|,
            ~s|RefundAgent.start(ticket_id: "t-1", amount: 5)|,
            ~s|RefundAgent.start(amount: 5, ticket_id: "t-1")|,
            ~s|RefundAgent.start("t-1", amount: 5)|,
            ~s|"t-1" \|> RefundAgent.start(5)|,
            "RefundAgent.start(id, n)"
          ] do
        assert errors(refunds(call)) == [], call
        assert warnings(refunds(call)) == [], call
      end
    end

    test "gives a Result[String, String]" do
      assert [] = errors(refunds("RefundAgent.start(id, n)!", returns: "String"))
      assert [%{code: "E0020"}] = errors(refunds("RefundAgent.start(id, n)", returns: "String"))

      assert [%{code: "E0022"} | _] =
               errors(refunds("RefundAgent.start(id, n)!!", returns: "String"))
    end

    test "the wrong names are an error that lists the right ones" do
      assert [%{code: "E0026", message: message, fix_hint: hint}] =
               errors(refunds(~s|RefundAgent.start(ticket: "t-1", amount: 5)|))

      assert message =~ "'ticket'"
      assert message =~ "RefundAgent.start"
      assert hint =~ "ticket_id, amount"

      assert [%{code: "E0026", message: message} | _] =
               errors(refunds(~s|RefundAgent.start(ticket_id: "t-1")|))

      assert message =~ "'amount'"
    end

    test "the wrong number or type is an error" do
      assert [%{code: "E0020", message: message}] = errors(refunds(~s|RefundAgent.start("t-1")|))
      assert message =~ "RefundAgent.start"
      assert message =~ "expects 2 argument(s), got 1"

      for call <- [
            ~s|RefundAgent.start(5, "t-1")|,
            ~s|RefundAgent.start(amount: "t-1", ticket_id: 5)|
          ] do
        assert [%{code: "E0020", message: message}, %{code: "E0020"}] = errors(refunds(call))
        assert message =~ "'ticket_id' expects String, got Int"
      end
    end

    test "an argument is checked like any other expression" do
      assert [%{code: "E0010"}] = errors(refunds("RefundAgent.start(nobody, 5)"))
    end

    test "needs capability process.spawn" do
      assert [%{code: "E0012", message: message, fix_code: "capability process.spawn"}] =
               errors(refunds("RefundAgent.start(id, n)", capability: ""))

      assert message =~ "RefundAgent"

      assert [] =
               errors(
                 refunds("RefundAgent.start(id, n)",
                   capability: ~s|capability process.spawn("refunds")|
                 )
               )
    end

    test "needs an on start handler" do
      assert [%{code: "E0046", severity: :error, message: message, fix_hint: hint}] =
               errors(refunds("NoStart.start()"))

      assert message =~ "NoStart"
      assert hint =~ "on start"

      # The arguments are not wrong as well.
      assert [%{code: "E0046"}] = errors(refunds(~s|NoStart.start(ticket_id: "t-1", amount: 5)|))
      assert [%{code: "E0046"}] = errors(refunds("NoStart.start(id, n)"))
    end

    test "is not allowed in a test, not even through a fn, but is in a scenario" do
      inside = fn body -> refunds("RefundAgent.start(id, n)", extra: body) end

      assert [%{code: "E0029", message: message}] =
               errors(inside.(~s|test "t" { assert Result.is_ok(RefundAgent.start("t", 1)) }|))

      assert message =~ "RefundAgent.start"

      assert [%{code: "E0029"}] =
               errors(inside.(~s|test "t" { assert Result.is_ok(go("t", 1)) }|))

      assert [] =
               errors(
                 inside.(
                   ~s|scenario "s" { expect { assert Result.is_ok(RefundAgent.start("t", 1)) } }|
                 )
               )
    end

    test "works in a handler, a tool, another agent and the agent itself" do
      source = """
      module RefundDesk {
        capability process.spawn
        capability http.in
        capability tool.use(RefundDesk.Begin)

        tool RefundDesk.Begin {
          input { ticket_id: String }
          output { id: String }
          implement {
            match First.start(ticket_id: ticket_id) {
              Ok(id) -> Ok({ id: id })
              Err(why) -> Err(why)
            }
          }
        }

        handler http POST "/refunds/:id" (req) -> {
          respond.json(202, { id: First.start(ticket_id: req.params.id)! })
        }

        agent First {
          on start(ticket_id: String) -> {
            let _next = Second.start(ticket_id: ticket_id, count: 1)!
            stop()
          }
        }

        agent Second {
          on start(ticket_id: String, count: Int) -> {
            match count {
              n if n < 3 -> {
                let _next = Second.start(ticket_id, count + 1)!
                stop()
              }
              _ -> stop()
            }
          }
        }
      }
      """

      assert errors(source) == []
      assert warnings(source) == []

      assert [%{code: "E0020"}] = errors(String.replace(source, "count + 1", ~s|"x"|))
    end

    test "an agent may hold the capability itself" do
      agent = fn capability ->
        """
        agent Loop {
          #{capability}
          on start(count: Int) -> {
            let _next = Loop.start(count: count + 1)
            stop()
          }
        }
        """
      end

      assert [] = errors(agent.("capability process.spawn"))
      assert [%{code: "E0012"}] = errors(agent.(""))
      assert [] = errors("module M { #{agent.("capability process.spawn")} }")
    end
  end

  describe "resume" do
    test "takes the id and a phase of the agent, by position or by name" do
      for call <- [
            "RefundAgent.resume(id, Phase.Refund)",
            "RefundAgent.resume(phase: Phase.Refund, id: id)",
            "id |> RefundAgent.resume(Phase.Denied)"
          ] do
        assert errors(refunds(call)) == [], call
        assert warnings(refunds(call)) == [], call
      end
    end

    test "gives a Result[String, String]" do
      call = "RefundAgent.resume(id, Phase.Refund)"
      assert [] = errors(refunds(call <> "!", returns: "String"))
      assert [%{code: "E0020"}] = errors(refunds(call, returns: "String"))
    end

    test "a phase that the agent does not have is an error" do
      assert [%{code: "E0030", message: message, fix_code: fix_code}] =
               errors(refunds("RefundAgent.resume(id, Phase.Refnud)"))

      assert message =~ "'Refnud'"
      assert message =~ "RefundAgent"
      assert fix_code == "Phase.Refund"
    end

    test "an agent without phases cannot be resumed" do
      assert [%{code: "E0030", message: message, fix_code: nil}] =
               errors(refunds("NoPhase.resume(id, Phase.Review)"))

      assert message =~ "'NoPhase' cannot be resumed: it has no phases"
    end

    test "the phase is written out" do
      for phase <- ["id", ~s|"Refund"|, "Refund", "Other.Refund"] do
        assert [%{code: "E0020", message: message, fix_code: "Phase.Review"}] =
                 errors(refunds("RefundAgent.resume(id, #{phase})"))

        assert message =~ "phase"
      end
    end

    test "the id is a String, and both are needed" do
      assert [%{code: "E0020"}] = errors(refunds("RefundAgent.resume(n, Phase.Refund)"))
      assert [%{code: "E0020", message: message}] = errors(refunds("RefundAgent.resume(id)"))
      assert message =~ "expects 2 argument(s), got 1"

      assert [%{code: "E0026"}] =
               errors(refunds("RefundAgent.resume(who: id, phase: Phase.Refund)"))
    end

    test "needs capability process.spawn, and is not allowed in a test" do
      assert [%{code: "E0012"}] =
               errors(refunds("RefundAgent.resume(id, Phase.Refund)", capability: ""))

      extra = ~s|test "t" { assert Result.is_ok(RefundAgent.resume("x", Phase.Refund)) }|

      assert [%{code: "E0029"}] =
               errors(refunds("RefundAgent.start(id, n)", extra: extra))
    end
  end

  test "an agent has no other calls" do
    assert [%{code: "E0010", message: message, fix_hint: hint} | _] =
             errors(refunds("RefundAgent.pause(id)"))

    assert message =~ "RefundAgent.pause"
    assert hint =~ "start"
    assert hint =~ "resume"
  end

  test "an agent of another module cannot be started" do
    for call <- ["Elsewhere.start(id)", "Elsewhere.start(ticket_id: id)"] do
      assert [%{code: "E0016", message: message, fix_hint: hint} = error] = errors(refunds(call))
      assert message =~ "No agent 'Elsewhere' is declared in this module"

      # An agent in a file of its own has no module that could have a tool, so a fix that
      # calls one would be a fix that cannot work.
      assert hint =~ "If 'Elsewhere' has a file of its own, put it and this code in one module"
      assert hint =~ "If another module declares it, call a tool of that module"
      assert %{fix_code: nil, fix_changes: nil} = error
    end
  end

  # What the hint says must be possible.
  test "a tool of the module that declares the agent starts it for the others" do
    assert errors("""
           module Watching {
             capability process.spawn

             tool Watching.Start {
               description: "Start a watcher"
               input { place: String }
               output { id: String }
               implement { Ok({ id: Watcher.start(place)! }) }
             }

             agent Watcher {
               enum Phase { Look -> [] }
               on start(place: String) -> { transition(Phase.Look) }
               on phase(Phase.Look) -> { stop() }
             }
           }
           """) == []

    assert errors("""
           module Shop {
             capability tool.use(Watching.Start)
             fn watch() -> Bool { Result.is_ok(tool.call(Watching.Start, { place: "door" })) }
           }
           """) == []
  end

  test "a misspelled agent is one error, which has the right name" do
    for {call, fix_code} <- [
          {"RefundAgnt.start(ticket_id: id, amount: n)", "RefundAgent.start"},
          {"RefundAgnt.start(id, n)", "RefundAgent.start"},
          {"NoPhas.resume(id: id, phase: Phase.Review)", "NoPhase.resume"}
        ] do
      assert [%{code: "E0016", fix_hint: hint, fix_code: ^fix_code, fix_changes: :code}] =
               errors(refunds(call))

      [name, _] = String.split(fix_code, ".")
      assert hint == "Did you mean '#{name}'?"
    end
  end
end
