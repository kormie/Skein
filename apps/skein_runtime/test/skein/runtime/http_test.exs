defmodule Skein.Runtime.HttpTest.WireServer do
  @moduledoc """
  A small HTTP/1.1 server that shows the bytes a client really sent.

  Every request is sent to the test process as `{:wire, port, request}`, with
  `:method`, `:target`, `:head` and `:body` as they came off the socket, and is
  answered by `answer.(request)`: `{status, headers, body}`.
  """

  @spec start((map() -> {integer(), [{binary(), binary()}], binary()}), keyword() | nil) ::
          :inet.port_number()
  def start(answer, tls \\ nil) do
    test = self()
    {:ok, listen} = listen(tls)
    port = port(listen, tls)

    ExUnit.Callbacks.start_supervised!({Task, fn -> loop(listen, tls, port, test, answer) end},
      id: port
    )

    port
  end

  defp listen(nil),
    do: :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, backlog: 128])

  defp listen(tls) do
    :ssl.listen(0, [:binary, active: false, reuseaddr: true, log_level: :none] ++ tls)
  end

  defp port(listen, nil), do: listen |> :inet.port() |> elem(1)
  defp port(listen, _tls), do: listen |> :ssl.sockname() |> elem(1) |> elem(1)

  defp loop(listen, tls, port, test, answer) do
    with {:ok, transport, socket} <- accept(listen, tls),
         {:ok, request} <- read(transport, socket, "") do
      send(test, {:wire, port, request})
      {status, headers, body} = answer.(request)

      head =
        for {name, value} <-
              headers ++ [{"content-length", "#{byte_size(body)}"}, {"connection", "close"}] do
          [name, ": ", value, "\r\n"]
        end

      transport.send(socket, ["HTTP/1.1 #{status} STATUS\r\n", head, "\r\n", body])
      transport.close(socket)
    end

    loop(listen, tls, port, test, answer)
  end

  defp accept(listen, nil) do
    with {:ok, socket} <- :gen_tcp.accept(listen), do: {:ok, :gen_tcp, socket}
  end

  defp accept(listen, _tls) do
    with {:ok, socket} <- :ssl.transport_accept(listen),
         {:ok, socket} <- :ssl.handshake(socket, 5_000),
         do: {:ok, :ssl, socket}
  end

  defp read(transport, socket, seen) do
    with [head, body] <- String.split(seen, "\r\n\r\n", parts: 2),
         true <- byte_size(body) >= content_length(head) do
      [method, target, _version] = head |> String.split("\r\n") |> hd() |> String.split(" ")
      {:ok, %{method: method, target: target, head: head, body: body}}
    else
      _incomplete ->
        with {:ok, more} <- transport.recv(socket, 0, 5_000),
             do: read(transport, socket, seen <> more)
    end
  end

  defp content_length(head) do
    case Regex.run(~r/^content-length: *(\d+)/im, head) do
      [_, length] -> String.to_integer(length)
      nil -> 0
    end
  end
end

