defmodule Skein.Runtime.DeclaredSupervisorsTest do
  @moduledoc """
  Starts every supervisor in examples/, in the spec and on the docs site, and compares
  what runs with what the source says. Nothing that a supervisor declares may be left
  out in silence.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Skein.Runtime.AgentSupervisor
  alias Skein.Runtime.EventStore
  alias Skein.Runtime.Llm
  alias Skein.Runtime.Llm.AskingBackend
  alias Skein.Runtime.Memory
  alias Skein.Runtime.Server
  alias Skein.Runtime.Store
  alias Skein.Runtime.SupervisorHost
  alias Skein.Runtime.TestPorts

  @root Path.expand("../../../../..", __DIR__)
  @example Path.join(@root, "examples/supervisor.skein")

  # Complete modules in fenced blocks. One that names an error code shows an error.
  @blocks_with_supervisors fn path ->
    for [_, code] <- Regex.scan(~r/^```\w*\n(.*?)^```/ms, File.read!(path)),
        code =~ ~r/\A(--.*\n)*module [A-Z]/,
        code =~ ~r/^ *supervisor /m,
        not (code =~ ~r/\bE\d{4}\b/),
        do: code
  end

  @examples for path <- Path.wildcard(Path.join(@root, "examples/**/*.skein")),
                code = File.read!(path),
                code =~ ~r/^ *supervisor /m,
                do: {Path.relative_to(path, @root), code}

  @spec_path Path.join(@root, "docs/SKEIN_SPEC.md")
  @pages [
    @spec_path | Path.wildcard(Path.join(@root, "docs/site/src/content/docs/**/*.{md,mdx}"))
  ]

  @in_docs for path <- @pages,
               {code, index} <- Enum.with_index(@blocks_with_supervisors.(path), 1),
               do: {"#{Path.relative_to(path, @root)}, supervisor example #{index}", code}

  setup do
    EventStore.clear()
    Memory.clear_all()
    Store.clear_all()
    backend = Llm.get_backend()
    Llm.set_backend(Llm.TestBackend)

    on_exit(fn ->
      AgentSupervisor.stop_all()
      Llm.set_backend(backend)
    end)
  end

  test "there are supervisors to start in the examples, the spec and the docs" do
    assert "examples/supervisor.skein" in Enum.map(@examples, &elem(&1, 0))

    for page <- ["docs/SKEIN_SPEC.md", "docs/site/src/content/docs/language/supervisors.md"] do
      assert Enum.any?(@in_docs, fn {name, _code} -> String.starts_with?(name, page) end), page
    end
  end

  for {name, code} <- @examples ++ @in_docs do
    test "starts exactly the declared children: #{name}" do
      code = unquote(code)
      declared = declared_children(code)
      assert declared != []

      assert {:module, module} = Skein.Compiler.compile_string(code)
      assert {:ok, supervisors} = SupervisorHost.start_supervisors(module)
      on_exit(fn -> Enum.each(supervisors, &stop/1) end)

      started =
        [kind: :supervisor, event: :child_started] |> EventStore.query() |> Enum.reverse()

      assert Enum.map(started, &{&1.supervisor, &1.child}) == declared
      assert started |> Enum.uniq_by(& &1.instance_id) |> length() == length(declared)
    end
  end

  # `{supervisor, agent}` for each child, in the order of the source, read from the text
  # and not by the compiler, which is part of what is tested.
  defp declared_children(code) do
    {children, _supervisor} =
      ~r/^ *supervisor (\w+)|\bchild (\w+)/m
      |> Regex.scan(String.replace(code, ~r/--.*/, ""))
      |> Enum.flat_map_reduce(nil, fn
        [_, "", child], supervisor -> {[{supervisor, child}], supervisor}
        [_, supervisor], _before -> {[], supervisor}
      end)

    children
  end

  defp stop(supervisor) do
    Supervisor.stop(supervisor)
  catch
    :exit, _already_stopped -> :ok
  end

  # ------------------------------------------------------------------
  # examples/supervisor.skein as a service
  # ------------------------------------------------------------------

  test "examples/supervisor.skein: a writer that crashes is replaced, unless it is temporary" do
    Llm.set_backend({AskingBackend, self()})
    {:module, module} = Skein.Compiler.compile_file(@example)
    server = start_supervised!({Server, module: module, port: 0})
    url = "http://127.0.0.1:#{TestPorts.server_port(server)}"

    writers =
      for _child <- 1..3, into: %{} do
        assert_receive {:model_asked, writer, topic}, 1000
        {topic, writer}
      end

    assert writers |> Map.keys() |> Enum.sort() == ["history", "refunds", "shipping"]
    AskingBackend.answer(writers["shipping"], "We ship on Mondays.")

    capture_log(fn ->
      Process.exit(writers["refunds"], :kill)
      Process.exit(writers["history"], :kill)
      assert_receive {:model_asked, new_writer, "refunds"}, 1000
      assert new_writer != writers["refunds"]

      ref = Process.monitor(new_writer)
      AskingBackend.answer(new_writer, "Send the book back.")
      assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
    end)

    assert {200, "Send the book back."} = get("#{url}/help/refunds")
    assert {200, "We ship on Mondays."} = get("#{url}/help/shipping")
    assert {404, _} = get("#{url}/help/history")
    refute_received {:model_asked, _writer, _topic}
  end

  defp get(url) do
    {:ok, {{_, status, _}, _, body}} =
      :httpc.request(:get, {to_charlist(url), []}, [], body_format: :binary)

    {status, body}
  end
end
