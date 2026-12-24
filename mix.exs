defmodule Skein.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "1.0.0-rc.5",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases(),

      # ExDoc
      name: "Skein",
      source_url: "https://github.com/kormie/Skein",
      homepage_url: "https://kormie.github.io/Skein/",
      docs: docs()
    ]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.35", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "Skein.Compiler",
      output: "docs/site/public/api",
      formatters: ["html"],
      extras: [
        "docs/SKEIN_SPEC.md": [title: "Language Specification"],
        "docs/ARCHITECTURE.md": [title: "Architecture"]
      ],
      groups_for_modules: [
        "Standard Library": ~r/Skein\.Runtime\.Stdlib\./,
        Compiler: ~r/Skein\.(Compiler|Lexer|Parser|Analyzer|AST|CodeGen|Error)/,
        Runtime: ~r/Skein\.Runtime\./,
        CLI: ~r/Skein\.CLI/,
        LSP: ~r/Skein\.Lsp/
      ],
      nest_modules_by_prefix: [
        Skein.Runtime.Stdlib,
        Skein.Runtime,
        Skein.CodeGen,
        Skein.Lsp
      ],
      before_closing_head_tag: &before_closing_head_tag/1
    ]
  end

  defp before_closing_head_tag(:html) do
    """
    <style>
      /* Link back to main docs site */
      .sidebar-projectLink a::after {
        content: " — API Reference";
      }
    </style>
    """
  end

  defp before_closing_head_tag(_), do: ""

  defp releases do
    [
      skein: [
        applications: [
          skein_cli: :permanent,
          skein_compiler: :permanent,
          skein_runtime: :permanent,
          skein_lsp: :permanent,
          # runtime: false deps are excluded from releases unless listed;
          # :load ships them started-on-demand (Bedrock credential chain).
          aws_credentials: :load,
          jsx: :load,
          eini: :load,
          iso8601: :load
        ],
        steps: [&remove_last_release/1, :assemble, &Burrito.wrap/1],
        burrito: [
          targets: [
            linux: [os: :linux, cpu: :x86_64],
            linux_arm: [os: :linux, cpu: :aarch64],
            macos: [os: :darwin, cpu: :x86_64],
            macos_arm: [os: :darwin, cpu: :aarch64]
          ]
        ]
      ]
    ]
  end

  # `mix release` copies over the last release and removes nothing, so after an update
  # both versions of a library are in there. Burrito compiles the C code of a library
  # again for the target, but only in the first folder with that name. When that is the
  # old version, the new one keeps the file for the machine that built it, and the
  # binary cannot load it.
  defp remove_last_release(release) do
    File.rm_rf!(release.path)
    release
  end

  # The aliases use Skein.CLI.Main.dispatch/1, as the standalone binary does, so
  # they print the same and have the same exit codes. The trailing `--` hands every
  # argument to Skein: without it `mix run` reads leading flags such as --help or
  # --last as its own.
  defp aliases do
    [
      "skein.compile": ["run -e 'Skein.CLI.Main.dispatch([\"compile\" | System.argv()])' --"],
      "skein.new": ["run -e 'Skein.CLI.Main.dispatch([\"new\" | System.argv()])' --"],
      "skein.build": ["run -e 'Skein.CLI.Main.dispatch([\"build\" | System.argv()])' --"],
      "skein.test": ["run -e 'Skein.CLI.Main.dispatch([\"test\" | System.argv()])' --"],
      "skein.run": ["run -e 'Skein.CLI.Main.dispatch([\"run\" | System.argv()])' --"],
      "skein.trace": ["run -e 'Skein.CLI.Main.dispatch([\"trace\" | System.argv()])' --"],
      # For work on Skein itself, so it is not a command of `skein`. It replays
      # recorded answers unless it gets `-- --live`.
      "skein.bench": ["run -e 'Skein.CLI.Bench.main(System.argv())'"],
      docs: ["docs"]
    ]
  end
end
