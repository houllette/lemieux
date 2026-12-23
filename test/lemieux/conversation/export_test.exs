defmodule Lemieux.Conversation.ExportTest do
  use ExUnit.Case, async: true

  alias Lemieux.Conversation.Export
  alias Lemieux.Entry

  test "a stop hook's message is exported as lmx speaking, without its tag" do
    entries = [
      Entry.new(:user, %{"text" => "migrate the module"}),
      Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "Step 1 is done."}]}),
      Entry.new(:user, %{
        "text" => "[lmx continue] You ended your turn, but your plan still has open tasks:",
        "stop_hook" => true
      })
    ]

    markdown = Export.markdown(%{id: "01M3TESTEXPORT0000000000000", entries: entries})

    assert markdown =~ "## You\n\nmigrate the module"
    assert markdown =~ "## lmx · sent back\n\nYou ended your turn"
    refute markdown =~ "## You\n\n[lmx continue]"
  end

  test "the export distinguishes results from calls and bounds untrusted Markdown" do
    entries = [
      Entry.new(:assistant, %{"content" => [%{"type" => "thinking", "text" => "private"}]}),
      Entry.new(:assistant, %{"tool_calls" => [%{"name" => "list", "arguments" => %{"n" => 1}}]}),
      Entry.new(:tool_result, %{"name" => "list", "output" => nil}),
      Entry.new(:assistant, %{
        "content" => [%{"type" => "text", "text" => "Checking."}],
        "tool_calls" => [%{"name" => "read", "arguments" => %{"path" => "`file`\nignored"}}]
      }),
      Entry.new(:tool_result, %{
        "name" => "read",
        "error" => true,
        "output" => "```\n" <> Enum.join(1..21, "\n")
      }),
      Entry.new(:compaction, %{}),
      Entry.new(:error, %{"reason" => "unavailable"}),
      Entry.new(:cancelled, %{})
    ]

    text = Export.markdown(%{id: "01M3TESTEXPORT0000000000000", entries: entries})
    assert text =~ "- **list**\n"
    assert text =~ "<summary>list result</summary></details>"
    assert text =~ "## lmx\n\nChecking.\n\n- **read** `'file'`"
    assert text =~ "<summary>read failed</summary>\n\n```\n'''"
    assert text =~ "\n19\n… 2 more lines\n```"
    assert text =~ "_The earlier conversation was summarised here._"
    assert text =~ "> error: unavailable"
    assert text =~ "_Cancelled._"
    refute text =~ "private"
    refute text =~ "ignored"
  end
end
