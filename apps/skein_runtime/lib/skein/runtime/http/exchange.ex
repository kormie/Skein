defmodule Skein.Runtime.Http.Exchange do
  @moduledoc """
  Sends one HTTP request over a new connection and reads the answer.

  This is the place that keeps the promise of `http.*`: a request is sent once.
  Nothing here tries again, whatever the server answers and whenever the
  connection drops.

  Connections are not kept for the next request, because reuse works against that
  promise. A server may close a kept connection just when the next request goes
  out. A client then has to repeat a request that may have been received, or
  report a failure that a new connection would not have had. Without a pool, calls
  also never wait for each other. The price is a new TCP and TLS handshake for
  each request.

  The protocol is left to Mint, which does what it is told and nothing by itself:
  no retry, no redirect, no decompression.
  """

  defmodule Socket do
    @moduledoc false
    # How a connection ends: together with its process, and never before the answer is
    # handed over.
    #
    # It is opened with `linger: {true, 0}`, so what is not sent by then is dropped.
    # Without that, an upload goes on after the program got `Timeout`.
    #
    # Mint reads the answer through this module. When the answer is complete, Mint
    # closes the connection first and hands the answer over after that. With TLS,
    # closing waits until the request is sent, and a server that refuses a large upload
    # may never read the rest. So here `close/1` does nothing.
    require Record

    defguardp is_tls(socket) when Record.is_record(socket, :sslsocket)

    @spec close(Mint.Types.socket()) :: :ok
    def close(_socket), do: :ok

    @spec recv(Mint.Types.socket(), non_neg_integer(), timeout()) ::
            {:ok, binary()} | {:error, Mint.TransportError.t()}
    def recv(socket, count, timeout) when is_tls(socket),
      do: Mint.Core.Transport.SSL.recv(socket, count, timeout)

    def recv(socket, count, timeout),
      do: Mint.Core.Transport.TCP.recv(socket, count, timeout)

    defdelegate wrap_error(reason), to: Mint.Core.Transport.TCP

    # With `linger` the server also loses what it has received and not read yet. If the
    # whole request is sent, that would be wrong: a server may answer first and read
    # the body later. If a part is not sent, the server has answered without it.
    @spec end_normally_if_sent(Mint.Types.socket()) :: term()
    def end_normally_if_sent(socket) do
      inet = if is_tls(socket), do: :ssl, else: :inet

      with {:ok, [send_pend: 0]} <- inet.getstat(socket, [:send_pend]),
           do: inet.setopts(socket, linger: {false, 0})
    end
  end

  # TCP and TLS each get this long.
  @connect_timeout_ms 10_000
  @tls_versions [:"tlsv1.3", :"tlsv1.2"]

  @type answer :: %{status: 100..999, headers: [{binary(), binary()}], body: binary()}
  @type error :: :timeout | :connection_failed | :no_certificate_authorities

  @doc """
  Sends one request to an http or https `uri` and returns the complete answer.

  `deadline` is in monotonic milliseconds. When it passes, the result is
  `{:error, :timeout}`, also if a part of the answer is in. Every other failure of
  the connection is `:connection_failed`. Neither of the two says if the server
  received the request.
  """
  @spec run(String.t(), URI.t(), [{String.t(), String.t()}], binary() | nil, integer()) ::
          {:ok, answer()} | {:error, error()}
  def run(method, %URI{} = uri, headers, body, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      time_left when time_left > 0 ->
        within(time_left, fn -> exchange(method, uri, headers, body) end)

      _no_time_left ->
        {:error, :timeout}
    end
  end

  # The connection belongs to a process of its own. When the time is up, that
  # process is stopped, whatever it waits for: a name lookup, a TLS handshake, or a
  # server that does not read. The connection ends after the process, so the caller
  # does not wait for that either. What is not sent by then is dropped: with http at
  # once, with https at most 10 seconds later, because Erlang first tries to end the
  # TLS session.
  defp within(time_left, exchange) do
    task = Task.async(exchange)
    answer = Task.yield(task, time_left) || Task.shutdown(task, :brutal_kill)

    # A caller that traps exits, as an HTTP handler does, must not get a message
    # about a process that it does not know.
    Process.unlink(task.pid)

    receive do
      {:EXIT, pid, _reason} when pid == task.pid -> :ok
    after
      0 -> :ok
    end

    case answer do
      {:ok, answer} -> answer
      nil -> {:error, :timeout}
      {:exit, reason} -> exit(reason)
    end
  end

  defp exchange(method, uri, headers, body) do
    # RFC 9112: a client that does not keep connections must say so.
    headers = [{"connection", "close"} | headers]

    with {:ok, conn} <- connect(uri),
         {:ok, conn, _ref} <- Mint.HTTP.request(conn, method, target(uri), headers, body) do
      conn = %{conn | transport: Socket}
      answer = read(conn, conn, %{})
      Socket.end_normally_if_sent(Mint.HTTP.get_socket(conn))
      answer
    else
      {:error, :no_certificate_authorities} -> {:error, :no_certificate_authorities}
      _failure -> {:error, :connection_failed}
    end
  end

  defp connect(uri) do
    scheme = if uri.scheme == "https", do: :https, else: :http

    with {:ok, tls} <- tls_options(scheme) do
      # `nodelay`: the request follows the TLS handshake at once. Without it, TCP
      # first waits for the server to confirm the handshake, about 40 milliseconds.
      Mint.HTTP.connect(scheme, uri.host, uri.port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: [timeout: @connect_timeout_ms, nodelay: true, linger: {true, 0}] ++ tls
      )
    end
  end

  # Mint checks the server's certificate chain and host name. It is given the
  # operating system's authorities, and the ciphers that Erlang/OTP uses by
  # default: Mint's own list still has RC4 and DES.
  defp tls_options(:http), do: {:ok, []}

  defp tls_options(:https) do
    with {:ok, authorities} <- certificate_authorities() do
      ciphers = Enum.flat_map(@tls_versions, &:ssl.cipher_suites(:default, &1))
      {:ok, [cacerts: authorities, versions: @tls_versions, ciphers: ciphers]}
    end
  end

  defp certificate_authorities do
    {:ok, :public_key.cacerts_get()}
  rescue
    ErlangError -> {:error, :no_certificate_authorities}
  end

  # `sent` is the connection as it was before any answer came in.
  defp read(conn, sent, answer) do
    conn |> Mint.HTTP.recv(0, :infinity) |> collect(sent, answer)
  end

  defp collect({:error, _conn, _reason, _parts}, _sent, _answer), do: {:error, :connection_failed}

  defp collect({:ok, conn, parts}, sent, answer) do
    answer = Enum.reduce(parts, answer, &add/2)

    cond do
      Enum.any?(parts, &encoded?/1) ->
        {:error, :connection_failed}

      not match?({:done, _ref}, List.last(parts)) ->
        read(conn, sent, answer)

      # An interim answer, such as 103 Early Hints: the real one comes after it on
      # the same connection. Mint takes it for the end of the exchange, so go on
      # with the connection as it was, and with the bytes that Mint already holds.
      answer.status in 100..199 and answer.status != 101 ->
        %{sent | buffer: conn.buffer}
        |> Mint.HTTP.stream({:tcp, Mint.HTTP.get_socket(sent), ""})
        |> collect(sent, %{})

      true ->
        {:ok, %{answer | body: IO.iodata_to_binary(answer.body)}}
    end
  end

  # An encoding for the transport, such as `gzip, chunked`, that we did not ask for.
  # Mint does not undo it: the program would get the chunks as they were sent, and
  # could not see that an answer is cut off.
  defp encoded?({:headers, _ref, headers}) do
    encodings =
      for {"transfer-encoding", value} <- headers,
          encoding <- value |> String.downcase() |> String.split([",", " ", "\t"], trim: true),
          uniq: true,
          do: encoding

    encodings not in [[], ["chunked"], ["identity"]]
  end

  defp encoded?(_part), do: false

  defp add({:status, _ref, status}, _answer), do: %{status: status, headers: [], body: []}
  # A chunked answer can have more headers after the body.
  defp add({:headers, _ref, headers}, answer), do: %{answer | headers: answer.headers ++ headers}
  defp add({:data, _ref, data}, answer), do: %{answer | body: [answer.body | data]}
  defp add({:done, _ref}, answer), do: answer

  defp target(%URI{path: path, query: nil}), do: path || "/"
  defp target(%URI{path: path, query: query}), do: "#{path || "/"}?#{query}"
end
