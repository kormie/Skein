defmodule Skein.PermissionCheckTest do
  @moduledoc """
  The compile-time permission checks see the whole program.

  Four checks ask where a program calls an effect: the capability check (E0012,
  E0013, E0014), the unused-capability warning (W0002), the purity of `test`
  bodies and providers (E0029) and scenario envelopes (E0028). The first half of
  this file puts an effect in every place an expression can be written and wants
  all four to find it. The second half is about targets: the compiler and the
  runtime must agree on every host, model, topic, queue and tool name that is
  written in the source.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.EffectABI
  alias Skein.Error.Edit
  alias Skein.Runtime.CapabilityStack

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Compiler.check_string(source)
    errors ++ warnings
  end

  defp codes(source), do: source |> diagnostics() |> Enum.map(& &1.code)

  # ------------------------------------------------------------------
  # Where an effect can be written
  # ------------------------------------------------------------------

  # Each one puts an expression, `EXPR`, inside a bigger one.
  @wrappers [
    "(EXPR)!",
    "(EXPR).status",
    "(EXPR)!.body.id",
    "-(EXPR)",
    "!(EXPR)",
    "1 + (EXPR)",
    "(EXPR) == 1",
    "[1, EXPR]",
    "{ a: 1, b: EXPR }",
    "Box { a: EXPR }",
    "twice(EXPR)",
    "twice(n: EXPR)",
    "String.length(EXPR)",
    "(EXPR) |> twice()",
    "1 |> add(EXPR)",
    "match (EXPR) { _ -> 1 }",
    "match 1 { 1 -> 2 _ -> EXPR }",
    "match 1 { _ -> { let x = EXPR x } }"
  ]

  defp wrapped(expression) do
    gen all(wrappers <- list_of(member_of(@wrappers), max_length: 6)) do
      Enum.reduce(wrappers, expression, &String.replace(&1, "EXPR", &2))
    end
  end

  @helpers """
    type Box { a: Int }
    fn twice(n: Int) -> Int { n * 2 }
    fn add(a: Int, b: Int) -> Int { a + b }
  """

  property "an effect inside any expression needs its capability, and uses it" do
    check all(expression <- wrapped("http.get(url)")) do
      body = "#{@helpers} fn f(url: String) -> Int { #{expression} }"

      assert "E0012" in codes("module M { #{body} }"), expression

      declared = codes("module M { capability http.out #{body} }")
      refute "E0012" in declared, expression
      refute "W0002" in declared, expression
    end
  end

  property "an effect inside any expression makes a test body impure" do
    check all(
            effect <- member_of(["http.get(url)", ~s|store.users.get("u1")|]),
            expression <- wrapped(effect)
          ) do
      source = """
      module M {
        capability http.out
        capability store.table("users", User)
        type User { id: String @primary }
        #{@helpers}
        test "t" {
          let url = "https://a.example"
          assert (#{expression})
        }
      }
      """

      assert "E0029" in codes(source), expression
    end
  end

  property "an effect inside any expression of a tool must be in its scenario envelope" do
    check all(
            effect <- member_of(["http.get(url)", "List.map([url], &fetch)", "fetch(url)"]),
            expression <- wrapped(effect)
          ) do
      source = """
      module M {
        capability http.out
        capability tool.use(Shop.Price)
        #{@helpers}
        fn fetch(url: String) -> Result[HttpResponse, HttpError] { http.get(url) }

        tool Shop.Price {
          input { url: String }
          output { price: Int }
          implement {
            let found = #{expression}
            Ok({ price: 1 })
          }
        }

        scenario "s" {
          capability tool.use(Shop.Price) { }
          expect { assert tool.call(Shop.Price, { url: "x" })!.price == 1 }
        }
      }
      """

      assert "E0028" in codes(source), expression
    end
  end

  # Every place outside an ordinary fn body that runs code. `EFFECT` stands for
  # the call.
  @agent_phases """
      enum Phase {
        Work -> []
      }
      on start(url: String) -> { transition(Phase.Work) }
  """

  @places [
    {"an http handler", ~S|capability http.in handler http GET "/" (req) -> { EFFECT }|},
    {"a tool", ~S|tool A.B { input { x: Int } output { y: Int } implement { EFFECT } }|},
    {"the seed values of a scenario", ~S|scenario "s" { given { seed: EFFECT } expect { } }|},
    {"the assertions of a scenario",
     ~S|scenario "s" { expect { assert String.length("a") == EFFECT } }|},
    {"a golden test", ~S|golden "g" from trace "t.json" { assert EFFECT }|},
    {"the key of an idempotent guard",
     ~S|capability http.in handler http GET "/" (req) -> { idempotent(EFFECT) respond.text(200, "") }|},
    {"an agent function",
     "agent A { #{@agent_phases} on phase(Phase.Work) -> { stop() } fn f() -> Int { EFFECT } }"},
    {"an agent start handler",
     "agent A { enum Phase { Work -> [] } on start(u: String) -> { EFFECT transition(Phase.Work) } on phase(Phase.Work) -> { stop() } }"},
    {"an agent phase", "agent A { #{@agent_phases} on phase(Phase.Work) -> { EFFECT stop() } }"},
    {"a field of an emitted event",
     "agent A { #{@agent_phases} on phase(Phase.Work) -> { emit Done { v: EFFECT } stop() } }"},
    {"the reason of a suspend",
     "agent A { #{@agent_phases} on phase(Phase.Work) -> { suspend(EFFECT) } }"}
  ]

  for {place, code} <- @places do
    test "an effect in #{place} needs its capability, and uses it" do
      body = String.replace(unquote(code), "EFFECT", ~s|http.get("https://a.example/")|)

      assert "E0012" in codes("module M { #{body} }")
      assert "E0013" in codes(~s|module M { capability http.out("b.example") #{body} }|)

      declared = codes(~s|module M { capability http.out("a.example") #{body} }|)
      assert Enum.filter(declared, &(&1 in ["E0012", "E0013", "W0002"])) == []
    end
  end

  test "every effect in the registry is recognised, with the capability it needs" do
    for entry <- EffectABI.entries(), entry.capability do
      args = Enum.map_join(entry.params, ", ", fn _ -> "x" end)

      source = "module M { fn f(x: String) -> Int { #{entry.ns}.#{entry.method}(#{args}) } }"

      assert Enum.any?(diagnostics(source), fn error ->
               error.code == "E0012" and error.message =~ "'#{entry.capability}'"
             end),
             "#{entry.ns}.#{entry.method} went unnoticed"
    end

    for %{method: method} <- EffectABI.store_entries() do
      source = "module M { fn f(x: String) -> Int { store.users.#{method}(x) } }"
      assert "E0012" in codes(source), "store.users.#{method} went unnoticed"
    end
  end

  test "an effect in a provider is reported as impure, not as a missing capability" do
    source = """
    module M {
      capability tool.use(A.B)
      tool A.B { input { x: Int } output { y: Int } implement { Ok({ y: 1 }) } }
      scenario "s" {
        capability tool.use(A.B) { capability uuid { implement() -> Uuid { uuid.new() } } }
        expect { assert tool.call(A.B, { x: 1 })!.y == 1 }
      }
    }
    """

    assert codes(source) == ["E0029"]
  end

  test "a tool called from the seed values of a scenario needs an envelope" do
    source = """
    module M {
      capability tool.use(A.B)
      tool A.B { input { x: Int } output { y: Int } implement { Ok({ y: 1 }) } }
      scenario "s" {
        given { seed: tool.call(A.B, { x: 1 })! }
        expect { assert seed.y == 1 }
      }
    }
    """

    assert codes(source) == ["E0028"]
  end

  test "nothing written in an annotation runs, so it needs no capability" do
    source = "module M { type T { id: Uuid @primary @default(uuid.new()) } }"
    refute "E0012" in codes(source)

    declared = "module M { capability uuid type T { id: Uuid @primary @default(uuid.new()) } }"
    assert "W0002" in codes(declared)
  end

  test "an agent's capabilities and its module's add up" do
    source = fn agent_capability, module_capability ->
      """
      module M {
        #{module_capability}
        fn from_module() -> Int { 1 }
        agent A {
          #{agent_capability}
          enum Phase { Work -> [] }
          on start(u: String) -> { transition(Phase.Work) }
          on phase(Phase.Work) -> {
            let a = http.get("https://a.example/")
            let b = http.get("https://b.example/")
            stop()
          }
        }
      }
      """
    end

    a = ~s|capability http.out("a.example")|
    b = ~s|capability http.out("b.example")|

    assert codes(source.(a, b)) == []
    assert codes(source.(a <> "\n" <> b, "")) == []
    assert codes(source.("", a <> "\n" <> b)) == []
    assert [%{code: "E0013", message: message}] = diagnostics(source.(a, ""))
    assert message =~ "b.example"
  end

  # ------------------------------------------------------------------
  # Targets
  # ------------------------------------------------------------------

  describe "a target written in the call (E0013)" do
    test "names the target, what is declared, and both ways out" do
      source = """
      module M {
        capability http.out("api.stripe.com")

        fn f() -> Result[HttpResponse, HttpError] {
          http.get("https://evil.example/x")
        }
      }
      """

      assert [error] = diagnostics(source)
      assert error.code == "E0013"
      assert error.message =~ "'http.get'"
      assert error.message =~ "'evil.example'"
      assert error.message =~ "'api.stripe.com'"
      assert error.location == %{file: "nofile", line: 5, col: 14}
      assert error.fix_hint =~ "Use a declared host"
      assert error.fix_code == ~s|capability http.out("evil.example")|

      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert diagnostics(fixed) == []
    end

    test "a URL without a host says so, because no declaration can help" do
      for url <- ["api.stripe.com/v1/refunds", "/v1/refunds", "", "https:///x"] do
        source =
          ~s|module M { capability http.out("api.stripe.com") fn f() -> Result[HttpResponse, HttpError] { http.get("#{url}") } }|

        assert [error] = diagnostics(source)
        assert error.code == "E0013"
        assert error.message =~ "has no host"
        assert error.fix_hint =~ "https://"
        assert error.fix_code == nil
      end
    end

    test "is found through named arguments and pipes" do
      for call <- [
            ~s|http.post(json: {}, url: "https://b.example/")|,
            ~s|"https://b.example/" \|> http.get()|,
            ~s|llm.chat(system: "s", input: "i", model: "other")|
          ] do
        source =
          ~s|module M { capability http.out("a.example") capability model("anthropic", "one") | <>
            "fn f() -> Int { #{call} } }"

        assert "E0013" in codes(source), call
      end
    end

    test "a target that only the running program knows is left to the runtime" do
      for call <- [
            ~s|http.get(x)|,
            ~s|http.get("${x}/path")|,
            ~s|http.get("https://${x}/path")|,
            ~s|http.get("https://b.example${x}")|,
            ~s|http.get("HTTPS://b.example${x}")|,
            ~s|topic.publish("orders.${x}", 1)|,
            ~s|queue.publish(x, 1)|,
            ~s|llm.embed(x, "text")|
          ] do
        source = """
        module M {
          capability http.out("a.example")
          capability topic.publish("orders")
          capability queue.publish("jobs")
          capability model("voyage", "voyage-3-large")
          fn f(x: String) -> Int { #{call} }
        }
        """

        refute "E0013" in codes(source), call
      end
    end
  end

  # One effect per kind of target: how to declare it, how to call it with the
  # target in the source or in a parameter, and what the compiler says when no
  # declaration covers it.
  @kinds %{
    http: {"http.out", "http.get(TARGET)", "HttpError", "E0013"},
    chat: {"model", ~s|llm.chat(TARGET, "s", "i")|, "LlmError", "E0013"},
    embed: {"model", ~s|llm.embed(TARGET, "i")|, "LlmError", "E0013"},
    topic: {"topic.publish", "topic.publish(TARGET, 1)", "PublishError", "E0013"},
    queue: {"queue.publish", "queue.publish(TARGET, 1)", "PublishError", "E0013"},
    tool: {"tool.use", "tool.call(TARGET, {})", "ToolError", "E0014"}
  }

  setup do
    previous = Skein.Runtime.Llm.get_backend()
    Skein.Runtime.Llm.set_backend(Skein.Runtime.Llm.TestBackend)
    on_exit(fn -> Skein.Runtime.Llm.set_backend(previous) end)
  end

  # A string literal for this text in Skein source.
  defp literal(text),
    do: ~s|"#{String.replace(text, ["\\", "\"", "$"], &("\\" <> &1))}"|

  defp declarations(kind, params_of_each) do
    {capability, _call, _error, _code} = Map.fetch!(@kinds, kind)

    Enum.map_join(params_of_each, "\n", fn
      [] -> "capability #{capability}"
      params -> "capability #{capability}(#{Enum.map_join(params, ", ", &literal/1)})"
    end)
  end

  defp call(kind, target) do
    {_capability, call, _error, _code} = Map.fetch!(@kinds, kind)
    String.replace(call, "TARGET", target)
  end

  defp compiler_allows?(kind, params_of_each, target_source) do
    {_capability, _call, _error, code} = Map.fetch!(@kinds, kind)

    source = """
    module M {
      #{declarations(kind, params_of_each)}
      fn f(x: String) -> Int {
        let _r = #{call(kind, target_source)}
        1
      }
    }
    """

    case codes(source) do
      [] -> true
      [^code] -> false
    end
  end

  # Builds a function that makes the same call with the target as a parameter,
  # which always compiles, so what it returns is the runtime's own answer:
  # "allowed", "denied", or "invalid" for a URL that can never be requested.
  defp runtime_check(kind, params_of_each) do
    {_capability, _call, error, _code} = Map.fetch!(@kinds, kind)
    invalid = if kind == :http, do: ~s|Err(HttpError.InvalidRequest(_)) -> "invalid"|

    {:module, module} =
      Compiler.compile_string("""
      module PermissionCheckRuntime {
        #{declarations(kind, params_of_each)}
        fn answer(target: String) -> String {
          match #{call(kind, "target")} {
            Err(#{error}.Denied(_)) -> "denied"
            #{invalid}
            _ -> "allowed"
          }
        }
      }
      """)

    # What the runtime checks against is what the source declares
    assert Enum.map(module.__capabilities__(), & &1.params) == params_of_each

    # An allowed request gets a canned answer instead of the network, and the
    # scenario has an envelope for every tool.
    answer = fn _request -> {:ok, %{status: 200, body: %{}, headers: %{}}} end

    fn target ->
      envelope = %{providers: %{"http.out" => answer}, nested: %{target => %{tool: target}}}
      CapabilityStack.with_envelope(envelope, fn -> module.answer(target) end)
    end
  end

  @hosts ["a.example", "b.example", "A.example", "localhost", "a.example.b.example"] ++
           ["[::1]", "[2001:db8::1]"]
  # As they are declared: without the brackets that a URL needs
  @declared_hosts Enum.map(@hosts, &String.trim(&1, "[")) |> Enum.map(&String.trim(&1, "]"))
  @names ["orders", "Orders", "orders.new", "", " orders", "a\"b", "a\\b", "${x}", "é"]
  @tools ["Shop.Price", "Shop.Stock", "Bank.Pay"]

  # Mostly the plain case, so that a declared host is reached often.
  defp mostly(usual, others),
    do: frequency([{3, constant(usual)}, {1, member_of(others)}])

  defp url do
    gen all(
          scheme <-
            mostly("https://", ~w(http:// HTTPS:// // ftp:// https:/ https: mailto:) ++ [""]),
          user <- mostly("", ["u@", "u:p@", "a.example@", "a.example/@"]),
          host <- frequency([{5, member_of(@hosts)}, {1, member_of(["", "\\"])}]),
          port <- mostly("", [":443", ":", ":x"]),
          tail <- member_of(["", "/", "/v1", "?q=1", "#f", "/@b.example", "\\@b.example", "\n"])
        ) do
      scheme <> user <> host <> port <> tail
    end
  end

  # The parameters of one to three declarations of a kind, some of them bare.
  defp declared(names, most \\ 3) do
    params = list_of(member_of(names), min_length: 1, max_length: most)
    list_of(frequency([{1, constant([])}, {4, params}]), min_length: 1, max_length: 3)
  end

  # Declared parameters and a target for one kind. The target is drawn from the
  # declared values often enough that both answers come up.
  defp kind_params_and_target do
    gen all(
          kind <- member_of([:http, :http, :http | Map.keys(@kinds)]),
          {params, target} <- params_and_target(kind)
        ) do
      {kind, params, target}
    end
  end

  defp params_and_target(:http) do
    {declared(@declared_hosts), frequency([{5, url()}, {1, string(:printable, max_length: 12)}])}
  end

  # Two tools with one short name cannot be declared together, so each is
  # declared once.
  defp params_and_target(:tool) do
    gen all(
          tools <- uniq_list_of(member_of(@tools), max_length: 2),
          bare <- boolean(),
          target <- member_of(@tools)
        ) do
      {if(bare or tools == [], do: [[] | Enum.map(tools, &[&1])], else: [tools]), target}
    end
  end

  # A model has a provider and a name, and a third parameter is an error.
  defp params_and_target(kind) do
    most = if match?({"model", _, _, _}, @kinds[kind]), do: 2, else: 3
    {declared(@names, most), member_of(@names)}
  end

  property "for a target in the source, the compiler and the runtime give the same answer" do
    check all({kind, params, target} <- kind_params_and_target(), max_runs: 400) do
      compiler_allows? = compiler_allows?(kind, params, literal(target))
      message = "#{kind} #{inspect(target)} with #{inspect(params)} declared"

      case runtime_check(kind, params).(target) do
        "allowed" -> assert compiler_allows?, message
        "denied" -> refute compiler_allows?, message
        # Nothing is sent, so there is no permission for the two to agree on.
        "invalid" -> :ok
      end
    end
  end

  property "a URL with ${...} is rejected only when no value could make it allowed" do
    # Values picked to change the host if anything can.
    values = [
      "",
      "x",
      "/",
      ".b.example",
      "@a.example/",
      "//a.example/",
      "https://a.example/",
      ":"
    ]

    check all(
            params <- declared(@declared_hosts),
            start <- url(),
            rest <- member_of(["", "/x", "@a.example/"]),
            max_runs: 400
          ) do
      source = String.slice(literal(start), 0..-2//1) <> "${x}" <> rest <> "\""
      answer = runtime_check(:http, params)

      if not compiler_allows?(:http, params, source) do
        for value <- values do
          refute answer.(start <> value <> rest) == "allowed",
                 "#{source} with x = #{inspect(value)}"
        end
      end
    end
  end

  test "a URL whose host ends before the first ${...} is checked like a plain one" do
    for rest <- ["/", "/v1/", "?q=", "#", ":8080/"] do
      source = ~s|"https://b.example#{rest}${x}"|
      refute compiler_allows?(:http, [["a.example"]], source)
      assert compiler_allows?(:http, [["b.example"]], source)
      assert compiler_allows?(:http, [[]], source)
    end
  end

  test "upper and lower case are the same in a host, and only there" do
    for {declared, called} <- [{"api.example", "API.Example"}, {"API.Example", "api.example"}] do
      url = "https://#{called}/v1"
      assert compiler_allows?(:http, [[declared]], literal(url))
      assert runtime_check(:http, [[declared]]).(url) == "allowed"
    end

    # Only for the letters A to Z: the Kelvin sign is not a k
    refute compiler_allows?(:http, [["k.example"]], literal("https://\u212A.example/"))

    for kind <- [:chat, :topic, :queue] do
      refute compiler_allows?(kind, [["orders"]], literal("Orders"))
      assert runtime_check(kind, [["orders"]]).("Orders") == "denied"
    end
  end

  property "the E0013 fix declares exactly the target that was refused" do
    check all(
            kind <- member_of([:http, :chat, :embed, :topic, :queue]),
            name <- member_of(@names -- [""])
          ) do
      target = if kind == :http, do: "https://b.example/#{name}", else: name

      source = """
      module M {
        #{declarations(kind, [["something.else"]])}

        fn f() -> Int {
          let _r = #{call(kind, literal(target))}
          1
        }
      }
      """

      assert [%{code: "E0013"} = error] = diagnostics(source)
      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert diagnostics(fixed) == [], fixed
    end
  end

  # ------------------------------------------------------------------
  # Kinds
  # ------------------------------------------------------------------

  describe "an unknown kind of capability (E0044)" do
    defp unknown_kind(kind, params \\ "") do
      diagnostics("""
      module M {
        capability   #{kind}#{params}
        fn f() -> Int { 1 }
      }
      """)
    end

    test "is an error with the closest real kind as the fix" do
      for {written, meant} <- [
            {"htpp.out", "http.out"},
            {"http", "http.out"},
            {"store", "store.table"},
            {"llm", "model"},
            {"model.anthropic", "model"},
            {"uuids", "uuid"},
            {"timer.after", "timer"},
            {"tools.use", "tool.use"},
            {"tool.call", "tool.use"}
          ] do
        assert %{code: "E0044"} = error = List.first(unknown_kind(written)), written
        assert error.message =~ "'#{written}'"
        assert error.message =~ "Did you mean '#{meant}'?"
        assert error.fix_code == meant
      end
    end

    test "with nothing close lists the kinds there are, and offers no edit" do
      assert [%{code: "E0044"} = error] = unknown_kind("filesystem")
      refute error.message =~ "Did you mean"
      assert error.fix_code == nil
      assert error.edit_kind == nil
      for kind <- EffectABI.capability_kinds(), do: assert(error.fix_hint =~ kind)
    end

    test "a kind made after the pattern of http.in gets the right name" do
      for {written, meant} <- [
            {"queue.in", "queue.consume"},
            {"schedule.in", "schedule.trigger"},
            {"topic.in", "topic.consume"}
          ] do
        assert %{code: "E0044"} = error = List.first(unknown_kind(written))
        assert error.message == "Unknown capability '#{written}'. Did you mean '#{meant}'?"
        assert error.fix_hint =~ "Write '#{meant}', or another of: "
        assert error.fix_code == meant
      end
    end

    test "one misspelling is one error, and its fix leaves the scope as narrow as it was" do
      source = """
      module M {
        capability  htpp.out("api.stripe.com")

        fn f() -> Result[HttpResponse, HttpError] {
          http.get("https://api.stripe.com/v1/refunds")
        }
      }
      """

      assert [%{code: "E0044"} = error] = diagnostics(source)
      assert {:ok, fixed} = Edit.apply_fix(source, error, allow: :rules)
      assert fixed =~ ~s|  capability  http.out("api.stripe.com")\n|
      assert diagnostics(fixed) == []
    end

    # A module, an agent and two levels of envelope, each declaring tools.
    @declares_tools """
    module M {
      capability tool.use(Shop.Price)
      capability tool.use(Shop.Stock)

      tool Shop.Stock { input { x: Int } output { n: Int } implement { Ok({ n: 1 }) } }

      tool Shop.Price {
        input { x: Int }
        output { n: Int }
        implement { tool.call(Shop.Stock, { x: 1 }) }
      }

      agent A {
        capability tool.use(Bank.Pay)
        enum Phase { Work -> [] }
        on start(u: String) -> { transition(Phase.Work) }
        on phase(Phase.Work) -> {
          let paid = tool.call(Bank.Pay, {})
          stop()
        }
      }

      scenario "s" {
        capability tool.use(Shop.Price) {
          capability tool.use(Shop.Stock)
        }
        expect { assert tool.call(Shop.Price, { x: 1 })!.n == 1 }
      }
    }
    """

    test "a misspelled `tool.use` is one error too, wherever it is declared" do
      assert diagnostics(@declares_tools) == []
      declarations = String.split(@declares_tools, "tool.use")
      assert length(declarations) == 6

      for written <- ["tol.use", "tools.use", "tool.call"], position <- 1..5 do
        {before, rest} = Enum.split(declarations, position)
        source = Enum.join(before, "tool.use") <> written <> Enum.join(rest, "tool.use")

        assert [%{code: "E0044"} = error] = diagnostics(source), source
        assert Edit.apply_fix(source, error, allow: :rules) == {:ok, @declares_tools}
      end
    end

    # Every clean program in the repository that declares something, with the
    # place of each kind in its text.
    defp declared_kinds do
      root = Path.expand("../../../..", __DIR__)

      for pattern <- [
            "examples/**/*.skein",
            "conformance/dogfood/**/*.skein",
            "apps/skein_compiler/test/skein/conformance/positive/*.skein"
          ],
          path <- Path.wildcard(Path.join(root, pattern)),
          source = File.read!(path),
          [_, {at, length}] <- Regex.scan(~r/^\s*capability\s+([a-z.]+)/m, source, return: :index),
          do: {source, at, length}
    end

    # The slips people make: a letter left out, doubled, or swapped with the next.
    defp misspelled(word) do
      gen all(
            at <- integer(0..(String.length(word) - 2)),
            slip <- member_of([:left_out, :doubled, :swapped])
          ) do
        {before, <<a::binary-size(1), b::binary-size(1), rest::binary>>} =
          String.split_at(word, at)

        case slip do
          :left_out -> before <> b <> rest
          :doubled -> before <> a <> a <> b <> rest
          :swapped -> before <> b <> a <> rest
        end
      end
    end

    property "one misspelled kind in a real program is one error, and its fix restores the program" do
      declared = declared_kinds()

      check all(
              {source, at, length} <- member_of(declared),
              kind = binary_part(source, at, length),
              written <- misspelled(kind),
              written != kind and written =~ ~r/\A[a-z]+(\.[a-z]+)?\z/
            ) do
        <<before::binary-size(at), _::binary-size(length), rest::binary>> = source
        found = diagnostics(before <> written <> rest)

        assert %{fix_code: suggestion} = error = Enum.find(found, &(&1.code == "E0044")), written

        # Some slips are as close to another kind (`http.ut`). What follows from
        # a wrong guess is not what this test is about.
        if suggestion == kind do
          assert Enum.map(found, & &1.code) -- codes(source) == ["E0044"], written
          repaired = Edit.apply_fix(before <> written <> rest, error, allow: :rules)
          assert repaired == {:ok, source}
        end
      end
    end

    test "a misspelled kind does not hide a second mistake in the same declaration" do
      source = """
      module M {
        capability tool.use(A.B)
        capability uuid
        tool A.B { input { x: Int } output { id: Uuid } implement { Ok({ id: uuid.new() }) } }
        scenario "s" {
          capability tool.use(A.B) { capability uuidx { implement() -> Int { 1 } } }
          expect { let _made = tool.call(A.B, { x: 1 })! }
        }
      }
      """

      assert [%{code: "E0044"}, %{code: "E0038"} = contract] = diagnostics(source)
      assert contract.message =~ "Provider for capability 'uuid' must be 'implement() -> Uuid'"
    end

    test "is found in agents and in scenario envelopes, at any depth" do
      agent = """
      agent A {
        capability memry.kv("notes")
        enum Phase { Work -> [] }
        on start(u: String) -> { memory.put("u", u) transition(Phase.Work) }
        on phase(Phase.Work) -> { stop() }
      }
      """

      assert ["E0044"] = codes(agent)
      assert ["E0044"] = codes("module M { #{agent} }")

      assert ["E0044"] =
               codes("""
               module M {
                 capability tool.use(A.B)
                 capability uuid
                 tool A.B { input { x: Int } output { id: Uuid } implement { Ok({ id: uuid.new() }) } }
                 scenario "s" {
                   capability tool.use(A.B) {
                     capability uid {
                       implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-000000000001")! }
                     }
                   }
                   expect { let _made = tool.call(A.B, { x: 1 })! }
                 }
               }
               """)
    end

    test "the kinds the compiler accepts are the ones the spec lists" do
      spec = File.read!(Path.expand("../../../../docs/SKEIN_SPEC.md", __DIR__))
      [_, grammar] = Regex.run(~r/^cap_kind    = (.*?)^cap_params/ms, spec)
      listed = Regex.scan(~r/"([a-z.]+)"/, grammar, capture: :all_but_first) |> List.flatten()

      assert Enum.sort(listed) == EffectABI.capability_kinds()
    end

    test "the editor snippet offers only kinds that exist" do
      path = Path.expand("../../../../editors/vscode/snippets/skein.json", __DIR__)
      %{"Capability" => %{"body" => body}} = path |> File.read!() |> Jason.decode!()
      [_, choices] = Regex.run(~r/\$\{1\|(.*?)\|\}/, body)

      assert String.split(choices, ",") -- EffectABI.capability_kinds() == []
    end
  end
end
