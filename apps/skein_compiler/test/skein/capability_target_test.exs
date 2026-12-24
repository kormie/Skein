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
      for address <- ["::1", "2001:db8::1", "fe80::1", "::ffff:10.0.0.1", "2001:DB8:0:0:0:0:0:1"] do
        place =
          String.replace(
            @places[:module],
            "api.example.com",
            "[#{String.downcase(address)}]:8080"
          )

        right = in_place(place, ~s|capability http.out("#{address}")|)
        assert diagnostics(right) == [], right

        assert {:module, module} = Skein.Compiler.compile_string(right)
        assert [%{kind: "http.out", params: [^address]}] = module.__capabilities__()

        for written <- ["[#{address}]", "http://[#{address}]:8080/v1", " #{address}"] do
          source = in_place(place, ~s|capability http.out("#{written}")|)
          assert [%{code: "E0048"} = error] = diagnostics(source), source
          assert Edit.apply_fix(source, error, allow: :rules) == {:ok, right}
        end
      end
    end

    test "is not half an IPv6 address" do
      for written <- ["2001:db8::1/64", "https://2001:db8::1/", "2001:db8:::1", "fe80::1%eth0"] do
        source = in_place(@places[:module], ~s|capability http.out("#{written}")|)
        assert [%{code: "E0048", fix_code: nil}] = diagnostics(source), written
      end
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
          {"b\u00fccher.example", "xn--"},
          {"a%2eexample", "like"}
        ] do
      source = in_place(place, ~s|capability http.out("#{written}")|)
      # Only this error: what the capability should allow is not known, so nothing
      # offers to add another one for the call
      assert [%{code: "E0048"} = error] = diagnostics(source), source
      assert %{fix_code: nil, edit_kind: nil, fix_changes: :rules} = error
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
    get = ~s|http.get("https://api.example.com/")|

    for {kind, params, word, call} <- [
          {"http.out", "api.example.com", "host", get},
          {"http.out", ~s|"${host}.example.com"|, "host", get},
          {"http.out", "443", "host", get},
          {"http.out", ~s|"b.example", api|, "host", get},
          {"topic.publish", "orders", "topic", ~s|topic.publish("orders", { a: 1 })|},
          {"queue.publish", "jobs", "queue", ~s|queue.publish("jobs", { a: 1 })|},
          {"model", "claude", "model", ~s|llm.chat("claude", "a", "b")|},
          {"model", ~s|"anthropic", claude|, "model", ~s|llm.chat("claude", "a", "b")|}
        ] do
      source =
        "module M {\n  capability #{kind}(#{params})\n  fn f() -> Int { let _r = #{call} 1 }\n}"

      assert [%{code: "E0048"} = error] = diagnostics(source), source
      assert error.message =~ word
      assert error.fix_hint =~ "between quotes"
      assert error.fix_code == nil
    end
  end

  # `memory.kv("cache-${id}")` was read as a namespace without a name, and then every call
  # was refused when the program ran.
  test "every other parameter is a fixed text too" do
    # `uuid` and `instant` take no parameter at all
    for kind <- Skein.EffectABI.capability_kinds() -- ~w(store.table tool.use uuid instant),
        parameter <- [~s|"a-${id}"|, "users", "users.main", "5"],
        kind not in ~w(http.out topic.publish queue.publish model) do
      for source <- [
            "module M { capability #{kind}(#{parameter}) }",
            "module M { agent A { capability #{kind}(#{parameter}) on start() -> { stop() } } }"
          ] do
        assert [error] = Enum.filter(diagnostics(source), &(&1.severity == :error)), source
        assert %{code: "E0048", fix_code: nil} = error

        assert error.message ==
                 "A parameter of capability '#{kind}' has to be a fixed text"

        assert error.fix_hint ==
                 "Write the text between quotes, without '${...}', or leave the parameter out"
      end
    end

    # Every call to a namespace without a name would be refused, so that is an error. An
    # empty label or note does no harm.
    assert [%{code: "E0048", message: message}] =
             diagnostics(
               ~s|module M { capability memory.kv("") fn f() -> Int { memory.put("a", 1)! } }|
             )

    assert message ==
             "A parameter of capability 'memory.kv' has to be a fixed text that is not empty"

    assert diagnostics(
             ~s|module M { capability event.log("") fn f() -> String { event.log("a", 1)! } }|
           ) == []

    # The provider of a model is a note, and the model is what is checked
    source =
      ~S|module M { capability model("${p}", "large") fn f() -> String { llm.chat("large", "a", "b")! } }|

    assert [%{code: "E0048", message: "A parameter of capability 'model'" <> _}] =
             diagnostics(source)
  end

  test "the parameter of tool.use is the name of a tool" do
    for parameter <- [~s|"Shop.${name}"|, "price", "5", ~s|""|] do
      source = """
      module M {
        capability tool.use(#{parameter})
        fn f() -> Int { let _ = tool.call(Shop.Price, { a: 1 }) 1 }
      }
      """

      assert [%{code: "E0048", fix_code: nil} = error] = diagnostics(source), source

      assert error.message ==
               "The parameter of capability 'tool.use' has to be the name of a tool"

      assert error.fix_hint ==
               "Write the name as it is, without quotes: capability tool.use(Shop.Price)"
    end
  end

  describe "a parameter that nothing would use" do
    # The most parameters of each kind. Any number is fine where each is one more target
    # or a note for the reader.
    @most %{
      "uuid" => 0,
      "instant" => 0,
      "memory.kv" => 1,
      "event.log" => 1,
      "process.spawn" => 1,
      "timer" => 1,
      "model" => 2,
      "store.table" => 2,
      "http.out" => :any,
      "topic.publish" => :any,
      "queue.publish" => :any,
      "tool.use" => :any,
      "http.in" => :any,
      "topic.consume" => :any,
      "queue.consume" => :any,
      "schedule.trigger" => :any
    }

    defp parameters("store.table", count), do: Enum.take([~s|"t"|, "T", "T", ~s|"u"|], count)
    defp parameters("tool.use", count), do: Enum.take(~w(A.B C.D E.F G.H), count)

    defp parameters(_kind, count),
      do: Enum.take([~s|"a.example"|, ~s|"b"|, ~s|"c"|, ~s|"d"|], count)

    test "is an error at the first one, in every capability and every place" do
      assert @most |> Map.keys() |> Enum.sort() == Skein.EffectABI.capability_kinds()

      for {kind, most} <- @most,
          count <- 0..4,
          kind != "store.table" or count >= 2,
          {place, before, rest} <- [
            {:module, "module M { type T { id: Int @primary } ", "}"},
            {:agent, "module M { type T { id: Int @primary } agent A { ",
             " on start() -> { stop() } } }"},
            {:envelope,
             "module M { type T { id: Int @primary } capability tool.use(A.B) " <>
               "scenario \"s\" { capability tool.use(A.B) { ", "} expect { assert true } } }"}
          ] do
        declaration = "capability #{kind}(#{kind |> parameters(count) |> Enum.join(", ")})"
        source = before <> declaration <> rest
        found = Enum.filter(diagnostics(source), &(&1.code == "E0048"))

        if most == :any or count <= most do
          assert found == [], "#{place}: #{source}"
        else
          assert [error] = found, "#{place}: #{source}"
          assert error.message =~ "Capability '#{kind}' takes "
          assert error.message =~ ", got #{count}"

          extra = kind |> parameters(count) |> Enum.at(most)
          assert source |> String.slice((error.location.col - 1)..-1//1) =~ ~r/^#{extra}/
        end
      end
    end

    test "is the only error, whatever is wrong with it" do
      for declaration <- [
            ~s|memory.kv("a", "b")|,
            ~S|memory.kv("a", "b-${id}", c)|,
            ~s|store.table("t", T, U)|,
            ~s|model("anthropic", "large", 5)|,
            ~s|uuid(x, y)|
          ] do
        source = """
        module M {
          type T { id: Int @primary }
          capability #{declaration}
          fn f() -> Int { 1 }
        }
        """

        assert [%{code: "E0048"}] = Enum.filter(diagnostics(source), &(&1.severity == :error)),
               declaration
      end
    end

    test "says what to write instead" do
      hint = fn declaration ->
        [error] =
          "module M { type T { id: Int @primary } capability #{declaration} }"
          |> diagnostics()
          |> Enum.filter(&(&1.severity == :error))

        error.fix_hint
      end

      assert hint.(~s|memory.kv("a", "b")|) ==
               "All calls of a module or an agent use one label, so keep the one that they should " <>
                 "use. An agent in the module can declare another one for itself"

      assert hint.(~s|model("anthropic", "small", "large")|) ==
               "Write one declaration for each model: the provider, then the model"

      assert hint.(~s|store.table("t", T, "u", T)|) ==
               "Write one declaration for each table: its name, then the type of its records"
    end

    test "is taken out of 'uuid' and 'instant' by the fix" do
      for {kind, call} <- [{"uuid", "uuid.new()"}, {"instant", "instant.now()"}] do
        source = """
        module M {
          capability #{kind}("a", "b") -- the reason
          fn f() -> Int { let _x = #{call} 1 }
        }
        """

        assert [%{code: "E0048", fix_code: "capability " <> ^kind} = error] = diagnostics(source)
        assert error.message == "Capability '#{kind}' takes no parameter, got 2"
        assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
        assert fixed == String.replace(source, ~s|("a", "b")|, "")
        assert diagnostics(fixed) == []
      end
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
                ::1 2001:db8::1 [2001:db8::1] : :443 / /v1 ? # @ * . .. - _ % é) ++ [" "]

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
