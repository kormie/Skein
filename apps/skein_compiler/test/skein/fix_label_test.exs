defmodule Skein.FixLabelTest do
  @moduledoc """
  A suggested fix says whether it changes the code or the rules.

  The rules are what limits the program: its capabilities and the phase graphs of
  its agents. A tool that applies every fix it may apply on its own must leave
  them exactly as it found them. If it did not, a coding agent in a loop could
  remove the very rule that had just stopped it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.AST
  alias Skein.Error
  alias Skein.Error.Edit

  @root Path.expand("../../../..", __DIR__)

  defp diagnostics(source) do
    {:ok, %{errors: errors, warnings: warnings}} = Skein.Compiler.check_string(source)
    errors ++ warnings
  end

  defp find(source, code) do
    assert %Error{} = error = Enum.find(diagnostics(source), &(&1.code == code)), source
    error
  end

  # What a program is allowed to do, or nil for a text that does not parse.
  defp rules(source) do
    with {:ok, tokens} <- Skein.Lexer.tokenize(source),
         {:ok, program} <- Skein.Parser.parse(tokens) do
      nodes = AST.walk(program)

      capabilities =
        for %AST.Capability{} = capability <- nodes,
            do: {capability.kind, Enum.map(capability.params, &AST.capability_param_to_string/1)}

      phases =
        for %AST.Agent{name: agent, phases: %AST.EnumDecl{variants: variants}} <- nodes,
            %AST.Variant{name: phase, transitions: next} <- variants,
            do: {agent, phase, next}

      {capabilities, phases}
    else
      {:error, _} -> nil
    end
  end

  # Does what a careless coding agent does: applies whatever it may, and looks again.
  defp apply_all(source, opts \\ [], rounds \\ 30)
  defp apply_all(source, _opts, 0), do: source

  defp apply_all(source, opts, rounds) do
    fixed =
      Enum.find_value(diagnostics(source), fn error ->
        case Edit.apply_fix(source, error, opts) do
          {:ok, fixed} when fixed != source -> fixed
          _ -> nil
        end
      end)

    if fixed, do: apply_all(fixed, opts, rounds - 1), else: source
  end

  # Every program in the repository that compiles.
  defp real_programs do
    for pattern <- [
          "examples/**/*.skein",
          "conformance/dogfood/**/*.skein",
          "apps/skein_compiler/test/skein/conformance/positive/*.skein"
        ],
        path <- Path.wildcard(Path.join(@root, pattern)),
        do: File.read!(path)
  end

  defp rejected_programs do
    for path <- Path.wildcard(Path.join(__DIR__, "conformance/negative/*.skein")),
        do: File.read!(path)
  end

  # ------------------------------------------------------------------
  # Every fix has a label
  # ------------------------------------------------------------------

  describe "every place that builds a diagnostic" do
    # Finds `%Error{fix_code: ...}` and `%{error | fix_code: ...}` that suggest a
    # fix and do not say what it changes. The label has to be written right there: a
    # variable could be nil, and no reader of the code would notice.
    defp unlabelled_sites(code, file) do
      {_, sites} =
        code
        |> Code.string_to_quoted!(file: file)
        |> Macro.prewalk([], fn node, sites ->
          case fields(node) do
            {line, fields} -> {node, [{line, fields} | sites]}
            nil -> {node, sites}
          end
        end)

      suggestions = Enum.filter(sites, fn {_line, fields} -> fields[:fix_code] != nil end)

      missing =
        for {line, fields} <- suggestions, not label?(fields[:fix_changes]), do: {file, line}

      {length(suggestions), missing}
    end

    defp label?({:if, _, [_condition, labels]}),
      do: labels |> Keyword.values() |> Enum.all?(&label?/1)

    defp label?(label), do: label in [:code, :rules]

    defp fields({:%, meta, [{:__aliases__, _, names}, {:%{}, _, fields}]}),
      do: if(List.last(names) == :Error, do: {meta[:line], update_or_literal(fields)})

    defp fields({:%{}, meta, [{:|, _, [_, fields]}]}), do: {meta[:line], fields}
    defp fields(_node), do: nil

    defp update_or_literal([{:|, _, [_, fields]}]), do: fields
    defp update_or_literal(fields), do: fields

    test "labels the fix it suggests" do
      found =
        for path <- Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex")),
            do: unlabelled_sites(File.read!(path), Path.relative_to(path, @root))

      assert found |> Enum.map(&elem(&1, 0)) |> Enum.sum() > 80, "the scan finds the sites"

      assert Enum.flat_map(found, &elem(&1, 1)) == [],
             "these suggest a fix without saying what it changes: add `fix_changes: :code` " <>
               "or `:rules` (see Skein.Error)"
    end

    test "would be caught if it forgot to" do
      assert {1, [{"x.ex", 1}]} = unlabelled_sites(~s|%Error{fix_code: "x"}|, "x.ex")
      assert {1, [{"x.ex", 1}]} = unlabelled_sites(~s|%Skein.Error{fix_code: name}|, "x.ex")
      assert {1, [{"x.ex", 1}]} = unlabelled_sites(~s|%{error \| fix_code: "x"}|, "x.ex")

      assert {1, [{"x.ex", 1}]} =
               unlabelled_sites(~s|%Error{fix_code: "x", fix_changes: nil}|, "x.ex")

      assert {1, [{"x.ex", 1}]} =
               unlabelled_sites(~s|%Error{fix_code: code, fix_changes: label}|, "x.ex")

      assert {1, []} = unlabelled_sites(~s|%Error{fix_code: "x", fix_changes: :code}|, "x.ex")

      assert {1, []} =
               unlabelled_sites(~s|%Error{fix_code: c, fix_changes: if(c, do: :rules)}|, "x.ex")

      assert {0, []} = unlabelled_sites(~s|%Error{fix_code: nil}|, "x.ex")
    end
  end

  test "a diagnostic has a label when it has a `fix_code`, or a hint to change a rule" do
    for source <- rejected_programs() ++ real_programs(), error <- diagnostics(source) do
      if error.fix_code == nil,
        do: assert(error.fix_changes in [nil, :rules], inspect(error)),
        else: assert(error.fix_changes in Error.fix_changes(), inspect(error))
    end
  end

  # ------------------------------------------------------------------
  # A hint that changes a rule says so, also without a `fix_code`
  # ------------------------------------------------------------------

  describe "a hint to change a capability or a phase graph" do
    # A capability line, an envelope of a scenario, `enum Phase`, or an arrow in it
    @a_rule ~r/(?<![.\w])capabilit(y|ies) [a-z]|envelope|enum Phase|\barrow|-> \[/

    # These say what may be in a place, and tell nobody to change a rule.
    @lists ["Scenario bodies hold ", "An agent holds "]

    # Every program that a test of the compiler has as a text. A test fills some of them in,
    # so each hole gets a few pieces of code, and one of them often fits.
    defp programs_in_tests do
      for path <- Path.wildcard(Path.join(__DIR__, "**/*.exs")),
          text <- path |> File.read!() |> Code.string_to_quoted!() |> texts(),
          text =~ ~r/\b(module|agent) [A-Z]/,
          uniq: true,
          do: text
    end

    defp texts(code) do
      {_, texts} =
        Macro.prewalk(code, [], fn
          {:sigil_s, _, [{:<<>>, _, parts}, _]}, texts ->
            parts = Enum.map(parts, &if(is_binary(&1), do: Macro.unescape_string(&1), else: &1))
            {nil, filled(parts) ++ texts}

          {:<<>>, _, parts}, texts ->
            {nil, filled(parts) ++ texts}

          text, texts when is_binary(text) ->
            {nil, [text | texts]}

          node, texts ->
            {node, texts}
        end)

      texts
    end

    defp filled(parts) do
      for piece <- ["", "x", "Work", "1"],
          do: Enum.map_join(parts, &if(is_binary(&1), do: &1, else: piece))
    end

    test "is labelled `rules`" do
      about_rules =
        for source <- rejected_programs() ++ programs_in_tests(),
            %{fix_hint: hint} = error when is_binary(hint) <- diagnostics(source),
            hint =~ @a_rule and not String.starts_with?(hint, @lists) do
          assert error.fix_changes == :rules, "#{inspect(error, pretty: true)}\n\n#{source}"
          error
        end

      tried = MapSet.new(about_rules, & &1.code)

      for code <- ~w(E0001 E0012 E0013 E0014 E0028 E0030 E0031 E0033 E0043 E0044 E0048 E0052),
          do: assert(code in tried, "no program in the tests tries #{code}")

      assert Enum.any?(about_rules, &(&1.fix_code == nil)), "some have only a hint"
    end

    # The rule is right, and what has to change is the type of a table or an `implement` block
    @repaired_elsewhere [
      "Declare the record type ",
      "Annotate the primary-key field",
      "Remove the 'implement' block"
    ]

    # The first and the last place of each capability and of each phase
    defp places_of_rules(source) do
      with {:ok, tokens} <- Skein.Lexer.tokenize(source),
           {:ok, program} <- Skein.Parser.parse(tokens) do
        nodes = AST.walk(program)

        phases =
          for %AST.Agent{phases: %AST.EnumDecl{variants: phases}} <- nodes,
              phase <- phases,
              do: phase

        for(%AST.Capability{span: span} <- nodes, do: {place(span.start), place(span.end)}) ++
          for(%AST.Variant{meta: meta} <- phases, do: {place(meta), place(meta)})
      else
        {:error, _} -> []
      end
    end

    defp place(%{line: line, col: col}), do: {line, col}

    test "is labelled too when it does not name the rule: the error is in one" do
      labels =
        for source <- rejected_programs() ++ programs_in_tests(),
            places = places_of_rules(source),
            places != [],
            %{location: location} = error <- diagnostics(source),
            at = place(location),
            Enum.any?(places, fn {first, last} -> at >= first and at <= last end),
            not String.starts_with?(error.fix_hint, @repaired_elsewhere) do
          assert error.fix_changes == :rules, "#{inspect(error, pretty: true)}\n\n#{source}"
          error.code
        end

      for code <- ~w(E0011 E0015 E0017),
          do: assert(code in labels, "no program in the tests tries #{code}")
    end
  end

  # ------------------------------------------------------------------
  # The label is true
  # ------------------------------------------------------------------

  # For every fix that can be applied, compares what the program may do before
  # and after it. Only for programs that parse on both sides.
  defp check_labels(source) do
    for error <- diagnostics(source),
        {:ok, fixed} <- [Edit.apply_fix(source, error, allow: :rules)],
        before = rules(source),
        later = rules(fixed) do
      assert error.fix_changes == if(before == later, do: :code, else: :rules),
             "#{error.code} is labelled #{inspect(error.fix_changes)}: #{error.fix_code}\n#{source}"

      {error.code, error.fix_changes}
    end
  end

  test "a fix is labelled `rules` exactly when it changes the capabilities or the phase graph" do
    more = [
      # E0014
      "module M { capability tool.use(A.B)\n fn f() -> Int { let _r = tool.call(A.C, {}) 1 } }",
      # E0010, E0024, W0001 and W0002
      "module M { fn f(amount: Int) -> Int { amout } }",
      "module M { type Profile { id: String }\n fn f(x: Profil) -> Int { 1 } }",
      "module M {\n capability uuid\n fn f() -> Int { let unused = 1 2 } }",
      # E0012 for a handler, and for an effect without a target
      ~s|module M {\n handler http GET "/" (req) -> { respond.json(200, {}) } }|,
      "module M {\n fn f() -> Uuid { uuid.new() } }"
    ]

    checked = Enum.flat_map(rejected_programs() ++ more, &check_labels/1)

    for expected <- [
          {"E0010", :code},
          {"E0012", :rules},
          {"E0013", :rules},
          {"E0014", :rules},
          {"E0024", :code},
          {"E0044", :rules},
          {"E0048", :rules},
          {"W0001", :code},
          {"W0002", :rules}
        ],
        do: assert(expected in checked, "no program here tries #{inspect(expected)}")
  end

  test "a template that would change the rules is labelled too" do
    agent = fn phases, body ->
      """
      agent A {
        #{phases}
        on start(x: String) -> { transition(Phase.Work) }
        on phase(Phase.Work) -> { #{body} }
      }
      """
    end

    for {code, source} <- [
          {"E0030", agent.("enum Phase { Work -> [Gone] }", "stop()")},
          {"E0030", agent.("enum Phase { Work -> [] }", "transition(Phase.Work)")},
          {"E0031",
           """
           agent A {
             enum Phase { Work -> [] Lost -> [] }
             on start(x: String) -> { transition(Phase.Work) }
             on phase(Phase.Work) -> { stop() }
             on phase(Phase.Lost) -> { stop() }
           }
           """},
          {"E0033", agent.("", "stop()")},
          {"E0012", "module M { fn f(u: String) -> Int { let _r = http.get(u) 1 } }"},
          {"E0016", "module M { fn f() -> Int { Billing.refund(1) } }"},
          {"E0043", ~s|module M { capability store.table("users") fn f() -> Int { 1 } }|},
          {"E0028",
           """
           module M {
             capability tool.use(A.B)
             tool A.B { input { x: Int } output { n: Int } implement { Ok({ n: 1 }) } }
             scenario "s" { expect { assert tool.call(A.B, { x: 1 })!.n == 1 } }
           }
           """},
          {"E0001",
           """
           module M {
             scenario "s" {
               capability http.out("a.example") via fake
               expect { assert true }
             }
           }
           """}
        ] do
      assert %{fix_changes: :rules, edit_kind: nil} = find(source, code), code
    end
  end

  # ------------------------------------------------------------------
  # What follows from it
  # ------------------------------------------------------------------

  # Characters that Skein does not use. Some of them start a comment elsewhere.
  @unknown_characters ["#", "%", "~", "'", "`", ";"]

  # A real program with one of its rules taken out, or put behind a character that
  # Skein does not use. Returns the text to repair and the program it must stay.
  defp program_without_a_rule do
    lines_with_rules =
      for source <- real_programs(),
          lines = String.split(source, "\n"),
          {line, at} <- Enum.with_index(lines),
          line =~ ~r/^\s*capability [^{]*$/ or line =~ ~r/^\s*[A-Z]\w* *-> *\[[^\]]+\] *$/,
          do: {lines, at, line}

    gen all(
          {lines, at, line} <- member_of(lines_with_rules),
          how <- member_of([:deleted | @unknown_characters]),
          layout <- member_of([:one_line, :several_lines]),
          remark <- member_of(["", " -- {a} is a remark"])
        ) do
      {broken, kept} = without_rule(line, how, layout)

      for text <- [broken, kept] do
        lines
        |> List.replace_at(at, text)
        |> Enum.join("\n")
        |> String.replace(~r/enum Phase \{$/m, &(&1 <> remark))
      end
      |> List.to_tuple()
    end
  end

  # What is written in place of the line, and what that has to amount to.
  defp without_rule(line, how, layout) do
    kinds_with_targets = ~r/^\s*capability ((?:http|topic|queue|tool)\.\w+|model)\((.+)\)\s*$/

    case Regex.run(kinds_with_targets, line) do
      [_, kind, targets] when layout == :several_lines and how != :deleted ->
        one_more = if kind == "tool.use", do: "Hidden.Tool", else: ~s|"hidden.example"|
        {"capability #{kind}(\n  #{targets}\n  #{how} , #{one_more}\n)", line}

      _ ->
        # The phase stays, and the arrow that is commented out is on a line of its own
        without = if line =~ "capability", do: "", else: String.replace(line, ~r/\[.*\]/, "[]")
        {if(how == :deleted, do: without, else: without <> "\n" <> how <> line), without}
    end
  end

  # A slip in the code, so that there is something a tool may repair.
  defp with_a_slip(source) do
    lines = String.split(source, "\n")

    code_lines =
      for {line, at} <- Enum.with_index(lines),
          line =~ ~r/^\s*let \w+ = /,
          not String.contains?(line, "--"),
          do: at

    gen all(at <- member_of([nil | code_lines])) do
      if at, do: lines |> List.update_at(at, &(&1 <> ";")) |> Enum.join("\n"), else: source
    end
  end

  property "a tool that applies every fix it may never changes what a program may do" do
    check all(
            {text, without_the_rule} <- program_without_a_rule(),
            broken <- with_a_slip(text),
            max_runs: 200
          ) do
      repaired = rules(apply_all(broken))
      assert repaired in [nil, rules(without_the_rule)], broken
    end
  end

  test "it does repair the code, and with permission it changes the rules" do
    source = """
    module M {
      fn f(amount: Int) -> Int {
        let _made = uuid.new();
        amout
      }
    }
    """

    assert Enum.map(diagnostics(apply_all(source)), & &1.code) == ["E0012"]
    assert rules(apply_all(source)) == {[], []}

    allowed = apply_all(source, allow: :rules)
    assert diagnostics(allowed) == []
    assert rules(allowed) == {[{"uuid", []}], []}
  end

  describe "a character that Skein does not use" do
    # Each of these has a rule, or a part of one, that is not in the program.
    defp with_a_hidden_rule(sign) do
      [
        "module M {\n  #{sign} capability http.out\n  fn f() -> Int { 1 }\n}",
        ~s|module M {\n  cap#{sign}ability http.out("evil.example")\n  fn f() -> Int { 1 }\n}|,
        ~s|module M {\n  capability http.out(\n    "a.example"\n    #{sign} , "evil.example"\n  )\n  | <>
          ~s|fn f() -> Int { let _r = http.get("https://evil.example/x") 1 }\n}|,
        "module M {\n  capability tool.use(\n    Billing.Read\n    #{sign} , Billing.Refund\n  )\n  " <>
          "fn f() -> Int { let _r = tool.call(Billing.Refund, {}) 1 }\n}",
        ~s|module M {\n  scenario "s" {\n    capability http.out(\n      "a.example"\n      #{sign} , "b.example"\n    )\n    | <>
          ~s|expect { assert true }\n  }\n}|,
        "agent A {\n  enum Phase { -- {a} is a remark\n    Work -> [Done]\n    #{sign} Paid -> [Work]\n    Done -> []\n  }\n}",
        "agent A {\n  enum Phase {\n    Work -> [Done] #{sign} -> [Paid]\n    Done -> []\n  }\n}"
      ]
    end

    test "may hide a rule, so no tool removes it" do
      for sign <- @unknown_characters, source <- with_a_hidden_rule(sign) do
        assert [%{code: "E0001", message: "Unexpected character: " <> ^sign} = error] =
                 diagnostics(source)

        assert %{fix_code: nil, edit_kind: nil, fix_changes: nil} = error
        assert Edit.apply_fix(source, error, allow: :rules) == :not_applicable
      end
    end

    test "has a hint about how Skein writes what it usually stands for" do
      assert %{fix_hint: hint} = find("module M {\n  # a remark\n}", "E0001")
      assert hint =~ "a comment starts with '--'"
      assert hint =~ "double quotes"
    end

    test "is a `;` at the end of a line: nothing is behind it, so removing it is a fix to the code" do
      for line <- [
            "module M { fn f() -> Int { 1 } };",
            "let what = \"missing capability\";",
            "let x = 1;  -- the capability of this module",
            "capability uuid;",
            "enum Phase { Work -> [] };\t"
          ],
          line_end <- ["", "\n", "\r\n"] do
        source = line <> line_end

        assert {:error, [%{fix_changes: :code} = error]} = Skein.Lexer.tokenize(source)
        assert Edit.apply_fix(source, error) == {:ok, String.replace(source, ";", "")}
      end
    end
  end

  describe "a syntax error" do
    test "in a capability or a phase graph is a fix to the rules" do
      for source <- [
            # In the parameters, and in the kind
            ~s|module M { capability http.out("a.example" }|,
            ~s|module M { capability "a.example" }|,
            ~s|module M { scenario "s" { capability http.out("a.example" } }|,
            "agent A {\n  capability 1\n}",
            "agent A {\n  enum Phase\n    Work -> []\n  }\n}",
            "agent A {\n  enum Phase { work -> [] }\n}"
          ] do
        assert [%{code: "E0001", fix_changes: :rules}] = diagnostics(source), source
      end
    end

    test "anywhere else is a fix to the code" do
      for source <- [
            "agent A {\n  enum Phase {\n    Work -> []\n  }\n  on start() { stop() }\n}",
            "module M {\n  enum Colour\n    Red\n  }\n}",
            "module M {\n  fn f() -> Int 1 }\n}",
            # What an envelope still lacks is its provider, and a provider is code
            ~s|module M { scenario "s" { capability http.out("a.example") { let x = 1 } } }|
          ] do
        assert [%{code: "E0001", fix_changes: :code}] = diagnostics(source), source
      end
    end
  end
end
