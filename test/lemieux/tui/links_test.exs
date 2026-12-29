defmodule Lemieux.TUI.LinksTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Text.{Line, Span}
  alias Lemieux.TUI.{Blocks, Links, RichText, Theme, Width}

  defp view(text), do: %{rows: RichText.lines([{:model, text}], 200), bottom: 0}

  test "opens a Markdown label and a bare URL at the clicked cell" do
    text = "Read [guide](https://example.com/guide) or https://example.org/x."
    assert Links.target_at(view(text), {0, 8}, nil) == "https://example.com/guide"
    assert Links.target_at(view(text), {0, 46}, nil) == "https://example.org/x"
    assert Links.target_at(view(text), {0, 0}, nil) == nil
    assert Links.target_at(view(text), {1, 8}, nil) == nil
  end

  test "a rendered link opens from its label or destination" do
    text = "Visit [Google](https://google.com) today"
    assert Links.target_at(view(text), {0, 9}, nil) == "https://google.com"
    assert Links.target_at(view(text), {0, 23}, nil) == "https://google.com"
    assert Links.target_at(view(text), {0, 0}, nil) == nil
  end

  test "a wrapped destination stays clickable when its first row has scrolled away" do
    url = "https://example.com/path/to/doc?line=15#notes"

    for text <- [url, "[doc](<#{url}>)"] do
      rows = RichText.lines([{:model, text}], 15)
      assert length(rows) > 2
      visible = %{rows: [Enum.at(rows, 1)], bottom: 1}
      assert Links.target_at(visible, {1, 0}, nil, 15) == url
    end
  end

  test "each clipped table link retains its own destination through the ellipsis" do
    left = "https://example.com/projects/long-project-name?q=one#details"
    right = "https://example.com/projects/long-project-name?q=two#review"
    text = "| One | Two |\n| --- | --- |\n| [項目](#{left}) | [Project](#{right}) |"
    rows = text |> Blocks.rows(Theme.default()) |> RichText.lines(76)
    view = %{rows: rows, bottom: 3}
    row = Enum.map_join(List.last(rows).spans, & &1.content)
    assert [first, second] = String.split(row, "  ")
    assert String.ends_with?(first, "…")
    assert String.ends_with?(second, "…")
    edge = Width.of(first)

    for column <- [2, 3, 16, edge - 1] do
      assert Links.target_at(view, {3, column}, nil, 76) == left
    end

    for column <- [edge + 4, edge + 22, Width.of(row) - 1] do
      assert Links.target_at(view, {3, column}, nil, 76) == right
    end

    for column <- [edge, edge + 1], do: refute(Links.target_at(view, {3, column}, nil, 76))
  end

  test "a clipped label in a table header retains the URL and still rejects other schemes" do
    url = "https://example.org/path?a=b#fragment"
    table = "| [a long heading](#{url}) | [unsafe](other://example.com/path) |\n| ---: | :---: |"
    rows = table |> Blocks.rows(Theme.default()) |> RichText.lines(26)
    view = %{rows: rows, bottom: 0}
    assert Links.target_at(view, {1, 2}, nil, 26) == url
    refute Links.target_at(view, {1, 17}, nil, 26)
  end

  test "only existing local files resolve and other URI schemes are ignored" do
    path = Path.join(System.tmp_dir!(), "lmx-link-#{System.unique_integer([:positive])}.ex")
    File.write!(path, ":ok")
    on_exit(fn -> File.rm(path) end)

    assert Links.target_at(view("Open #{path}"), {0, 6}, nil) == path
    assert Links.target_at(view("Open [file](#{path})"), {0, 8}, nil) == path
    assert Links.target_at(view("javascript:alert(1)"), {0, 5}, nil) == nil
    assert Links.target_at(view("./missing.ex"), {0, 4}, Path.dirname(path)) == nil
  end

  test "an ordinary word stays inert beside real local documentation links" do
    text = "Use `lmx`: docs/getting-started.md"
    row = view(text)

    assert Links.target_at(row, {0, 5}, File.cwd!()) == nil

    assert Links.target_at(row, {0, 12}, File.cwd!()) ==
             Path.join(File.cwd!(), "docs/getting-started.md")
  end

  test "macOS opens Markdown in a text editor instead of its file association" do
    assert Links.opener_command("/repo/docs/guide.md", {:unix, :darwin}) ==
             {"open", ["-t", "/repo/docs/guide.md"]}

    assert Links.opener_command("https://example.com", {:unix, :darwin}) ==
             {"open", ["https://example.com"]}

    assert Links.opener_command("https://example.com/guide.md", {:unix, :darwin}) ==
             {"open", ["https://example.com/guide.md"]}
  end

  test "a URL stays clickable on both sides of a soft wrap" do
    style = %ExRatatui.Style{modifiers: [:underlined]}

    rows = [
      Line.new([Span.new("see "), Span.new("https://exam", style: style)]),
      Line.new([Span.new("ple.com/guide", style: style)])
    ]

    view = %{rows: rows, bottom: 0}

    assert Links.target_at(view, {1, 6}, nil, 16) == "https://example.com/guide"
    assert Links.target_at(view, {0, 3}, nil, 16) == "https://example.com/guide"
  end
end
