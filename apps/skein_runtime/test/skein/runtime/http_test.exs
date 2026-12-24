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
  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.Http
  alias Skein.Runtime.HttpTest.WireServer
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Replay
  alias Skein.Runtime.ScriptedServer
  alias Skein.Runtime.TestPolicy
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

    test "post/3 reports a body with no JSON form as an error, and sends nothing" do
      capabilities = [%{kind: "http.out", params: []}]

      assert {:error, {:invalid_request, reason}} =
               Http.post("https://api.example.com/x", %{bad: self()}, capabilities)

      assert reason =~ "JSON"
    end

    test "get/2 with wildcard capability allows any host" do
      # Wildcard = http.out with no params
      capabilities = [%{kind: "http.out", params: []}]
      # This will likely fail to connect but should not be blocked by capability check
      result = Http.get("https://api.example.com/data", capabilities)
      # The result will be either {:ok, _} or {:error, _} from the HTTP call,
      # but NOT a capability denial.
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

    test "outbound requests say which version of Skein they come from" do
      project = File.read!(Path.expand("../../../../../mix.exs", __DIR__))
      [_, version] = Regex.run(~r/version: "([^"]+)"/, project)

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
      assert request =~ "user-agent: skein/#{version}\r\n"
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
            {"http://josé:pw@localhost/", "user name"},
            {"http://localhost:99999/", "port"},
            {"http://localhost:0/", "port"},
            {"http://local%68ost/", "host"},
            {"http://localhost/100%", "%25"},
            {"http://localhost/50% off", "%25"},
            {"http://localhost/?q=5%zz", "%25"}
          ] do
        assert {:error, {:invalid_request, reason}} = Http.get(url, @any_host)
        # The URL as the program wrote it, not as we encoded it.
        assert reason =~ "'#{url}'"
        assert reason =~ expected
        assert [%{kind: :http, outcome: :error}] = Trace.recent_spans(1)
      end
    end
  end

  describe "a URL that is percent-encoded on the wire" do
    @written "https://api.example.com/search?q=café au lait&ids[]=1"

    test "reaches a scenario stub as the program wrote it" do
      provider = fn request -> {:ok, %{status: 200, body: request.url, headers: %{}}} end

      CapabilityStack.with_envelope(
        %{tool: "T", providers: %{"http.out" => provider}, nested: %{}},
        fn -> assert {:ok, %{body: @written}} = Http.get(@written, @any_host) end
      )
    end

    test "matches a recorded URL that is not encoded" do
      event = %{"kind" => "http", "method" => "GET", "status" => 200, "response_body" => "ok"}

      for recorded <- [@written, URI.encode(@written)] do
        Replay.with_replay([Map.put(event, "url", recorded)], fn ->
          assert {:ok, %{body: "ok"}} = Http.get(@written, @any_host)
        end)
      end

      assert_raise Skein.Runtime.ReplayError,
                   ~r{recorded: http.get https://api.example.com/other},
                   fn ->
                     Replay.with_replay(
                       [Map.put(event, "url", "https://api.example.com/other")],
                       fn ->
                         Http.get(@written, @any_host)
                       end
                     )
                   end
    end
  end

  # ------------------------------------------------------------------
  # Redirects
  # ------------------------------------------------------------------

  # The same local server is reachable as "localhost" and as "127.0.0.1". To the
  # permission check these are two hosts.
  describe "redirects" do
    @localhost_only [%{kind: "http.out", params: ["localhost"]}]
    @both_hosts [%{kind: "http.out", params: ["localhost", "127.0.0.1"]}]

    test "a GET follows a redirect to a declared host" do
      for status <- [301, 302, 303, 307, 308] do
        target = target_server()
        port = redirect_server(status, "http://127.0.0.1:#{target}/final")

        assert {:ok, %{status: 200, body: "arrived"}} =
                 Http.get("http://localhost:#{port}/start", @both_hosts)

        assert [%{method: "GET", target: "/final"}] = wire(target)
      end
    end

    test "a redirect to an undeclared host is denied, and that host is never contacted" do
      target = target_server()
      port = redirect_server(302, "http://127.0.0.1:#{target}/secret")

      assert {:error, {:denied, reason}} =
               Http.get("http://localhost:#{port}/start", @localhost_only)

      assert reason =~ "'127.0.0.1' not declared"
      assert reason =~ "'localhost' answered GET with this 302 redirect"
      assert [] = wire(target)
    end

    test "every hop is checked, not only the first" do
      target = target_server()
      second = redirect_server(302, "http://127.0.0.1:#{target}/secret")
      first = redirect_server(302, "http://localhost:#{second}/next")

      assert {:error, {:denied, reason}} = Http.get("http://localhost:#{first}/", @localhost_only)
      assert reason =~ "'127.0.0.1' not declared"
      assert [_] = wire(second)
      assert [] = wire(target)
    end

    test "a relative Location, also with raw UTF-8 in it, stays on the same host" do
      for {location, expected} <- [
            {"/final?a=1", "/final?a=1"},
            {"next", "/dir/next"},
            {"../up", "/up"},
            {"/café", "/caf%C3%A9"}
          ] do
        port =
          WireServer.start(fn
            %{target: "/dir/start"} -> {302, [{"location", location}], ""}
            _ -> {200, [], "arrived"}
          end)

        assert {:ok, %{body: "arrived"}} =
                 Http.get("http://localhost:#{port}/dir/start", @localhost_only)

        assert [_, %{target: ^expected}] = wire(port)
      end
    end

    test "a 303 answer to any method is followed with a GET that has no body" do
      for {method, call} <- [
            {"POST", &Http.post(&1, %{a: 1}, @both_hosts)},
            {"PUT", &Http.put(&1, %{a: 1}, @both_hosts)},
            {"PATCH", &Http.patch(&1, %{a: 1}, @both_hosts)},
            {"DELETE", &Http.delete(&1, @both_hosts)}
          ] do
        target = target_server()
        port = redirect_server(303, "http://127.0.0.1:#{target}/final")

        assert {:ok, %{body: "arrived"}} = call.("http://localhost:#{port}/start")
        assert [%{method: ^method}] = wire(port)
        assert [%{method: "GET", target: "/final", body: ""}] = wire(target)
      end
    end

    test "when a 303 leads to an undeclared host, the denial says that the write was answered" do
      target = target_server()
      port = redirect_server(303, "http://127.0.0.1:#{target}/final")

      assert {:error, {:denied, reason}} =
               Http.post("http://localhost:#{port}/start", %{a: 1}, @localhost_only)

      assert reason =~ "'127.0.0.1' not declared"
      assert reason =~ "'localhost' answered POST with this 303 redirect"
      assert [] = wire(target)
    end

    test "a refusal further on still says that the write was answered" do
      target = target_server()
      second = redirect_server(302, "http://127.0.0.1:#{target}/final")
      first = redirect_server(303, "http://localhost:#{second}/status")
      loop = WireServer.start(fn _ -> {303, [{"location", "/again"}], ""} end)

      for port <- [first, loop] do
        assert {:error, {:denied, reason}} =
                 Http.post("http://localhost:#{port}/pay", %{a: 1}, @localhost_only)

        assert reason =~ "'localhost' answered GET with this"
        assert reason =~ "The POST before it was answered with a 303 redirect"
        assert [%{method: "POST"} | _] = wire(port)
      end

      assert [] = wire(target)
    end

    test "any other redirect of a write comes back to the program, and nothing is sent again" do
      for status <- [301, 302, 307, 308],
          call <- [
            &Http.post(&1, %{a: 1}, @both_hosts),
            &Http.put(&1, %{a: 1}, @both_hosts),
            &Http.patch(&1, %{a: 1}, @both_hosts),
            &Http.delete(&1, @both_hosts)
          ] do
        target = target_server()
        port = redirect_server(status, "http://127.0.0.1:#{target}/final")

        assert {:error, {:status, ^status, "moved"}} = call.("http://localhost:#{port}/start")
        assert [] = wire(target)
      end
    end

    test "a 3xx that is not a redirect, or names no place to go, is Err(Status)" do
      target = target_server()

      for {status, headers} <- [
            {300, [{"location", "http://127.0.0.1:#{target}/"}]},
            {304, [{"location", "http://127.0.0.1:#{target}/"}]},
            {305, [{"location", "http://127.0.0.1:#{target}/"}]},
            {302, []}
          ] do
        port = WireServer.start(fn _ -> {status, headers, ""} end)

        assert {:error, {:status, ^status, ""}} =
                 Http.get("http://localhost:#{port}/", @both_hosts)
      end

      assert [] = wire(target)
    end

    test "five redirects are followed and a sixth is not" do
      port =
        WireServer.start(fn
          %{target: "/0"} -> {200, [], "arrived"}
          %{target: "/" <> n} -> {302, [{"location", "/#{String.to_integer(n) - 1}"}], ""}
        end)

      assert {:ok, %{body: "arrived"}} = Http.get("http://localhost:#{port}/5", @localhost_only)
      assert length(wire(port)) == 6

      assert {:error, {:denied, reason}} = Http.get("http://localhost:#{port}/6", @localhost_only)
      assert reason =~ "5 redirects"
      assert reason =~ "localhost"
      assert length(wire(port)) == 6
    end

    test "a Location that is not an http URL is InvalidRequest and names who sent it" do
      port = redirect_server(302, "ftp://files.example/x")

      assert {:error, {:invalid_request, reason}} =
               Http.get("http://localhost:#{port}/", @any_host)

      assert reason =~ "ftp://files.example/x"
      assert reason =~ "'localhost' answered GET with this 302 redirect"
    end

    test "each request has its own span, so the trace names every host that was called" do
      target = target_server()
      final = "http://127.0.0.1:#{target}/final"
      port = redirect_server(302, final)
      start = "http://localhost:#{port}/start"

      Http.get(start, @both_hosts)

      assert [
               %{method: :get, url: ^final, status: 200, outcome: :ok, redirected_from: ^start},
               %{method: :get, url: ^start, status: 302, outcome: :ok} = first
             ] = Trace.recent_spans(10)

      refute Map.has_key?(first, :redirected_from)
      assert first.redirected_to == final

      Trace.clear()
      Http.get(start, @localhost_only)

      assert [%{url: ^final, outcome: :error}, %{url: ^start, status: 302}] =
               Trace.recent_spans(10)
    end

    test "under skein test, a hop is blocked unless its host is allowed too" do
      target = target_server()
      port = redirect_server(302, "http://127.0.0.1:#{target}/final")
      url = "http://localhost:#{port}/start"

      error =
        assert_raise LiveEffectError, fn ->
          TestPolicy.with_policy([allow_live: [{"http.out", "localhost"}]], fn ->
            Http.get(url, @any_host)
          end)
        end

      assert error.scope == "127.0.0.1"
      assert [] = wire(target)

      allow = [{"http.out", "localhost"}, {"http.out", "127.0.0.1"}]

      TestPolicy.with_policy([allow_live: allow], fn ->
        assert {:ok, %{body: "arrived"}} = Http.get(url, @any_host)
      end)
    end

    test "a recorded redirect replays the same, with the servers gone" do
      target = target_server()
      port = redirect_server(302, "http://127.0.0.1:#{target}/final")
      url = "http://localhost:#{port}/start"

      assert {:ok, response} = Http.get(url, @both_hosts)
      # A refused hop was never sent, so it must not take a place in the replay.
      assert {:error, {:denied, denied}} = Http.get(url, @localhost_only)
      assert {:ok, ^response} = Http.get("http://127.0.0.1:#{target}/final", @both_hosts)

      trace = exported_trace()
      stop_supervised!(target)
      stop_supervised!(port)

      Replay.with_replay(trace, fn ->
        assert {:ok, ^response} = Http.get(url, @both_hosts)
        assert {:error, {:denied, ^denied}} = Http.get(url, @localhost_only)
        assert {:ok, ^response} = Http.get("http://127.0.0.1:#{target}/final", @both_hosts)
      end)
    end

    test "a recording in which a redirect was not followed replays as it was recorded" do
      # Older versions gave these answers to the program and did not follow them.
      event = fn method, path, status, location ->
        %{
          "kind" => "http",
          "method" => method,
          "url" => "http://localhost" <> path,
          "status" => status,
          "response_body" => path,
          "response_headers" => %{"location" => location}
        }
      end

      trace = [
        event.("put", "/orders/1", 303, "/orders/1/status"),
        event.("get", "/loop", 302, "/loop"),
        event.("get", "/fine", 200, "/unused")
      ]

      Replay.with_replay(trace, fn ->
        assert {:error, {:status, 303, "/orders/1"}} =
                 Http.put("http://localhost/orders/1", %{a: 1}, @localhost_only)

        assert {:error, {:status, 302, "/loop"}} =
                 Http.get("http://localhost/loop", @localhost_only)

        assert {:ok, %{body: "/fine"}} = Http.get("http://localhost/fine", @localhost_only)
      end)
    end

    test "the time limit covers the whole call, not each hop" do
      Application.put_env(:skein_runtime, :http_timeout_ms, 400)
      on_exit(fn -> Application.delete_env(:skein_runtime, :http_timeout_ms) end)

      # Each hop is well within the limit; five of them are not.
      port =
        WireServer.start(fn
          %{target: "/0"} ->
            {200, [], "arrived"}

          %{target: "/" <> n} ->
            Process.sleep(150)
            {302, [{"location", "/#{String.to_integer(n) - 1}"}], ""}
        end)

      assert {:error, :timeout} = Http.get("http://localhost:#{port}/5", @localhost_only)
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

    test "a server that offers only old ciphers is refused", %{tls: tls, roots: roots} do
      trust(roots)

      # Erlang still has this one, and does not use it unless it is told to.
      old = %{cipher: :aes_128_cbc, key_exchange: :ecdhe_ecdsa, mac: :sha, prf: :default_prf}
      assert old in :ssl.cipher_suites(:all, :"tlsv1.2")
      tls = [versions: [:"tlsv1.2"], ciphers: [old]] ++ tls
      port = WireServer.start(fn _ -> {200, [], "ok"} end, tls)

      assert {:error, :connection_failed} = Http.get("https://localhost:#{port}/", @any_host)
      assert [] = wire(port)
    end

    test "sends one request, and does not wait for the server to close the connection",
         %{tls: tls, roots: roots} do
      trust(roots)
      busy = "HTTP/1.1 503 Busy\r\nretry-after: 1\r\ncontent-length: 4\r\n\r\nbusy"

      # This server keeps the connection open after its answer.
      for {steps, expected} <- [
            {[busy], {:status, 503, "busy"}},
            {[:close], :connection_failed}
          ] do
        port = ScriptedServer.start(fn _number, _request -> steps end, tls)

        {microseconds, result} =
          :timer.tc(fn -> Http.post("https://localhost:#{port}/", %{a: 1}, @any_host) end)

        assert {:error, expected} == result
        assert microseconds < 900_000
        assert_receive {:request, ^port, "POST / " <> _}
        refute_receive {:request, ^port, _}, 50
      end
    end

    test "an answer that comes before the request is sent does not wait for that",
         %{tls: tls, roots: roots} do
      trust(roots)
      large = String.duplicate("x", 20_000_000)
      busy = "HTTP/1.1 503 Busy\r\nconnection: close\r\ncontent-length: 4\r\n\r\nbusy"
      steps = [busy, {:wait, :infinity}]
      port = ScriptedServer.start(fn _, _ -> steps end, [read: :head] ++ tls)

      {microseconds, result} =
        :timer.tc(fn -> Http.post("https://localhost:#{port}/", large, @any_host) end)

      assert {:error, {:status, 503, "busy"}} = result
      assert microseconds < 3_000_000
    end

    test "the time limit holds when the server does not read the request",
         %{tls: tls, roots: roots} do
      trust(roots)
      Application.put_env(:skein_runtime, :http_timeout_ms, 1_000)
      on_exit(fn -> Application.delete_env(:skein_runtime, :http_timeout_ms) end)

      {:ok, listen} = :ssl.listen(0, [:binary, active: false, recbuf: 1_000] ++ tls)
      {:ok, {_address, port}} = :ssl.sockname(listen)

      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :ssl.transport_accept(listen)
           {:ok, _socket} = :ssl.handshake(socket)
           Process.sleep(:infinity)
         end}
      )

      body = String.duplicate("x", 20_000_000)

      {microseconds, result} =
        :timer.tc(fn -> Http.post("https://localhost:#{port}/", body, @any_host) end)

      assert {:error, :timeout} = result
      assert microseconds < 2_500_000
    end

    test "a redirect from https to http is refused", %{tls: tls, roots: roots} do
      trust(roots)
      target = target_server()
      location = "http://localhost:#{target}/final"
      port = WireServer.start(fn _ -> {302, [{"location", location}], ""} end, tls)

      assert {:error, {:denied, reason}} = Http.get("https://localhost:#{port}/", @any_host)
      assert reason =~ "https to http"
      assert reason =~ "localhost"
      assert [] = wire(target)
    end

    test "a redirect from http to https is followed", %{tls: tls, roots: roots} do
      trust(roots)
      secure = WireServer.start(fn _ -> {200, [], "secure"} end, tls)
      port = redirect_server(301, "https://localhost:#{secure}/")

      assert {:ok, %{body: "secure"}} = Http.get("http://localhost:#{port}/", @any_host)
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

  defp target_server do
    WireServer.start(fn _ -> {200, [], "arrived"} end)
  end

  defp redirect_server(status, location) do
    WireServer.start(fn _ -> {status, [{"location", location}], "moved"} end)
  end

  # The requests this server has received since the last look, oldest first.
  defp wire(port) do
    receive do
      {:wire, ^port, request} -> [request | wire(port)]
    after
      0 -> []
    end
  end

  # The recorded spans as `skein trace` and a golden file hold them: JSON, oldest first.
  defp exported_trace do
    Trace.recent_spans(100)
    |> Enum.reverse()
    |> Enum.map(&Map.delete(&1, :_key))
    |> Jason.encode!()
    |> Jason.decode!()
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
