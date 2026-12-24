defmodule Skein.ScenarioNoEffectTest do
  @moduledoc """
  What is written in a scenario counts, or it is an error (E0052). The author of a
  stand-in that is never asked would otherwise read the result of a test that ran
  against something else.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Error.Edit

  defp errors(source) do
    {:ok, %{errors: errors}} = Compiler.check_string(source)
    errors
  end

  # A module with two hosts, two models, the clock and ids, each behind a function,
  # and a tool that calls only the first host and makes an id.
  @module """
  module M {
    capability http.out("a.example")
    capability http.out("b.example")
    capability model("anthropic", "large")
    capability model("anthropic", "small")
    capability uuid
    capability instant
    capability tool.use(Net.A)
    capability tool.use(Net.Outer)
    fn a() -> Int { http.get("https://a.example/")!.status }
    fn b() -> Int { http.get("https://b.example/")!.status }
    fn any(host: String) -> Int { http.get("https://${host}/")!.status }
    fn large() -> String { llm.chat("large", "sys", "hi")! }
    fn width() -> Int { List.length(llm.embed("small", "hi")!) }
    fn id() -> Uuid { uuid.new() }
    fn now() -> Instant { instant.now() }
    tool Net.A { input { x: Int } output { n: Int } implement { let _id = id() Ok({ n: a() }) } }
    tool Net.Outer {
      input { x: Int }
      output { n: Int }
      implement { Ok({ n: tool.call(Net.A, { x: x })!.n }) }
    }
    fn run() -> Int { tool.call(Net.A, { x: 1 })!.n }
    fn outer() -> Int { tool.call(Net.Outer, { x: 1 })!.n }
    scenario "s" { SCENARIO }
  }
  """

  defp scenario(text), do: String.replace(@module, "SCENARIO", text)

  defp host(host),
    do:
      ~s|capability http.out("#{host}") { implement(req: HttpRequest) -> | <>
        "Result[HttpResponse, HttpError] { Ok(HttpResponse { status: 200, body: {}, headers: {} }) } }"

  defp model(model),
    do:
      ~s|capability model("anthropic", "#{model}") { implement(req: LlmRequest) -> | <>
        ~s|Result[LlmResponse, LlmError] { Ok(LlmResponse { text: "x" }) } }|

  @uuid ~s|capability uuid { implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-0000000000aa")! } }|

  # The one error that a scenario gives, which must be E0052.
  defp no_effect(text) do
    source = scenario(text)
    assert [%{code: "E0052"} = error] = errors(source), source
    assert error.fix_hint
    {error, source}
  end

  describe "a scenario in which everything counts is accepted" do
    for {name, text} <- [
          {"a stand-in for the scenario's own call",
           ~s|#HOST(a.example) expect { assert a() == 200 }|},
          {"a stand-in for a call in given",
           ~s|#HOST(a.example) given { n: a() } expect { assert n == 200 }|},
          {"a stand-in for one of several calls",
           ~s|#HOST(a.example) capability http.out("b.example") expect { assert a() == b() }|},
          {"a host in upper case", ~s|#HOST(A.example) expect { assert a() == 200 }|},
          {"a host that the program computes",
           ~s|#HOST(c.example) expect { assert any("c.example") == 200 }|},
          {"a capability without a stand-in, for a call that is made",
           ~s|capability instant expect { let _t = now() assert 1 == 1 }|},
          {"a model without a stand-in, for an embedding",
           ~s|capability model("anthropic", "small") expect { assert width() > 0 }|},
          {"an envelope for a tool that a function calls",
           ~s|capability tool.use(Net.A) { #HOST(a.example) capability uuid } expect { assert run() == 200 }|},
          {"an envelope inside an envelope",
           ~s|capability tool.use(Net.Outer) { capability tool.use(Net.A) { #HOST(a.example) capability uuid } } expect { assert outer() == 200 }|},
          {"anything in the envelope of a tool of another module",
           ~s|capability tool.use(Else.Where) { #HOST(c.example) capability timer } expect { let _r = tool.call(Else.Where, {}) assert 1 == 1 }|},
          {"an envelope for a tool whose name is computed",
           ~s|capability tool.use(Net.A) { #HOST(a.example) capability uuid } given { name: "Net.A" } expect { let _r = tool.call(name, { x: 1 }) assert 1 == 1 }|}
        ] do
      test name do
        text = Regex.replace(~r/#HOST\((.*?)\)/, unquote(text), fn _, host -> host(host) end)

        others = Enum.reject(errors(scenario(text)), &(&1.code == "E0014"))
        assert others == []
      end
    end
  end

  describe "a stand-in that no call asks" do
    test "names who makes no such call" do
      {error, _} = no_effect("#{host("a.example")} expect { assert 1 == 1 }")

      assert error.message ==
               "The stand-in for host 'a.example' has no effect: " <>
                 "the scenario makes no call to host 'a.example'"
    end

    test "for the wrong host is given the right one" do
      {error, source} = no_effect("#{host("aa.example")} expect { assert a() == 200 }")
      assert error.fix_hint =~ "a.example"

      assert {:refused, :rules} = Edit.apply_fix(source, error)
      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert errors(fixed) == []
    end

    test "for the wrong model, in an envelope, is one mistake and one error" do
      wrong = "capability tool.use(Net.A) { #{host("aa.example")} capability uuid }"
      {error, source} = no_effect("#{wrong} expect { assert run() == 200 }")

      assert error.message =~ "tool 'Net.A' makes no call to host 'aa.example'"
      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert errors(fixed) == []
    end

    test "for a kind that is not used at all" do
      {error, _} = no_effect("#{@uuid} expect { assert a() == 400 }")
      assert error.message =~ "the scenario makes no 'uuid' call"
    end

    test "names each host of several" do
      several = String.replace(host("a.example"), ~s|"a.example"|, ~s|"a.example", "c.example"|)
      {error, _} = no_effect("#{several} expect { assert a() == 200 }")
      assert error.message =~ "host 'c.example'"
    end

    test "is told to go into the envelope of the tool that makes the call" do
      {error, _} =
        no_effect(
          "#{host("a.example")} capability tool.use(Net.A) { capability uuid } " <>
            "expect { assert run() == 200 }"
        )

      assert error.message =~ "the scenario makes no call to host 'a.example'"
      assert error.fix_hint =~ "Tool 'Net.A' makes that call"
      assert error.fix_hint =~ "into 'capability tool.use(Net.A) { ... }'"

      # Without it the scenario has no stand-in, so its own call to a host is fine
      no_effect(
        "#{host("a.example")} capability tool.use(Net.A) { capability uuid } " <>
          "expect { assert run() == b() }"
      )
    end

    test "is told to go out of the envelope if the scenario makes the call" do
      envelope =
        ~s|capability tool.use(Net.A) { #{host("a.example")} #{host("b.example")} capability uuid }|

      {error, _} = no_effect("#{envelope} expect { assert run() == b() }")

      assert error.message =~ "tool 'Net.A' makes no call to host 'b.example'"
      assert error.fix_hint =~ "The scenario makes that call itself"
    end

    test "cannot be for an embedding" do
      {error, _} = no_effect("#{model("small")} expect { assert width() > 0 }")
      assert error.message =~ "'llm.embed'"
      assert error.fix_hint =~ "Remove the 'implement' block"
    end
  end

  describe "an envelope for a tool that is not called" do
    test "is an error" do
      {error, _} =
        no_effect("capability tool.use(Net.A) { capability uuid } expect { assert a() == 400 }")

      assert error.message ==
               "The envelope of tool 'Net.A' has no effect: the scenario makes no call to tool 'Net.A'"
    end

    test "with a misspelled name is given the right one" do
      wrong = "capability tool.use(Net.B) { #{host("a.example")} capability uuid }"
      {error, source} = no_effect("#{wrong} expect { assert run() == 200 }")
      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert errors(fixed) == []
    end

    test "is told to go into the envelope of the tool that calls it" do
      inner = "capability tool.use(Net.A) { #{host("a.example")} capability uuid }"

      {error, _} =
        no_effect("#{inner} capability tool.use(Net.Outer) { } expect { assert outer() == 200 }")

      assert error.fix_hint =~ "Tool 'Net.Outer' makes that call"
    end

    test "must name its tool" do
      {error, source} =
        no_effect(
          "capability tool.use { #{host("a.example")} capability uuid } expect { assert run() == 200 }"
        )

      assert error.message =~ "names no tool"
      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert errors(fixed) == []
    end
  end

  test "a capability inside one that is not a tool is an error" do
    {error, _} =
      no_effect(
        "capability uuid { capability instant } expect { let _id = id() let _t = now() assert 1 == 1 }"
      )

    assert error.message == "'capability instant' has no effect inside 'capability uuid'"
    assert error.fix_hint =~ "Only 'capability tool.use(T) { ... }' holds other capabilities"
  end

  describe "two for one call" do
    for {name, first, second} <- [
          {"the same host", ~s|http.out("a.example")|, ~s|http.out("A.example")|},
          {"a host and every host", ~s|http.out("a.example")|, "http.out"},
          {"the same model of two providers", ~s|model("anthropic", "large")|,
           ~s|model("other", "large")|},
          {"no target", "uuid", "uuid"}
        ] do
      test "are refused: #{name}" do
        {error, _} =
          no_effect("""
          capability #{unquote(first)}
          capability #{unquote(second)}
          expect { let _a = a() let _id = id() let _l = large() assert 1 == 1 }
          """)

        assert error.message =~ "has no effect"
        assert error.message =~ "the one on line #{error.location.line - 1} is for the same calls"
      end
    end

    test "are refused for envelopes, also inside one" do
      envelope = "capability tool.use(Net.A) { #{host("a.example")} capability uuid }"
      {error, _} = no_effect("#{envelope} #{envelope} expect { assert run() == 200 }")
      assert error.fix_hint =~ "one envelope"

      {error, _} =
        no_effect(
          "capability tool.use(Net.Outer) { #{envelope} #{envelope} } expect { assert outer() == 200 }"
        )

      assert error.message =~ "tool 'Net.A'"
    end
  end

  property "the hosts that are declared are those that are called" do
    hosts = ["a.example", "b.example", "c.example", "d.example"]

    check all(
            called <- map(list_of(member_of(hosts)), &Enum.uniq/1),
            declared <- map(list_of(member_of(hosts)), &Enum.uniq/1),
            in_tool? <- boolean()
          ) do
      calls = Enum.map_join(called, " ", &~s|let _r = http.get("https://#{&1}/")|)
      declarations = Enum.map_join(declared, " ", &host/1)

      {in_tool, scenario} =
        if in_tool?,
          do:
            {calls,
             "capability tool.use(T) { #{declarations} } expect { let _r = tool.call(T, {}) }"},
          else: {"", "#{declarations} expect { #{calls} assert 1 == 1 }"}

      source = """
      module M {
        #{Enum.map_join(hosts, "\n", &~s|capability http.out("#{&1}")|)}
        capability tool.use(T)
        tool T { input { } output { n: Int } implement { #{in_tool} Ok({ n: 1 }) } }
        scenario "s" { #{scenario} }
      }
      """

      found =
        for error <- errors(source) do
          [_, host] = Regex.run(~r/(?:host '|http.out\(")(.*?)['"]/, error.message)
          {error.code, host}
        end

      expected =
        case {declared -- called, called -- declared} do
          # A scenario without any stand-in gets the defaults of a test
          {[], _} when declared == [] and not in_tool? -> []
          {[], missing} -> Enum.map(missing, &{"E0028", &1})
          # The stand-in for the wrong host is why the right one is missing
          {idle, _} -> Enum.map(idle, &{"E0052", &1})
        end

      assert Enum.sort(found) == Enum.sort(expected)
    end
  end

  describe "a mistake in the program is one error, and not a second one here" do
    for {name, wrong, scenario, code} <- [
          {"the name of a function", {"SCENARIO", "SCENARIO"},
           ~s|#MODEL(large) expect { assert larg() == "x" }|, "E0010"},
          {"the name of an effect", {"llm.chat(", "llm.chatt("},
           ~s|#MODEL(large) expect { assert large() == "x" }|, "E0010"},
          {"a model, with a stand-in for the right one", {~s|chat("large"|, ~s|chat("larg"|},
           ~s|#MODEL(large) expect { assert large() == "x" }|, "E0013"},
          {"a model that another call has right",
           {"SCENARIO",
            ~s|} fn again() -> String { llm.chat("larg", "s", "i")! } scenario "t" { SCENARIO|},
           ~s|#MODEL(large) expect { assert large() == again() }|, "E0013"},
          {"a host in a tool", {~s|"https://a.example/"|, ~s|"https://aa.example/"|},
           ~s|capability tool.use(Net.A) { #HOST(a.example) capability uuid } expect { assert run() == 200 }|,
           "E0013"},
          {"the name of a tool", {"tool.call(Net.A, { x: 1 })", "tool.call(Net.AA, { x: 1 })"},
           ~s|capability tool.use(Net.A) { #HOST(a.example) capability uuid } expect { assert run() == 200 }|,
           "E0014"}
        ] do
      test name do
        {right, wrong} = unquote(wrong)
        text = Regex.replace(~r/#HOST\((.*?)\)/, unquote(scenario), fn _, host -> host(host) end)
        text = Regex.replace(~r/#MODEL\((.*?)\)/, text, fn _, model -> model(model) end)

        source =
          @module
          |> String.replace(right, wrong)
          |> String.replace(~s|scenario "s" { } |, "")
          |> String.replace("SCENARIO", text)

        found = Enum.reject(errors(source), &(&1.code == "E0037"))
        assert Enum.map(found, & &1.code) == [unquote(code)]
      end
    end
  end

  test "a declaration that is wrong in itself is one error" do
    for {wrong, code} <- [
          {~s|capability memory.kv("n") { implement() -> String { "x" } }|, "E0038"},
          {~s|capability tool.use(Net.A) { implement() -> String { "x" } }|, "E0038"},
          {~s|capability http.out("*.example")|, "E0048"},
          {~s|capability banana("x")|, "E0044"}
        ] do
      source = scenario("#{wrong} #{host("a.example")} expect { assert a() == 200 }")
      assert Enum.map(errors(source), & &1.code) == [code]
    end
  end
end
