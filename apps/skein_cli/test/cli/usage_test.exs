defmodule Skein.CLI.UsageTest do
  @moduledoc "`skein help` and `skein <command> --help` print the same facts."
  use ExUnit.Case, async: true

  alias Skein.CLI.Usage

  test "every command has a help text with all its options" do
    for command <- Usage.commands() do
      assert {:ok, text} = Usage.command(command.name)
      assert text =~ "Usage: skein #{command.name}"
      assert text =~ command.about

      for {option, lines} <- command.options, part <- [option | lines] do
        assert text =~ part
      end
    end
  end

  test "the general help lists every command and every option with its command" do
    overview = Usage.overview("1.2.3")
    assert overview =~ "Skein 1.2.3"
    assert overview =~ "skein <command> --help"

    for command <- Usage.commands() do
      assert overview =~ "\n  #{command.name} "

      for {option, _lines} <- command.options, option != "--json" do
        assert overview =~ "\n  #{command.name} #{option} "
      end
    end
  end

  test "every option that a command accepts is in its help" do
    # An unknown option is an error that names it, so an accepted one is not.
    for {command, run} <- [
          {"build", &Skein.CLI.build/1},
          {"test", &Skein.CLI.test_all/1},
          {"run", &Skein.CLI.run_config/1},
          {"trace", &Skein.CLI.trace/1}
        ],
        %{options: options} = Enum.find(Usage.commands(), &(&1.name == command)),
        {option, _lines} <- options,
        option != "--json" do
      [flag | _value] = String.split(option)
      assert {:error, message} = run.(["/no/such/project", flag, "not-a-valid-value"])
      refute message =~ "Unknown option", "skein #{command} does not accept #{flag}"
    end
  end

  test "the mix aliases pass leading options on to skein" do
    aliases =
      "../../../../mix.exs"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "Skein.CLI.Main.dispatch(["))

    assert length(aliases) == 6
    # Without the `--`, `mix run` takes --help and --last for itself.
    for line <- aliases, do: assert(line =~ ~r/\)' --"\],$/)
  end

  test "lines fit in 80 columns" do
    texts = [
      Usage.overview("1.0.0") | for(c <- Usage.commands(), do: elem(Usage.command(c.name), 1))
    ]

    for text <- texts, line <- String.split(text, "\n") do
      assert String.length(line) <= 80, "too long: #{line}"
    end
  end

  test "an unknown command has no help" do
    assert Usage.command("no-such-command") == :error
  end
end