defmodule Skein.Runtime.HttpTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Runtime.Capability
  alias Skein.Runtime.Http
  alias Skein.Runtime.HttpTest.WireServer
  alias Skein.Runtime.Trace

  @any_host [%{kind: "http.out", params: []}]

  setup do
    Trace.clear()
    :ok
  end

  # ------------------------------------------------------------------
  # Capability enforcement
  # ------------------------------------------------------------------

  describe "capability enforcement" do
    test "get/2 blocks requests to undeclared hosts" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]
      assert {:error, {:denied, reason}} = Http.get("https://api.blocked.com/data", capabilities)
      assert reason =~ "not declared"
    end

    test "post/3 blocks requests to undeclared hosts" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]

      assert {:error, {:denied, reason}} =
               Http.post("https://api.blocked.com/data", "body", capabilities)

      assert reason =~ "not declared"
    end

    test "put/3 blocks requests to undeclared hosts" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]

      assert {:error, {:denied, reason}} =
               Http.put("https://api.blocked.com/data", "body", capabilities)

      assert reason =~ "not declared"
    end

    test "patch/3 blocks requests to undeclared hosts" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]

      assert {:error, {:denied, reason}} =
               Http.patch("https://api.blocked.com/data", "body", capabilities)

      assert reason =~ "not declared"
    end

    test "delete/2 blocks requests to undeclared hosts" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]

      assert {:error, {:denied, reason}} =
               Http.delete("https://api.blocked.com/data", capabilities)

      assert reason =~ "not declared"
    end

    test "get/2 with no capabilities blocks all requests" do
      assert {:error, {:denied, _reason}} = Http.get("https://api.example.com/data", [])
    end

    test "post/3 accepts a map body and JSON-encodes it" do
      # Spec section 8.4 implement blocks pass map literals to http.post.
      # Capability is denied, so this never reaches the network — the map
      # body must survive to the capability check instead of crashing on
      # the binary guard.
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]

      assert {:error, {:denied, reason}} =
               Http.post("https://api.blocked.com/data", %{query: "ai", n: 1}, capabilities)

      assert reason =~ "not declared"
    end

    test "put/3 and patch/3 accept map bodies" do
      capabilities = []

      assert {:error, {:denied, reason}} =
               Http.put("https://api.example.com/x", %{a: 1}, capabilities)

      assert reason =~ "not declared"

      assert {:error, {:denied, reason}} =
               Http.patch("https://api.example.com/x", %{a: 1}, capabilities)

      assert reason =~ "not declared"
    end

    test "post/3 reports unencodable map bodies as errors" do
      capabilities = [%{kind: "http.out", params: []}]

      assert {:error, {:invalid_request, reason}} =
               Http.post("https://api.example.com/x", %{bad: {:ok, "tuple"}}, capabilities)

      assert reason =~ "JSON"
    end

    test "get/2 with wildcard capability allows any host" do
      # Wildcard = http.out with no params
      capabilities = [%{kind: "http.out", params: []}]
      # This will likely fail to connect but should not be blocked by capability check
      result = Http.get("https://api.example.com/data", capabilities)
      # The result will be either {:ok, _} or {:error, _} from the HTTP call,
      # but NOT a capability denial. A transport failure is an HttpError
      # variant atom (:timeout / :connection_failed), unchanged by C2.
      case result do
        {:error, {:denied, reason}} -> flunk("wildcard capability was denied: #{reason}")
        {:error, reason} when is_atom(reason) -> assert reason in [:timeout, :connection_failed]
        {:error, {:status, status, _body}} -> assert is_integer(status)
        {:ok, %{status: status}} -> assert is_integer(status)
      end
    end
  end

  # ------------------------------------------------------------------
  # Response shape (spec §6.1 HttpResponse)
  # ------------------------------------------------------------------

  describe "response shape" do
    test "a 2xx response returns {:ok, %{status, body, headers}} with a decoded JSON body" do
      port = serve_once(200, ~s({"hero":"Gandalf","level":20}), [])
      caps = [%{kind: "http.out", params: []}]

      assert {:ok, response} = Http.get("http://localhost:#{port}/hero", caps)
      assert response.status == 200
      assert response.body == %{"hero" => "Gandalf", "level" => 20}
      assert is_map(response.headers)
    end

    test "a non-2xx response is Err(Status(code, body)) the caller can match on" do
      port = serve_once(503, "upstream down", [])
      caps = [%{kind: "http.out", params: []}]

      assert {:error, {:status, 503, "upstream down"}} =
               Http.get("http://localhost:#{port}/x", caps)
    end

    test "a non-JSON body is returned as the raw string" do
      port = serve_once(200, "plain text", [])
      caps = [%{kind: "http.out", params: []}]

      assert {:ok, %{status: 200, body: "plain text"}} =
               Http.get("http://localhost:#{port}/t", caps)
    end

    test "outbound requests carry a default User-Agent header" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      parent = self()

      Task.start(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
        send(parent, {:request, request})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
        )

        :gen_tcp.close(socket)
        :gen_tcp.close(listen)
      end)

      caps = [%{kind: "http.out", params: []}]
      assert {:ok, %{status: 200}} = Http.get("http://localhost:#{port}/ua", caps)

      assert_receive {:request, request}, 5_000
      assert String.downcase(request) =~ "user-agent: skein/"
    end
  end

  # A minimal one-shot HTTP/1.1 server; returns the listening port.
  defp serve_once(status, body, _opts) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    Task.start(fn ->
      {:ok, socket} = :gen_tcp.accept(listen, 5_000)
      {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)

      response =
        "HTTP/1.1 #{status} STATUS\r\ncontent-type: application/json\r\n" <>
          "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"

      :gen_tcp.send(socket, response)
      :gen_tcp.close(socket)
      :gen_tcp.close(listen)
    end)

    port
  end

  # ------------------------------------------------------------------
  # Methods and text on the wire
  # ------------------------------------------------------------------

  describe "what goes over the wire" do
    test "each verb sends its own method" do
      port = WireServer.start(fn _ -> {200, [], "ok"} end)
      url = "http://localhost:#{port}/m"

      Http.get(url, @any_host)
      Http.post(url, %{a: 1}, @any_host)
      Http.put(url, %{a: 1}, @any_host)
      Http.patch(url, %{a: 1}, @any_host)
      Http.delete(url, @any_host)

      assert ["GET", "POST", "PUT", "PATCH", "DELETE"] = Enum.map(wire(port), & &1.method)
    end

    test "a request body is sent as UTF-8" do
      port = WireServer.start(fn _ -> {200, [], "ok"} end)
      url = "http://localhost:#{port}/m"

      for send <- [&Http.post/3, &Http.put/3, &Http.patch/3] do
        assert {:ok, _} = send.(url, "é 日本", @any_host)
        assert {:ok, _} = send.(url, %{city: "日本"}, @any_host)
      end

      raw = "é 日本"
      json = ~s({"city":"日本"})
      assert [^raw, ^json, ^raw, ^json, ^raw, ^json] = Enum.map(wire(port), & &1.body)
    end

    test "a UTF-8 response body and header arrive as written" do
      port = WireServer.start(fn _ -> {200, [{"x-city", "日本"}], "日本 é"} end)

      assert {:ok, %{body: "日本 é", headers: %{"x-city" => "日本"}}} =
               Http.get("http://localhost:#{port}/", @any_host)

      assert [%{response_body: "日本 é"}] = Trace.recent_spans(1)
    end

    test "a UTF-8 error body arrives as written" do
      port = WireServer.start(fn _ -> {422, [], "prénom manquant"} end)

      assert {:error, {:status, 422, "prénom manquant"}} =
               Http.post("http://localhost:#{port}/", %{}, @any_host)
    end

    test "bytes that are not UTF-8 are read as Latin-1, so the body is still a valid string" do
      port =
        WireServer.start(fn _ -> {200, [{"x-city", <<"Montr", 0xE9, "al">>}], <<0xE9, 0xFF>>} end)

      assert {:ok, %{body: "éÿ", headers: %{"x-city" => "Montréal"}}} =
               Http.get("http://localhost:#{port}/", @any_host)
    end

    property "any UTF-8 string survives http.post and the answer" do
      port = WireServer.start(fn request -> {200, [], request.body} end)
      url = "http://localhost:#{port}/echo"

      check all(text <- string(:utf8)) do
        assert {:ok, %{body: %{"text" => ^text}}} = Http.post(url, %{text: text}, @any_host)

        # The prefix keeps the plain text from being JSON by accident.
        plain = "text " <> text
        assert {:ok, %{body: ^plain}} = Http.post(url, plain, @any_host)
        assert [_json, %{body: ^plain}] = wire(port)
      end
    end
  end

  describe "URLs" do
    test "characters a URL cannot hold are percent-encoded, and existing escapes are kept" do
      port = WireServer.start(fn _ -> {200, [], "ok"} end)
      base = "http://localhost:#{port}"

      for path <- ["/café?q=日本 1", "/caf%C3%A9/a%2Fb?expand[]=x&y=a%26b", "/x\r\nX-Evil: 1"] do
        assert {:ok, _} = Http.get(base <> path, @any_host)
      end

      assert [
               "/caf%C3%A9?q=%E6%97%A5%E6%9C%AC%201",
               "/caf%C3%A9/a%2Fb?expand%5B%5D=x&y=a%26b",
               "/x%0D%0AX-Evil:%201"
             ] = Enum.map(wire(port), & &1.target)
    end

    property "any text in a query reaches the server unchanged" do
      port = WireServer.start(fn _ -> {200, [], "ok"} end)

      # "%" starts an escape and "#" ends the query, so a program must write those as %25 and %23.
      check all(text <- string(:utf8), text = String.replace(text, ["%", "#"], "")) do
        assert {:ok, _} = Http.get("http://localhost:#{port}/x?q=#{text}", @any_host)
        assert [%{target: "/x?q=" <> sent}] = wire(port)
        assert URI.decode(sent) == text
      end
    end

    property "the host that is checked is the host that is called" do
      # Pieces that make two URL parsers disagree.
      piece =
        member_of(~w(a.test b.test user :80 : @ / \\ ? # [ ] [::1] . %2e % é) ++ [" ", "\n"])

      check all(pieces <- list_of(piece, max_length: 6)) do
        # With no capability nothing is sent: a URL we accept is Denied.
        result = Http.get("http://" <> Enum.join(pieces), [])
        [%{url: url}] = Trace.recent_spans(1)

        case result do
          {:error, {:denied, _}} ->
            {:ok, checked} = Capability.extract_host(url)
            called = url |> :uri_string.normalize([:return_map]) |> Map.fetch!(:host)
            assert checked == called

          {:error, {:invalid_request, _}} ->
            :ok
        end
      end
    end

    test "a URL that cannot be requested is InvalidRequest and says what is wrong" do
      for {url, expected} <- [
            {"api.example.com/x", "http://"},
            {"127.0.0.1:8080/x", "http://"},
            {"ftp://api.example.com/x", "http://"},
            {"http:///x", "host"},
            {"http://localhost:abc/", "host"},
            {"http://localhost\\@evil.example/", "host"},
            {"http://[::1].evil.example/", "host"},
            {"https://bücher.example/", "xn--"},
            {"http://local%68ost/", "host"},
            {"http://localhost/100%", "%25"},
            {"http://localhost/?q=5%zz", "%25"}
          ] do
        assert {:error, {:invalid_request, reason}} = Http.get(url, @any_host)
        assert reason =~ url
        assert reason =~ expected
        assert [%{kind: :http, outcome: :error}] = Trace.recent_spans(1)
      end
    end
  end

  # ------------------------------------------------------------------
  # HTTPS
  # ------------------------------------------------------------------

  describe "https" do
    @describetag :capture_log

    setup do
      key = [digest: :sha256, key: {:namedCurve, :secp256r1}]
      # subjectAltName: the certificate is good for "localhost" only.
      san = [extensions: [{:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}]]

      %{server_config: server, client_config: client} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: key, intermediates: [], peer: key ++ san},
          client_chain: %{root: key, intermediates: [], peer: key}
        })

      %{tls: Keyword.take(server, [:cert, :key]), roots: client[:cacerts]}
    end

    test "a server whose certificate nobody vouches for is refused before anything is sent",
         %{tls: tls} do
      port = WireServer.start(fn _ -> {200, [], "ok"} end, tls)

      assert {:error, :connection_failed} = Http.get("https://localhost:#{port}/", @any_host)
      assert [] = wire(port)
    end

    test "a trusted certificate is accepted for its own host name only", %{tls: tls, roots: roots} do
      trust(roots)
      port = WireServer.start(fn _ -> {200, [], "ok"} end, tls)

      assert {:ok, %{body: "ok"}} = Http.get("https://localhost:#{port}/", @any_host)
      assert {:error, :connection_failed} = Http.get("https://127.0.0.1:#{port}/", @any_host)
      assert [_only_the_first] = wire(port)
    end
  end

  # Makes `roots` the only certificate authorities this machine trusts, for one test.
  defp trust(roots) do
    path = Path.join(System.tmp_dir!(), "skein_http_ca_#{System.unique_integer([:positive])}.pem")
    entries = Enum.map(roots, &{:Certificate, &1, :not_encrypted})
    File.write!(path, :public_key.pem_encode(entries))
    :ok = :public_key.cacerts_load(path)

    on_exit(fn ->
      :public_key.cacerts_clear()
      File.rm!(path)
    end)
  end

  # The requests this server has received since the last look, oldest first.
  defp wire(port) do
    receive do
      {:wire, ^port, request} -> [request | wire(port)]
    after
      0 -> []
    end
  end

  # ------------------------------------------------------------------
  # Trace recording
  # ------------------------------------------------------------------

  describe "trace recording" do
    test "blocked request records a trace span" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]
      Http.get("https://api.blocked.com/data", capabilities)

      spans = Trace.recent_spans(10)
      assert length(spans) >= 1
      span = hd(spans)
      assert span.kind == :http
      assert span.method == :get
      assert span.outcome == :error
    end

    test "trace span includes URL" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]
      Http.get("https://api.blocked.com/data", capabilities)

      [span] = Trace.recent_spans(1)
      assert span.url == "https://api.blocked.com/data"
    end

    test "trace span includes timing" do
      capabilities = [%{kind: "http.out", params: ["api.allowed.com"]}]
      Http.get("https://api.blocked.com/data", capabilities)

      [span] = Trace.recent_spans(1)
      assert is_integer(span.duration_us)
      assert span.duration_us >= 0
    end
  end
end
