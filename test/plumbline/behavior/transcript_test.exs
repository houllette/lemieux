defmodule Lemieux.TranscriptCompatibilityTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Store}
  alias Lemieux.Store.JSONL
  @moduletag obligation: "transcript.compatibility", tmp_dir: true

  @tag scenario: "reopen"
  test "a second reader sees the entire ordered log", %{tmp_dir: dir} do
    original = JSONL.new(dir)
    first = Entry.new(:user, %{"text" => "hello"})
    second = Entry.new(:assistant, %{"content" => []}, parent: first, seq: 1)
    :ok = Store.append(original, "s", [first])
    :ok = Store.append(original, "s", [second])
    assert Store.read(JSONL.new(dir), "s") == {:ok, [first, second]}
  end

  @tag scenario: "unknown"
  test "an unknown version preserves all transcript bytes", %{tmp_dir: dir} do
    first = Entry.new(:user, %{"text" => "hello"})
    second = Entry.new(:user, %{"text" => "new"}, parent: first, seq: 1)
    future = second |> Entry.encode!() |> JSON.decode!() |> Map.put("v", 999)
    bytes = Entry.encode!(first) <> "\n" <> JSON.encode!(future) <> "\n"
    path = Path.join(dir, "s.jsonl")
    File.write!(path, bytes)
    assert {:error, {:unreadable, "s", reason}} = Store.read(JSONL.new(dir), "s")
    assert reason =~ "999"
    assert File.read!(path) == bytes
  end
end
