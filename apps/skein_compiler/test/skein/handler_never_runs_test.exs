defmodule Skein.HandlerNeverRunsTest do
  @moduledoc """
  `handler schedule "99 * * * *"` waits for a minute that does not exist, and no request
  has the path of `handler http GET "/a?x=1"`. The program would start without the handler
  and say nothing, so the declaration is an error (E0057).

  That the compiler and the runtime mean the same is tested in the runtime, in
  `handler_agreement_test.exs`.
  """
  use ExUnit.Case, async: true

  defp errors(source) do
    {:ok, %{errors: errors}} = Skein.Compiler.check_string(source)
    errors
  end

  defp schedule(cron) do
    errors("""
    module M {
      capability schedule.trigger
      handler schedule "#{cron}" () -> { trace.annotate("ran", true) }
    }
    """)
  end

  defp route(route) do
    errors("""
    module M {
      capability http.in
      handler http GET "#{route}" (req) -> { respond.text(200, "hit") }
    }
    """)
  end

  describe "a cron expression" do
    test "that is wrong is an error that says what is wrong with it" do
      for {cron, reason} <- [
            {"nope", "Invalid cron expression: expected 5 space-separated fields"},
            {"", "Invalid cron expression: expected 5 space-separated fields"},
            {"0 * * * * *", "Invalid cron expression: expected 5 space-separated fields"},
            {"99 * * * *", "Invalid cron field 'minute': value 99 out of range 0-59"},
            {"0 24 * * *", "Invalid cron field 'hour': value 24 out of range 0-23"},
            {"0 0 * * MON", "Invalid cron field 'weekday': 'MON' is not a number"},
            {"*/0 * * * *", "Invalid cron field 'minute': invalid step '0'"},
            {"0 17-9 * * *", "Invalid cron field 'hour': range '17-9' is reversed"},
            {"0/15 * * * *",
             "Invalid cron field 'minute': '0/15' has a step without a range, write '0-59/15'"},
            {"0 1,8/2 * * *",
             "Invalid cron field 'hour': '8/2' has a step without a range, write '8-23/2'"},
            {"0 0 31 2 *", "Invalid cron expression: day '31' never comes in month '2'"},
            {"0 0 31 4,6 *", "Invalid cron expression: day '31' never comes in month '4,6'"}
          ] do
        assert [error] = schedule(cron), cron
        assert %{code: "E0057", severity: :error, location: %{line: 3, col: 3}} = error
        assert error.message == reason <> ". This handler would never run"

        assert error.fix_hint ==
                 "Write five fields: minute, hour, day of the month, month and weekday, " <>
                   "such as \"30 9 * * 1-5\" for 9:30 from Monday to Friday"
      end
    end

    test "that names some moment is fine" do
      for cron <- [
            "* * * * *",
            "*/5 * * * *",
            "30 9-17 * * 1,3,5",
            "0 0 1-31/10 * 7",
            "0 0 29 2 *",
            "0 0 31 1-12 *",
            # The day or the weekday is enough, and February has Mondays
            "0 0 31 2 1"
          ] do
        assert schedule(cron) == [], cron
      end
    end
  end

  describe "a route" do
    test "that no request can have as its path is an error with the path that is meant" do
      for {route, path} <- [
            {"/a?x=1", "/a"},
            {"/users/:id?verbose=1", "/users/:id"},
            {"/a#top", "/a"},
            {"/a?x=#1", "/a"},
            {"/a b", "/a%20b"},
            {"/a\\tb", "/a%09b"},
            {" /a ", "/a"},
            {"?x=1", "/"},
            {" ", "/"}
          ] do
        assert [error] = route(route), route
        assert %{code: "E0057", severity: :error, location: %{line: 3, col: 3}} = error
        assert error.message =~ "The path of a request has no white space, control characters, "
        assert error.fix_code == ~s|"#{path}"|
        assert error.fix_changes == :code
        assert error.fix_hint =~ ~s|"#{path}"|
        assert route(path) == []
      end
    end

    test "that a request can have is fine, however unusual it is" do
      for route <- ["/", "", "a", "/a/", "//a", "/a%20b", "/\u00fc", "/a|b", "/a*", "/:id.json"] do
        assert route(route) == [], route
      end
    end
  end

  test "the name of a queue or a topic can be anything" do
    for source <- ~w(queue topic) do
      assert errors("""
             module M {
               capability #{source}.consume
               handler #{source} "what? a #1 name" (msg) -> { trace.annotate("ran", true) }
             }
             """) == []
    end
  end
end
