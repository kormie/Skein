defmodule Skein.CLI.RenderTest do
  @moduledoc """
  Golden tests for the pure CLI renderer (#284). Output is byte-stable and
  total over every span kind, so `skein trace` never crashes on a real span.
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
