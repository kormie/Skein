defmodule Skein.Runtime.BanditServerTest do
  use ExUnit.Case, async: false

  alias Skein.Runtime.Server

  # Helper to compile a Skein module and return the loaded module atom
  defp compile_module!(source) do
    {:ok, tokens} = Skein.Lexer.tokenize(source)
    {:ok, ast} = Skein.Parser.parse(tokens)
    analyzed = analyze_ok!(Skein.Analyzer.analyze(ast))
    {:ok, [{module_name, beam} | _]} = Skein.CodeGen.CoreErlang.generate(analyzed)
    {:module, mod} = :code.load_binary(module_name, ~c"nofile", beam)
    mod
  end

  defp analyze_ok!({:ok, ast}), do: ast
  defp analyze_ok!({:ok, ast, _warnings}), do: ast
  defp analyze_ok!({:error, errors}), do: raise("Compilation failed: #{inspect(errors)}")

  defp server_port(server), do: Skein.Runtime.TestPorts.server_port(server)

  # Helper to make HTTP requests using :httpc
  defp http_get(port, path) do
    :inets.start()
    :ssl.start()
    url = ~c"http://127.0.0.1:#{port}#{path}"

    case :httpc.request(:get, {url, []}, [{:timeout, 5000}], []) do
      {:ok, {{_version, status, _reason}, _headers, body}} ->
        {status, List.to_string(body)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp http_post(port, path, body) do
    :inets.start()
    :ssl.start()
    url = ~c"http://127.0.0.1:#{port}#{path}"

    case :httpc.request(
           :post,
           {url, [], ~c"application/json", String.to_charlist(body)},
           [{:timeout, 5000}],
           []
         ) do
      {:ok, {{_version, status, _reason}, _headers, resp_body}} ->
        {status, List.to_string(resp_body)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  describe "what a handler gets from a real request" do
    test "header names are in lower case, and the query is not there" do
      mod =
        compile_module!("""
        module BanditRequestTest {
          capability http.in

          fn header(headers: Map[String, String], name: String) -> String {
            match Map.get(headers, name) { Some(value) -> value None -> "none" }
          }

          handler http POST "/a/:id" (req) -> {
            respond.json(200, [
              req.method, req.path, req.params.id, req.body,
              header(req.headers, "x-team"), header(req.headers, "X-Team"),
              header(req.headers, "x-twice")
            ])
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", server_port(pid), [:binary, active: false])

      # `:httpc` would write the names of the headers in its own way
      :ok =
        :gen_tcp.send(socket, [
          "POST /a/b%20c?page=2 HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Team: Blue\r\n",
          "X-Twice: one\r\nX-Twice: two\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbody"
        ])

      [_head, body] = socket |> read_all() |> String.split("\r\n\r\n", parts: 2)

      assert Jason.decode!(body) == ["POST", "/a/b%20c", "b c", "body", "Blue", "none", "two"]

      Server.stop(pid)
    end

    defp read_all(socket, read \\ "") do
      case :gen_tcp.recv(socket, 0, 5000) do
        {:ok, more} -> read_all(socket, read <> more)
        {:error, :closed} -> read
      end
    end
  end

  describe "Bandit-based server: start and serve" do
    test "starts and serves GET requests" do
      mod =
        compile_module!("""
        module BanditGetTest {
          capability http.in

          handler http GET "/hello" (req) -> {
            respond.json(200, "Hello from Bandit!")
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)

      # Give Bandit time to start accepting
      Process.sleep(100)

      {status, body} = http_get(port, "/hello")
      assert status == 200
      assert Jason.decode!(body) == "Hello from Bandit!"

      Server.stop(pid)
    end

    test "serves POST requests" do
      mod =
        compile_module!("""
        module BanditPostTest {
          capability http.in

          handler http POST "/items" (req) -> {
            respond.json(201, "created")
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      {status, body} = http_post(port, "/items", ~s({"name":"test"}))
      assert status == 201
      assert Jason.decode!(body) == "created"

      Server.stop(pid)
    end

    test "route params work through Bandit" do
      mod =
        compile_module!("""
        module BanditParamsTest {
          capability http.in

          handler http GET "/greet/:name" (req) -> {
            respond.json(200, "hello")
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      {status, _body} = http_get(port, "/greet/world")
      assert status == 200

      Server.stop(pid)
    end

    test "unmatched route returns 404" do
      mod =
        compile_module!("""
        module BanditNotFound {
          capability http.in

          handler http GET "/exists" (req) -> {
            respond.json(200, "found")
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      {status, body} = http_get(port, "/does-not-exist")
      assert status == 404
      assert body =~ "Not Found"

      Server.stop(pid)
    end

    test "multiple handlers route correctly" do
      mod =
        compile_module!("""
        module BanditMulti {
          capability http.in

          handler http GET "/a" (req) -> {
            respond.json(200, "route_a")
          }

          handler http GET "/b" (req) -> {
            respond.json(200, "route_b")
          }

          handler http POST "/a" (req) -> {
            respond.json(201, "posted_a")
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      {status_a, body_a} = http_get(port, "/a")
      assert status_a == 200
      assert Jason.decode!(body_a) == "route_a"

      {status_b, body_b} = http_get(port, "/b")
      assert status_b == 200
      assert Jason.decode!(body_b) == "route_b"

      {status_post, body_post} = http_post(port, "/a", "")
      assert status_post == 201
      assert Jason.decode!(body_post) == "posted_a"

      Server.stop(pid)
    end

    test "handler with computation in body" do
      mod =
        compile_module!("""
        module BanditCompute {
          capability http.in

          handler http GET "/add" (req) -> {
            let result = 3 + 4
            respond.json(200, result)
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      {status, body} = http_get(port, "/add")
      assert status == 200
      assert Jason.decode!(body) == 7

      Server.stop(pid)
    end

    test "handler calling module function" do
      mod =
        compile_module!("""
        module BanditFnCall {
          capability http.in

          fn greeting(name: String) -> String {
            "Hello, ${name}!"
          }

          handler http GET "/greet" (req) -> {
            let msg = greeting("Skein")
            respond.json(200, msg)
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      {status, body} = http_get(port, "/greet")
      assert status == 200
      assert Jason.decode!(body) == "Hello, Skein!"

      Server.stop(pid)
    end
  end

  describe "Bandit-based server: large request bodies" do
    test "are read whole up to the limit, and answered with 413 above it" do
      mod =
        compile_module!("""
        module BanditLargeBody {
          capability http.in

          handler http POST "/size" (req) -> {
            respond.json(200, String.length(req.body))
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)

      assert {200, "3000000"} = http_post(port, "/size", String.duplicate("a", 3_000_000))
      assert {200, "8000000"} = http_post(port, "/size", String.duplicate("a", 8_000_000))
      assert {413, _} = http_post(port, "/size", String.duplicate("a", 8_000_001))
      assert {200, "8000000"} = post_in_chunks(port, "/size", 8, String.duplicate("a", 1_000_000))
      assert {413, _} = post_in_chunks(port, "/size", 9, String.duplicate("a", 1_000_000))

      # The server goes on
      assert {200, "2"} = http_post(port, "/size", "ab")

      Server.stop(pid)
    end

    # Without a Content-Length, the server learns the size only as it reads
    defp post_in_chunks(port, path, count, chunk) do
      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw])

      size = Integer.to_string(byte_size(chunk), 16)

      :ok =
        :gen_tcp.send(socket, [
          "POST #{path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
          "transfer-encoding: chunked\r\n\r\n",
          List.duplicate([size, "\r\n", chunk, "\r\n"], count),
          "0\r\n\r\n"
        ])

      {:ok, "HTTP/1.1 " <> <<status::binary-size(3), answer::binary>>} =
        :gen_tcp.recv(socket, 0, 5000)

      :gen_tcp.close(socket)
      {String.to_integer(status), answer |> String.split("\r\n\r\n") |> List.last()}
    end
  end

  describe "Bandit-based server: concurrent requests" do
    test "handles concurrent requests correctly" do
      mod =
        compile_module!("""
        module BanditConcurrent {
          capability http.in

          handler http GET "/slow" (req) -> {
            respond.json(200, "done")
          }
        }
        """)

      {:ok, pid} = Server.start_link(module: mod, port: 0)
      port = server_port(pid)
      Process.sleep(100)

      # Launch 10 concurrent requests
      tasks =
        for _i <- 1..10 do
          Task.async(fn -> http_get(port, "/slow") end)
        end

      results = Task.await_many(tasks, 10_000)

      # All should succeed
      for {status, body} <- results do
        assert status == 200
        assert Jason.decode!(body) == "done"
      end

      Server.stop(pid)
    end
  end
end
