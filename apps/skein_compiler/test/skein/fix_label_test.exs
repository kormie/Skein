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

    defp label?({:if, _, [_condition, [do: label]]}), do: label?(label)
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

  test "a diagnostic has a label exactly when it suggests a fix" do
    for source <- rejected_programs() ++ real_programs(), error <- diagnostics(source) do
      if error.fix_code == nil,
        do: assert(error.fix_changes == nil, inspect(error)),
        else: assert(error.fix_changes in Error.fix_changes(), inspect(error))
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

  # Characters the lexer does not know. Some of them start a comment elsewhere.
  @unknown_characters ["#", "%", "~", "'", "`", ";"]

  # A real program with one of its rules taken out or put behind an unknown
  # character. Returns the text to repair and the program it must stay.
  defp program_without_a_rule do
    lines_with_rules =
      for source <- real_programs(),
          lines = String.split(source, "\n"),
          {line, at} <- Enum.with_index(lines),
          line =~ ~r/^\s*capability [^{]*$/ or line =~ ~r/^\s*[A-Z]\w* *-> *\[[^\]]+\] *$/,
          do: {lines, at, line}

    gen all(
          {lines, at, line} <- member_of(lines_with_rules),
          how <- member_of([:deleted | @unknown_characters])
        ) do
      deleted = if line =~ "capability", do: "", else: String.replace(line, ~r/\[.*\]/, "[]")
      without = lines |> List.replace_at(at, deleted) |> Enum.join("\n")

      cond do
        how == :deleted ->
          {without, without}

        line =~ "capability" ->
          {lines |> List.replace_at(at, how <> line) |> Enum.join("\n"), without}

        # The phase stays, and the arrow that is commented out is on a line of its own
        true ->
          {lines |> List.replace_at(at, deleted <> "\n" <> how <> line) |> Enum.join("\n"),
           without}
      end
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

  describe "a syntax error in a rule" do
    test "that keeps the rule out of the program is not the tool's to remove" do
      for sign <- @unknown_characters do
        source = """
        module M {
          #{sign} capability http.out
          fn f() -> Int { 1 }
        }
        """

        assert %{fix_code: "", edit_kind: :replace, fix_changes: :rules} =
                 error = find(source, "E0001")

        assert Edit.apply_fix(source, error) == {:refused, :rules}
      end
    end

    test "is one wherever the rule is written" do
      for source <- [
            "module M {\n  capability http.out('a.example')\n}",
            ~S|module M { capability http.out("${host") }|,
            "agent A {\n  enum Phase {\n    Work -> [Done] # -> [Paid]\n    Done -> []\n  }\n}",
            "agent A {\n  enum Phase {\n    Work -> [Done]\n    # Done -> [Work]\n  }\n}",
            "agent A {\n  enum Phase\n    Work -> []\n  }\n}"
          ] do
        assert [%{fix_changes: :rules} = error] = diagnostics(source), source
        assert error.edit_kind, source
      end
    end

    test "is not one after the phase graph, or in any other enum" do
      for source <- [
            "agent A {\n  enum Phase {\n    Work -> []\n  }\n  on start() -> { stop(); }\n}",
            "module M {\n  enum Colour {\n    Red;\n  }\n}",
            "module M {\n  fn f() -> Int { 1; }\n}"
          ] do
        assert [%{fix_changes: :code}] = diagnostics(source), source
      end
    end
  end
end
