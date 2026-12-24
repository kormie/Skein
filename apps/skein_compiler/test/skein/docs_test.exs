defmodule Skein.DocsTest do
  @moduledoc """
  Rules for the documents themselves: Markdown files and docs site pages.

  - A link into this repository or to the docs site leads to a file, a page or a
    heading that exists. Nothing here uses the network, so links to other sites are
    not checked.
  - A page that `mix docs` copies into the API reference works there too.
  - A page that is in `docs/` and on the site says the same in both places.
  - The README and the pages in `docs/` do not show what `skein version` prints, so a
    release does not touch them.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @pages Path.join(@root, "docs/site/src/content/docs")
  @public Path.join(@root, "docs/site/public")

  # Folders that hold fetched or generated files.
  @skipped ~w(.git .elixir_ls .skein _build burrito_out deps dist node_modules tmp)

  # These appear on the site only when it is built (ExDoc, the llms.txt plugin) or
  # deployed (install.sh).
  @built ~w(api llms.txt llms-full.txt llms-small.txt install.sh)

  @site_url "https://kormie.github.io/Skein"
  @file_url ~r{\Ahttps://github\.com/kormie/Skein/(?:blob|tree)/main/}
  @own_url ~r{https://(?:kormie\.github\.io/Skein|github\.com/kormie/Skein/(?:blob|tree)/main)[^\s"'`<>()\[\]\\]*[\w/]}
  @markdown_link ~r{\]\(\s*<?([^)\s>]+)|^\s*\[[^\]]+\]:\s+<?([^\s>]+)|\b(?:href|src)="([^"]+)"|^\s*link: (\S+)}

  test "every link to a file or page of this project leads somewhere" do
    broken =
      for file <- files(@root, ~w(.md .mdx .yml)),
          {link, line} <- links(File.read!(file)),
          {:error, reason} <- [follow(link, file)] do
        "#{Path.relative_to(file, @root)}:#{line}: #{link} (#{reason})"
      end

    assert broken == [], "broken links:\n" <> Enum.join(broken, "\n")
  end

  # The copy is alone in its folder, so a link to a file next to the original breaks.
  test "a page that is copied into the API reference links by full address" do
    mix = File.read!(Path.join(@root, "mix.exs"))
    copied = ~r{"(docs/\w+\.md)":} |> Regex.scan(mix, capture: :all_but_first) |> List.flatten()
    assert "docs/ARCHITECTURE.md" in copied

    relative =
      for page <- copied,
          {link, line} <- links(File.read!(Path.join(@root, page))),
          not (link =~ ~r/\A(?:#|[a-z]+:)/),
          do: "#{page}:#{line}: #{link}"

    assert relative == [], "write the full address:\n" <> Enum.join(relative, "\n")
  end

  for {page, copy} <- [
        {"docs/STABILITY.md", "reference/stability.md"},
        {"docs/ROADMAP.md", "roadmap/overview.md"}
      ] do
    test "#{page} and its copy on the site say the same" do
      assert words(Path.join(@pages, unquote(copy))) == words(Path.join(@root, unquote(page)))
    end
  end

  # The title is in another place on the site, and the links lead there by another way.
  defp words(file) do
    file
    |> File.read!()
    |> String.replace(~r/\A(?:---\n.*?\n---|# [^\n]*)\n/s, "")
    |> String.replace(~r/\]\([^)]*\)/, "]")
  end

  test "the README and the docs do not show the version that `skein version` prints" do
    showing =
      for file <- [Path.join(@root, "README.md") | files(Path.join(@root, "docs"), ~w(.md .mdx))],
          not String.starts_with?(file, Path.join(@root, "docs/history")),
          {line, number} <- lines(File.read!(file)),
          line =~ ~r/\bskein v?\d+\.\d+\.\d+/i,
          do: "#{Path.relative_to(file, @root)}:#{number}: #{line}"

    assert showing == [], "leave the number out:\n" <> Enum.join(showing, "\n")
  end

  # -- Finding links --------------------------------------------------------------

  defp files(directory, extensions) do
    directory
    |> File.ls!()
    |> Enum.reject(&(&1 in @skipped))
    |> Enum.map(&Path.join(directory, &1))
    |> Enum.flat_map(fn path ->
      cond do
        File.dir?(path) -> files(path, extensions)
        Path.extname(path) in extensions -> [path]
        true -> []
      end
    end)
  end

  # A full address of this project means the same thing everywhere, so those are
  # taken from code too. Other link syntax counts only outside code.
  defp links(text) do
    full =
      for {line, number} <- lines(text), [url] <- Regex.scan(@own_url, line), do: {url, number}

    written =
      for {line, number} <- text |> without_code() |> lines(),
          [_match | groups] <- Regex.scan(@markdown_link, line),
          do: {List.last(groups), number}

    Enum.uniq(full ++ written)
  end

  defp lines(text), do: text |> String.split("\n") |> Enum.with_index(1)

  defp without_code(text) do
    ~r/^ *(```|~~~).*?^ *\1 *$/ms
    |> Regex.replace(text, fn block -> String.duplicate("\n", length(lines(block)) - 1) end)
    |> String.replace(~r/`[^`\n]+`/, "")
  end

  # -- Following a link ----------------------------------------------------------

  defp follow(link, file) do
    [address | anchor] = String.split(link, "#", parts: 2)
    on_site? = String.starts_with?(file, @pages)

    cond do
      address == "" -> heading(file, anchor)
      String.starts_with?(address, @site_url) -> page(address, @site_url, anchor)
      address =~ @file_url -> address |> String.replace(@file_url, "") |> file(@root, anchor)
      address =~ ~r/\A[a-z]+:/ -> :ok
      on_site? and address =~ ~r{\A/Skein(/|\z)} -> page(address, "/Skein", anchor)
      on_site? -> {:error, "a link on the site starts with /Skein/"}
      true -> file(address, Path.dirname(file), anchor)
    end
  end

  defp file(address, directory, anchor) do
    path = address |> URI.decode() |> Path.expand(directory)
    if File.exists?(path), do: heading(path, anchor), else: {:error, "no such file"}
  end

  defp page(address, prefix, anchor) do
    name = address |> String.replace_prefix(prefix, "") |> String.trim("/")
    source = if name == "", do: "index", else: name

    cond do
      hd(Path.split(source)) in @built ->
        :ok

      File.regular?(Path.join(@public, source)) ->
        :ok

      path = Enum.find([".md", ".mdx"], &File.exists?(Path.join(@pages, source <> &1))) ->
        heading(Path.join(@pages, source <> path), anchor)

      true ->
        {:error, "no such page"}
    end
  end

  defp heading(_path, []), do: :ok

  defp heading(path, [anchor]) do
    if Path.extname(path) not in [".md", ".mdx"] or anchor in anchors(File.read!(path)),
      do: :ok,
      else: {:error, "no such heading"}
  end

  # GitHub and the site build an anchor from a heading in the same way.
  defp anchors(text) do
    text
    |> String.replace(~r/^ *(```|~~~).*?^ *\1 *$/ms, "")
    |> then(&Regex.scan(~r/^\#{1,6} +(.+?) *$/m, &1, capture: :all_but_first))
    |> Enum.map_reduce(%{}, fn [title], seen ->
      name =
        title
        |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1")
        |> String.downcase()
        |> String.replace(~r/[^\p{L}\p{N}\p{M}_ -]/u, "")
        |> String.replace(" ", "-")

      count = Map.get(seen, name, 0)
      {if(count == 0, do: name, else: "#{name}-#{count}"), Map.put(seen, name, count + 1)}
    end)
    |> elem(0)
  end
end
