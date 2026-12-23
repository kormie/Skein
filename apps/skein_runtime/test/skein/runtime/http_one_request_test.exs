defmodule Skein.Runtime.HttpOneRequestTest do
  @moduledoc """
  One `http.*` call sends one request, whatever the server or the connection does.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Runtime.Http
  alias Skein.Runtime.Replay
  alias Skein.Runtime.ScriptedServer
  alias Skein.Runtime.Trace

  @any_host [%{kind: "http.out", params: []}]
  @payment %{amount: 100}
  @half "HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\nonly a part"

  setup do
    Trace.clear()
    :ok
  end

  # ------------------------------------------------------------------
  # How many requests arrive
  # ------------------------------------------------------------------

  describe "one call, one request" do
    for {name, steps, expected} <- [
          {"503 with Retry-After", [{503, "retry-after: 1\r\n", "busy"}], {:status, 503, "busy"}},
          {"503", [{503, "", "busy"}], {:status, 503, "busy"}},
          {"429 with Retry-After", [{429, "retry-after: 1\r\n", "slow"}], {:status, 429, "slow"}},
          {"a connection closed before any answer", [:close], :connection_failed},
          {"a connection closed inside the head", ["HTTP/1.1 200 OK\r\ncont", :close],
           :connection_failed},
          {"a connection closed halfway through the body", [@half, :close], :connection_failed}
        ] do
      @steps steps
      @expected expected

      test "#{name}" do
        steps = Enum.map(@steps, &step/1)

        for {verb, call} <- calls() do
          port = ScriptedServer.start(fn _number, _request -> steps end)

          # A repeated request would come after a second, and only then the answer.
          {microseconds, result} = :timer.tc(fn -> call.("http://localhost:#{port}/pay") end)

          assert {:error, @expected} == result
          assert microseconds < 900_000
          assert [request] = requests(port)
          assert request =~ verb <> " /pay HTTP/1.1\r\n"
        end
      end
    end

    test "a connection that the server closes between two calls" do
      for {verb, call} <- calls() do
        port = ScriptedServer.start(fn _number, _request -> [answer(200, "", "ok"), :close] end)

        for _ <- 1..2, do: assert({:ok, %{body: "ok"}} = call.("http://localhost:#{port}/pay"))
        assert [^verb <> _, ^verb <> _] = requests(port)
      end
    end

    test "a server that answers one call, reads the next one and hangs up" do
      for {verb, call} <- calls() do
        port =
          ScriptedServer.start(fn
            1, _request -> [answer(200, "", "ok")]
            _number, _request -> [:close]
          end)

        assert {:ok, %{body: "ok"}} = call.("http://localhost:#{port}/pay")
        assert {:error, :connection_failed} = call.("http://localhost:#{port}/pay")
        assert [^verb <> _, ^verb <> _] = requests(port)
      end
    end

    test "a connection that drops while the request goes out" do
      # Depending on the moment, the client finds out while it connects, sends or reads.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, backlog: 1024])
      {:ok, port} = :inet.port(listen)
      connections = :counters.new(1, [])

      drop = fn drop ->
        {:ok, socket} = :gen_tcp.accept(listen)
        :counters.add(connections, 1, 1)
        :inet.setopts(socket, linger: {true, 0})
        :gen_tcp.close(socket)
        drop.(drop)
      end

      start_supervised!({Task, fn -> drop.(drop) end})
      large = String.duplicate("x", 5_000_000)

      for number <- 1..200 do
        body = if rem(number, 2) == 0, do: large, else: "x"

        # An address, not a name: `localhost` can stand for two addresses. Erlang then
        # connects to the second one if the first drops before anything is sent.
        assert {:error, :connection_failed} =
                 Http.post("http://127.0.0.1:#{port}/", body, @any_host)
      end

      assert :counters.get(connections, 1) == 200
    end

    test "each hop of a redirect" do
      port =
        ScriptedServer.start(fn
          1, _request -> [answer(303, "location: /receipt\r\n", "")]
          _number, _request -> [answer(503, "retry-after: 1\r\n", "busy")]
        end)

      assert {:error, {:status, 503, "busy"}} =
               Http.post("http://localhost:#{port}/pay", @payment, @any_host)

      assert ["POST /pay " <> _, "GET /receipt " <> _] = requests(port)
    end
  end

  # ------------------------------------------------------------------
  # An answer that comes before the request is sent
  # ------------------------------------------------------------------

  describe "a server that answers before it reads the body" do
    test "is not sent the rest, and its answer does not wait for that" do
      large = String.duplicate("x", 20_000_000)

      for close <- ["connection: close\r\n", ""] do
        steps = [answer(503, close, "busy"), {:wait, :infinity}]
        port = ScriptedServer.start(fn _, _ -> steps end, read: :head)

        {microseconds, result} =
          :timer.tc(fn -> Http.post("http://localhost:#{port}/", large, @any_host) end)

        assert {:error, {:status, 503, "busy"}} == result
        assert microseconds < 900_000
        wait_until(fn -> ScriptedServer.clients(port) == 0 end)
      end
    end

    test "can still read a body that was sent" do
      # `show_econnreset`: a connection that is cut off is not `:closed`.
      options = [:binary, active: false, show_econnreset: true]
      {:ok, listen} = :gen_tcp.listen(0, options)
      {:ok, port} = :inet.port(listen)

      server =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listen)
          {:ok, "POST"} = :gen_tcp.recv(socket, 4)
          :ok = :gen_tcp.send(socket, answer(202, "connection: close\r\n", "later"))
          # By now the client has read the answer and is gone.
          assert_receive :answered, 5_000
          Process.sleep(50)
          read_to_end(socket, "")
        end)

      assert {:ok, %{status: 202}} = Http.post("http://localhost:#{port}/", @payment, @any_host)
      send(server.pid, :answered)
      assert {rest, :closed} = Task.await(server)
      assert String.ends_with?(rest, ~s({"amount":100}))
    end

    defp read_to_end(socket, seen) do
      case :gen_tcp.recv(socket, 0) do
        {:ok, more} -> read_to_end(socket, seen <> more)
        {:error, reason} -> {seen, reason}
      end
    end
  end

  # ------------------------------------------------------------------
  # Many calls at once
  # ------------------------------------------------------------------

  test "200 calls at once do not wait for each other" do
    waiting = :counters.new(1, [])

    # Nobody gets an answer before all 200 requests are in.
    port =
      ScriptedServer.start(fn _number, _request ->
        :counters.add(waiting, 1, 1)
        wait_until(fn -> :counters.get(waiting, 1) == 200 end)
        [answer(200, "", "ok")]
      end)

    results =
      1..200
      |> Enum.map(fn _ ->
        Task.async(fn -> Http.get("http://localhost:#{port}/", @any_host) end)
      end)
      |> Task.await_many(20_000)

    assert Enum.all?(results, &match?({:ok, %{body: "ok"}}, &1))
    assert length(requests(port)) == 200
  end

  # ------------------------------------------------------------------
  # The time limit
  # ------------------------------------------------------------------

  describe "the time limit" do
    setup do
      Application.put_env(:skein_runtime, :http_timeout_ms, 400)
      on_exit(fn -> Application.delete_env(:skein_runtime, :http_timeout_ms) end)
    end

    test "holds for a server that never answers, or answers a little at a time" do
      drip = Enum.flat_map(1..20, fn _ -> ["x", {:wait, 100}] end)

      for steps <- [[{:wait, 2_000}], ["HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\n" | drip]] do
        port = ScriptedServer.start(fn _number, _request -> steps end)

        assert {:error, :timeout} = in_time(fn -> get(port) end)
        assert [_] = requests(port)
      end
    end

    test "holds for an answer that has no end" do
      # Something to read is always there, so waiting for more never takes long.
      piece = String.duplicate("x", 100_000)
      port = ScriptedServer.start(fn _, _ -> ["HTTP/1.1 200 OK\r\n\r\n", {:forever, piece}] end)
      assert {:error, :timeout} = in_time(fn -> get(port) end)
    end

    test "holds when the server does not read the request" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, recbuf: 1_000])
      {:ok, port} = :inet.port(listen)
      body = String.duplicate("x", 20_000_000)

      assert {:error, :timeout} =
               in_time(fn -> Http.post("http://localhost:#{port}/", body, @any_host) end)

      # The rest of the body is not sent after the program got its result.
      wait_until(fn -> ScriptedServer.clients(port) == 0 end)
    end

    @tag :capture_log
    test "holds when the server does not complete the TLS handshake" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listen)

      assert {:error, :timeout} =
               in_time(fn -> Http.get("https://localhost:#{port}/", @any_host) end)
    end

    defp in_time(call) do
      {microseconds, result} = :timer.tc(call)
      assert microseconds < 1_500_000
      result
    end
  end

  test "a call leaves no message, socket or process with its caller" do
    # An HTTP handler traps exits, so it would get a message about a process that ends.
    Process.flag(:trap_exit, true)
    Application.put_env(:skein_runtime, :http_timeout_ms, 200)
    on_exit(fn -> Application.delete_env(:skein_runtime, :http_timeout_ms) end)

    for steps <- [[answer(200, "", "ok")], [@half, :close], ["not http\r\n\r\n"], [{:wait, 500}]] do
      port = ScriptedServer.start(fn _number, _request -> steps end)
      {:links, before} = Process.info(self(), :links)
      get(port)
      assert [_] = requests(port)
      {:links, links} = Process.info(self(), :links)
      assert links -- before == []
    end

    refute_receive _, 50
  end

  # ------------------------------------------------------------------
  # Reading an answer
  # ------------------------------------------------------------------

  describe "an answer" do
    property "arrives whole, however it is cut into chunks and packets" do
      check all(
              chunks <- list_of(string(:utf8, min_length: 1), max_length: 5),
              cuts <- list_of(positive_integer(), max_length: 8),
              max_runs: 60
            ) do
        body = Enum.map(chunks, &[Integer.to_string(byte_size(&1), 16), "\r\n", &1, "\r\n"])
        head = "HTTP/1.1 422 No\r\nTransfer-Encoding: chunked\r\n\r\n"
        packets = cut(IO.iodata_to_binary([head, body, "0\r\n\r\n"]), cuts)

        port =
          ScriptedServer.start(fn _, _ -> Enum.intersperse(packets, {:wait, 1}) end)

        assert {:error, {:status, 422, received}} = get(port)
        assert received == Enum.join(chunks)
        stop_supervised!(port)
      end
    end

    property "that is damaged is an answer or an error, never a crash" do
      good = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-A: 1\r\n\r\n2\r\nok\r\n0\r\n\r\n"

      check all(
              at <- integer(0..byte_size(good)),
              damage <- one_of([binary(max_length: 6), string(~c"\r\n: 0f-,", max_length: 6)]),
              skip <- integer(0..3)
            ) do
        <<left::binary-size(^at), rest::binary>> = good
        right = binary_part(rest, min(skip, byte_size(rest)), max(byte_size(rest) - skip, 0))
        port = ScriptedServer.start(fn _, _ -> [left <> damage <> right, :close] end)

        case get(port) do
          {:ok, %{status: status, body: _, headers: %{}}} -> assert status in 200..299
          {:error, {:status, status, body}} -> assert is_integer(status) and String.valid?(body)
          {:error, error} -> assert error == :connection_failed
        end

        assert [_] = requests(port)
        stop_supervised!(port)
      end
    end

    test "without a length ends where the server closes the connection" do
      for version <- ["HTTP/1.1", "HTTP/1.0"] do
        port =
          ScriptedServer.start(fn _, _ ->
            [version <> " 200 OK\r\n\r\nall ", {:wait, 20}, "of it", :close]
          end)

        assert {:ok, %{status: 200, body: "all of it"}} = get(port)
      end
    end

    test "can come after interim answers (1xx), which are not for the program" do
      interim = "HTTP/1.1 103 Early Hints\r\nlink: </style.css>\r\n\r\n"

      for steps <- [
            ["HTTP/1.1 100 Continue\r\n\r\n" <> answer(201, "x-a: 1\r\n", "made")],
            [interim, {:wait, 20}, interim <> "HTTP/1.1 201", {:wait, 20}] ++
              [" Created\r\nx-a: 1\r\ncontent-length: 4\r\n\r\nmade"],
            ["HTTP/1.1 100 Continue\r\nconnection: close\r\n\r\n", {:wait, 20}] ++
              [answer(201, "x-a: 1\r\n", "made")]
          ] do
        port = ScriptedServer.start(fn _, _ -> steps end)

        assert {:ok, %{status: 201, body: "made", headers: headers}} =
                 Http.post("http://localhost:#{port}/", @payment, @any_host)

        assert headers == %{"x-a" => "1", "content-length" => "4"}
        assert [_] = requests(port)
      end
    end

    test "with a header that is repeated has all its values" do
      expires = "a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT"

      headers =
        "Vary: Accept\r\nVary: Origin\r\nX-Folded: one\r\n  two\r\nX-Empty:\r\n" <>
          "Set-Cookie: #{expires}\r\nSet-Cookie: b=2\r\n"

      port = ScriptedServer.start(fn _, _ -> [answer(200, headers, "ok")] end)

      assert {:ok, %{headers: headers}} = get(port)
      assert headers["vary"] == "Accept, Origin"
      assert headers["x-folded"] == "one two"
      assert headers["x-empty"] == ""
      # A cookie can hold ", ", so that would not show where the next one starts.
      assert String.split(headers["set-cookie"], "\n") == [expires, "b=2"]
    end

    test "that names the next URL twice leads to the first one" do
      # A URL can have a comma in it, so two of them do not make a list.
      for second <- ["/a,b", "/other"] do
        port =
          ScriptedServer.start(fn
            1, _ -> [answer(302, "location: /a,b\r\nlocation: #{second}\r\n", "")]
            _number, _request -> [answer(200, "", "ok")]
          end)

        assert {:ok, %{body: "ok"}} = get(port)
        assert ["GET / " <> _, "GET /a,b HTTP" <> _] = requests(port)

        trace = Trace.recent_spans(2) |> Enum.reverse() |> Enum.map(&Map.delete(&1, :_key))
        Replay.with_replay(trace, fn -> assert {:ok, %{body: "ok"}} = get(port) end)
        assert [] = requests(port)
      end
    end

    test "in an encoding that nobody asked for is ConnectionFailed" do
      # The chunks would be left in the body, and an answer that is cut off would look complete.
      for encoding <- ["gzip, chunked", "chunked, gzip", "gzip"] do
        head = "HTTP/1.1 200 OK\r\ntransfer-encoding: #{encoding}\r\n\r\n"
        port = ScriptedServer.start(fn _, _ -> [head <> "2\r\nok\r\n0\r\n\r\n"] end)
        assert {:error, :connection_failed} = get(port)
      end
    end

    test "with a compressed body that nobody asked for is handed over as it is" do
      packed = :zlib.gzip("hello")

      port =
        ScriptedServer.start(fn _, _ -> [answer(200, "content-encoding: gzip\r\n", packed)] end)

      assert {:ok, %{body: body, headers: %{"content-encoding" => "gzip"}}} = get(port)
      # One character for each byte: nothing is lost.
      assert :unicode.characters_to_binary(body, :utf8, :latin1) == packed
      assert [request] = requests(port)
      refute String.downcase(request) =~ "accept-encoding"
    end

    test "that is not HTTP is ConnectionFailed" do
      port = ScriptedServer.start(fn _, _ -> ["SSH-2.0-OpenSSH_9.9\r\n\r\n"] end)
      assert {:error, :connection_failed} = get(port)
    end
  end

  # ------------------------------------------------------------------
  # The request
  # ------------------------------------------------------------------

  describe "a request" do
    test "needs nothing that does not start together with the runtime" do
      {:ok, applications} = :application.get_key(:skein_runtime, :applications)
      assert [:mint, :ssl] -- applications == []
    end

    test "carries the path and query of the URL, and not its fragment" do
      port = ScriptedServer.start(fn _, _ -> [answer(200, "", "ok")] end)

      for {rest, target} <- [{"", "/"}, {"?a=1", "/?a=1"}, {"/x/?a=1&b#top", "/x/?a=1&b"}] do
        assert {:ok, _} = Http.get("http://localhost:#{port}#{rest}", @any_host)
        assert [request] = requests(port)
        assert request =~ "GET #{target} HTTP/1.1\r\n"
        assert request =~ "host: localhost:#{port}\r\n"
        assert request =~ "connection: close\r\n"
      end
    end

    test "sends a user name and password in the URL as Basic credentials" do
      port = ScriptedServer.start(fn _, _ -> [answer(200, "", "ok")] end)

      for {userinfo, credentials} <- [
            {"us%40er:p%3Aw@", "us@er:p:w"},
            {"user@", "user:"},
            {"user:a:b@", "user:a:b"},
            {"", nil},
            {"@", nil}
          ] do
        assert {:ok, _} = Http.get("http://#{userinfo}localhost:#{port}/", @any_host)
        assert [request] = requests(port)

        sent =
          with [_, encoded] <- Regex.run(~r/^authorization: Basic (.*)\r$/im, request),
               do: Base.decode64!(encoded)

        assert sent == credentials
      end
    end

    property "goes only to a declared host, whatever the URL looks like" do
      port = ScriptedServer.start(fn _, _ -> [answer(200, "", "ok")] end)
      # One server with two names. To the permission check these are two hosts.
      only = [%{kind: "http.out", params: ["127.0.0.1"]}]
      place = member_of(["127.0.0.1:#{port}", "localhost:#{port}"])
      odd = member_of(~w(user a:b : / \\ ? # [ ] . %2e % é))
      noise = one_of([constant(""), constant("@"), odd])
      sent = :counters.new(1, [])

      check all(pieces <- list_of(tuple({noise, place}), length: 1..3), max_runs: 500) do
        url = "http://" <> Enum.map_join(pieces, fn {noise, place} -> noise <> place end)
        Http.get(url, only)

        for request <- requests(port) do
          :counters.add(sent, 1, 1)
          assert [_, "127.0.0.1:" <> _] = Regex.run(~r/^host: (.*)\r$/im, request)
        end
      end

      assert :counters.get(sent, 1) > 0
    end
  end

  # ------------------------------------------------------------------
  # Certificates
  # ------------------------------------------------------------------

  describe "on a computer without certificate authorities" do
    setup do
      Application.put_env(:public_key, :cacerts_path, "/no/such/file.pem")
      :public_key.cacerts_clear()

      on_exit(fn ->
        Application.delete_env(:public_key, :cacerts_path)
        :public_key.cacerts_clear()
      end)
    end

    test "http works" do
      port = ScriptedServer.start(fn _, _ -> [answer(200, "", "ok")] end)
      assert {:ok, %{body: "ok"}} = get(port)
    end

    test "https is refused with the reason, and nothing is sent" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listen)

      assert {:error, {:denied, reason}} = Http.get("https://localhost:#{port}/", @any_host)
      assert reason =~ "'localhost'"
      assert reason =~ "ca-certificates"
      assert {:error, :timeout} = :gen_tcp.accept(listen, 0)
      assert [%{outcome: :error, not_sent: true}] = Trace.recent_spans(1)
    end

    test "after a redirect, the refusal says that the first request was answered" do
      port =
        ScriptedServer.start(fn _, _ -> [answer(303, "location: https://h.test/\r\n", "")] end)

      assert {:error, {:denied, reason}} =
               Http.post("http://localhost:#{port}/pay", @payment, @any_host)

      assert reason =~ "'h.test'"
      assert reason =~ "'localhost' answered POST with this 303 redirect"
    end
  end

  # ------------------------------------------------------------------
  # Replay
  # ------------------------------------------------------------------

  describe "replay of a call that got no answer" do
    test "gives the same error again" do
      closed = ScriptedServer.start(fn _, _ -> [:close] end)
      silent = ScriptedServer.start(fn _, _ -> [{:wait, 2_000}] end)
      call = fn port -> Http.post("http://localhost:#{port}/pay", @payment, @any_host) end

      Application.put_env(:skein_runtime, :http_timeout_ms, 200)
      on_exit(fn -> Application.delete_env(:skein_runtime, :http_timeout_ms) end)

      assert {:error, :connection_failed} = call.(closed)
      assert {:error, :timeout} = call.(silent)

      spans = Trace.recent_spans(2) |> Enum.reverse() |> Enum.map(&Map.delete(&1, :_key))
      assert [%{error: "ConnectionFailed"}, %{error: "Timeout"}] = spans

      # Both as it is in memory and as `skein trace` writes it to a file.
      for trace <- [spans, spans |> Jason.encode!() |> Jason.decode!()] do
        Replay.with_replay(trace, fn ->
          assert {:error, :connection_failed} = call.(closed)
          assert {:error, :timeout} = call.(silent)
        end)
      end
    end

    test "tells the two errors apart in an older recording, which does not name them" do
      # Those versions gave every call 30 seconds, so the time shows what happened.
      for {duration, expected} <- [
            {30_004_000, :timeout},
            {1_200, :connection_failed},
            {nil, :connection_failed}
          ] do
        event = %{
          "kind" => "http",
          "method" => "get",
          "url" => "http://localhost/",
          "outcome" => "error",
          "duration_us" => duration
        }

        Replay.with_replay([event], fn ->
          assert {:error, ^expected} = Http.get("http://localhost/", @any_host)
        end)
      end
    end
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp calls do
    [
      {"GET", &Http.get(&1, @any_host)},
      {"POST", &Http.post(&1, @payment, @any_host)},
      {"PUT", &Http.put(&1, @payment, @any_host)},
      {"PATCH", &Http.patch(&1, @payment, @any_host)},
      {"DELETE", &Http.delete(&1, @any_host)}
    ]
  end

  defp get(port), do: Http.get("http://localhost:#{port}/", @any_host)

  defp step({status, headers, body}), do: answer(status, headers, body)
  defp step(step), do: step

  defp answer(status, headers, body) do
    "HTTP/1.1 #{status} STATUS\r\n#{headers}content-length: #{byte_size(body)}\r\n\r\n" <> body
  end

  # The requests that this server has received since the last look, oldest first.
  defp requests(port) do
    receive do
      {:request, ^port, request} -> [request | requests(port)]
    after
      0 -> []
    end
  end

  defp cut(data, [size | sizes]) when size < byte_size(data) do
    <<packet::binary-size(^size), rest::binary>> = data
    [packet | cut(rest, sizes)]
  end

  defp cut(data, _sizes), do: [data]

  defp wait_until(condition) do
    unless condition.() do
      Process.sleep(1)
      wait_until(condition)
    end
  end
end
