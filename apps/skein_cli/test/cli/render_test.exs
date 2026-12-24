defmodule Skein.CLI.RenderTest do
  @moduledoc """
  The exact text that `skein trace` and `skein build` print, and that no kind of event
  makes it crash.
  """
  use ExUnit.Case, async: true

  alias Skein.CLI.Render

  describe "trace/1 (pure, byte-stable)" do
    test "renders http + llm spans to the exact golden string" do
      result = %{
        count: 2,
        spans: [
          %{
            kind: :http,
            method: :get,
            url: "/test",
            status: 200,
            outcome: :ok,
            duration_us: 1500
          },
          %{kind: :llm, method: :chat, url: "openai", outcome: :ok, duration_us: 3200}
        ]
      }

      assert Render.trace(result) == """
             Traces (2):
               [http] get /test -> 200 ok (1.5ms)
               [llm] chat openai ok (3.2ms)
             """
    end

    test "an empty trace renders just the header" do
      assert Render.trace(%{count: 0, spans: []}) == "Traces (0):\n"
    end

    test "says so when nothing is recorded, and when only other kinds are" do
      assert Render.trace(%{count: 0, spans: [], kind: nil, kinds: []}) ==
               "No events are recorded yet. Send the service a request, " <>
                 "then run 'skein trace' again.\n"

      assert Render.trace(%{count: 0, spans: [], kind: "LLM", kinds: ["handler", "llm"]}) ==
               "No events of kind 'LLM'. The recorded kinds are: handler, llm.\n"
    end

    test "a span missing method/url/status renders without crashing" do
      result = %{count: 1, spans: [%{kind: :uuid, duration_us: 100}]}
      assert Render.trace(result) == "Traces (1):\n  [uuid] (0.1ms)\n"
    end

    test "string-keyed spans (replayed from JSON) render identically" do
      result = %{
        count: 1,
        spans: [%{"kind" => "http", "method" => "post", "url" => "/x", "duration_us" => 2000}]
      }

      assert Render.trace(result) == "Traces (1):\n  [http] post /x (2.0ms)\n"
    end

    test "a span with no recognized fields still renders a line" do
      assert Render.trace(%{count: 1, spans: [%{}]}) == "Traces (1):\n  [?]\n"
    end
  end

  describe "diagnostic/1" do
    defp rendered(source, code) do
      {:ok, %{errors: errors, warnings: warnings}} =
        Skein.Compiler.check_string(source, "app.skein")

      (errors ++ warnings) |> Enum.find(&(&1.code == code)) |> Render.diagnostic()
    end

    test "a fix to the code is a message and a hint" do
      assert rendered("module M { fn f(amount: Int) -> Int { amout } }", "E0010") == """
             app.skein:1: Unknown identifier 'amout'
               hint: Did you mean 'amount'?\
             """
    end

    test "a fix to the rules has a note that says which part needs approval" do
      assert rendered("module M {\n  fn f() -> Uuid { uuid.new() }\n}", "E0012") == """
             app.skein:2: Capability 'uuid' required but not declared. Effect calls to 'uuid' require this capability.
               hint: Add a capability declaration to the module: capability uuid
               note: `capability uuid` changes what the program is allowed to do, not the code. Get it approved first.\
             """
    end

    test "the note is about the wider arrow, not about the repair in the hint" do
      source = """
      agent Refunds {
        enum Phase { Review -> [Denied] Denied -> [] Paid -> [] }
        on start(id: String) -> { transition(Phase.Review) }
        on phase(Phase.Review) -> { transition(Phase.Paid) }
        on phase(Phase.Denied) -> { stop() }
        on phase(Phase.Paid) -> { stop() }
      }
      """

      assert [_message, hint, note] = source |> rendered("E0030") |> String.split("\n")
      assert hint == "  hint: Go to an allowed phase instead: Denied"
      assert note =~ "note: `Review -> [Denied, Paid]` changes what the program is allowed to do"
    end

    test "the note stays on one line, and has words for a deletion" do
      warning = rendered("module M {\n  capability uuid\n  fn f() -> Int { 1 }\n}", "W0002")
      assert warning =~ "\n  note: removing this changes what the program is allowed to do"

      error = rendered("module M { fn f() -> Int { Billing.refund(1) } }", "E0016")
      assert error =~ "\n  note: `capability tool.use(Billing.Refund) ...` changes what"
      assert length(String.split(error, "\n")) == 3
    end

    test "a hint to change a rule has a note too when there is no `fix_code`" do
      error =
        rendered(
          ~s|module M {\n  capability timer("a")\n  capability timer("b")\n  fn f() -> Int { 1 }\n}|,
          "E0017"
        )

      assert [_message, "  hint: Remove this declaration" <> _, note] = String.split(error, "\n")

      assert note ==
               "  note: a change to a capability or a phase changes what the program is allowed " <>
                 "to do, not the code. Get it approved first."
    end

    test "a declaration that is not finished has no note, there is no rule to change yet" do
      assert rendered(
               ~s|module M {\n  capability http.out("a.example"\n  fn f() -> Int { 1 }\n}|,
               "E0001"
             ) ==
               """
               app.skein:3: Expected an expression, got 'fn'
                 hint: Write an expression here\
               """

      for source <- [
            "agent A {\n  enum Phase { review -> [Paid] }\n}",
            ~s|module M { scenario "s" { capability http.out("a.example") { let x = 1 } } }|
          ],
          do: refute(rendered(source, "E0001") =~ "note:")

      # Here the declaration lacks a closing quote
      source = ~s|module M {\n  capability http.out(\n    "a.example\n  )\n}|
      refute rendered(source, "E0002") =~ "note:"
    end

    test "a semicolon after ordinary code has nothing to do with the rules" do
      for statement <- [
            ~s|let what = "missing capability";|,
            "let what = 1; -- the capability of this module"
          ] do
        source = "module M {\n  fn f() -> Int {\n    #{statement}\n    1\n  }\n}"

        assert rendered(source, "E0001") == """
               app.skein:3: Unexpected character: ;
                 hint: Skein does not use semicolons; a statement ends at the end of the line\
               """
      end
    end

    test "a diagnostic without a hint is only its message" do
      bare = %{message: "It broke", location: %{file: "a.skein", line: 3, col: 1}}
      assert Render.diagnostic(bare) == "a.skein:3: It broke"
    end
  end

  describe "build/1" do
    defp build_result(fields) do
      Map.merge(%{compiled: 0, errors: 0, modules: [], failed: []}, Map.new(fields))
    end

    test "says that nothing was written, and how to write something" do
      assert Render.build(build_result(compiled: 1)) ==
               "Checked 1 module, wrote nothing. Use --output <dir> to write .beam files.\n"

      assert Render.build(build_result(compiled: 3)) =~ "Checked 3 modules, wrote nothing."
    end

    test "says what was written and where" do
      written = [compiled: 2, beam_files: ["/out/a.beam", "/out/b.beam"], output_dir: "/out"]
      assert Render.build(build_result(written)) == "Wrote 2 .beam files to /out.\n"

      written = [compiled: 1, beam_files: ["/out/a.beam"], output_dir: "/out"]
      assert Render.build(build_result(written)) == "Wrote 1 .beam file to /out.\n"
    end

    test "says how many files did not compile" do
      assert Render.build(build_result(compiled: 2, errors: 1)) ==
               "Checked 2 modules, wrote nothing. 1 file did not compile:\n"

      partial = [compiled: 1, errors: 2, beam_files: ["/out/a.beam"], output_dir: "/out"]

      assert Render.build(build_result(partial)) ==
               "Wrote 1 .beam file to /out. 2 files did not compile:\n"
    end
  end
end
