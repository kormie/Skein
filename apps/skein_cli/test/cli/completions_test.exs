defmodule Skein.CLI.CompletionsTest do
  @moduledoc """
  The script that `skein completions zsh` prints has every command that the help text
  lists.
  """
  use ExUnit.Case, async: true

  alias Skein.CLI

  test "completions zsh returns a zsh completion script" do
    assert {:ok, script} = CLI.completions(["zsh"])
    assert script =~ "#compdef skein"
    assert script =~ "_skein"
  end

  test "every subcommand in the help text appears in the completion script" do
    {:ok, script} = CLI.completions(["zsh"])
    usage = Skein.CLI.Main.usage_text()

    commands =
      Regex.scan(~r/^  (\w[\w-]*)\b/m, usage)
      |> Enum.map(fn [_, command] -> command end)
      |> Enum.uniq()

    assert commands != []

    for command <- commands do
      assert script =~ command,
             "subcommand '#{command}' from skein help is missing from the zsh completions"
    end
  end

  test "every option in the help of a command is completed for that command" do
    {:ok, script} = CLI.completions(["zsh"])

    for command <- Skein.CLI.Usage.commands(), {option, _description} <- command.options do
      [flag | _value] = String.split(option)
      [_, branch] = Regex.run(~r/^    #{command.name}\)\n(.*?);;/ms, script)

      assert branch =~ "'#{flag}[" or branch =~ "'*#{flag}[",
             "skein #{command.name} #{flag} is missing from the zsh completions"
    end
  end

  test "a command that takes a .skein file completes one" do
    {:ok, script} = CLI.completions(["zsh"])

    for command <- Skein.CLI.Usage.commands(), command.args =~ "file.skein" do
      [_, branch] = Regex.run(~r/^    #{command.name}\)\n(.*?);;/ms, script)
      assert branch =~ "*.skein"
    end
  end

  test "new --backend offers the recognized llm backends" do
    {:ok, script} = CLI.completions(["zsh"])
    assert script =~ "anthropic bedrock openai_compatible test"
  end

  test "compile completes .skein files and trace --kind offers span kinds" do
    {:ok, script} = CLI.completions(["zsh"])
    assert script =~ "*.skein"
    assert script =~ "http llm tool"
  end

  test "unsupported shells are a structured error" do
    assert {:error, message} = CLI.completions(["fish"])
    assert message =~ "zsh"
  end

  test "missing shell argument is a usage error" do
    assert {:error, message} = CLI.completions([])
    assert message =~ "Usage"
  end
end
