defmodule Skein.Runtime.ScriptedServer do
  @moduledoc """
  A local server that says exactly what the test tells it to say.

  Connections are kept open and served side by side. Every complete request goes
  to the test process as `{:request, port, text}` and is answered by
  `script.(number, text)`: a list of binaries to send, `{:forever, binary}`,
  `{:wait, milliseconds}` and `:close`. When the list is done, the connection waits
  for the next request.

  With `read: :head` a request counts as complete when its head is in, so that the
  answer can come before the body is sent. All other options are for TLS.
  """

  @spec start((pos_integer(), binary() -> list()), keyword()) :: :inet.port_number()
  def start(script, options \\ []) do
    test = self()
    {what, tls} = Keyword.pop(options, :read, :all)
    transport = if tls == [], do: :gen_tcp, else: :ssl
    options = [:binary, active: false, reuseaddr: true, backlog: 1024] ++ tls
    {:ok, listen} = transport.listen(0, options)
    {:ok, {_address, port}} = sockname(transport, listen)
    count = :counters.new(1, [])

    ExUnit.Callbacks.start_supervised!(
      {Task,
       fn -> accept(transport, listen, &serve(&1, &2, "", {test, port, count, script, what})) end},
      id: port
    )

    port
  end

  @doc "How many connections to this port the clients on this machine still hold open."
  @spec clients(:inet.port_number()) :: non_neg_integer()
  def clients(port) do
    Enum.count(Port.list(), &match?({:ok, {_address, ^port}}, :inet.peername(&1)))
  end

  defp sockname(:gen_tcp, listen), do: :inet.sockname(listen)
  defp sockname(:ssl, listen), do: :ssl.sockname(listen)

  # Every connection gets a process that stops with the server.
  defp accept(transport, listen, serve) do
    with {:ok, socket} <- accept_one(transport, listen) do
      pid =
        spawn_link(fn ->
          receive do: (:yours -> :ok)
          with {:ok, socket} <- handshake(transport, socket), do: serve.(transport, socket)
        end)

      :ok = transport.controlling_process(socket, pid)
      send(pid, :yours)
      accept(transport, listen, serve)
    end
  end

  defp accept_one(:gen_tcp, listen), do: :gen_tcp.accept(listen)
  defp accept_one(:ssl, listen), do: :ssl.transport_accept(listen)

  defp handshake(:gen_tcp, socket), do: {:ok, socket}
  defp handshake(:ssl, socket), do: :ssl.handshake(socket, 5_000)

  defp serve(transport, socket, seen, {test, port, count, script, what} = server) do
    case read(transport, socket, seen, what) do
      {:ok, request, rest} ->
        send(test, {:request, port, request})
        :counters.add(count, 1, 1)

        if play(script.(:counters.get(count, 1), request), transport, socket) == :open,
          do: serve(transport, socket, rest, server)

      {:error, _closed} ->
        :ok
    end
  end

  defp play([], _transport, _socket), do: :open
  defp play([:close | _], transport, socket), do: transport.close(socket)

  defp play([{:wait, milliseconds} | steps], transport, socket) do
    Process.sleep(milliseconds)
    play(steps, transport, socket)
  end

  defp play([{:forever, data}] = steps, transport, socket) do
    with :ok <- transport.send(socket, data), do: play(steps, transport, socket)
  end

  defp play([data | steps], transport, socket) do
    transport.send(socket, data)
    play(steps, transport, socket)
  end

  defp read(transport, socket, seen, what) do
    with [head, body] <- String.split(seen, "\r\n\r\n", parts: 2),
         length = if(what == :head, do: 0, else: content_length(head)),
         true <- byte_size(body) >= length do
      <<body::binary-size(^length), rest::binary>> = body
      {:ok, head <> "\r\n\r\n" <> body, rest}
    else
      _incomplete ->
        with {:ok, more} <- transport.recv(socket, 0),
             do: read(transport, socket, seen <> more, what)
    end
  end

  defp content_length(head) do
    case Regex.run(~r/^content-length: *(\d+)/im, head) do
      [_, length] -> String.to_integer(length)
      nil -> 0
    end
  end
end
