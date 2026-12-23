defmodule Skein.CapabilityTargetTest do
  @moduledoc """
  A capability that is limited to something no call can ever name allows nothing,
  and the program finds out at run time, one refused call at a time. The
  declaration itself is the mistake, so that is where the error is (E0048).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Error.Edit
  alias Skein.Runtime.Capability

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  @tool "tool A.B { input { a: Int } output { y: Int } " <>
          ~s|implement { let _r = http.get("https://api.example.com/v1") Ok({ y: 1 }) } }|

  # Everywhere a capability can be declared. In each place the program calls
  # api.example.com, so a repaired declaration is all it needs.
  @places [
    module: """
    module M {
      CAPABILITY
      fn f() -> Int { let _r = http.get("https://api.example.com/v1") 1 }
    }
    """,
    agent: """
    agent A {
      CAPABILITY
      enum Phase { Work -> [] }
      on start(n: Int) -> { transition(Phase.Work) }
      on phase(Phase.Work) -> { let _r = http.get("https://api.example.com/v1") stop() }
    }
    """,
    nested_agent: """
    module M {
      agent A {
        CAPABILITY
        enum Phase { Work -> [] }
        on start(n: Int) -> { transition(Phase.Work) }
        on phase(Phase.Work) -> { let _r = http.get("https://api.example.com/v1") stop() }
      }
    }
    """,
    envelope: """
    module M {
      capability http.out("api.example.com")
      capability tool.use(A.B)
      #{@tool}
      scenario "s" {
        capability tool.use(A.B) {
          CAPABILITY
        }
        expect { let r = tool.call(A.B, { a: 1 }) assert Result.is_ok(r) }
      }
    }
    """
  ]

  defp in_place(place, capability), do: String.replace(place, "CAPABILITY", capability)

  describe "a host that is more than a host" do
    test "is one error with the host as its fix, wherever it is declared" do
      for {_name, place} <- @places,
          written <- [
            "https://api.example.com",
            "https://api.example.com/",
            "http://user@api.example.com:80/v1?q=1#f",
            "//api.example.com",
            "api.example.com:443",
            "api.example.com/v1",
            "api.example.com/",
            " api.example.com"
          ] do
        source = in_place(place, ~s|capability http.out("#{written}")|)
        assert [error] = diagnostics(source), source

        assert %{code: "E0048", severity: :error, fix_changes: :rules} = error
        assert error.fix_code == ~s|"api.example.com"|
        assert error.message =~ "'#{written}'"
        assert error.fix_hint =~ ~s|"api.example.com"|

        assert Edit.apply_fix(source, error) == {:refused, :rules}
        assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
        assert fixed == in_place(place, ~s|capability http.out("api.example.com")|)
        assert diagnostics(fixed) == []
      end
    end

    test "keeps an IPv6 address, which is written without its brackets" do
      place = @places[:module]
      assert [error | _] = diagnostics(in_place(place, ~s|capability http.out("[::1]:8080")|))
      assert %{code: "E0048", fix_code: ~s|"::1"|} = error

      refute "E0048" in Enum.map(
               diagnostics(in_place(place, ~s|capability http.out("::1")|)),
               & &1.code
             )
    end
  end

  test "a host with no host in it is an error without a fix" do
    for {_name, place} <- @places,
        {written, hint} <- [
          {"*.example.com", "no patterns"},
          {"https://*.example.com", "no patterns"},
          {"*", "no patterns"},
          {".example.com", "like"},
          {"", "like"},
          {" ", "like"},
          {"https://", "like"},
          {"https:/api.example.com", "like"},
          {"api example com", "like"},
          {"b\u00fccher.example", "like"},
          {"a%2eexample", "like"}
        ] do
      source = in_place(place, ~s|capability http.out("#{written}")|)
      assert %{} = error = Enum.find(diagnostics(source), &(&1.code == "E0048")), source
      assert %{fix_code: nil, edit_kind: nil, fix_changes: nil} = error
      assert error.fix_hint =~ hint, "#{written}: #{error.fix_hint}"
    end
  end

  test "every host of a declaration is checked, and good ones are left alone" do
    source =
      in_place(@places[:module], ~s|capability http.out("api.example.com", "https://b.example")|)

    assert [%{code: "E0048", fix_code: ~s|"b.example"|}] = diagnostics(source)

    for host <-
          ~w(localhost 127.0.0.1 a.example a-b.example my_service xn--bcher-kva.example a.example.) do
      source = in_place(@places[:module], ~s|capability http.out("api.example.com", "#{host}")|)
      assert diagnostics(source) == []
    end
  end

  test "a target that is not a fixed text is an error" do
    for {kind, params, word} <- [
          {"http.out", "api.example.com", "host"},
          {"http.out", ~s|"${host}.example.com"|, "host"},
          {"http.out", "443", "host"},
          {"topic.publish", "orders", "topic"},
          {"queue.publish", "jobs", "queue"},
          {"model", "claude", "model"},
          {"model", ~s|"anthropic", claude|, "model"}
        ] do
      assert %{} =
               error =
               "module M {\n  capability #{kind}(#{params})\n  fn f() -> Int { 1 }\n}"
               |> diagnostics()
               |> Enum.find(&(&1.code == "E0048"))

      assert error.message =~ word
      assert error.fix_hint =~ "between quotes"
      assert error.fix_code == nil
    end
  end

  test "other names are not hosts, and may be anything" do
    for declaration <- [
          ~s|topic.publish("https://a.example")|,
          ~s|queue.publish("jobs:new")|,
          ~s|model("openai/gpt:latest")|,
          "topic.publish",
          "http.out",
          ~s|event.log("a/b")|
        ] do
      source = "module M {\n  capability #{declaration}\n  fn f() -> Int { 1 }\n}"
      refute "E0048" in Enum.map(diagnostics(source), & &1.code), declaration
    end
  end

  # What the runtime says about a call to this host, with this declared.
  defp allowed?(declared, host),
    do:
      Capability.check_http("https://#{host}/", [%{kind: "http.out", params: [declared]}]) == :ok

  property "a declared host is accepted exactly when some call can match it" do
    pieces = ~w(https:// http:// // a b.example api.example.com A.Example localhost 10.0.0.1 [::1]
                ::1 : :443 / /v1 ? # @ * . .. - _ % é) ++ [" "]

    check all(text <- map(list_of(member_of(pieces), max_length: 4), &Enum.join/1)) do
      source =
        "module M {\n  capability http.out(\"#{text}\")\n  fn f() -> Int { 1 }\n}"

      case Enum.find(diagnostics(source), &(&1.code == "E0048")) do
        nil ->
          assert allowed?(text, if(text =~ ":", do: "[#{text}]", else: text)), text

        error ->
          refute text =~ ~r/\A\w[\w-]*(\.\w[\w-]*)*\z/, "a plain name is a host"

          if error.fix_code do
            [_, host] = Regex.run(~r/^"(.+)"$/, error.fix_code)
            assert text =~ host
            assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
            refute "E0048" in Enum.map(diagnostics(fixed), & &1.code)
          end
      end
    end
  end
end
