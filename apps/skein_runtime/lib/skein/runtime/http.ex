defmodule Skein.Runtime.Http do
  @moduledoc """
  Runtime HTTP client for Skein effect calls.

  Every call is:
  1. Checked against the module's declared capabilities
  2. Traced with timing, metadata, and outcome
  3. Returns `{:ok, %HttpResponse}` or `{:error, <HttpError>}`

  ## One call, one request

  A call sends its request once. It is never repeated, whatever the server answers
  and whenever the connection drops: only the program knows if a payment may be
  made twice. `Skein.Runtime.Http.Exchange` keeps this promise.

  ## Redirects

  A GET follows a redirect, at most 5 times. So does any other method when the
  answer is 303, which turns the next request into a GET. Each hop is treated as
  if the program had made that call itself: the same capability check, the same
  `skein test` policy, the same replay, and a trace span of its own.

  Any other redirect of a POST, PUT, PATCH or DELETE comes back to the program as
  `Status(code, body)`, because only the program knows if it may write again.

  ## Text

  Skein strings are UTF-8, and bodies are sent and received as UTF-8. In a URL,
  characters after the host that a URL cannot carry are percent-encoded before the
  call. A `%` that does not start an escape is refused, because it may be a mistake.

  A body is never unpacked. We do not ask for a compressed one, and if a server
  sends it all the same, the program gets the packed bytes, one character for each
  byte, and the header `content-encoding`.

  ## Headers

  The names are in lower case. The values of a header that is repeated are joined
  with `", "`. A cookie can have that text inside it, so the values of `set-cookie`
  are joined with a line break, which no header can hold. A `location` is one URL,
  so only the first one is kept.

  ## Result shape (spec §6.1)

  `http.<verb>` returns `Result[HttpResponse, HttpError]`:

  - **2xx success** (`{:ok, %{status, body, headers}}`) — `status` is the
    integer code, `headers` is a `Map[String, String]`, and `body` is the
    JSON-decoded value when the response parses as a JSON object/array,
    otherwise the raw body string. Wire keys inside `body` stay strings (they
    are arbitrary data, never interned as atoms).
  - **Non-2xx** (`{:error, {:status, code, body}}`) — the spec `HttpError`
    `Status(code, body)` variant, which the caller can `match` on to react to
    upstream 4xx/5xx instead of getting an opaque raise (skein-testing#22).
  - **Transport failure** (`{:error, error}`) — no complete response came.
    `error` is `:timeout` (lowered `Timeout`) or `:connection_failed` (lowered
    `ConnectionFailed`). The server may have received the request all the same.
  - **Not sent** — `{:error, {:denied, reason}}` when the call, or a redirect of
    it, is not allowed or the server of an https URL cannot be checked, and
    `{:error, {:invalid_request, reason}}` when the URL or the body cannot be sent.

  This module is called by compiled Skein code — the codegen emits calls
  like `Skein.Runtime.Http.get(url, capabilities)`.
  """

  alias Skein.Runtime.Capability
  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.Http.Exchange
  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.LiveEffectError
  alias Skein.Runtime.Replay
  alias Skein.Runtime.TestPolicy
  alias Skein.Runtime.Trace

  @max_redirects 5

  # For the whole call, redirects included. The application setting
  # `:http_timeout_ms` overrides it.
  @timeout_ms 30_000

  @doc """
  Performs an HTTP GET request.

  Returns `{:ok, %{status, body, headers}}` or `{:error, <HttpError>}`.
  """
  @spec get(String.t(), [map()]) :: {:ok, map()} | {:error, term()}
  def get(url, capabilities) when is_binary(url) and is_list(capabilities) do
    execute(:get, url, nil, capabilities)
  end

  @doc """
  Performs an HTTP POST request.

  A string is sent as it is, and anything else as JSON. Compiled code has written
  the body already, since only the compiler knows how the enums in it are written
  (`Skein.Runtime.JsonSchema.encode_body/2`).

  Returns `{:ok, %{status, body, headers}}` or `{:error, <HttpError>}`.
  """
  @spec post(String.t(), term(), [map()]) :: {:ok, map()} | {:error, term()}
  def post(url, body, capabilities) when is_binary(url) and is_list(capabilities),
    do: send_body(:post, url, body, capabilities)

  @doc """
  Performs an HTTP PUT request.

  Accepts the same bodies as `post/3`.

  Returns `{:ok, %{status, body, headers}}` or `{:error, <HttpError>}`.
  """
  @spec put(String.t(), term(), [map()]) :: {:ok, map()} | {:error, term()}
  def put(url, body, capabilities) when is_binary(url) and is_list(capabilities),
    do: send_body(:put, url, body, capabilities)

  @doc """
  Performs an HTTP PATCH request.

  Accepts the same bodies as `post/3`.

  Returns `{:ok, %{status, body, headers}}` or `{:error, <HttpError>}`.
  """
  @spec patch(String.t(), term(), [map()]) :: {:ok, map()} | {:error, term()}
  def patch(url, body, capabilities) when is_binary(url) and is_list(capabilities),
    do: send_body(:patch, url, body, capabilities)

  @doc """
  Performs an HTTP DELETE request.

  Returns `{:ok, %{status, body, headers}}` or `{:error, <HttpError>}`.
  """
  @spec delete(String.t(), [map()]) :: {:ok, map()} | {:error, term()}
  def delete(url, capabilities) when is_binary(url) and is_list(capabilities) do
    execute(:delete, url, nil, capabilities)
  end

  # ------------------------------------------------------------------
  # Internal
  # ------------------------------------------------------------------

  defp method_string(method), do: method |> Atom.to_string() |> String.upcase()

  # The host used as the `http.out` block scope, matching the capability check's
  # host extraction so `--allow-live http.out:<host>` lines up with declarations.
  defp host(url) do
    case Capability.extract_host(url) do
      {:ok, host} -> host
      {:error, _} -> url
    end
  end

  # Compiled code has tried to write the body, and passed the error on.
  defp send_body(_method, _url, %JsonSchema.EncodeError{message: message}, _capabilities),
    do: {:error, {:invalid_request, message}}

  defp send_body(method, url, text, capabilities) when is_binary(text),
    do: execute(method, url, text, capabilities)

  defp send_body(method, url, body, capabilities),
    do: send_body(method, url, JsonSchema.encode_body(body), capabilities)

  defp execute(method, url, body, capabilities) do
    send_request(
      %{
        method: method,
        url: encode_url(url),
        # As the program, or later the redirect, wrote it.
        written_url: url,
        first_method: method,
        body: body,
        redirect: nil,
        redirects: 0,
        deadline: now_ms() + Application.get_env(:skein_runtime, :http_timeout_ms, @timeout_ms)
      },
      capabilities
    )
  end

  # Sends one request. A redirect comes back here as a new request, so there is
  # no way to reach a host without passing the checks below.
  defp send_request(request, capabilities) do
    result =
      Trace.with_recorded_span(span(request), fn ->
        with :ok <- check_url(request),
             :ok <- check_redirect(request),
             :ok <- check_capability(request.url, capabilities) do
          dispatch(request)
        else
          # `not_sent` tells replay that there is no recorded answer to serve.
          {:error, {variant, reason}} ->
            {{:error, {variant, reason <> redirected_by(request)}}, %{not_sent: true}}
        end
      end)

    case result do
      {:redirect, next} -> send_request(next, capabilities)
      result -> result
    end
  end

  # What was sent and what came back is recorded, so that a golden test can compare the
  # one and give the other. The headers that we send are not: they can hold a password.
  defp span(%{method: method, url: url, body: body, redirect: redirect}) do
    %{kind: :http, method: method, url: url}
    |> put_present(:request_body, body)
    |> put_present(:redirected_from, redirect && redirect.from)
  end

  defp put_present(span, _field, nil), do: span
  defp put_present(span, field, value), do: Map.put(span, field, value)

  # Names the answer that sent us here. After a 303 the program must be able to
  # tell that its write was received, although the call as a whole is refused.
  defp redirected_by(%{redirect: nil}), do: ""

  defp redirected_by(%{redirect: %{from: from, method: method, status: status}} = request) do
    answer = ". '#{host(from)}' answered #{method_string(method)} with this #{status} redirect"

    # Only a 303 turns another method into a GET.
    if method == request.first_method,
      do: answer,
      else:
        answer <>
          ". The #{method_string(request.first_method)} before it was answered with a 303 redirect"
  end

  # `URI.new/1` is the strict parser that `do_request/1` uses too. The capability
  # check has a more lenient one, so a URL that the two read differently is refused:
  # the host we check must be the host that is called.
  defp check_url(%{url: url, written_url: written_url}) do
    {called_host, port} =
      case URI.new(url) do
        {:ok, uri} -> {uri.host || "", uri.port}
        {:error, _part} -> {:malformed, nil}
      end

    advice =
      cond do
        not (url =~ ~r{\Ahttps?://}i) ->
          "It must start with http:// or https://"

        # Only the part before the path can still hold these: the rest is encoded by now.
        url =~ ~r/[^\x00-\x7F]/ ->
          "Before the path it must be ASCII: write an international host name as xn--..., " <>
            "and percent-encode a user name"

        called_host == "" ->
          "It names no host"

        called_host != host(url) or port not in 1..65_535 ->
          "Check the host and port"

        called_host =~ "%" ->
          "Write the host name without % escapes"

        url =~ ~r/%(?![0-9A-Fa-f]{2})/ ->
          "Write a percent sign as %25"

        true ->
          nil
      end

    if advice,
      do:
        {:error,
         {:invalid_request, "'#{written_url}' is not a URL that can be requested. #{advice}"}},
      else: :ok
  end

  defp check_redirect(%{redirects: redirects, url: url}) when redirects > @max_redirects do
    {:error, {:denied, "Stopped after #{@max_redirects} redirects, before calling #{url}"}}
  end

  defp check_redirect(%{redirect: %{from: from}, url: url}) do
    if URI.parse(from).scheme == "https" and URI.parse(url).scheme == "http",
      do: {:error, {:denied, "A redirect from https to http is not followed: #{url}"}},
      else: :ok
  end

  defp check_redirect(_request), do: :ok

  defp check_capability(url, capabilities) do
    with {:error, reason} <- Capability.check_http(url, capabilities) do
      {:error, {:denied, reason}}
    end
  end

  @doc """
  Percent-encodes what a URL cannot carry.

  A URL is ASCII on the wire. After the host, a character that a URL cannot carry
  is written as the percent-encoded bytes of its UTF-8 form. Escapes that are
  already there are not encoded again. Works on a relative URL too.
  """
  @spec encode_url(String.t()) :: String.t()
  def encode_url(url) when is_binary(url) do
    [origin, rest] =
      Regex.run(~r{\A((?:[A-Za-z][A-Za-z0-9+.-]*:)?//[^/?#]*)?(.*)\z}s, url,
        capture: :all_but_first
      )

    origin <> URI.encode(rest, &(&1 == ?% or (&1 not in ~c"[]" and URI.char_unescaped?(&1))))
  end

  # Resolution order: a scenario `implement` provider for this host wins; then
  # an active replay context serves recorded
  # responses; otherwise the live network. The recorded event must match the
  # live call's method and URL — divergence is a clear error. A provider sees the
  # URL as the program wrote it, so a scenario can compare it with that text.
  defp dispatch(%{method: method, written_url: url, body: body} = request) do
    case CapabilityStack.resolve("http.out", host(request.url)) do
      {:implement, provider} ->
        provider_request = %{method: method_string(method), url: url, headers: %{}, body: body}
        implemented_result(provider.(provider_request))

      {:not_for, hosts} ->
        raise LiveEffectError.no_stand_in("http.out", host(request.url), hosts)

      :no_provider ->
        dispatch_replay_or_live(request)
    end
  end

  defp dispatch_replay_or_live(%{method: method, url: url, body: body} = request) do
    case Replay.next_response(:http, %{method: method, url: url, request_body: body}) do
      :no_replay ->
        # Under `skein test`, an outbound request with no implement/replay is
        # blocked unless the host was explicitly allowed — raising so a program's
        # own error handling cannot swallow it and let an offline test pass.
        if TestPolicy.block_live?("http.out", host(url)) do
          raise LiveEffectError.new("http.out", host(url))
        end

        do_request(request)

      {:ok, recorded} ->
        {recorded_result(request, recorded), %{replayed: true}}
    end
  end

  # A provider stands in for the server, so its response takes the same path as
  # one that came over the network: the body is written as text and read back.
  # Otherwise a program could pass its tests and fail against a real service.
  defp implemented_result({:ok, %{status: status, body: body} = response}) do
    text = if is_binary(body), do: body, else: body |> JsonSchema.encode() |> Jason.encode!()
    headers = response |> Map.get(:headers, %{}) |> JsonSchema.encode() |> normalize_headers()
    extra = %{status: status, response_body: text, response_headers: headers, implemented: true}
    {classify_response(status, text, headers), extra}
  end

  defp implemented_result(other), do: {other, %{implemented: true}}

  # Replayed responses reconstruct the spec Result from the recorded
  # status/body/headers. A redirect leads to the next recorded event, but only if
  # the recording shows that it was followed: older recordings hold redirects that
  # went to the program as Status. A call that got no answer has no status.
  defp recorded_result(request, %{"status" => status} = recorded) when status != nil do
    body = recorded["response_body"] || ""
    headers = recorded["response_headers"] || %{}

    if recorded["redirected_to"],
      do: answer(request, status, body, headers),
      else: classify_response(status, body, headers)
  end

  # Written by a person: without this, the body would look like no answer at all.
  defp recorded_result(request, %{"response_body" => body}) when body != nil do
    Replay.fail(
      "The recording of http.#{request.method} #{request.url} has a 'response_body' " <>
        "and no 'status'."
    )
  end

  defp recorded_result(_request, recorded), do: {:error, recorded_error(recorded)}

  defp recorded_error(%{"error" => "Timeout"}), do: :timeout
  defp recorded_error(%{"error" => "ConnectionFailed"}), do: :connection_failed

  # Older recordings do not name the error. They gave every call 30 seconds, so a
  # call that took that long was a timeout.
  defp recorded_error(%{"duration_us" => duration})
       when is_integer(duration) and duration >= @timeout_ms * 1000,
       do: :timeout

  defp recorded_error(_recorded), do: :connection_failed

  defp do_request(%{method: method, url: url, body: body} = request) do
    uri = URI.new!(url)
    headers = [user_agent() | credentials(uri)] ++ content_type(body)

    case Exchange.run(method_string(method), uri, headers, body, request.deadline) do
      {:ok, %{status: status, headers: headers, body: body}} ->
        body_string = to_text(body)
        headers_map = normalize_headers(headers)
        # Status/body/headers are recorded on the span so the trace replays.
        extra = %{status: status, response_body: body_string, response_headers: headers_map}

        case answer(request, status, body_string, headers_map) do
          {:redirect, next} = redirect -> {redirect, Map.put(extra, :redirected_to, next.url)}
          result -> {result, extra}
        end

      # The name of the error is recorded so that it replays as itself.
      {:error, :timeout} ->
        {{:error, :timeout}, %{error: "Timeout"}}

      {:error, :connection_failed} ->
        {{:error, :connection_failed}, %{error: "ConnectionFailed"}}

      {:error, :no_certificate_authorities} ->
        reason =
          "Nothing was sent to '#{uri.host}'. This computer has no list of certificate " <>
            "authorities, so it cannot check who an https server is. Install the list: " <>
            "on most Linux systems it is the package ca-certificates"

        {{:error, {:denied, reason <> redirected_by(request)}}, %{not_sent: true}}
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # What a completed exchange means: the next request to send when it is a
  # redirect that we follow, otherwise the program's Result.
  defp answer(%{method: method} = request, status, _body, %{"location" => location})
       when status == 303 or (method == :get and status in [301, 302, 307, 308]) do
    next = %{
      request
      | method: :get,
        body: nil,
        url: resolve(encode_url(location), request.url),
        written_url: location,
        redirect: %{from: request.url, method: method, status: status},
        redirects: request.redirects + 1
    }

    {:redirect, next}
  end

  defp answer(_request, status, body, headers), do: classify_response(status, body, headers)

  # A location that cannot be parsed is kept as it is, for `check_url/1` to report.
  defp resolve(location, base) do
    case :uri_string.resolve(location, base) do
      url when is_binary(url) -> url
      {:error, _, _} -> location
    end
  end

  # Map a completed response to the spec Result[HttpResponse, HttpError]:
  # a 2xx is {:ok, HttpResponse}; any other status is Err(Status(code, body))
  # (the spec §6.1 HttpError.Status variant), which the caller can match on.
  defp classify_response(status, body_string, headers) when status >= 200 and status < 300 do
    {:ok, build_response(status, body_string, headers)}
  end

  defp classify_response(status, body_string, _headers) do
    {:error, {:status, status, body_string}}
  end

  # Build the spec HttpResponse: status (Int), body (decoded JSON when the
  # payload is a JSON object/array, else the raw string), headers (Map).
  defp build_response(status, body_string, headers) do
    %{status: status, body: decode_body(body_string), headers: normalize_headers(headers)}
  end

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) -> decoded
      _ -> body
    end
  end

  defp decode_body(body), do: body

  # Skein strings are UTF-8. Bytes that are not UTF-8 (an old Latin-1 page, a
  # picture) are read as Latin-1, one character for each byte, so the result is
  # always a valid string.
  defp to_text(bytes) do
    if String.valid?(bytes), do: bytes, else: :unicode.characters_to_binary(bytes, :latin1)
  end

  # The wire has a list of headers, with the names in lower case. The program gets
  # a map of strings. A recording has that map, and a provider writes one that may
  # spell a name its own way.
  defp normalize_headers(headers) when is_map(headers) do
    Map.new(headers, fn {name, value} -> {String.downcase(to_string(name)), to_string(value)} end)
  end

  defp normalize_headers(headers) when is_list(headers) do
    Enum.reduce(headers, %{}, fn {name, value}, map ->
      # A value may go on in the next line, if that starts with a space.
      value = value |> String.replace(~r/[ \t]*\r?\n[ \t]*/, " ") |> to_text()
      Map.update(map, to_text(name), value, &join(name, &1, value))
    end)
  end

  defp join("location", first, _next), do: first
  defp join("set-cookie", values, next), do: values <> "\n" <> next
  defp join(_name, values, next), do: values <> ", " <> next

  defp user_agent do
    version =
      case :application.get_key(:skein_runtime, :vsn) do
        {:ok, vsn} -> List.to_string(vsn)
        _ -> "dev"
      end

    {"user-agent", "skein/#{version}"}
  end

  # https://user:password@host/ asks for Basic authentication.
  defp credentials(%URI{userinfo: userinfo}) when userinfo in [nil, ""], do: []

  defp credentials(%URI{userinfo: userinfo}) do
    [user | password] = String.split(userinfo, ":", parts: 2)
    credentials = URI.decode(user) <> ":" <> URI.decode(Enum.join(password))
    [{"authorization", "Basic " <> Base.encode64(credentials)}]
  end

  defp content_type(nil), do: []
  defp content_type(_body), do: [{"content-type", "application/json"}]
end
