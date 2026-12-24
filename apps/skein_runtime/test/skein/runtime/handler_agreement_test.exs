defmodule Skein.Runtime.HandlerAgreementTest do
  @moduledoc """
  A handler that can never run is a compile error (E0057). These properties hold the
  compiler to what the runtime does: what the runtime runs has to compile, and what
  compiles has to run.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Skein.Runtime.Schedule
  alias Skein.Runtime.Server

  # What the server asks a compiled module for. The route is one for the whole test.
  defmodule OneRoute do
    def __handlers__,
      do: [%{source: :http, method: :get, route: :persistent_term.get(__MODULE__), handler: :hit}]

    def hit(_req), do: {:respond_text, 200, "hit"}
  end

  setup do
    on_exit(&Schedule.reset_all/0)
  end

  defp refused?(handler) do
    source = "module M { capability http.in capability schedule.trigger #{handler} }"
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
    assert Enum.all?(errors, &(&1.code == "E0057")), inspect(errors)
    errors != []
  end

  defp in_quotes(text) do
    text
    |> Skein.Analyzer.Capabilities.quoted()
    |> String.replace(["\n", "\t"], &if(&1 == "\n", do: "\\n", else: "\\t"))
  end

  describe "a cron expression" do
    defp schedule_refused?(cron),
      do: refused?("handler schedule #{in_quotes(cron)} () -> { trace.annotate(\"a\", 1) }")

    # Some moment of a leap year at which the handler is due
    defp due?(cron) do
      {:ok, compiled} = Schedule.compile_cron(cron)

      Enum.any?(Date.range(~D[2024-01-01], ~D[2024-12-31]), fn date ->
        Enum.any?(0..23, fn hour ->
          Enum.any?(
            0..59,
            &Schedule.cron_match?(compiled, DateTime.new!(date, Time.new!(hour, &1, 0)))
          )
        end)
      end)
    end

    property "compiles exactly when the runtime takes it" do
      piece = member_of(~w(* 0 5 7 12 31 59 60 99 / - , a) ++ [" "])
      loose = map(list_of(piece, max_length: 12), &Enum.join/1)
      field = map(list_of(piece, min_length: 1, max_length: 3), &Enum.join/1)
      five_fields = map(list_of(field, length: 5), &Enum.join(&1, " "))

      check all(cron <- one_of([loose, five_fields])) do
        assert schedule_refused?(cron) == match?({:error, _}, Schedule.register(cron, M, :f)),
               inspect(cron)
      end
    end

    property "with fields that are right compiles exactly when its time comes" do
      number = fn range -> map(integer(range), &to_string/1) end

      field = fn min..max//_ = range ->
        frequency([
          {2, constant("*")},
          {3, number.(range)},
          {1, map({number.(range), number.(range)}, fn {a, b} -> "#{a},#{b}" end)},
          {1, map(integer(min..max), &"#{&1}-#{max}")},
          {1, map(integer(1..max), &"*/#{&1}")}
        ])
      end

      # Mostly the days and months that matter: only few months lack a day
      day = one_of([field.(1..31), member_of(~w(29 30 31 30,31 30-31 28,31))])
      month = one_of([field.(1..12), member_of(~w(2 4 2,4 6,9,11 2-3))])
      weekday = frequency([{3, constant("*")}, {1, field.(0..7)}])

      check all(fields <- fixed_list([field.(0..59), field.(0..23), day, month, weekday])) do
        cron = Enum.join(fields, " ")

        if schedule_refused?(cron) do
          assert {:error, "Invalid cron expression: day " <> _} = Schedule.compile_cron(cron)
          [_minute, _hour, day, month, "*"] = fields

          refute Enum.any?(Date.range(~D[2024-01-01], ~D[2024-12-31]), fn date ->
                   {:ok, every_day} = Schedule.compile_cron("* * #{day} * *")
                   {:ok, every_month} = Schedule.compile_cron("* * * #{month} *")
                   moment = DateTime.new!(date, ~T[00:00:00])

                   Schedule.cron_match?(every_day, moment) and
                     Schedule.cron_match?(every_month, moment)
                 end),
                 cron
        else
          assert due?(cron), cron
        end
      end
    end
  end

  describe "a route" do
    defp status(port, path) do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")

      answer = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.close(socket)

      case answer do
        {:ok, "HTTP/1.1 " <> <<status::binary-size(3), _::binary>>} -> status
        {:ok, "HTTP/1.0 " <> <<status::binary-size(3), _::binary>>} -> status
        {:error, _closed} -> "none"
      end
    end

    # The requests that could be meant: as it is written, without what is not in a path,
    # and with that percent-encoded
    defp requests(route) do
      path = "/" <> (route |> String.split("/", trim: true) |> Enum.join("/"))
      path = String.replace(path, ":id", "7")

      Enum.uniq([
        path,
        path |> String.split(["?", "#"]) |> hd(),
        URI.encode(path),
        URI.encode(path, &(URI.char_unreserved?(&1) or &1 == ?/))
      ])
    end

    @tag capture_log: true
    property "compiles exactly when a request to the server can reach it" do
      :persistent_term.put(OneRoute, "/")
      {:ok, server} = Server.start_link(module: OneRoute, port: 0)
      port = Skein.Runtime.TestPorts.server_port(server)

      on_exit(fn -> :persistent_term.erase(OneRoute) end)

      odd = ["?", "#", " ", "\t", "\n", "\u007f", "\u00a0", "\u00fc", "\u2028"]
      pieces = ~w(/ / /a b /:id/ . .. % %20 * | \\ ") ++ ["<", "{", "$", "&", "=", "+", ";"]

      check all(
              route <- map(list_of(member_of(pieces ++ odd), max_length: 6), &Enum.join/1),
              # Two parameters with one name are another error
              length(String.split(route, ":id")) <= 2,
              max_runs: 300
            ) do
        :persistent_term.put(OneRoute, route)
        reached? = Enum.any?(requests(route), &(status(port, &1) == "200"))

        refused? =
          refused?("handler http GET #{in_quotes(route)} (req) -> { respond.text(200, \"\") }")

        assert refused? == not reached?, inspect(route)
      end

      Server.stop(server)
    end
  end
end
