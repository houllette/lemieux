defmodule Lemieux.CLI.ACP.WireTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.ACP.Wire

  test "approval titles show the command or file even when the editor hides raw input" do
    for {name, arguments, title} <- [
          {"bash", %{"command" => "echo one\necho two"}, "echo one\\necho two"},
          {"write", %{"path" => "a file.txt", "content" => "body"}, "write a file.txt"},
          {"edit", %{"path" => "a\rb", "old" => "body"}, "edit a\\rb"},
          {"read", %{"path" => "part.txt"}, "read part.txt"},
          {"fixture__echo", %{"path" => "other"}, "fixture__echo"},
          {"bash", %{"command" => nil}, "bash"}
        ] do
      call = %{id: "c1", name: name, arguments: arguments}

      assert %{"toolCall" => %{"title" => ^title, "name" => ^name, "rawInput" => ^arguments}} =
               Wire.permission(1, "session", call)

      assert %{"title" => ^title} = Wire.permission(2, "session", call)
      assert %{"title" => ^title, "rawInput" => ^arguments} = Wire.tool(1, call)
    end
  end

  test "v2 diffs carry structured operations and a complete text patch" do
    event = {:diff, "/workspace/a file.txt", "before\n\n", "after"}
    packet = Wire.tool_event("edit", event, 2)
    assert [%{"type" => "diff", "changes" => [change], "patch" => patch}] = packet["content"]

    assert change == %{
             "operation" => "modify",
             "path" => "/workspace/a file.txt",
             "fileType" => "text"
           }

    assert patch["format"] == "git_patch"
    assert patch["text"] =~ "@@ -1,2 +1,1 @@\n-before\n-\n+after\n\\ No newline at end of file\n"
    assert patch["text"] =~ "\"a//workspace/a file.txt\""

    assert [%{"oldText" => "before\n\n", "newText" => "after"}] =
             Wire.tool_event("edit", event, 1)["content"]
  end

  test "v2 new files are additions with an empty original side" do
    assert [%{"changes" => [%{"operation" => "add"}], "patch" => patch}] =
             Wire.tool_event("write", {:diff, "/workspace/new.txt", nil, "created\n"}, 2)[
               "content"
             ]

    assert patch["text"] =~ "--- /dev/null\n"
    assert patch["text"] =~ "@@ -0,0 +1,1 @@\n+created\n"
  end
end
